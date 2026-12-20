import 'package:postgres/postgres.dart';

import 'expense_allocator.dart';

class BatchExpenseOutcome {
  const BatchExpenseOutcome({
    required this.expenseId,
    required this.chunks,
    required this.warnings,
    required this.shortage,
  });

  final int expenseId;
  final List<AllocationChunk> chunks;
  final List<String> warnings;
  final AllocationShortage? shortage;
}

int _batchInteger(Object? value) {
  if (value == null) return 0;
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(value.toString()) ?? 0;
}

int _batchMin(int left, int right) => left < right ? left : right;

Future<List<BatchExpenseOutcome>> allocateOrderExpensesBatch(
  TxSession tx,
  int orderId,
) async {
  final orderRows = await tx.execute(r'''
    SELECT COALESCE(order_date::date, created_at::date)::text
    FROM orders
    WHERE id = $1
    FOR UPDATE
  ''', parameters: [orderId]);
  if (orderRows.isEmpty) {
    throw AllocationExpenseNotFound(orderId);
  }

  final cutoffDate = orderRows.first[0]?.toString();
  if (cutoffDate == null || cutoffDate.isEmpty) {
    throw const OrderDateMissing();
  }

  final expenseRows = await tx.execute(r'''
    SELECT id, raw_material_id, product_barcode, quantity_kg::text
    FROM material_expenses
    WHERE order_id = $1
    ORDER BY id ASC
    FOR UPDATE
  ''', parameters: [orderId]);
  if (expenseRows.isEmpty) return <BatchExpenseOutcome>[];

  final rawMaterialIds = expenseRows
      .map((row) => _batchInteger(row[1]))
      .where((id) => id > 0)
      .toSet()
      .toList();
  final expenseIds = expenseRows
      .map((row) => _batchInteger(row[0]))
      .toList();
  final barcodes = expenseRows
      .map((row) => row[2]?.toString())
      .where((barcode) => barcode != null && barcode.isNotEmpty)
      .cast<String>()
      .toSet()
      .toList();

  if (rawMaterialIds.isEmpty || barcodes.isEmpty) {
    return expenseRows.map((row) {
      final expenseId = _batchInteger(row[0]);
      final quantityKg = row[3]?.toString() ?? '0';
      final requiredMg = _batchKgToMg(quantityKg);
      return BatchExpenseOutcome(
        expenseId: expenseId,
        chunks: const <AllocationChunk>[],
        warnings: const <String>[],
        shortage: AllocationShortage(
          expenseId: expenseId,
          requiredMg: requiredMg > 0 ? requiredMg : 1,
          availableMg: 0,
        ),
      );
    }).toList();
  }

  final lotRows = await tx.execute(r'''
    SELECT income.id, income.raw_material_id, income.permit_id,
      income.income_date::text, income.netto_kg::text,
      COALESCE(SUM(allocation.quantity_mg), 0)::bigint AS allocated_mg,
      permit.permit_number
    FROM material_incomes income
    JOIN customs_permits permit ON permit.id = income.permit_id
    LEFT JOIN material_expense_allocations allocation
      ON allocation.material_income_id = income.id
    WHERE income.raw_material_id = ANY($1)
      AND income.permit_id IS NOT NULL
      AND income.income_date IS NOT NULL
      AND income.income_date <= $2::date
      AND permit.permit_date <= income.income_date
      AND permit.valid_until IS NOT NULL
      AND income.income_date <= permit.valid_until
      AND EXISTS (
        SELECT 1
        FROM permit_materials permit_material
        WHERE permit_material.permit_id = income.permit_id
          AND permit_material.raw_material_id = income.raw_material_id
      )
      AND EXISTS (
        SELECT 1
        FROM permit_products permit_product
        WHERE permit_product.permit_id = income.permit_id
          AND permit_product.product_barcode = ANY($3)
      )
    GROUP BY income.id, income.raw_material_id, income.permit_id,
      income.income_date, income.netto_kg, permit.permit_number
    ORDER BY income.income_date ASC, income.id ASC
  ''', parameters: [rawMaterialIds, cutoffDate, barcodes]);

  await tx.execute(r'''
    SELECT income.id
    FROM material_incomes income
    WHERE income.id = ANY(
      SELECT DISTINCT income.id
      FROM material_incomes income
      JOIN customs_permits permit ON permit.id = income.permit_id
      WHERE income.raw_material_id = ANY($1)
        AND income.permit_id IS NOT NULL
        AND income.income_date IS NOT NULL
        AND income.income_date <= $2::date
        AND permit.permit_date <= income.income_date
        AND permit.valid_until IS NOT NULL
        AND income.income_date <= permit.valid_until
    )
    ORDER BY income.id ASC
    FOR UPDATE OF income
  ''', parameters: [rawMaterialIds, cutoffDate]);

  final permitLimitRows = await tx.execute(r'''
    SELECT permit_id, raw_material_id, SUM(net_kg)::text
    FROM permit_materials
    WHERE raw_material_id = ANY($1)
    GROUP BY permit_id, raw_material_id
  ''', parameters: [rawMaterialIds]);

  final permitUsedRows = await tx.execute(r'''
    SELECT income.permit_id, income.raw_material_id,
      SUM(allocation.quantity_mg)::bigint
    FROM material_expense_allocations allocation
    JOIN material_incomes income
      ON income.id = allocation.material_income_id
    WHERE income.raw_material_id = ANY($1)
      AND income.permit_id IS NOT NULL
    GROUP BY income.permit_id, income.raw_material_id
  ''', parameters: [rawMaterialIds]);

  final permitRemainingMg = <String, int>{};
  for (final row in permitLimitRows) {
    final key = '${_batchInteger(row[0])}:${_batchInteger(row[1])}';
    permitRemainingMg[key] = _batchKgToMg(row[2]);
  }
  for (final row in permitUsedRows) {
    final key = '${_batchInteger(row[0])}:${_batchInteger(row[1])}';
    final remaining = permitRemainingMg[key] ?? 0;
    final used = _batchInteger(row[2]);
    permitRemainingMg[key] = remaining > used ? remaining - used : 0;
  }

  final permitProductRows = await tx.execute(r'''
    SELECT permit_id, product_barcode, line_id
    FROM permit_products
    WHERE product_barcode = ANY($1)
  ''', parameters: [barcodes]);

  final permitsByBarcode = <String, Set<int>>{};
  for (final row in permitProductRows) {
    final barcode = row[1]?.toString();
    if (barcode == null) continue;
    permitsByBarcode.putIfAbsent(barcode, () => <int>{})
        .add(_batchInteger(row[0]));
  }

  // TN VED eligibility: (barcode) -> set of permit_ids whose product lines
  // have a TN VED matching this barcode's product TN VED (digits only).
  final tnvedEligiblePermitsByBarcode = <String, Set<int>>{};
  if (barcodes.isNotEmpty) {
    final tnvedRows = await tx.execute(r'''
      SELECT DISTINCT pp.permit_id, pp.product_barcode
      FROM permit_products pp
      JOIN products pr ON pr.barcode = pp.product_barcode
      JOIN permit_product_lines pl ON pl.permit_id = pp.permit_id
      WHERE pp.product_barcode = ANY($1)
        AND pr.tnved IS NOT NULL AND pr.tnved != ''
        AND regexp_replace(pr.tnved, '\D', '', 'g') =
            regexp_replace(pl.tnved, '\D', '', 'g')
    ''', parameters: [barcodes]);
    for (final row in tnvedRows) {
      final barcode = row[1]?.toString();
      if (barcode == null) continue;
      tnvedEligiblePermitsByBarcode.putIfAbsent(barcode, () => <int>{})
          .add(_batchInteger(row[0]));
    }
  }

  final existingRows = await tx.execute(r'''
    SELECT expense_id, material_income_id, quantity_mg
    FROM material_expense_allocations
    WHERE expense_id = ANY($1)
    ORDER BY expense_id ASC, id ASC
  ''', parameters: [expenseIds]);

  final existingByExpense = <int, List<AllocationChunk>>{};
  for (final row in existingRows) {
    final expenseId = _batchInteger(row[0]);
    existingByExpense.putIfAbsent(expenseId, () => <AllocationChunk>[]).add(
      AllocationChunk(
        incomeId: _batchInteger(row[1]),
        quantityMg: _batchInteger(row[2]),
      ),
    );
  }

  final lotRemainingMg = <int, int>{};
  final lotPermitById = <int, int>{};
  final lotsByPermitMaterial = <String, List<Map<String, dynamic>>>{};
  for (final row in lotRows) {
    final lotId = _batchInteger(row[0]);
    final rawMaterialId = _batchInteger(row[1]);
    final permitId = _batchInteger(row[2]);
    final nettoMg = _batchKgToMg(row[4]);
    final allocatedMg = _batchInteger(row[5]);
    lotPermitById[lotId] = permitId;
    lotRemainingMg[lotId] = nettoMg > allocatedMg ? nettoMg - allocatedMg : 0;
    lotsByPermitMaterial
        .putIfAbsent('$permitId:$rawMaterialId', () => <Map<String, dynamic>>[])
        .add({'id': lotId, 'income_date': row[3]?.toString() ?? ''});
  }

  final outcomes = <BatchExpenseOutcome>[];
  final insertRows = <List<Object?>>[];
  final exhaustedAlerts = <String>{};

  for (final expenseRow in expenseRows) {
    final expenseId = _batchInteger(expenseRow[0]);
    final rawMaterialId = _batchInteger(expenseRow[1]);
    final barcode = expenseRow[2]?.toString();
    final requiredMg = _batchKgToMg(expenseRow[3]);

    final existing = existingByExpense[expenseId];
    if (existing != null && existing.isNotEmpty) {
      outcomes.add(BatchExpenseOutcome(
        expenseId: expenseId,
        chunks: existing,
        warnings: const <String>[],
        shortage: null,
      ));
      continue;
    }

    if (requiredMg == 0) {
      outcomes.add(BatchExpenseOutcome(
        expenseId: expenseId,
        chunks: const <AllocationChunk>[],
        warnings: const <String>[],
        shortage: null,
      ));
      continue;
    }

    if (requiredMg < 0 || rawMaterialId <= 0 || barcode == null || barcode.isEmpty) {
      outcomes.add(BatchExpenseOutcome(
        expenseId: expenseId,
        chunks: const <AllocationChunk>[],
        warnings: const <String>[],
        shortage: AllocationShortage(
          expenseId: expenseId,
          requiredMg: requiredMg,
          availableMg: 0,
        ),
      ));
      continue;
    }

    final eligibleLots = <Map<String, dynamic>>[];
    final eligibleLotsWithoutTnved = <Map<String, dynamic>>[];
    final tnvedPermits = tnvedEligiblePermitsByBarcode[barcode] ??
        const <int>{};
    for (final permitId in permitsByBarcode[barcode] ?? const <int>{}) {
      final lotsForPermit =
          lotsByPermitMaterial['$permitId:$rawMaterialId'] ??
              const <Map<String, dynamic>>[];
      eligibleLotsWithoutTnved.addAll(lotsForPermit);
      if (tnvedPermits.contains(permitId)) {
        eligibleLots.addAll(lotsForPermit);
      }
    }
    eligibleLots.sort((left, right) {
      final dateCompare = (left['income_date'] as String)
          .compareTo(right['income_date'] as String);
      if (dateCompare != 0) return dateCompare;
      return (left['id'] as int).compareTo(right['id'] as int);
    });

    var remainingMg = requiredMg;
    var availableMg = 0;
    final chunks = <AllocationChunk>[];

    for (final lot in eligibleLots) {
      final lotId = lot['id'] as int;
      final permitId = lotPermitById[lotId]!;
      final key = '$permitId:$rawMaterialId';
      final take = _batchMin(
        lotRemainingMg[lotId] ?? 0,
        permitRemainingMg[key] ?? 0,
      );
      if (take > 0) availableMg += take;
    }

    for (final lot in eligibleLots) {
      if (remainingMg == 0) break;
      final lotId = lot['id'] as int;
      final permitId = lotPermitById[lotId]!;
      final key = '$permitId:$rawMaterialId';
      final lotCapacity = lotRemainingMg[lotId] ?? 0;
      final permitCapacity = permitRemainingMg[key] ?? 0;
      final take = _batchMin(
        remainingMg,
        _batchMin(lotCapacity, permitCapacity),
      );
      if (take <= 0) continue;

      chunks.add(AllocationChunk(incomeId: lotId, quantityMg: take));
      remainingMg -= take;
      lotRemainingMg[lotId] = lotCapacity - take;
      permitRemainingMg[key] = permitCapacity - take;
      if ((permitRemainingMg[key] ?? 0) == 0) {
        exhaustedAlerts.add('$permitId:$rawMaterialId');
      }
    }

    if (remainingMg > 0) {
      // TN VED mismatch: candidates exist without TN VED condition but none
      // pass with it.
      AllocationShortage? shortage;
      if (eligibleLotsWithoutTnved.isNotEmpty && eligibleLots.isEmpty) {
        final productTnvedRows = await tx.execute(
          r'SELECT tnved FROM products WHERE barcode = $1 '
          "AND tnved IS NOT NULL AND tnved != '' LIMIT 1",
          parameters: [barcode],
        );
        final productTnved = productTnvedRows.isNotEmpty
            ? productTnvedRows.first[0]?.toString()
            : null;
        shortage = AllocationTnvedMismatch(
          expenseId: expenseId,
          productBarcode: barcode,
          productTnved: productTnved,
        );
      } else {
        shortage = AllocationShortage(
          expenseId: expenseId,
          requiredMg: requiredMg,
          availableMg: availableMg,
        );
      }
      outcomes.add(BatchExpenseOutcome(
        expenseId: expenseId,
        chunks: const <AllocationChunk>[],
        warnings: const <String>[],
        shortage: shortage,
      ));
      continue;
    }

    for (final chunk in chunks) {
      insertRows.add([expenseId, chunk.incomeId, chunk.quantityMg]);
    }
    outcomes.add(BatchExpenseOutcome(
      expenseId: expenseId,
      chunks: chunks,
      warnings: const <String>[],
      shortage: null,
    ));
  }

  for (var start = 0; start < insertRows.length; start += 500) {
    final end = start + 500 > insertRows.length
        ? insertRows.length
        : start + 500;
    final batch = insertRows.sublist(start, end);
    final values = <String>[];
    final parameters = <Object?>[];
    var parameterIndex = 1;
    for (final row in batch) {
      values.add('(\$$parameterIndex, \$${parameterIndex + 1}, \$${parameterIndex + 2})');
      parameters.addAll(row);
      parameterIndex += 3;
    }
    await tx.execute(
      'INSERT INTO material_expense_allocations '
      '(expense_id, material_income_id, quantity_mg) VALUES ${values.join(', ')}',
      parameters: parameters,
    );
  }

  if (exhaustedAlerts.isNotEmpty) {
    final values = <String>[];
    final parameters = <Object?>[];
    var parameterIndex = 1;
    for (final alert in exhaustedAlerts) {
      final parts = alert.split(':');
      values.add('(\$$parameterIndex, \$${parameterIndex + 1}, NOW())');
      parameters.addAll([int.parse(parts[0]), int.parse(parts[1])]);
      parameterIndex += 2;
    }
    await tx.execute(
      'INSERT INTO permit_material_alerts '
      '(permit_id, raw_material_id, exhausted_at) VALUES ${values.join(', ')} '
      'ON CONFLICT (permit_id, raw_material_id) DO NOTHING',
      parameters: parameters,
    );
  }

  final orderItemRows = await tx.execute(r'''
    SELECT barcode, SUM(quantity)::bigint AS quantity,
      SUM(quantity::numeric * COALESCE(price_usd, 0))::text AS value_usd
    FROM order_items
    WHERE order_id = $1 AND found = true AND quantity > 0
    GROUP BY barcode
  ''', parameters: [orderId]);

  final warningCounts = <String, int>{};
  for (final item in orderItemRows) {
    final barcode = item[0]?.toString();
    if (barcode == null) continue;
    final qtyUsed = _batchInteger(item[1]);
    final valueUsed = double.tryParse(item[2]?.toString() ?? '0') ?? 0;

    var netUsedMg = 0;
    for (final expenseRow in expenseRows) {
      if (expenseRow[2]?.toString() == barcode) {
        netUsedMg += _batchKgToMg(expenseRow[3]);
      }
    }

    final lineRows = await tx.execute(r'''
      SELECT permit_line.qty_pcs, permit_line.net_kg::text,
        permit_line.value_usd::text
      FROM permit_products permit_product
      JOIN permit_product_lines permit_line
        ON permit_line.id = permit_product.line_id
       AND permit_line.permit_id = permit_product.permit_id
      WHERE permit_product.product_barcode = $1
    ''', parameters: [barcode]);

    for (final line in lineRows) {
      final qtyLimit = line[0] == null ? null : _batchInteger(line[0]);
      final netLimitMg = line[1] == null ? null : _batchKgToMg(line[1]);
      final valueLimit = line[2] == null
          ? null
          : double.tryParse(line[2].toString());
      if ((qtyLimit != null && qtyUsed > qtyLimit) ||
          (netLimitMg != null && netUsedMg > netLimitMg) ||
          (valueLimit != null && valueUsed > valueLimit)) {
        warningCounts['PERMIT_PRODUCT_LIMIT_EXCEEDED'] =
            (warningCounts['PERMIT_PRODUCT_LIMIT_EXCEEDED'] ?? 0) + 1;
      }
    }
  }

  if (warningCounts.isNotEmpty) {
    for (var i = 0; i < outcomes.length; i++) {
      final outcome = outcomes[i];
      outcomes[i] = BatchExpenseOutcome(
        expenseId: outcome.expenseId,
        chunks: outcome.chunks,
        warnings: const <String>['PERMIT_PRODUCT_LIMIT_EXCEEDED'],
        shortage: outcome.shortage,
      );
    }
  }

  return outcomes;
}

int _batchKgToMg(Object? value) {
  final text = value?.toString().trim();
  if (text == null || text.isEmpty) return 0;

  final match = RegExp(r'^([+-]?)(?:(\d+)(?:\.(\d*))?|\.(\d+))$')
      .firstMatch(text);
  if (match == null) {
    throw FormatException('Invalid kilogram value: $text');
  }

  final whole = match.group(2) ?? '0';
  final fraction = match.group(3) ?? match.group(4) ?? '';
  if (fraction.length > 6 && fraction.substring(6).contains(RegExp(r'[1-9]'))) {
    throw FormatException('Kilogram value exceeds milligram precision: $text');
  }

  final fractionalMg = fraction.padRight(6, '0').substring(0, 6);
  var mg = BigInt.parse(whole) * BigInt.from(1000000) +
      BigInt.parse(fractionalMg);
  if (match.group(1) == '-') mg = -mg;
  return mg.toInt();
}

/*
  This batch implementation preserves FIFO, permit-material limits, idempotency,
  shortage isolation, and exhaustion alert behavior. It differs from the old
  per-expense function by loading order data and permits in grouped queries and
  by batching allocation and alert writes. Product limit warnings are calculated
  once after the order is loaded.
*/
