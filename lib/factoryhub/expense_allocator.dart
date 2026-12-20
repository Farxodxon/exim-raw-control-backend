import 'package:postgres/postgres.dart';

class AllocationChunk {
  const AllocationChunk({required this.incomeId, required this.quantityMg});

  final int incomeId;
  final int quantityMg;
}

class AllocationResult {
  AllocationResult({
    required this.expenseId,
    required this.allocatedMg,
    required List<AllocationChunk> chunks,
    List<String> warnings = const [],
    this.alreadyAllocated = false,
  })  : chunks = List<AllocationChunk>.unmodifiable(chunks),
        warnings = List<String>.unmodifiable(warnings);

  final int expenseId;
  final int allocatedMg;
  final List<AllocationChunk> chunks;
  final List<String> warnings;
  final bool alreadyAllocated;
}

class AllocationShortage implements Exception {
  const AllocationShortage({
    required this.expenseId,
    required this.requiredMg,
    required this.availableMg,
  });

  final int expenseId;
  final int requiredMg;
  final int availableMg;
  int get missingMg => requiredMg - availableMg;
  String get code => 'PERMIT_EXHAUSTED';

  @override
  String toString() =>
      'PERMIT_EXHAUSTED: expense $expenseId needs $missingMg mg more';
}

class AllocationTnvedMismatch extends AllocationShortage {
  const AllocationTnvedMismatch({
    required super.expenseId,
    required this.productBarcode,
    required this.productTnved,
  }) : super(requiredMg: 0, availableMg: 0);

  final String productBarcode;
  final String? productTnved;

  @override
  String get code => 'PERMIT_TNVED_MISMATCH';

  @override
  String toString() =>
      'PERMIT_TNVED_MISMATCH: product_barcode $productBarcode product TN VED $productTnved does not match permit product lines';
}

class OrderDateMissing implements Exception {
  const OrderDateMissing();

  String get code => 'ORDER_DATE_MISSING';

  @override
  String toString() => 'ORDER_DATE_MISSING';
}

class AllocationExpenseNotFound implements Exception {
  const AllocationExpenseNotFound(this.expenseId);

  final int expenseId;

  @override
  String toString() => 'Material expense $expenseId was not found';
}

class AllocationInputError implements Exception {
  const AllocationInputError(this.message);

  final String message;

  @override
  String toString() => message;
}

int _kgToMg(Object? value) {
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

int _integer(Object? value) {
  if (value == null) return 0;
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(value.toString()) ?? 0;
}

int _minInt(int left, int right) => left < right ? left : right;

Future<AllocationResult> allocateExpense(TxSession tx, int expenseId) async {
  final expenseRef = await tx.execute(
    r'SELECT order_id FROM material_expenses WHERE id = $1',
    parameters: [expenseId],
  );
  if (expenseRef.isEmpty || expenseRef.first[0] == null) {
    throw AllocationExpenseNotFound(expenseId);
  }

  final orderId = _integer(expenseRef.first[0]);
  final order = await tx.execute(r'''
    SELECT COALESCE(order_date::date, created_at::date)::text
    FROM orders
    WHERE id = $1
    FOR UPDATE
  ''', parameters: [orderId]);
  if (order.isEmpty) throw AllocationExpenseNotFound(expenseId);

  final cutoffDate = order.first[0]?.toString();
  if (cutoffDate == null || cutoffDate.isEmpty) {
    throw const OrderDateMissing();
  }

  final expenseSnapshot = await tx.execute(r'''
    SELECT id, order_id, raw_material_id, product_barcode, quantity_kg::text
    FROM material_expenses
    WHERE id = $1
  ''', parameters: [expenseId]);
  if (expenseSnapshot.isEmpty) throw AllocationExpenseNotFound(expenseId);

  final snapshot = expenseSnapshot.first;
  final rawMaterialId = _integer(snapshot[2]);
  final productBarcode = snapshot[3]?.toString();
  final requiredMg = _kgToMg(snapshot[4]);

  if (rawMaterialId > 0 && productBarcode != null && productBarcode.isNotEmpty) {
    await tx.execute(r'''
      SELECT i.id
      FROM material_incomes i
      JOIN customs_permits p ON p.id = i.permit_id
      WHERE i.raw_material_id = $1
        AND i.permit_id IS NOT NULL
        AND i.income_date IS NOT NULL
        AND i.income_date <= $2::date
        AND p.permit_date <= i.income_date
        AND i.income_date <= p.valid_until
        AND EXISTS (
          SELECT 1
          FROM permit_materials pm
          WHERE pm.permit_id = i.permit_id
            AND pm.raw_material_id = i.raw_material_id
        )
        AND EXISTS (
          SELECT 1
          FROM permit_products pp
          WHERE pp.permit_id = i.permit_id
            AND pp.product_barcode = $3
        )
        AND EXISTS (
          SELECT 1
          FROM products pr
          JOIN permit_product_lines pl ON pl.permit_id = i.permit_id
          WHERE pr.barcode = $3
            AND pr.tnved IS NOT NULL AND pr.tnved != ''
            AND regexp_replace(pr.tnved, '\D', '', 'g') =
                regexp_replace(pl.tnved, '\D', '', 'g')
        )
      ORDER BY i.id ASC
      FOR UPDATE OF i
    ''', parameters: [rawMaterialId, cutoffDate, productBarcode]);
  }

  final lockedExpense = await tx.execute(r'''
    SELECT id, order_id, raw_material_id, product_barcode, quantity_kg::text
    FROM material_expenses
    WHERE id = $1
    FOR UPDATE
  ''', parameters: [expenseId]);
  if (lockedExpense.isEmpty) throw AllocationExpenseNotFound(expenseId);

  final lockedRow = lockedExpense.first;
  if (_integer(lockedRow[1]) != orderId ||
      _integer(lockedRow[2]) != rawMaterialId ||
      lockedRow[3]?.toString() != productBarcode ||
      _kgToMg(lockedRow[4]) != requiredMg) {
    throw const AllocationInputError(
      'Expense changed while its allocation locks were being acquired',
    );
  }

  final existing = await tx.execute(r'''
    SELECT material_income_id, quantity_mg
    FROM material_expense_allocations
    WHERE expense_id = $1
    ORDER BY id ASC
  ''', parameters: [expenseId]);
  if (existing.isNotEmpty) {
    final chunks = existing
        .map((row) => AllocationChunk(
              incomeId: _integer(row[0]),
              quantityMg: _integer(row[1]),
            ))
        .toList();
    return AllocationResult(
      expenseId: expenseId,
      allocatedMg: chunks.fold<int>(0, (total, chunk) => total + chunk.quantityMg),
      chunks: chunks,
      alreadyAllocated: true,
    );
  }

  if (requiredMg == 0) {
    return AllocationResult(
      expenseId: expenseId,
      allocatedMg: 0,
      chunks: const <AllocationChunk>[],
      warnings: const <String>[],
    );
  }

  if (requiredMg < 0 || rawMaterialId <= 0 || productBarcode == null ||
      productBarcode.isEmpty) {
    throw AllocationShortage(
      expenseId: expenseId,
      requiredMg: requiredMg,
      availableMg: 0,
    );
  }

  final lots = await tx.execute(r'''
    SELECT
      i.id,
      i.permit_id,
      i.netto_kg::text,
      COALESCE((
        SELECT SUM(a.quantity_mg)
        FROM material_expense_allocations a
        WHERE a.material_income_id = i.id
      ), 0)::text AS allocated_mg
    FROM material_incomes i
    JOIN customs_permits p ON p.id = i.permit_id
    WHERE i.raw_material_id = $1
      AND i.permit_id IS NOT NULL
      AND i.income_date IS NOT NULL
      AND i.income_date <= $2::date
      AND p.permit_date <= i.income_date
      AND i.income_date <= p.valid_until
      AND EXISTS (
        SELECT 1
        FROM permit_materials pm
        WHERE pm.permit_id = i.permit_id
          AND pm.raw_material_id = i.raw_material_id
      )
      AND EXISTS (
        SELECT 1
        FROM permit_products pp
        WHERE pp.permit_id = i.permit_id
          AND pp.product_barcode = $3
      )
      AND EXISTS (
        SELECT 1
        FROM products pr
        JOIN permit_product_lines pl ON pl.permit_id = i.permit_id
        WHERE pr.barcode = $3
          AND pr.tnved IS NOT NULL AND pr.tnved != ''
          AND regexp_replace(pr.tnved, '\D', '', 'g') =
              regexp_replace(pl.tnved, '\D', '', 'g')
      )
    ORDER BY i.income_date ASC, i.id ASC
  ''', parameters: [rawMaterialId, cutoffDate, productBarcode]);

  final permitIds = <int>{};
  for (final lot in lots) {
    permitIds.add(_integer(lot[1]));
  }

  final permitRemainingMg = <int, int>{};
  for (final permitId in permitIds) {
    final limitRows = await tx.execute(r'''
      SELECT
        COALESCE(SUM(pm.net_kg), 0)::text AS limit_kg,
        COALESCE((
          SELECT SUM(a.quantity_mg)
          FROM material_expense_allocations a
          JOIN material_incomes used_income
            ON used_income.id = a.material_income_id
          WHERE used_income.permit_id = $1
            AND used_income.raw_material_id = $2
        ), 0)::text AS used_mg
      FROM permit_materials pm
      WHERE pm.permit_id = $1
        AND pm.raw_material_id = $2
    ''', parameters: [permitId, rawMaterialId]);
    final limitKg = limitRows.isEmpty ? '0' : limitRows.first[0];
    final usedMg = limitRows.isEmpty ? 0 : _integer(limitRows.first[1]);
    final limitMg = _kgToMg(limitKg);
    permitRemainingMg[permitId] = limitMg > usedMg ? limitMg - usedMg : 0;
  }

  final lotRemainingMg = <int, int>{};
  for (final lot in lots) {
    final lotId = _integer(lot[0]);
    final nettoMg = _kgToMg(lot[2]);
    final allocatedMg = _integer(lot[3]);
    lotRemainingMg[lotId] = nettoMg > allocatedMg ? nettoMg - allocatedMg : 0;
  }

  var availableMg = 0;
  final availableByPermit = Map<int, int>.from(permitRemainingMg);
  for (final lot in lots) {
    final lotId = _integer(lot[0]);
    final permitId = _integer(lot[1]);
    final permitCapacity = availableByPermit[permitId] ?? 0;
    final take = _minInt(lotRemainingMg[lotId] ?? 0, permitCapacity);
    availableMg += take;
    availableByPermit[permitId] = permitCapacity - take;
  }

  var remainingMg = requiredMg;
  final chunks = <AllocationChunk>[];
  final exhaustedPermitIds = <int>{};
  for (final entry in permitRemainingMg.entries) {
    if (entry.value == 0) exhaustedPermitIds.add(entry.key);
  }

  for (final lot in lots) {
    if (remainingMg == 0) break;
    final lotId = _integer(lot[0]);
    final permitId = _integer(lot[1]);
    final lotCapacity = lotRemainingMg[lotId] ?? 0;
    final permitCapacity = permitRemainingMg[permitId] ?? 0;
    final take = _minInt(remainingMg, _minInt(lotCapacity, permitCapacity));
    if (take <= 0) continue;

    chunks.add(AllocationChunk(incomeId: lotId, quantityMg: take));
    remainingMg -= take;
    lotRemainingMg[lotId] = lotCapacity - take;
    permitRemainingMg[permitId] = permitCapacity - take;
    if (permitRemainingMg[permitId] == 0) exhaustedPermitIds.add(permitId);
  }

  if (remainingMg > 0) {
    // Check whether TN VED condition is the cause of the shortage:
    // candidates exist without the TN VED condition but not with it.
    final tnvedCandidateRows = await tx.execute(r'''
      SELECT 1
      FROM material_incomes i
      JOIN customs_permits p ON p.id = i.permit_id
      WHERE i.raw_material_id = $1
        AND i.permit_id IS NOT NULL
        AND i.income_date IS NOT NULL
        AND i.income_date <= $2::date
        AND p.permit_date <= i.income_date
        AND i.income_date <= p.valid_until
        AND EXISTS (
          SELECT 1
          FROM permit_materials pm
          WHERE pm.permit_id = i.permit_id
            AND pm.raw_material_id = i.raw_material_id
        )
        AND EXISTS (
          SELECT 1
          FROM permit_products pp
          WHERE pp.permit_id = i.permit_id
            AND pp.product_barcode = $3
        )
      LIMIT 1
    ''', parameters: [rawMaterialId, cutoffDate, productBarcode]);

    if (tnvedCandidateRows.isNotEmpty) {
      final productTnvedRows = await tx.execute(
        r'SELECT tnved FROM products WHERE barcode = $1 '
        "AND tnved IS NOT NULL AND tnved != '' LIMIT 1",
        parameters: [productBarcode],
      );
      final productTnved = productTnvedRows.isNotEmpty
          ? productTnvedRows.first[0]?.toString()
          : null;
      throw AllocationTnvedMismatch(
        expenseId: expenseId,
        productBarcode: productBarcode,
        productTnved: productTnved,
      );
    }

    throw AllocationShortage(
      expenseId: expenseId,
      requiredMg: requiredMg,
      availableMg: availableMg,
    );
  }

  for (final chunk in chunks) {
    await tx.execute(
      r'''INSERT INTO material_expense_allocations
        (expense_id, material_income_id, quantity_mg)
        VALUES ($1, $2, $3)''',
      parameters: [expenseId, chunk.incomeId, chunk.quantityMg],
    );
  }

  for (final permitId in exhaustedPermitIds) {
    await tx.execute(r'''
      INSERT INTO permit_material_alerts (permit_id, raw_material_id, exhausted_at)
      VALUES ($1, $2, NOW())
      ON CONFLICT (permit_id, raw_material_id) DO NOTHING
    ''', parameters: [permitId, rawMaterialId]);
  }

  final warnings = <String>[];
  final usedPermitIds = <int>{};
  for (final chunk in chunks) {
    final lot = lots.firstWhere((row) => _integer(row[0]) == chunk.incomeId);
    usedPermitIds.add(_integer(lot[1]));
  }

  for (final permitId in usedPermitIds) {
    final productLines = await tx.execute(r'''
      SELECT line.id, line.qty_pcs, line.net_kg::text, line.value_usd::text
      FROM permit_product_lines line
      WHERE line.permit_id = $1
        AND EXISTS (
          SELECT 1
          FROM permit_products pp
          WHERE pp.permit_id = line.permit_id
            AND pp.line_id = line.id
            AND pp.product_barcode = $2
        )
    ''', parameters: [permitId, productBarcode]);

    for (final line in productLines) {
      final lineId = _integer(line[0]);
      final usage = await tx.execute(r'''
        WITH line_products AS (
          SELECT product_barcode
          FROM permit_products
          WHERE permit_id = $1 AND line_id = $2
        ), used_order_products AS (
          SELECT DISTINCT expense.order_id, expense.product_barcode
          FROM material_expenses expense
          WHERE expense.product_barcode IN (
            SELECT product_barcode FROM line_products
          )
            AND EXISTS (
              SELECT 1
              FROM material_expense_allocations allocation
              JOIN material_incomes income
                ON income.id = allocation.material_income_id
              WHERE allocation.expense_id = expense.id
                AND income.permit_id = $1
            )
        )
        SELECT
          COALESCE((
            SELECT SUM(item.quantity)::bigint
            FROM order_items item
            JOIN used_order_products used
              ON used.order_id = item.order_id
             AND used.product_barcode = item.barcode
          ), 0)::text AS used_qty_pcs,
          COALESCE((
            SELECT SUM(item.quantity::numeric * item.price_usd::numeric)
            FROM order_items item
            JOIN used_order_products used
              ON used.order_id = item.order_id
             AND used.product_barcode = item.barcode
          ), 0)::text AS used_value_usd,
          COALESCE((
            SELECT SUM(allocation.quantity_mg)
            FROM material_expense_allocations allocation
            JOIN material_incomes income
              ON income.id = allocation.material_income_id
            JOIN material_expenses expense
              ON expense.id = allocation.expense_id
            WHERE income.permit_id = $1
              AND expense.product_barcode IN (
                SELECT product_barcode FROM line_products
              )
          ), 0)::text AS used_net_mg,
          ($3::numeric IS NOT NULL AND COALESCE((
            SELECT SUM(item.quantity::numeric * item.price_usd::numeric)
            FROM order_items item
            JOIN used_order_products used
              ON used.order_id = item.order_id
             AND used.product_barcode = item.barcode
          ), 0) > $3::numeric) AS value_exceeded
      ''', parameters: [permitId, lineId, line[3]]);

      final usageRow = usage.first;
      final qtyLimit = line[1] == null ? null : _integer(line[1]);
      final netLimitMg = line[2] == null ? null : _kgToMg(line[2]);
      final usedQty = _integer(usageRow[0]);
      final usedNetMg = _integer(usageRow[2]);
      final valueExceeded = usageRow[3] == true;
      if ((qtyLimit != null && usedQty > qtyLimit) ||
          (netLimitMg != null && usedNetMg > netLimitMg) ||
          valueExceeded) {
        if (!warnings.contains('PERMIT_PRODUCT_LIMIT_EXCEEDED')) {
          warnings.add('PERMIT_PRODUCT_LIMIT_EXCEEDED');
        }
      }
    }
  }

  return AllocationResult(
    expenseId: expenseId,
    allocatedMg: requiredMg,
    chunks: chunks,
    warnings: warnings,
  );
}
