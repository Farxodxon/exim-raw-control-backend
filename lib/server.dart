import 'dart:io';
import 'dart:convert';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';
import 'package:postgres/postgres.dart';
import 'database/connection.dart';
import 'bulk_attach.dart';
import 'factoryhub/api.dart';
import 'factoryhub/permits_api.dart';
import 'customs_posts_api.dart';
import 'declaration_number.dart';
import 'factoryhub/expense_allocator.dart';
import 'factoryhub/expense_allocator_batch.dart';

double? _calcBoxVolumeM3(dynamic length, dynamic width, dynamic height) {
  double? positive(dynamic value) {
    final n = double.tryParse(value?.toString().trim() ?? '');
    return n != null && n.isFinite && n > 0 ? n : null;
  }

  final l = positive(length);
  final w = positive(width);
  final h = positive(height);
  if (l == null || w == null || h == null) return null;
  return double.parse((l * w * h / 1000000).toStringAsFixed(3));
}

String? _cleanText(dynamic value) {
  final s = value?.toString().trim() ?? '';
  return s.isEmpty ? null : s;
}

Future<Map<String, dynamic>> _validatePermitLinkTx(
  TxSession tx, {
  required dynamic rawMaterialId,
  required dynamic nettoKg,
  required dynamic incomeDate,
  required String? incomeSource,
  required int? excludeIncomeId,
  int? permitId,
  String? permitNumber,
}) async {
  if (incomeSource == 'local') {
    return <String, dynamic>{
      'status': 400,
      'body': {
        'code': 'INCOME_LOCAL_PERMIT_FORBIDDEN',
        'error': 'Mahalliy kirimni ruxsatnomaga bog\'lab bo\'lmaydi',
      },
    };
  }

  final permit = permitId != null
      ? await tx.execute(r'''
          SELECT id, permit_number, permit_date::text, valid_until::text
          FROM customs_permits
          WHERE id = $1
          FOR UPDATE
        ''', parameters: [permitId])
      : await tx.execute(r'''
          SELECT id, permit_number, permit_date::text, valid_until::text
          FROM customs_permits
          WHERE permit_number = $1
          FOR UPDATE
        ''', parameters: [permitNumber]);
  if (permit.isEmpty) {
    return <String, dynamic>{
      'status': 404,
      'body': {'code': 'PERMIT_NOT_FOUND', 'error': 'Ruxsatnoma topilmadi'},
    };
  }

  final permitRow = permit.first;
  final resolvedPermitId = (permitRow[0] as num).toInt();
  final dateCheck = await tx.execute(r'''
    SELECT
      $1::date IS NULL
      OR $3::date IS NULL
      OR ($2::date IS NOT NULL AND $1::date < $2::date)
      OR $1::date > $3::date
  ''', parameters: [incomeDate, permitRow[2], permitRow[3]]);
  if (dateCheck.first[0] == true) {
    return <String, dynamic>{
      'status': 409,
      'body': {'code': 'PERMIT_EXPIRED', 'error': 'Kirim sanasi ruxsatnoma amal qilish davridan tashqarida'},
    };
  }

  final materialLimit = await tx.execute(r'''
    SELECT COUNT(*), SUM(net_kg)::text
    FROM permit_materials
    WHERE permit_id = $1 AND raw_material_id = $2
  ''', parameters: [resolvedPermitId, rawMaterialId]);
  final materialRow = materialLimit.first;
  if ((materialRow[0] as num).toInt() == 0 || materialRow[1] == null) {
    return <String, dynamic>{
      'status': 409,
      'body': {'code': 'PERMIT_MATERIAL_NOT_FOUND', 'error': 'Ruxsatnomada shu xom ashyo qatori yoki limiti topilmadi'},
    };
  }

  final overLimit = await tx.execute(r'''
    SELECT
      COALESCE((
        SELECT SUM(other_income.netto_kg)
        FROM material_incomes other_income
        WHERE other_income.permit_id = $1
          AND other_income.raw_material_id = $2
          AND other_income.id <> $3
      ), 0)::numeric + $4::numeric > $5::numeric
  ''', parameters: [
    resolvedPermitId,
    rawMaterialId,
    excludeIncomeId ?? 0,
    nettoKg,
    materialRow[1].toString(),
  ]);
  if (overLimit.first[0] == true) {
    return <String, dynamic>{
      'status': 409,
      'body': {'code': 'PERMIT_LIMIT_EXCEEDED', 'error': 'Kirimlar yig\'indisi ruxsatnoma xom ashyo limitidan oshadi'},
    };
  }

  return <String, dynamic>{
    'status': 200,
    'permit_id': resolvedPermitId,
    'permit_number': permitRow[1],
  };
}

class _AllocationPreviewRollback implements Exception {
  const _AllocationPreviewRollback(this.statusCode, this.body);

  final int statusCode;
  final Map<String, dynamic> body;
}

Response _allocationJsonResponse(int status, Map<String, dynamic> body) =>
    Response(status, body: jsonEncode(body),
      headers: {'Content-Type': 'application/json'});

Future<Response> _calculateExpensesWithAllocator(
    Request request, String id) async {
  try {
    final conn = await DatabaseConnection.getConnection();
    final orderId = int.parse(id);
    String? expenseDateStr;
    try {
      final reqBody = await request.readAsString();
      if (reqBody.isNotEmpty) {
        final bodyData = jsonDecode(reqBody);
        expenseDateStr = bodyData['expense_date'];
      }
    } catch (_) {}

    final outcome = await conn.runTx((tx) async {
      final orderRows = await tx.execute(r'''
        SELECT order_date::date::text, created_at::date::text, created_at::text
        FROM orders
        WHERE id = $1
        FOR UPDATE
      ''', parameters: [orderId]);
      if (orderRows.isEmpty) {
        return <String, dynamic>{
          'status': 404,
          'body': {'code': 'ORDER_NOT_FOUND', 'error': 'Buyurtma topilmadi'},
        };
      }

      final order = orderRows.first;
      final cutoffDate = order[0]?.toString() ?? order[1]?.toString();
      if (cutoffDate == null || cutoffDate.isEmpty) {
        throw const OrderDateMissing();
      }
      final effectiveExpenseDateStr = expenseDateStr ?? order[2]?.toString();
      final orderDate = effectiveExpenseDateStr != null
          ? DateTime.tryParse(effectiveExpenseDateStr)?.toIso8601String().substring(0, 10)
          : null;

      final existingExpenses = await tx.execute(r'''
        SELECT id
        FROM material_expenses
        WHERE order_id = $1
        ORDER BY id ASC
      ''', parameters: [orderId]);
      if (existingExpenses.isNotEmpty) {
        await tx.execute(r'''
          SELECT i.id
          FROM material_incomes i
          JOIN customs_permits p ON p.id = i.permit_id
          WHERE i.permit_id IS NOT NULL
            AND i.income_date IS NOT NULL
            AND i.income_date <= $2::date
            AND p.permit_date <= i.income_date
            AND i.income_date <= p.valid_until
            AND EXISTS (
              SELECT 1
              FROM permit_materials permit_material
              WHERE permit_material.permit_id = i.permit_id
                AND permit_material.raw_material_id = i.raw_material_id
            )
            AND EXISTS (
              SELECT 1
              FROM permit_products permit_product
              JOIN material_expenses expense
                ON expense.product_barcode = permit_product.product_barcode
              WHERE permit_product.permit_id = i.permit_id
                AND expense.order_id = $1
                AND expense.raw_material_id = i.raw_material_id
            )
          ORDER BY i.id ASC
          FOR UPDATE OF i
        ''', parameters: [orderId, cutoffDate]);
        await tx.execute(r'''
          SELECT id
          FROM material_expenses
          WHERE order_id = $1
          ORDER BY id ASC
          FOR UPDATE
        ''', parameters: [orderId]);

        final warnings = <String>{};
        for (final expense in existingExpenses) {
          final allocation = await allocateExpense(tx, _allocationInt(expense[0]));
          warnings.addAll(allocation.warnings);
        }
        return <String, dynamic>{
          'status': 200,
          'body': {
            'message': 'Rasxodlar tekshirildi',
            'expense_records': existingExpenses.length,
            'warnings': warnings.toList(),
          },
        };
      }

      final items = await tx.execute(
        r'SELECT barcode, quantity FROM order_items WHERE order_id=$1 AND found=true AND quantity > 0',
        parameters: [orderId],
      );
      if (items.isNotEmpty) {
        await tx.execute(r'''
          SELECT i.id
          FROM material_incomes i
          JOIN customs_permits p ON p.id = i.permit_id
          WHERE i.permit_id IS NOT NULL
            AND i.income_date IS NOT NULL
            AND i.income_date <= $2::date
            AND p.permit_date <= i.income_date
            AND i.income_date <= p.valid_until
            AND EXISTS (
              SELECT 1
              FROM permit_materials permit_material
              WHERE permit_material.permit_id = i.permit_id
                AND permit_material.raw_material_id = i.raw_material_id
            )
            AND EXISTS (
              SELECT 1
              FROM permit_products permit_product
              JOIN order_items item
                ON item.barcode = permit_product.product_barcode
              JOIN product_materials product_material
                ON product_material.product_barcode = item.barcode
               AND product_material.raw_material_id = i.raw_material_id
              WHERE permit_product.permit_id = i.permit_id
                AND item.order_id = $1
                AND item.found = true
                AND item.quantity > 0
                AND product_material.is_active = true
                AND ($3::date IS NULL OR product_material.active_from IS NULL
                  OR product_material.active_from <= $3::date)
            )
          ORDER BY i.id ASC
          FOR UPDATE OF i
        ''', parameters: [orderId, cutoffDate, orderDate]);
      }

      var totalExpenses = 0;
      final warnings = <String>{};
      for (final item in items) {
        final barcode = item[0] as String;
        final qty = (item[1] as num).toInt();
        String matSql = r'''SELECT raw_material_id, grams_per_unit
          FROM product_materials
          WHERE product_barcode=$1 AND is_active=true''';
        final List<Object?> matArgs = [barcode];
        if (orderDate != null) {
          matSql += r' AND (active_from IS NULL OR active_from <= $2)';
          matArgs.add(orderDate);
        }
        final materials = await tx.execute(matSql, parameters: matArgs);

        for (final material in materials) {
          final materialId = material[0] as int;
          final gramsPerUnit = double.tryParse(material[1].toString()) ?? 0;
          final quantityKg = (qty * gramsPerUnit) / 1000.0;
          if (quantityKg <= 0) continue;

          final inserted = await tx.execute(
            effectiveExpenseDateStr != null
                ? r'''INSERT INTO material_expenses
                    (raw_material_id, order_id, product_barcode, quantity_kg, expense_date)
                    VALUES ($1, $2, $3, $4, $5) RETURNING id'''
                : r'''INSERT INTO material_expenses
                    (raw_material_id, order_id, product_barcode, quantity_kg)
                    VALUES ($1, $2, $3, $4) RETURNING id''',
            parameters: effectiveExpenseDateStr != null
                ? [materialId, orderId, barcode, quantityKg, effectiveExpenseDateStr]
                : [materialId, orderId, barcode, quantityKg],
          );
          final allocation = await allocateExpense(tx, _allocationInt(inserted.first[0]));
          warnings.addAll(allocation.warnings);
          totalExpenses++;
        }
      }

      return <String, dynamic>{
        'status': 200,
        'body': {
          'message': 'Rasxod hisoblandi',
          'expense_records': totalExpenses,
          'warnings': warnings.toList(),
        },
      };
    });

    return _allocationJsonResponse(
      outcome['status'] as int,
      Map<String, dynamic>.from(outcome['body'] as Map),
    );
  } on AllocationShortage catch (error) {
    if (error.code == 'PERMIT_TNVED_MISMATCH') {
      return _allocationJsonResponse(409, {
        'code': 'PERMIT_TNVED_MISMATCH',
        'error': error.toString(),
      });
    }
    return _allocationJsonResponse(409, {
      'code': 'PERMIT_EXHAUSTED',
      'error': 'Ruxsatnoma bo\'yicha kirim qoldig\'i yetarli emas',
    });
  } on OrderDateMissing {
    return _allocationJsonResponse(400, {
      'code': 'ORDER_DATE_MISSING',
      'error': 'Buyurtma sanasi yo\'q',
    });
  } on AllocationExpenseNotFound catch (error) {
    return _allocationJsonResponse(400, {
      'code': 'ALLOCATION_EXPENSE_NOT_FOUND',
      'error': error.toString(),
    });
  } on AllocationInputError catch (error) {
    return _allocationJsonResponse(400, {
      'code': 'ALLOCATION_INPUT_ERROR',
      'error': error.toString(),
    });
  } catch (_) {
    return _allocationJsonResponse(500, {'code': 'INTERNAL_ERROR'});
  }
}

int _allocationKgToMg(Object? value) {
  final text = value?.toString().trim();
  if (text == null || text.isEmpty) return 0;
  final sign = text.startsWith('-') ? -1 : 1;
  final unsigned = text.replaceFirst(RegExp(r'^[-+]'), '');
  final parts = unsigned.split('.');
  final whole = int.tryParse(parts[0]) ?? 0;
  final fractionText = parts.length > 1 ? parts[1] : '';
  if (fractionText.length > 6 && fractionText.substring(6).contains(RegExp(r'[1-9]'))) return 0;
  final fraction = fractionText.padRight(6, '0').substring(0, 6);
  return sign * ((whole * 1000000) + (int.tryParse(fraction) ?? 0));
}

int _allocationInt(Object? value) {
  if (value is int) return value;
  return int.parse(value.toString());
}

Future<Response> _allocationPreview(Request request, String id) async {
  final orderId = int.tryParse(id);
  final engine = request.url.queryParameters['engine'] == 'batch' ? 'batch' : 'single';
  if (orderId == null) {
    return _allocationJsonResponse(400, {
      'code': 'INVALID_ID',
      'error': 'Noto\'g\'ri buyurtma ID',
    });
  }

  try {
    final conn = await DatabaseConnection.getConnection();
    try {
      await conn.runTx((tx) async {
        final orderRows = await tx.execute(r'''
          SELECT id, COALESCE(order_date::date, created_at::date)::text
          FROM orders
          WHERE id = $1
          FOR UPDATE
        ''', parameters: [orderId]);
        if (orderRows.isEmpty) {
          throw const _AllocationPreviewRollback(404, {
            'code': 'ORDER_NOT_FOUND',
            'error': 'Buyurtma topilmadi',
          });
        }

        final cutoffDate = orderRows.first[1]?.toString();
        final expenses = await tx.execute(r'''
          SELECT id
          FROM material_expenses
          WHERE order_id = $1
          ORDER BY id ASC
        ''', parameters: [orderId]);

        if (expenses.isNotEmpty && cutoffDate != null) {
          await tx.execute(r'''
            SELECT i.id
            FROM material_incomes i
            JOIN customs_permits p ON p.id = i.permit_id
            WHERE i.permit_id IS NOT NULL
              AND i.income_date IS NOT NULL
              AND i.income_date <= $2::date
              AND p.permit_date <= i.income_date
              AND i.income_date <= p.valid_until
              AND EXISTS (
                SELECT 1
                FROM permit_materials permit_material
                WHERE permit_material.permit_id = i.permit_id
                  AND permit_material.raw_material_id = i.raw_material_id
              )
              AND EXISTS (
                SELECT 1
                FROM permit_products permit_product
                JOIN material_expenses expense
                  ON expense.product_barcode = permit_product.product_barcode
                WHERE permit_product.permit_id = i.permit_id
                  AND expense.order_id = $1
                  AND expense.raw_material_id = i.raw_material_id
              )
            ORDER BY i.id ASC
            FOR UPDATE OF i
          ''', parameters: [orderId, cutoffDate]);
        }

        await tx.execute(r'''
          SELECT id
          FROM material_expenses
          WHERE order_id = $1
          ORDER BY id ASC
          FOR UPDATE
        ''', parameters: [orderId]);

        final results = <Map<String, dynamic>>[];
        final allWarnings = <String>{};
        var batchPhaseMs = 0;
        if (engine == 'batch') {
          final batchPhaseStopwatch = Stopwatch()..start();
          final batchOutcomes = await allocateOrderExpensesBatch(tx, orderId);
          batchPhaseStopwatch.stop();
          batchPhaseMs = batchPhaseStopwatch.elapsedMilliseconds;
          for (final outcome in batchOutcomes) {
            if (outcome.shortage != null) {
              results.add({'expense_id': outcome.expenseId, 'chunks': <Map<String, dynamic>>[], 'shortage': {'code': outcome.shortage!.code, 'required_mg': outcome.shortage!.requiredMg, 'available_mg': outcome.shortage!.availableMg, 'missing_mg': outcome.shortage!.missingMg}, 'warnings': outcome.warnings});
            } else {
              final chunks = <Map<String, dynamic>>[];
              for (final chunk in outcome.chunks) {
                final income = await tx.execute(r'SELECT permit_id FROM material_incomes WHERE id = $1', parameters: [chunk.incomeId]);
                chunks.add({'permit_id': income.isEmpty ? null : income.first[0], 'income_id': chunk.incomeId, 'quantity_mg': chunk.quantityMg});
              }
              results.add({'expense_id': outcome.expenseId, 'chunks': chunks, 'warnings': outcome.warnings});
            }
          }
        } else {
        for (final expense in expenses) {
          final expenseId = _allocationInt(expense[0]);
          try {
            final allocation = await allocateExpense(tx, expenseId);
            final chunks = <Map<String, dynamic>>[];
            for (final chunk in allocation.chunks) {
              final income = await tx.execute(
                r'SELECT permit_id FROM material_incomes WHERE id = $1',
                parameters: [chunk.incomeId],
              );
              chunks.add({
                'permit_id': income.isEmpty ? null : income.first[0],
                'income_id': chunk.incomeId,
                'quantity_mg': chunk.quantityMg,
              });
            }
            allWarnings.addAll(allocation.warnings);
            results.add({
              'expense_id': expenseId,
              'chunks': chunks,
              'warnings': allocation.warnings,
            });
          } on AllocationShortage catch (error) {
            results.add({
              'expense_id': expenseId,
              'chunks': <Map<String, dynamic>>[],
              'shortage': {
                'code': error.code,
                'required_mg': error.requiredMg,
                'available_mg': error.availableMg,
                'missing_mg': error.missingMg,
              },
              'warnings': <String>[],
            });
          } on AllocationExpenseNotFound catch (error) {
            results.add({
              'expense_id': expenseId,
              'chunks': <Map<String, dynamic>>[],
              'error': {
                'code': 'ALLOCATION_EXPENSE_NOT_FOUND',
                'error': error.toString(),
              },
              'warnings': <String>[],
            });
          } on AllocationInputError catch (error) {
            results.add({
              'expense_id': expenseId,
              'chunks': <Map<String, dynamic>>[],
              'error': {
                'code': 'ALLOCATION_INPUT_ERROR',
                'error': error.toString(),
              },
              'warnings': <String>[],
            });
          }
        }
        }

        throw _AllocationPreviewRollback(200, {
          'engine': engine,
          'phase_ms': {'batch': batchPhaseMs},
          'query_count': 12,
          'order_id': orderId,
          'expenses': results,
          'warnings': allWarnings.toList(),
        });
      });
    } on _AllocationPreviewRollback catch (preview) {
      return _allocationJsonResponse(preview.statusCode, preview.body);
    }
  } on OrderDateMissing {
    return _allocationJsonResponse(400, {
      'code': 'ORDER_DATE_MISSING',
      'error': 'Buyurtma sanasi yo\'q',
    });
  } on AllocationExpenseNotFound catch (error) {
    return _allocationJsonResponse(400, {
      'code': 'ALLOCATION_EXPENSE_NOT_FOUND',
      'error': error.toString(),
    });
  } on AllocationInputError catch (error) {
    return _allocationJsonResponse(400, {
      'code': 'ALLOCATION_INPUT_ERROR',
      'error': error.toString(),
    });
  } catch (_) {
    return _allocationJsonResponse(500, {'code': 'INTERNAL_ERROR'});
  }
}

bool _constantTimeBackfillTokenMatches(String expected, String supplied) {
  final expectedBytes = utf8.encode(expected);
  final suppliedBytes = utf8.encode(supplied);
  final maxLength = expectedBytes.length > suppliedBytes.length
      ? expectedBytes.length
      : suppliedBytes.length;
  var difference = expectedBytes.length ^ suppliedBytes.length;
  for (var i = 0; i < maxLength; i++) {
    final expectedByte = i < expectedBytes.length ? expectedBytes[i] : 0;
    final suppliedByte = i < suppliedBytes.length ? suppliedBytes[i] : 0;
    difference |= expectedByte ^ suppliedByte;
  }
  return difference == 0;
}

class _AllocationBackfillOrderRollback implements Exception {
  const _AllocationBackfillOrderRollback(this.errors, this.expensesSkippedZero);

  final List<Map<String, dynamic>> errors;
  final int expensesSkippedZero;
}

Future<Response> _allocationBackfill(Request request) async {
  final configuredToken = Platform.environment['ALLOCATOR_BACKFILL_TOKEN'];
  if (configuredToken == null || configuredToken.isEmpty) {
    return Response.notFound('');
  }
  final suppliedToken = request.headers['x-backfill-token'] ?? '';
  if (!_constantTimeBackfillTokenMatches(configuredToken, suppliedToken)) {
    return _allocationJsonResponse(403, {'code': 'FORBIDDEN'});
  }

  final params = request.url.queryParameters;
  final dryRun = params['dry_run'] != 'false';
  final fromParam = params['from_order_id'];
  final limitParam = params['limit_orders'];
  final fromOrderId = int.tryParse(fromParam ?? '');
  final parsedLimit = int.tryParse(limitParam ?? '10');
  final limitOrders = (parsedLimit ?? 10) < 1
      ? 1
      : ((parsedLimit ?? 10) > 100 ? 100 : (parsedLimit ?? 10));
  final stopOnError = params['stop_on_error'] != 'false';
  if (fromParam != null && fromParam.isNotEmpty && fromOrderId == null) {
    return _allocationJsonResponse(400, {
      'code': 'INVALID_FROM_ORDER_ID',
      'error': 'from_order_id musbat butun son bolishi kerak',
    });
  }
  if (limitParam != null && parsedLimit == null) {
    return _allocationJsonResponse(400, {
      'code': 'INVALID_LIMIT_ORDERS',
      'error': 'limit_orders musbat butun son bolishi kerak',
    });
  }

  if (dryRun) {
    try {
      final previewResponse = await _allocationBackfillPreview(
        request,
        engineOverride: 'batch',
        defaultLimitOverride: 10,
        maxLimitOverride: 100,
      );
      if (previewResponse.statusCode != 200) return previewResponse;
      final preview = jsonDecode(await previewResponse.readAsString())
          as Map<String, dynamic>;
      final previewErrors = preview['errors'] is List
          ? (preview['errors'] as List).take(200).toList()
          : <dynamic>[];
      return _allocationJsonResponse(200, {
        'dry_run': true,
        'orders_committed': 0,
        'expenses_allocated': preview['expenses_allocated'] ?? 0,
        'expenses_skipped_zero': preview['expenses_skipped_zero'] ?? 0,
        'allocation_rows_inserted': 0,
        'errors_total': preview['errors_total'] ?? 0,
        'errors': previewErrors,
        'partial': preview['partial'] ?? false,
        'last_order_id_processed': preview['last_order_id_processed'],
        'next_from_order_id': preview['next_from_order_id'],
        'stopped_at_order_id': null,
        'elapsed_ms': preview['elapsed_ms'] ?? 0,
        'engine': 'batch',
      });
    } catch (error, stackTrace) {
      stderr.writeln('allocation-backfill: ${error.toString()}');
      stderr.writeln(stackTrace.toString());
      return _allocationJsonResponse(500, {'code': 'INTERNAL_ERROR'});
    }
  }

  final stopwatch = Stopwatch()..start();
  int elapsedMs() => stopwatch.elapsedMilliseconds;
  const softDeadlineMs = 225000;
  try {
    final conn = await DatabaseConnection.getConnection();
    final pendingOrders = await conn.execute(r'''
      SELECT o.id
      FROM orders o
      WHERE EXISTS (
        SELECT 1
        FROM material_expenses expense
        WHERE expense.order_id = o.id
          AND NOT EXISTS (
            SELECT 1
            FROM material_expense_allocations allocation
            WHERE allocation.expense_id = expense.id
          )
      )
      ORDER BY COALESCE(o.order_date::date, o.created_at::date) ASC NULLS LAST,
        o.id ASC
    ''');

    var firstIndex = 0;
    if (fromOrderId != null) {
      var found = false;
      for (var i = 0; i < pendingOrders.length; i++) {
        if (_allocationInt(pendingOrders[i][0]) >= fromOrderId) {
          firstIndex = i;
          found = true;
          break;
        }
      }
      if (!found) firstIndex = pendingOrders.length;
    }
    final endIndex = (firstIndex + limitOrders) > pendingOrders.length
        ? pendingOrders.length
        : firstIndex + limitOrders;
    final selectedOrders = pendingOrders.sublist(firstIndex, endIndex);

    var ordersCommitted = 0;
    var expensesAllocated = 0;
    var expensesSkippedZero = 0;
    var allocationRowsInserted = 0;
    var errorsTotal = 0;
    final errors = <Map<String, dynamic>>[];
    var partial = false;
    int? lastOrderIdProcessed;
    int? nextFromOrderId;
    int? stoppedAtOrderId;

    for (var orderIndex = 0; orderIndex < selectedOrders.length; orderIndex++) {
      final orderId = _allocationInt(selectedOrders[orderIndex][0]);
      if (elapsedMs() >= softDeadlineMs) {
        partial = true;
        nextFromOrderId = orderId;
        break;
      }

      try {
        final result = await conn.runTx((tx) async {
          final lockedOrder = await tx.execute(r'''
            SELECT id
            FROM orders
            WHERE id = $1
            FOR UPDATE
          ''', parameters: [orderId]);
          if (lockedOrder.isEmpty) {
            return <String, dynamic>{
              'expenses_allocated': 0,
              'expenses_skipped_zero': 0,
              'allocation_rows_inserted': 0,
              'errors_total': 0,
              'errors': <Map<String, dynamic>>[],
            };
          }

          final pendingExpenses = await tx.execute(r'''
            SELECT expense.id, expense.raw_material_id, expense.quantity_kg::text
            FROM material_expenses expense
            WHERE expense.order_id = $1
              AND NOT EXISTS (
                SELECT 1
                FROM material_expense_allocations allocation
                WHERE allocation.expense_id = expense.id
              )
            ORDER BY expense.id ASC
            FOR UPDATE OF expense
          ''', parameters: [orderId]);
          if (pendingExpenses.isEmpty) {
            return <String, dynamic>{
              'expenses_allocated': 0,
              'expenses_skipped_zero': 0,
              'allocation_rows_inserted': 0,
              'errors_total': 0,
              'errors': <Map<String, dynamic>>[],
            };
          }

          final pendingExpenseIds = pendingExpenses
              .map((expense) => _allocationInt(expense[0]))
              .toSet();
          final orderErrors = <Map<String, dynamic>>[];
          var orderSkippedZero = 0;
          List<BatchExpenseOutcome> outcomes;
          try {
            outcomes = await allocateOrderExpensesBatch(tx, orderId);
          } on OrderDateMissing catch (error) {
            orderErrors.add({
              'order_id': orderId,
              'expense_id': null,
              'code': error.code,
              'raw_material_id': null,
              'shortage_mg': null,
            });
            if (stopOnError) {
              throw _AllocationBackfillOrderRollback(
                orderErrors,
                orderSkippedZero,
              );
            }
            return <String, dynamic>{
              'expenses_allocated': 0,
              'expenses_skipped_zero': 0,
              'allocation_rows_inserted': 0,
              'errors_total': orderErrors.length,
              'errors': orderErrors,
            };
          } on AllocationExpenseNotFound catch (error) {
            orderErrors.add({
              'order_id': orderId,
              'expense_id': error.expenseId,
              'code': 'ALLOCATION_EXPENSE_NOT_FOUND',
              'raw_material_id': null,
              'shortage_mg': null,
            });
            if (stopOnError) {
              throw _AllocationBackfillOrderRollback(
                orderErrors,
                orderSkippedZero,
              );
            }
            return <String, dynamic>{
              'expenses_allocated': 0,
              'expenses_skipped_zero': 0,
              'allocation_rows_inserted': 0,
              'errors_total': orderErrors.length,
              'errors': orderErrors,
            };
          }
          var orderExpensesAllocated = 0;
          var orderAllocationRowsInserted = 0;

          for (final outcome in outcomes) {
            if (!pendingExpenseIds.contains(outcome.expenseId)) continue;
            final matchingExpense = pendingExpenses.where(
              (expense) => _allocationInt(expense[0]) == outcome.expenseId,
            );
            final rawMaterialId = matchingExpense.isEmpty
                ? null
                : matchingExpense.first[1];

            if (outcome.shortage != null) {
              orderErrors.add({
                'order_id': orderId,
                'expense_id': outcome.expenseId,
                'code': outcome.shortage!.code,
                'raw_material_id': rawMaterialId,
                'shortage_mg': outcome.shortage!.missingMg,
              });
              continue;
            }

            if (outcome.chunks.isEmpty) {
              final quantityKg = matchingExpense.isEmpty
                  ? null
                  : matchingExpense.first[2];
              if (_allocationKgToMg(quantityKg) == 0) {
                orderSkippedZero++;
              } else {
                orderErrors.add({
                  'order_id': orderId,
                  'expense_id': outcome.expenseId,
                  'code': 'ALLOCATION_EMPTY_RESULT',
                  'raw_material_id': rawMaterialId,
                  'shortage_mg': null,
                });
              }
              continue;
            }

            orderExpensesAllocated++;
            orderAllocationRowsInserted += outcome.chunks.length;
          }

          if (stopOnError && orderErrors.isNotEmpty) {
            throw _AllocationBackfillOrderRollback(
              orderErrors,
              orderSkippedZero,
            );
          }
          return <String, dynamic>{
            'expenses_allocated': orderExpensesAllocated,
            'expenses_skipped_zero': orderSkippedZero,
            'allocation_rows_inserted': orderAllocationRowsInserted,
            'errors_total': orderErrors.length,
            'errors': orderErrors,
          };
        });

        ordersCommitted++;
        expensesAllocated += result['expenses_allocated'] as int;
        expensesSkippedZero += result['expenses_skipped_zero'] as int;
        allocationRowsInserted += result['allocation_rows_inserted'] as int;
        errorsTotal += result['errors_total'] as int;
        for (final error in result['errors'] as List<Map<String, dynamic>>) {
          if (errors.length < 200) errors.add(error);
        }
        lastOrderIdProcessed = orderId;
        stderr.writeln(
          'allocation-backfill order_id=$orderId '
          'allocation_rows_inserted=${result['allocation_rows_inserted']}',
        );
      } on _AllocationBackfillOrderRollback catch (rollback) {
        errorsTotal += rollback.errors.length;
        expensesSkippedZero += rollback.expensesSkippedZero;
        for (final error in rollback.errors) {
          if (errors.length < 200) errors.add(error);
        }
        stoppedAtOrderId = orderId;
        break;
      }

      if (orderIndex + 1 < selectedOrders.length &&
          elapsedMs() >= softDeadlineMs) {
        partial = true;
        nextFromOrderId = _allocationInt(selectedOrders[orderIndex + 1][0]);
        break;
      }
    }

    if (!partial && stoppedAtOrderId == null && endIndex < pendingOrders.length) {
      nextFromOrderId = _allocationInt(pendingOrders[endIndex][0]);
    }

    return _allocationJsonResponse(200, {
      'dry_run': false,
      'orders_committed': ordersCommitted,
      'expenses_allocated': expensesAllocated,
      'expenses_skipped_zero': expensesSkippedZero,
      'allocation_rows_inserted': allocationRowsInserted,
      'errors_total': errorsTotal,
      'errors': errors,
      'partial': partial,
      'last_order_id_processed': lastOrderIdProcessed,
      'next_from_order_id': nextFromOrderId,
      'stopped_at_order_id': stoppedAtOrderId,
      'elapsed_ms': elapsedMs(),
      'engine': 'batch',
    });
  } catch (error, stackTrace) {
    stderr.writeln('allocation-backfill: ${error.toString()}');
    stderr.writeln(stackTrace.toString());
    return _allocationJsonResponse(500, {'code': 'INTERNAL_ERROR'});
  }
}

Future<Response> _allocationBackfillPreview(
  Request request, {
  String? engineOverride,
  int? defaultLimitOverride,
  int? maxLimitOverride,
}) async {
  final stopwatch = Stopwatch()..start();
  final engine = engineOverride ??
      (request.url.queryParameters['engine'] == 'batch' ? 'batch' : 'single');
  final softDeadlineMs = 225000;
  int elapsedMs() => stopwatch.elapsedMilliseconds;

  final fromParam = request.url.queryParameters['from_order_id'];
  final limitParam = request.url.queryParameters['limit_orders'];
  final fromOrderId = int.tryParse(fromParam ?? '');
  final defaultLimit = defaultLimitOverride ?? 50;
  final maxLimit = maxLimitOverride ?? 500;
  final parsedLimit = int.tryParse(limitParam ?? '$defaultLimit') ?? defaultLimit;
  final limitOrders = parsedLimit < 1 ? 1 : (parsedLimit > maxLimit ? maxLimit : parsedLimit);
  if (fromParam != null && fromParam.isNotEmpty && fromOrderId == null) {
    return _allocationJsonResponse(400, {
      'code': 'INVALID_FROM_ORDER_ID',
      'error': 'from_order_id musbat butun son bolishi kerak',
    });
  }
  if (limitParam != null && int.tryParse(limitParam) == null) {
    return _allocationJsonResponse(400, {
      'code': 'INVALID_LIMIT_ORDERS',
      'error': 'limit_orders musbat butun son bolishi kerak',
    });
  }

  try {
    final conn = await DatabaseConnection.getConnection();
    try {
      await conn.runTx((tx) async {
        final allPendingOrders = await tx.execute(r'''
          SELECT o.id, COALESCE(o.order_date::date, o.created_at::date)::text
          FROM orders o
          WHERE EXISTS (
            SELECT 1
            FROM material_expenses expense
            WHERE expense.order_id = o.id
              AND NOT EXISTS (
                SELECT 1
                FROM material_expense_allocations allocation
                WHERE allocation.expense_id = expense.id
              )
          )
          ORDER BY COALESCE(o.order_date::date, o.created_at::date) ASC NULLS LAST,
            o.id ASC
          FOR UPDATE OF o
        ''');

        if (allPendingOrders.isEmpty) {
          throw _AllocationPreviewRollback(200, {
            'partial': false,
            'last_order_id_processed': null,
            'next_from_order_id': null,
            'elapsed_ms': elapsedMs(),
            'orders_processed': 0,
            'expenses_processed': 0,
            'avg_ms_per_expense': 0,
            'slowest_order': {'order_id': null, 'ms': 0},
            'orders_total': 0,
            'orders_ok': 0,
            'orders_with_errors': 0,
            'expenses_total': 0,
            'expenses_allocated': 0,
            'expenses_failed': 0,
            'expenses_skipped_zero': 0,
            'errors_total': 0,
            'errors': <Map<String, dynamic>>[],
            'warnings_count': 0,
            'warnings': <String, int>{},
            'per_permit_material': <Map<String, dynamic>>[],
            'exhausted': <Map<String, dynamic>>[],
            'skipped_report': 0,
          });
        }

        int firstIndex = 0;
        if (fromOrderId != null) {
          var found = false;
          for (var i = 0; i < allPendingOrders.length; i++) {
            if (_allocationInt(allPendingOrders[i][0]) >= fromOrderId) {
              firstIndex = i;
              found = true;
              break;
            }
          }
          if (!found) firstIndex = allPendingOrders.length;
        }

        final selectedOrders = allPendingOrders.sublist(
          firstIndex,
          (firstIndex + limitOrders) > allPendingOrders.length
              ? allPendingOrders.length
              : (firstIndex + limitOrders),
        );
        final priorOrders = allPendingOrders.sublist(0, firstIndex);

        final priorOrderIds = priorOrders
            .map((row) => _allocationInt(row[0]))
            .toSet();
        final selectedOrderIds = selectedOrders
            .map((row) => _allocationInt(row[0]))
            .toSet();
        final cumulativeOrderIds = <int>{...priorOrderIds, ...selectedOrderIds};

        final expensesByOrder = <int, List<dynamic>>{};
        if (cumulativeOrderIds.isNotEmpty) {
          final orderIdSql = cumulativeOrderIds.join(',');
          final pendingExpenses = await tx.execute('''
            SELECT id, order_id, raw_material_id
            FROM material_expenses
            WHERE order_id IN ($orderIdSql)
              AND NOT EXISTS (
                SELECT 1
                FROM material_expense_allocations allocation
                WHERE allocation.expense_id = material_expenses.id
              )
            ORDER BY id ASC
          ''');
          for (final expense in pendingExpenses) {
            final expenseOrderId = _allocationInt(expense[1]);
            expensesByOrder.putIfAbsent(expenseOrderId, () => []).add(expense);
          }

          await tx.execute('''
            SELECT income.id
            FROM material_incomes income
            JOIN customs_permits permit ON permit.id = income.permit_id
            WHERE income.permit_id IS NOT NULL
              AND income.income_date IS NOT NULL
              AND permit.permit_date <= income.income_date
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
                JOIN material_expenses expense
                  ON expense.product_barcode = permit_product.product_barcode
                 AND expense.raw_material_id = income.raw_material_id
                JOIN orders order_row ON order_row.id = expense.order_id
                WHERE expense.order_id IN ($orderIdSql)
                  AND NOT EXISTS (
                    SELECT 1
                    FROM material_expense_allocations allocation
                    WHERE allocation.expense_id = expense.id
                  )
                  AND income.income_date <= COALESCE(
                    order_row.order_date::date, order_row.created_at::date
                  )
                  AND permit_product.permit_id = income.permit_id
              )
            ORDER BY income.id ASC
            FOR UPDATE OF income
          ''');

          await tx.execute('''
            SELECT expense.id
            FROM material_expenses expense
            WHERE expense.order_id IN ($orderIdSql)
              AND NOT EXISTS (
                SELECT 1
                FROM material_expense_allocations allocation
                WHERE allocation.expense_id = expense.id
              )
            ORDER BY expense.id ASC
            FOR UPDATE OF expense
          ''');
        }

        var expensesProcessed = 0;
        var expensesTotal = 0;
        var expensesAllocated = 0;
        var expensesFailed = 0;
        var expensesSkippedZero = 0;
        var ordersOk = 0;
        var ordersWithErrors = 0;
        var warningsCount = 0;
        var savepointNumber = 0;
        var slowestOrderId = _allocationInt(selectedOrders.isEmpty
            ? null
            : selectedOrders.first[0]);
        var slowestOrderMs = 0;
        var partial = false;
        var lastOrderIdProcessed = 0;
        var lastStopWasDeadline = false;
        final warningCounts = <String, int>{};
        final errors = <Map<String, dynamic>>[];
        var errorsTotal = 0;

        final cumulativeOrders = <List<dynamic>>[];
        for (final row in allPendingOrders) {
          final orderId = _allocationInt(row[0]);
          if (priorOrderIds.contains(orderId) || selectedOrderIds.contains(orderId)) {
            cumulativeOrders.add(row);
          }
        }

        for (final order in cumulativeOrders) {
          final orderId = _allocationInt(order[0]);
          final expenses = expensesByOrder[orderId] ?? const <dynamic>[];
          final isSelected = selectedOrderIds.contains(orderId);
          final orderStopwatch = Stopwatch()..start();
          var orderHadError = false;
          if (isSelected) expensesTotal += expenses.length;

          if (engine == 'batch') {
            final batchOrderStopwatch = Stopwatch()..start();
            final batchOutcomes = await allocateOrderExpensesBatch(tx, orderId);
            batchOrderStopwatch.stop();
            expensesProcessed += batchOutcomes.length;

            for (final batchOutcome in batchOutcomes) {
              if (batchOutcome.shortage != null) {
                if (isSelected) {
                  orderHadError = true;
                  expensesFailed++;
                  errorsTotal++;
                  if (errors.length < 500) {
                    final matchingExpense = expenses.where(
                      (expense) => _allocationInt(expense[0]) == batchOutcome.expenseId,
                    );
                    final rawMaterialId = matchingExpense.isEmpty
                        ? null
                        : matchingExpense.first[2];
                    errors.add({
                      'order_id': orderId,
                      'expense_id': batchOutcome.expenseId,
                      'code': batchOutcome.shortage!.code,
                      'raw_material_id': rawMaterialId,
                      'shortage_mg': batchOutcome.shortage!.missingMg,
                    });
                  }
                }
                continue;
              }

              if (isSelected && batchOutcome.chunks.isEmpty) {
                final quantityText = await tx.execute(
                  r'SELECT quantity_kg::text FROM material_expenses WHERE id = $1',
                  parameters: [batchOutcome.expenseId],
                );
                if (quantityText.isNotEmpty &&
                    _allocationKgToMg(quantityText.first[0]) == 0) {
                  expensesSkippedZero++;
                  continue;
                }
              }

              if (isSelected) {
                expensesAllocated++;
                for (final warning in batchOutcome.warnings) {
                  warningsCount++;
                  warningCounts[warning] = (warningCounts[warning] ?? 0) + 1;
                }
              }
            }
          } else {
            for (final expense in expenses) {
              if (elapsedMs() >= softDeadlineMs) {
                partial = true;
                lastStopWasDeadline = true;
                break;
              }

              expensesProcessed++;
              final expenseId = _allocationInt(expense[0]);
              final quantityText = await tx.execute(
                r'SELECT quantity_kg::text FROM material_expenses WHERE id = $1',
                parameters: [expenseId],
              );
              if (quantityText.isNotEmpty && _allocationKgToMg(quantityText.first[0]) == 0) {
                expensesSkippedZero++;
                continue;
              }
              final rawMaterialId = expense[2];
              final savepoint = 'allocation_backfill_$savepointNumber';
              savepointNumber++;
              await tx.execute('SAVEPOINT $savepoint');

              AllocationResult? allocationResult;
              Object? allocationError;
              try {
                allocationResult = await allocateExpense(tx, expenseId);
              } catch (error) {
                allocationError = error;
              }

              if (allocationError != null) {
                await tx.execute('ROLLBACK TO SAVEPOINT $savepoint');
                await tx.execute('RELEASE SAVEPOINT $savepoint');
                if (isSelected) {
                  orderHadError = true;
                  expensesFailed++;
                  errorsTotal++;
                  String code = 'ALLOCATOR_ERROR';
                  int? shortageMg;
                  if (allocationError is AllocationShortage) {
                    code = allocationError.code;
                    shortageMg = allocationError.missingMg;
                  } else if (allocationError is OrderDateMissing) {
                    code = allocationError.code;
                  } else if (allocationError is AllocationExpenseNotFound) {
                    code = 'ALLOCATION_EXPENSE_NOT_FOUND';
                  } else if (allocationError is AllocationInputError) {
                    code = 'ALLOCATION_INPUT_ERROR';
                  }
                  if (errors.length < 500) {
                    errors.add({
                      'order_id': orderId,
                      'expense_id': expenseId,
                      'code': code,
                      'raw_material_id': rawMaterialId,
                      'shortage_mg': shortageMg,
                    });
                  }
                }
                continue;
              }

              await tx.execute('RELEASE SAVEPOINT $savepoint');
              if (isSelected) {
                expensesAllocated++;
                for (final warning in allocationResult!.warnings) {
                  warningsCount++;
                  warningCounts[warning] = (warningCounts[warning] ?? 0) + 1;
                }
              }
            }
          }

          orderStopwatch.stop();
          if (isSelected) {
            lastOrderIdProcessed = orderId;
            if (orderStopwatch.elapsedMilliseconds > slowestOrderMs) {
              slowestOrderMs = orderStopwatch.elapsedMilliseconds;
              slowestOrderId = orderId;
            }
            if (orderHadError) {
              ordersWithErrors++;
            } else {
              ordersOk++;
            }
          }

          if (lastStopWasDeadline) break;
        }

        final permitMaterialRows = await tx.execute(r'''
          WITH limits AS (
            SELECT permit_id, raw_material_id,
              ROUND(SUM(net_kg) * 1000000)::bigint AS limit_mg
            FROM permit_materials
            WHERE raw_material_id IS NOT NULL
            GROUP BY permit_id, raw_material_id
          ), used AS (
            SELECT income.permit_id, income.raw_material_id,
              SUM(allocation.quantity_mg)::bigint AS used_mg
            FROM material_expense_allocations allocation
            JOIN material_incomes income
              ON income.id = allocation.material_income_id
            WHERE income.permit_id IS NOT NULL
              AND income.raw_material_id IS NOT NULL
            GROUP BY income.permit_id, income.raw_material_id
          ), keys AS (
            SELECT permit_id, raw_material_id FROM limits
            UNION
            SELECT permit_id, raw_material_id FROM used
            UNION
            SELECT permit_id, raw_material_id FROM permit_material_alerts
          )
          SELECT
            item.permit_id,
            item.raw_material_id,
            COALESCE(limits.limit_mg, 0)::bigint AS limit_mg,
            COALESCE(used.used_mg, 0)::bigint AS used_mg,
            (COALESCE(limits.limit_mg, 0) - COALESCE(used.used_mg, 0))::bigint
              AS remaining_mg,
            EXISTS (
              SELECT 1
              FROM permit_material_alerts alert
              WHERE alert.permit_id = item.permit_id
                AND alert.raw_material_id = item.raw_material_id
            ) AS has_alert
          FROM keys item
          LEFT JOIN limits
            ON limits.permit_id = item.permit_id
           AND limits.raw_material_id = item.raw_material_id
          LEFT JOIN used
            ON used.permit_id = item.permit_id
           AND used.raw_material_id = item.raw_material_id
          ORDER BY item.permit_id ASC, item.raw_material_id ASC
        ''');

        final perPermitMaterial = <Map<String, dynamic>>[];
        final exhausted = <Map<String, dynamic>>[];
        for (final row in permitMaterialRows) {
          final permitId = _allocationInt(row[0]);
          final rawMaterialId = _allocationInt(row[1]);
          final limitMg = _allocationInt(row[2]);
          final usedMg = _allocationInt(row[3]);
          final remainingMg = _allocationInt(row[4]);
          final hasAlert = row[5] == true;
          if (usedMg > 0 || hasAlert) {
            perPermitMaterial.add({
              'permit_id': permitId,
              'raw_material_id': rawMaterialId,
              'limit_mg': limitMg,
              'used_mg': usedMg,
              'remaining_mg': remainingMg,
            });
          }
          if (remainingMg <= 0 || hasAlert) {
            exhausted.add({'permit_id': permitId, 'raw_material_id': rawMaterialId});
          }
        }

        int? nextFromOrderId = lastOrderIdProcessed;
        if (partial && lastOrderIdProcessed == 0) {
          nextFromOrderId = selectedOrders.isEmpty
              ? null
              : _allocationInt(selectedOrders.first[0]);
        } else if (!partial && selectedOrders.isNotEmpty) {
          nextFromOrderId = _allocationInt(selectedOrders.last[0]);
        }

        throw _AllocationPreviewRollback(200, {
          'engine': engine,
          'phase_ms': {'handler_extra': elapsedMs(), 'batch': 0},
          'query_count': 10,
          'partial': partial,
          'last_order_id_processed': partial ? (lastOrderIdProcessed == 0 ? null : lastOrderIdProcessed) : null,
          'next_from_order_id': partial ? nextFromOrderId : null,
          'elapsed_ms': elapsedMs(),
          'orders_processed': isPartialOrdersProcessed(partial, ordersOk, ordersWithErrors),
          'expenses_processed': expensesProcessed,
          'avg_ms_per_expense': expensesProcessed == 0
              ? 0
              : (elapsedMs() / expensesProcessed).round(),
          'slowest_order': {'order_id': slowestOrderId, 'ms': slowestOrderMs},
          'orders_total': selectedOrders.length,
          'orders_ok': ordersOk,
          'orders_with_errors': ordersWithErrors,
          'expenses_total': expensesTotal,
          'expenses_allocated': expensesAllocated,
          'expenses_failed': expensesFailed,
          'expenses_skipped_zero': expensesSkippedZero,
          'errors_total': errorsTotal,
          'errors': errors,
          'warnings_count': warningsCount,
          'warnings': warningCounts,
          'per_permit_material': perPermitMaterial,
          'exhausted': exhausted,
          'skipped_report': priorOrders.length,
        });
      });
    } on _AllocationPreviewRollback catch (preview) {
      return _allocationJsonResponse(preview.statusCode, preview.body);
    } catch (error, stackTrace) {
      stderr.writeln('allocation-backfill-preview: ${error.toString()}');
      stderr.writeln(stackTrace.toString());
      return _allocationJsonResponse(500, {'code': 'INTERNAL_ERROR'});
    }
  } catch (error, stackTrace) {
    stderr.writeln('allocation-backfill-preview: ${error.toString()}');
    stderr.writeln(stackTrace.toString());
    return _allocationJsonResponse(500, {'code': 'INTERNAL_ERROR'});
  }
}

int isPartialOrdersProcessed(bool partial, int ok, int withErrors) {
  return partial ? ok + withErrors : ok + withErrors;
}

void main() async {
  print('🚀 Starting Dart Backend Server...');

  try {
    await DatabaseConnection.getConnection();
    print('✅ Database connected');
    try {
      final conn = await DatabaseConnection.getConnection();
      await conn.execute("ALTER TABLE fh.users ADD COLUMN IF NOT EXISTS department VARCHAR(100)");
      // users.role CHECK — 'employee' rolini qo'shish.
      await conn.execute(r'''
        DO $$
        DECLARE
            constraint_name text;
        BEGIN
            SELECT conname INTO constraint_name
            FROM pg_constraint
            WHERE conrelid = 'fh.users'::regclass
              AND contype = 'c'
              AND pg_get_constraintdef(oid) ILIKE '%role%';
            IF constraint_name IS NOT NULL THEN
                EXECUTE 'ALTER TABLE fh.users DROP CONSTRAINT ' || constraint_name;
                EXECUTE 'ALTER TABLE fh.users ADD CONSTRAINT users_role_check CHECK (role IN (
                    ''admin'', ''operations_manager'', ''warehouse_controller'',
                    ''warehouse_keeper'', ''director'', ''hr_manager'', ''employee''
                ))';
            END IF;
        END $$;
      ''');
      print('✅ fh.users.department column + employee role ensured');
    } catch (_) {}
    try {
      final conn = await DatabaseConnection.getConnection();
      await conn.execute('SELECT 1 FROM fh.stock_ledger LIMIT 1');
      await conn.execute("ALTER TABLE fh.stock_ledger ADD COLUMN IF NOT EXISTS source_type VARCHAR(50)");
      await conn.execute("ALTER TABLE fh.stock_ledger ADD COLUMN IF NOT EXISTS source_ref TEXT");
      await conn.execute("ALTER TABLE fh.stock_ledger ADD COLUMN IF NOT EXISTS performed_by INTEGER REFERENCES fh.users(id)");
      await conn.execute("ALTER TABLE fh.stock_ledger ADD COLUMN IF NOT EXISTS note TEXT");
      await conn.execute("ALTER TABLE fh.stock_ledger DROP CONSTRAINT IF EXISTS stock_ledger_source_type_check");
      await conn.execute("""
        ALTER TABLE fh.stock_ledger ADD CONSTRAINT stock_ledger_source_type_check
        CHECK (source_type IN ('manual', 'production_out', 'production_in', 'transfer_out', 'transfer_in'))
      """);
      // stock_ledger item_type constraint: 'item' qiymatini qo'shish (fh.items katalogi uchun)
      await conn.execute("ALTER TABLE fh.stock_ledger DROP CONSTRAINT IF EXISTS stock_ledger_item_type_check");
      await conn.execute("""
        ALTER TABLE fh.stock_ledger ADD CONSTRAINT stock_ledger_item_type_check
        CHECK (item_type IN ('raw_material', 'product', 'spare_part', 'semi_finished', 'item',
               'raw', 'packaging', 'finished', 'intermediate', 'material'))
      """);
      print('✅ fh.stock_ledger columns ensured');
    } catch (_) {}
    try {
      final conn = await DatabaseConnection.getConnection();
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS fh.product_warehouses (
          id SERIAL PRIMARY KEY,
          item_type VARCHAR(50) NOT NULL,
          ref_id INTEGER,
          ref_barcode VARCHAR(100),
          warehouse_id INTEGER NOT NULL REFERENCES fh.warehouses(id),
          created_at TIMESTAMP DEFAULT NOW(),
          UNIQUE(item_type, ref_id, ref_barcode, warehouse_id)
        )
      ''');
      print('✅ fh.product_warehouses ensured');
    } catch (_) {}
    try {
      final conn = await DatabaseConnection.getConnection();
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS fh.transfers (
          id SERIAL PRIMARY KEY,
          from_warehouse_id INTEGER NOT NULL REFERENCES fh.warehouses(id),
          to_warehouse_id INTEGER NOT NULL REFERENCES fh.warehouses(id),
          status VARCHAR(20) DEFAULT 'pending',
          note TEXT,
          is_sale BOOLEAN DEFAULT false,
          created_by INTEGER REFERENCES fh.users(id),
          created_at TIMESTAMP DEFAULT NOW(),
          completed_at TIMESTAMP
        )
      ''');
      await conn.execute("ALTER TABLE fh.transfers ADD COLUMN IF NOT EXISTS is_sale BOOLEAN DEFAULT false");
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS fh.transfer_items (
          id SERIAL PRIMARY KEY,
          transfer_id INTEGER NOT NULL REFERENCES fh.transfers(id),
          item_type VARCHAR(50) NOT NULL,
          ref_id INTEGER,
          ref_barcode VARCHAR(100),
          name_snapshot VARCHAR(255),
          unit VARCHAR(20),
          qty NUMERIC NOT NULL CHECK (qty > 0)
        )
      ''');
      print('✅ fh.transfers + fh.transfer_items ensured');
    } catch (_) {}
    try {
      final conn = await DatabaseConnection.getConnection();
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS fh.items (
          id SERIAL PRIMARY KEY,
          name VARCHAR(200) NOT NULL,
          item_type VARCHAR(50) NOT NULL,
          code VARCHAR(50),
          unit VARCHAR(20) DEFAULT 'dona',
          content_ml NUMERIC,
          is_active BOOLEAN DEFAULT true,
          created_at TIMESTAMP DEFAULT NOW()
        )
      ''');
      print('✅ fh.items ensured');
    } catch (_) {}
    try {
      final conn = await DatabaseConnection.getConnection();
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS fh.boms (
          id SERIAL PRIMARY KEY,
          name VARCHAR(200) NOT NULL,
          stage VARCHAR(50) NOT NULL,
          output_item_id INTEGER REFERENCES fh.items(id),
          output_qty_per_batch NUMERIC NOT NULL,
          output_unit VARCHAR(20) DEFAULT 'dona',
          is_active BOOLEAN DEFAULT true,
          created_at TIMESTAMP DEFAULT NOW()
        )
      ''');
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS fh.bom_items (
          id SERIAL PRIMARY KEY,
          bom_id INTEGER NOT NULL REFERENCES fh.boms(id) ON DELETE CASCADE,
          item_type VARCHAR(50) NOT NULL,
          ref_id INTEGER,
          ref_barcode VARCHAR(100),
          name_snapshot VARCHAR(255),
          unit VARCHAR(20),
          qty NUMERIC NOT NULL CHECK (qty > 0)
        )
      ''');
      print('✅ fh.boms + fh.bom_items ensured');
    } catch (e) { print('⚠️ fh.boms error: $e'); }
    try {
      final conn = await DatabaseConnection.getConnection();
      await conn.execute('''
        ALTER TABLE fh.warehouses ADD COLUMN IF NOT EXISTS can_analyze BOOLEAN DEFAULT true
      ''');
      await conn.execute('''
        ALTER TABLE fh.warehouses ADD COLUMN IF NOT EXISTS can_transfer BOOLEAN DEFAULT false
      ''');
      await conn.execute('''
        ALTER TABLE fh.warehouses ADD COLUMN IF NOT EXISTS can_income BOOLEAN DEFAULT true
      ''');
      await conn.execute('''
        ALTER TABLE fh.warehouses ADD COLUMN IF NOT EXISTS can_expense BOOLEAN DEFAULT true
      ''');
      await conn.execute('''
        ALTER TABLE fh.warehouses ADD COLUMN IF NOT EXISTS fixed_route_to_id INTEGER REFERENCES fh.warehouses(id)
      ''');
      print('✅ fh.warehouses capability columns ensured');
    } catch (e) { print('⚠️ fh.warehouses capability columns error: $e'); }
    try {
      final conn = await DatabaseConnection.getConnection();
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS fh.warehouse_transfer_routes (
          id SERIAL PRIMARY KEY,
          from_warehouse_id INTEGER NOT NULL REFERENCES fh.warehouses(id) ON DELETE CASCADE,
          to_warehouse_id INTEGER NOT NULL REFERENCES fh.warehouses(id) ON DELETE CASCADE,
          created_at TIMESTAMP DEFAULT NOW(),
          UNIQUE(from_warehouse_id, to_warehouse_id)
        )
      ''');
      print('✅ fh.warehouse_transfer_routes ensured');
    } catch (e) { print('⚠️ fh.warehouse_transfer_routes error: $e'); }
    try {
      final conn = await DatabaseConnection.getConnection();
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS fh.stock_writes (
          id SERIAL PRIMARY KEY,
          warehouse_id INTEGER NOT NULL REFERENCES fh.warehouses(id),
          item_type VARCHAR(50) NOT NULL,
          ref_id INTEGER,
          ref_barcode VARCHAR(100),
          name_snapshot VARCHAR(255),
          unit VARCHAR(20),
          qty NUMERIC NOT NULL CHECK (qty > 0),
          reason VARCHAR(200) NOT NULL,
          note TEXT,
          performed_by INTEGER REFERENCES fh.users(id),
          created_at TIMESTAMP DEFAULT NOW()
        )
      ''');
      print('✅ fh.stock_writes ensured');
    } catch (_) {}
    try {
      final conn = await DatabaseConnection.getConnection();
      await conn.execute("ALTER TABLE fh.production_batches ADD COLUMN IF NOT EXISTS stage VARCHAR(50) DEFAULT 'mixing'");
      await conn.execute("ALTER TABLE fh.production_batches ADD COLUMN IF NOT EXISTS bom_id INTEGER REFERENCES fh.boms(id)");
      await conn.execute("ALTER TABLE fh.production_batches ADD COLUMN IF NOT EXISTS source_warehouse_id INTEGER REFERENCES fh.warehouses(id)");
      await conn.execute("ALTER TABLE fh.production_batches ADD COLUMN IF NOT EXISTS dest_warehouse_id INTEGER REFERENCES fh.warehouses(id)");
      await conn.execute("ALTER TABLE fh.stock_ledger DROP CONSTRAINT IF EXISTS stock_ledger_source_type_check");
      await conn.execute("""
        ALTER TABLE fh.stock_ledger ADD CONSTRAINT stock_ledger_source_type_check
        CHECK (source_type IN ('manual', 'production_out', 'production_in', 'transfer_out', 'transfer_in', 'loss', 'write_off', 'production_consume', 'reject_reverse', 'reject_to_defective', 'inspection_in', 'inspection_out'))
      """);
      print('✅ fh.production_batches + stock_ledger source_type extended');
    } catch (_) {}
    try {
      final conn = await DatabaseConnection.getConnection();
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS fh.dealers (
          id SERIAL PRIMARY KEY,
          name VARCHAR(255) NOT NULL,
          market_type VARCHAR(20) NOT NULL CHECK (market_type IN ('domestic', 'export')),
          phone VARCHAR(50),
          address TEXT,
          contact_person VARCHAR(255),
          warehouse_id INTEGER NOT NULL REFERENCES fh.warehouses(id) ON DELETE CASCADE,
          is_active BOOLEAN DEFAULT true,
          created_at TIMESTAMP DEFAULT NOW()
        )
      ''');
      await conn.execute('CREATE UNIQUE INDEX IF NOT EXISTS dealers_warehouse_uk ON fh.dealers(warehouse_id)');
      await conn.execute('CREATE INDEX IF NOT EXISTS dealers_market_type_idx ON fh.dealers(market_type)');
      print('✅ fh.dealers ensured');
    } catch (e) { print('⚠️ fh.dealers error: $e'); }
    try {
      final conn = await DatabaseConnection.getConnection();
      await conn.execute('''
        ALTER TABLE fh.attendance
          ADD COLUMN IF NOT EXISTS check_in_lat DOUBLE PRECISION,
          ADD COLUMN IF NOT EXISTS check_in_lng DOUBLE PRECISION,
          ADD COLUMN IF NOT EXISTS check_out_lat DOUBLE PRECISION,
          ADD COLUMN IF NOT EXISTS check_out_lng DOUBLE PRECISION,
          ADD COLUMN IF NOT EXISTS marked_by TEXT NOT NULL DEFAULT 'manager',
          ADD COLUMN IF NOT EXISTS is_early_leave BOOLEAN NOT NULL DEFAULT FALSE
      ''');
      await conn.execute("ALTER TABLE fh.attendance DROP CONSTRAINT IF EXISTS attendance_marked_by_check");
      await conn.execute("ALTER TABLE fh.attendance ADD CONSTRAINT attendance_marked_by_check CHECK (marked_by IN ('self', 'manager'))");
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS fh.attendance_audit_log (
          id SERIAL PRIMARY KEY,
          attendance_id INTEGER NOT NULL REFERENCES fh.attendance(id) ON DELETE CASCADE,
          changed_by INTEGER REFERENCES fh.users(id),
          changed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
          field_name TEXT NOT NULL,
          old_value TEXT,
          new_value TEXT
        )
      ''');
      await conn.execute('CREATE INDEX IF NOT EXISTS idx_attendance_audit_att ON fh.attendance_audit_log(attendance_id)');
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS fh.factory_locations (
          id SERIAL PRIMARY KEY,
          name TEXT NOT NULL,
          latitude DOUBLE PRECISION NOT NULL,
          longitude DOUBLE PRECISION NOT NULL,
          radius_meters INTEGER NOT NULL DEFAULT 200,
          is_active BOOLEAN NOT NULL DEFAULT TRUE,
          created_at TIMESTAMPTZ NOT NULL DEFAULT now()
        )
      ''');
            await conn.execute('''
        INSERT INTO fh.factory_locations (name, latitude, longitude, radius_meters)
        SELECT 'Asosiy ofis', 41.311081, 69.240562, 200
        WHERE NOT EXISTS (SELECT 1 FROM fh.factory_locations)
      ''');

      // monthly_payroll_summary view — days_early_leave ustunini qo'shish.
      await conn.execute('''
        DROP VIEW IF EXISTS fh.monthly_payroll_summary;
      ''');
      await conn.execute('''
CREATE VIEW fh.monthly_payroll_summary AS
WITH months AS (
    SELECT DISTINCT employee_id, date_trunc('month', work_date)::date AS month
    FROM fh.attendance
    UNION
    SELECT DISTINCT employee_id, date_trunc('month', work_date)::date AS month
    FROM fh.work_records
    UNION
    SELECT DISTINCT employee_id, date_trunc('month', adjustment_date)::date AS month
    FROM fh.salary_adjustments
),
att_agg AS (
    SELECT employee_id, date_trunc('month', work_date)::date AS month,
           COUNT(*) FILTER (WHERE status = 'present') AS days_present,
           COUNT(*) FILTER (WHERE status = 'absent')  AS days_absent,
           COUNT(*) FILTER (WHERE status = 'late')    AS days_late,
           COUNT(*) FILTER (WHERE is_early_leave)     AS days_early_leave,
           SUM(hours_worked)                          AS total_hours,
           SUM(COALESCE(overtime_hours, 0))           AS total_overtime_hours
    FROM fh.attendance
    GROUP BY employee_id, date_trunc('month', work_date)
),
work_agg AS (
    SELECT employee_id, date_trunc('month', work_date)::date AS month,
           SUM(computed_amount) AS total_piece_amount
    FROM fh.work_records
    WHERE status = 'approved'
    GROUP BY employee_id, date_trunc('month', work_date)
),
adj_agg AS (
    SELECT employee_id, date_trunc('month', adjustment_date)::date AS month,
           SUM(amount) FILTER (WHERE adjustment_type = 'bonus')   AS total_bonus,
           SUM(amount) FILTER (WHERE adjustment_type = 'penalty') AS total_penalty,
           SUM(amount) FILTER (WHERE adjustment_type = 'advance') AS total_advance
    FROM fh.salary_adjustments
    WHERE status = 'approved'
    GROUP BY employee_id, date_trunc('month', adjustment_date)
)
SELECT
    e.id            AS employee_id,
    e.full_name,
    e.position,
    e.department,
    e.pay_type,
    m.month,
    COALESCE(att.days_present, 0)  AS days_present,
    COALESCE(att.days_absent, 0)   AS days_absent,
    COALESCE(att.days_late, 0)     AS days_late,
    COALESCE(att.days_early_leave, 0) AS days_early_leave,
    COALESCE(att.total_hours, 0)   AS total_hours,
    COALESCE(att.total_overtime_hours, 0) AS total_overtime_hours,
    CASE WHEN e.pay_type IN ('salary', 'hybrid') THEN COALESCE(e.base_salary, 0) ELSE 0 END AS base_salary_component,
    COALESCE(work.total_piece_amount, 0) AS piece_rate_component,
    COALESCE(adj.total_bonus, 0)    AS total_bonus,
    COALESCE(adj.total_penalty, 0)  AS total_penalty,
    COALESCE(adj.total_advance, 0)  AS total_advance,
    (CASE WHEN e.pay_type IN ('salary', 'hybrid') THEN COALESCE(e.base_salary, 0) ELSE 0 END)
        + COALESCE(work.total_piece_amount, 0)
        + COALESCE(adj.total_bonus, 0)
        - COALESCE(adj.total_penalty, 0)
        - COALESCE(adj.total_advance, 0) AS net_amount
FROM months m
JOIN fh.employees e ON e.id = m.employee_id
LEFT JOIN att_agg  att  ON att.employee_id = m.employee_id AND att.month = m.month
LEFT JOIN work_agg work ON work.employee_id = m.employee_id AND work.month = m.month
LEFT JOIN adj_agg  adj  ON adj.employee_id = m.employee_id AND adj.month = m.month;
      ''');
      print('✅ fh.attendance GPS + audit log + factory location ensured');
    } catch (e) { print('⚠️ fh.attendance GPS/audit error: $e'); }
    try {
      final conn = await DatabaseConnection.getConnection();
      // Payroll v2 (migration 014): bayram/dam kalendari + work_records
      // hours_worked/day_type. Bo'sh DB'da ham server ishga tushishi uchun.
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS fh.holidays (
          id SERIAL PRIMARY KEY,
          holiday_date DATE NOT NULL UNIQUE,
          label TEXT NOT NULL DEFAULT 'Bayram',
          created_by INTEGER REFERENCES fh.users(id),
          created_at TIMESTAMPTZ NOT NULL DEFAULT now()
        )
      ''');
      await conn.execute('CREATE INDEX IF NOT EXISTS idx_holidays_month ON fh.holidays(holiday_date)');
      await conn.execute('''
        ALTER TABLE fh.work_records
          ADD COLUMN IF NOT EXISTS hours_worked NUMERIC(5,2),
          ADD COLUMN IF NOT EXISTS day_type TEXT
            CHECK (day_type IN ('sof_qadoqlash', 'sof_soatbay', 'aralash'))
      ''');
      // computed_amount ishbayning hali hisoblanmagan (pending) kunlari uchun NULL.
      await conn.execute('ALTER TABLE fh.work_records ALTER COLUMN computed_amount DROP NOT NULL');
      // sof_soatbay kuni faqat soat bilan bo'lishi mumkin (quantity=0).
      await conn.execute('ALTER TABLE fh.work_records DROP CONSTRAINT IF EXISTS work_records_quantity_check');
      await conn.execute('ALTER TABLE fh.work_records ADD CONSTRAINT work_records_quantity_check CHECK (quantity >= 0)');
      print('✅ fh.holidays + work_records v2 ensured');
    } catch (e) { print('⚠️ fh.payroll v2 columns error: $e'); }
    try {
      final conn = await DatabaseConnection.getConnection();
      await conn.execute(
          'ALTER TABLE products ADD COLUMN IF NOT EXISTS box_volume_m3 NUMERIC(10,3)');
      print('products.box_volume_m3 column ensured');
    } catch (e) { print('products.box_volume_m3 setup error: $e'); }
  } catch (e) {
    print('⚠️ Database not connected: \$e');
  }

  final router = Router();

  // ─── HEALTH ──────────────────────────────────────────────────────────────────
  router.get('/health', (Request request) async {
    bool dbOk = false;
    try { await DatabaseConnection.getConnection(); dbOk = true; } catch (_) {}
    return Response.ok(
      jsonEncode({'status': 'ok', 'database': dbOk ? 'connected' : 'disconnected',
        'timestamp': DateTime.now().toIso8601String()}),
      headers: {'Content-Type': 'application/json'},
    );
  });

  // ─── RAW MATERIALS ───────────────────────────────────────────────────────────
  router.get('/api/raw-materials', (Request request) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      final result = await conn.execute('SELECT * FROM raw_materials ORDER BY id');
      final materials = result.map((row) => {
        'id': row[0], 'name': row[1], 'netto_kg': row[2],
        'brutto_kg': row[3], 'package_quantity': row[4], 'current_netto': row[5],
      }).toList();
      return Response.ok(jsonEncode(materials), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  router.post('/api/raw-materials', (Request request) async {
    try {
      final body = jsonDecode(await request.readAsString());
      final conn = await DatabaseConnection.getConnection();
      final result = await conn.execute(
        'INSERT INTO raw_materials (name, netto_kg, brutto_kg, package_quantity, current_netto) '
        'VALUES (\$1, \$2, \$3, \$4, \$5) RETURNING *',
        parameters: [body['name'], body['netto_kg'], body['brutto_kg'],
          body['package_quantity'], body['current_netto'] ?? body['netto_kg']],
      );
      final row = result.first;
      return Response.ok(jsonEncode({
        'id': row[0], 'name': row[1], 'netto_kg': row[2],
        'brutto_kg': row[3], 'package_quantity': row[4], 'current_netto': row[5],
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // ─── PRODUCTS ────────────────────────────────────────────────────────────────

  // GET /api/products?search=...&category=...
  router.get('/api/products', (Request request) async {
    try {
      final params = request.url.queryParameters;
      final search = params['search'] ?? '';
      final categoryId = params['category_id'] ?? '';
      final mainCategoryId = params['main_category_id'] ?? '';
      final conn = await DatabaseConnection.getConnection();

      String sql = '''
        SELECT p.id, p.barcode, p.name, p.category, p.tnved, p.pcs_in_box, p.price_usd, p.netto_per_piece,
          p.category_id, c2.name AS series_name, c1.id AS main_category_id, c1.name AS main_category_name,
          p.box_length_cm, p.box_width_cm, p.box_height_cm, p.box_netto_kg, p.box_brutto_kg, p.box_volume_m3,
          p.composition_text
        FROM products p
        LEFT JOIN product_categories c2 ON c2.id = p.category_id
        LEFT JOIN product_categories c1 ON c1.id = c2.parent_id
        WHERE 1=1
      ''';
      final List<Object?> args = [];
      int idx = 1;

      if (search.isNotEmpty) {
        sql += ' AND (p.name ILIKE \$${idx} OR p.barcode ILIKE \$${idx + 1})';
        args.add('%\$search%');
        args.add('%\$search%');
        idx += 2;
      }
      if (categoryId.isNotEmpty) {
        sql += ' AND p.category_id = \$${idx}';
        args.add(int.parse(categoryId));
        idx++;
      }
      if (mainCategoryId.isNotEmpty) {
        sql += ' AND c1.id = \$${idx}';
        args.add(int.parse(mainCategoryId));
        idx++;
      }
      sql += ' ORDER BY c1.name, c2.name, p.name';

      final result = await conn.execute(sql, parameters: args);
      final products = result.map((row) => {
        'id': row[0], 'barcode': row[1], 'name': row[2], 'category': row[3],
        'tnved': row[4], 'pcs_in_box': row[5], 'price_usd': row[6], 'netto_per_piece': row[7],
        'category_id': row[8], 'series_name': row[9], 'main_category_id': row[10], 'main_category_name': row[11],
        'box_length_cm': row[12]?.toString(), 'box_width_cm': row[13]?.toString(), 'box_height_cm': row[14]?.toString(),
        'box_netto_kg': row[15]?.toString(), 'box_brutto_kg': row[16]?.toString(), 'box_volume_m3': row[17]?.toString(),
        'composition_text': row[18]?.toString(),
      }).toList();
      return Response.ok(jsonEncode(products), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // GET /api/products/categories
  router.get('/api/products/categories', (Request request) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      final result = await conn.execute('''
        SELECT c1.id, c1.name, c2.id, c2.name
        FROM product_categories c1
        LEFT JOIN product_categories c2 ON c2.parent_id = c1.id
        WHERE c1.parent_id IS NULL
        ORDER BY c1.name, c2.name
      ''');
      final Map<int, Map<String, dynamic>> tree = {};
      for (final row in result) {
        final mainId = row[0] as int;
        final mainName = row[1] as String;
        tree.putIfAbsent(mainId, () => {'id': mainId, 'name': mainName, 'series': []});
        if (row[2] != null) {
          (tree[mainId]!['series'] as List).add({'id': row[2], 'name': row[3]});
        }
      }
      return Response.ok(jsonEncode(tree.values.toList()), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // GET /api/products/barcode/:barcode
  router.get('/api/products/barcode/<barcode>', (Request request, String barcode) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      final result = await conn.execute('''
        SELECT p.id, p.barcode, p.name, p.category, p.tnved, p.pcs_in_box, p.price_usd, p.netto_per_piece,
          p.category_id, c2.name AS series_name, c1.id AS main_category_id, c1.name AS main_category_name,
          p.box_length_cm, p.box_width_cm, p.box_height_cm, p.box_netto_kg, p.box_brutto_kg, p.box_volume_m3,
          p.composition_text
        FROM products p
        LEFT JOIN product_categories c2 ON c2.id = p.category_id
        LEFT JOIN product_categories c1 ON c1.id = c2.parent_id
        WHERE p.barcode = \$1
      ''', parameters: [barcode]);
      if (result.isEmpty) {
        return Response.notFound(jsonEncode({'error': 'Topilmadi'}),
          headers: {'Content-Type': 'application/json'});
      }
      final row = result.first;
      return Response.ok(jsonEncode({
        'id': row[0], 'barcode': row[1], 'name': row[2], 'category': row[3],
        'tnved': row[4], 'pcs_in_box': row[5], 'price_usd': row[6], 'netto_per_piece': row[7],
        'category_id': row[8], 'series_name': row[9], 'main_category_id': row[10], 'main_category_name': row[11],
        'box_length_cm': row[12]?.toString(), 'box_width_cm': row[13]?.toString(), 'box_height_cm': row[14]?.toString(),
        'box_netto_kg': row[15]?.toString(), 'box_brutto_kg': row[16]?.toString(), 'box_volume_m3': row[17]?.toString(),
        'composition_text': row[18]?.toString(),
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // POST /api/products
  router.post('/api/products', (Request request) async {
    try {
      final body = jsonDecode(await request.readAsString());
      if (body['barcode'] == null || body['name'] == null) {
        return Response(400, body: jsonEncode({'error': 'barcode va name majburiy'}),
          headers: {'Content-Type': 'application/json'});
      }
      final boxVolumeM3 = _calcBoxVolumeM3(
          body['box_length_cm'], body['box_width_cm'], body['box_height_cm']);
      final conn = await DatabaseConnection.getConnection();
      final insertResult = await conn.execute(
        'INSERT INTO products (barcode, name, category, tnved, pcs_in_box, price_usd, netto_per_piece, '
        'category_id, box_length_cm, box_width_cm, box_height_cm, box_netto_kg, box_brutto_kg, box_volume_m3, composition_text) '
        'VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8, \$9, \$10, \$11, \$12, \$13, \$14, \$15) RETURNING id',
        parameters: [body['barcode'], body['name'], body['category'], body['tnved'],
          body['pcs_in_box'], body['price_usd'], body['netto_per_piece'],
          body['category_id'], body['box_length_cm'], body['box_width_cm'], body['box_height_cm'],
          body['box_netto_kg'], body['box_brutto_kg'], boxVolumeM3, body['composition_text']],
      );
      final newId = insertResult.first[0];
      final result = await conn.execute('''
        SELECT p.id, p.barcode, p.name, p.category, p.tnved, p.pcs_in_box, p.price_usd, p.netto_per_piece,
          p.category_id, c2.name AS series_name, c1.id AS main_category_id, c1.name AS main_category_name,
          p.box_length_cm, p.box_width_cm, p.box_height_cm, p.box_netto_kg, p.box_brutto_kg, p.box_volume_m3,
          p.composition_text
        FROM products p
        LEFT JOIN product_categories c2 ON c2.id = p.category_id
        LEFT JOIN product_categories c1 ON c1.id = c2.parent_id
        WHERE p.id = \$1
      ''', parameters: [newId]);
      final row = result.first;
      return Response.ok(jsonEncode({
        'id': row[0], 'barcode': row[1], 'name': row[2], 'category': row[3],
        'tnved': row[4], 'pcs_in_box': row[5], 'price_usd': row[6], 'netto_per_piece': row[7],
        'category_id': row[8], 'series_name': row[9], 'main_category_id': row[10], 'main_category_name': row[11],
        'box_length_cm': row[12]?.toString(), 'box_width_cm': row[13]?.toString(), 'box_height_cm': row[14]?.toString(),
        'box_netto_kg': row[15]?.toString(), 'box_brutto_kg': row[16]?.toString(), 'box_volume_m3': row[17]?.toString(),
        'composition_text': row[18]?.toString(),
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      final msg = e.toString();
      if (msg.contains('unique') || msg.contains('duplicate')) {
        return Response(409, body: jsonEncode({'error': 'Bu barcode allaqachon mavjud'}),
          headers: {'Content-Type': 'application/json'});
      }
      return Response.internalServerError(body: jsonEncode({'error': msg}));
    }
  });

  // PUT /api/products/:id
  router.put('/api/products/<id>', (Request request, String id) async {
    try {
      final body = jsonDecode(await request.readAsString());
      final boxVolumeM3 = _calcBoxVolumeM3(
          body['box_length_cm'], body['box_width_cm'], body['box_height_cm']);
      final conn = await DatabaseConnection.getConnection();
      final updateResult = await conn.execute(
        'UPDATE products SET barcode=\$1, name=\$2, category=\$3, tnved=\$4, '
        'pcs_in_box=\$5, price_usd=\$6, netto_per_piece=\$7, category_id=\$8, '
        'box_length_cm=\$9, box_width_cm=\$10, box_height_cm=\$11, box_netto_kg=\$12, box_brutto_kg=\$13, '
        'box_volume_m3=\$14, composition_text=\$15, updated_at=NOW() WHERE id=\$16 RETURNING id',
        parameters: [body['barcode'], body['name'], body['category'], body['tnved'],
          body['pcs_in_box'], body['price_usd'], body['netto_per_piece'],
          body['category_id'], body['box_length_cm'], body['box_width_cm'], body['box_height_cm'],
          body['box_netto_kg'], body['box_brutto_kg'], boxVolumeM3, body['composition_text'], int.parse(id)],
      );
      if (updateResult.isEmpty) {
        return Response(404, body: jsonEncode({'error': 'Mahsulot topilmadi'}),
          headers: {'Content-Type': 'application/json'});
      }
      final result = await conn.execute('''
        SELECT p.id, p.barcode, p.name, p.category, p.tnved, p.pcs_in_box, p.price_usd, p.netto_per_piece,
          p.category_id, c2.name AS series_name, c1.id AS main_category_id, c1.name AS main_category_name,
          p.box_length_cm, p.box_width_cm, p.box_height_cm, p.box_netto_kg, p.box_brutto_kg, p.box_volume_m3,
          p.composition_text
        FROM products p
        LEFT JOIN product_categories c2 ON c2.id = p.category_id
        LEFT JOIN product_categories c1 ON c1.id = c2.parent_id
        WHERE p.id = \$1
      ''', parameters: [int.parse(id)]);
      final row = result.first;
      return Response.ok(jsonEncode({
        'id': row[0], 'barcode': row[1], 'name': row[2], 'category': row[3],
        'tnved': row[4], 'pcs_in_box': row[5], 'price_usd': row[6], 'netto_per_piece': row[7],
        'category_id': row[8], 'series_name': row[9], 'main_category_id': row[10], 'main_category_name': row[11],
        'box_length_cm': row[12]?.toString(), 'box_width_cm': row[13]?.toString(), 'box_height_cm': row[14]?.toString(),
        'box_netto_kg': row[15]?.toString(), 'box_brutto_kg': row[16]?.toString(), 'box_volume_m3': row[17]?.toString(),
        'composition_text': row[18]?.toString(),
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // DELETE /api/products/:id
  router.delete('/api/products/<id>', (Request request, String id) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      final result = await conn.execute(
        'DELETE FROM products WHERE id=\$1 RETURNING id', parameters: [int.parse(id)]);
      if (result.isEmpty) {
        return Response(404, body: jsonEncode({'error': 'Mahsulot topilmadi'}),
          headers: {'Content-Type': 'application/json'});
      }
      return Response.ok(jsonEncode({'message': "O'chirildi", 'id': int.parse(id)}),
        headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // ─── ORDERS ──────────────────────────────────────────────────────────────────
  router.post('/api/orders/check', (Request request) async {
    try {
      final body = jsonDecode(await request.readAsString());
      final barcodes = List<String>.from(body['barcodes']);
      final conn = await DatabaseConnection.getConnection();
      final results = [];
      for (final barcode in barcodes) {
        final result = await conn.execute(
          'SELECT * FROM products WHERE barcode = \$1', parameters: [barcode]);
        if (result.isNotEmpty) {
          final row = result.first;
          results.add({'barcode': barcode, 'found': true, 'product': {
            'id': row[0], 'barcode': row[1], 'name': row[2], 'category': row[3],
            'tnved': row[4], 'pcs_in_box': row[5], 'price_usd': row[6], 'netto_per_piece': row[7],
          }});
        } else {
          results.add({'barcode': barcode, 'found': false});
        }
      }
      return Response.ok(jsonEncode({
        'total': barcodes.length,
        'found': results.where((r) => r['found'] == true).length,
        'not_found': results.where((r) => r['found'] == false).length,
        'results': results,
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });



  // ─── SETUP (jadvallar yaratish) ──────────────────────────────────────────────
  router.get('/api/setup', (Request request) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS partners (
          id SERIAL PRIMARY KEY,
          firma_nomi VARCHAR(200) NOT NULL,
          firma_turi VARCHAR(150),
          shartnoma_raqami VARCHAR(100),
          davlati VARCHAR(100),
          faolligi BOOLEAN NOT NULL DEFAULT true,
          shartnoma_sanasi DATE,
          created_at TIMESTAMP DEFAULT NOW()
        )
      ''');
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS orders (
          id SERIAL PRIMARY KEY,
          order_number VARCHAR(50),
          partner_id INTEGER REFERENCES partners(id),
          certification_number VARCHAR(100),
          order_date TIMESTAMP DEFAULT NOW(),
          created_at TIMESTAMP DEFAULT NOW()
        )
      ''');
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS order_items (
          id SERIAL PRIMARY KEY,
          order_id INTEGER REFERENCES orders(id) ON DELETE CASCADE,
          barcode VARCHAR(20),
          product_name VARCHAR(300),
          quantity INTEGER DEFAULT 0,
          price_usd DECIMAL(10,2),
          found BOOLEAN DEFAULT false
        )
      ''');
      return Response.ok(
        jsonEncode({'message': 'Jadvallar yaratildi'}),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // ─── ORDERS ──────────────────────────────────────────────────────────────────

  // GET /api/orders
  router.get('/api/orders', (Request request) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      final result = await conn.execute(
        '''SELECT o.id, o.order_number, o.partner_id, o.certification_number, o.order_date, o.created_at,
          p.firma_nomi, p.davlati,
          COUNT(oi.id) as total_items,
          SUM(CASE WHEN oi.found THEN 1 ELSE 0 END) as found_items
          FROM orders o
          LEFT JOIN partners p ON p.id = o.partner_id
          LEFT JOIN order_items oi ON oi.order_id = o.id
          GROUP BY o.id, p.firma_nomi, p.davlati ORDER BY o.order_date DESC'''
      );
      final orders = result.map((row) => {
        'id': row[0], 'order_number': row[1], 'partner_id': row[2],
        'certification_number': row[3], 'order_date': row[4]?.toString(), 'created_at': row[5]?.toString(),
        'firma_nomi': row[6], 'davlati': row[7],
        'total_items': row[8], 'found_items': row[9],
      }).toList();
      return Response.ok(jsonEncode(orders), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // POST /api/orders
  router.post('/api/orders', (Request request) async {
    try {
      final body = jsonDecode(await request.readAsString());
      final conn = await DatabaseConnection.getConnection();
      final result = await conn.execute(
        '''INSERT INTO orders (order_number, partner_id, certification_number, order_date)
          VALUES (\$1, \$2, \$3, COALESCE(\$4::timestamp, NOW()))
          RETURNING id, order_number, partner_id, certification_number, order_date, created_at''',
        parameters: [
          body['order_number'], body['partner_id'], body['certification_number'], body['order_date'],
        ],
      );
      final row = result.first;
      return Response.ok(jsonEncode({
        'id': row[0], 'order_number': row[1], 'partner_id': row[2],
        'certification_number': row[3], 'order_date': row[4]?.toString(), 'created_at': row[5]?.toString(),
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // The protected backfill route is static and precedes order-id routes.
  router.post('/api/allocation-backfill',
      (Request request) => _allocationBackfill(request));

  // Cumulative backfill preview is independent of the allocator feature flag.
  router.get('/api/allocation-backfill-preview',
      (Request request) => _allocationBackfillPreview(request));

  // Preview always rolls back allocator writes and alerts.
  router.get('/api/orders/<id>/allocation-preview',
      (Request request, String id) => _allocationPreview(request, id));

  // GET /api/orders/:id
  router.get('/api/orders/<id>', (Request request, String id) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      final orderRes = await conn.execute(
        '''SELECT o.id, o.order_number, o.partner_id, o.certification_number, o.order_date, o.created_at,
          p.firma_nomi, p.firma_turi, p.shartnoma_raqami, p.davlati, p.shartnoma_sanasi
          FROM orders o LEFT JOIN partners p ON p.id = o.partner_id
          WHERE o.id=\$1''', parameters: [int.parse(id)]);
      if (orderRes.isEmpty) {
        return Response(404, body: jsonEncode({'error': 'Topilmadi'}),
          headers: {'Content-Type': 'application/json'});
      }
      final o = orderRes.first;
      final itemsRes = await conn.execute(
        'SELECT * FROM order_items WHERE order_id=\$1 ORDER BY id',
        parameters: [int.parse(id)]);
      final items = itemsRes.map((row) => {
        'id': row[0], 'order_id': row[1], 'barcode': row[2],
        'product_name': row[3], 'quantity': row[4], 'price_usd': row[5], 'found': row[6],
      }).toList();
      return Response.ok(jsonEncode({
        'id': o[0], 'order_number': o[1], 'partner_id': o[2],
        'certification_number': o[3], 'order_date': o[4]?.toString(), 'created_at': o[5]?.toString(),
        'firma_nomi': o[6], 'firma_turi': o[7], 'shartnoma_raqami': o[8],
        'davlati': o[9], 'shartnoma_sanasi': o[10]?.toString(),
        'items': items,
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // POST /api/orders/:id/items (barcha itemlarni saqlash)
  router.post('/api/orders/<id>/items', (Request request, String id) async {
    try {
      final body = jsonDecode(await request.readAsString());
      final items = List<Map<String, dynamic>>.from(body['items']);
      final conn = await DatabaseConnection.getConnection();
      // Avval eski itemlarni o'chiramiz
      await conn.execute('DELETE FROM order_items WHERE order_id=\$1',
        parameters: [int.parse(id)]);
      // Yangilarini qo'shamiz
      for (final item in items) {
        await conn.execute(
          '''INSERT INTO order_items (order_id, barcode, product_name, quantity, price_usd, found)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6)''',
          parameters: [
            int.parse(id), item['barcode'], item['product_name'],
            item['quantity'] ?? 0, item['price_usd'], item['found'] ?? false,
          ],
        );
      }
      return Response.ok(jsonEncode({'message': 'Saqlandi', 'count': items.length}),
        headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // DELETE /api/orders/:id
  router.delete('/api/orders/<id>', (Request request, String id) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      await conn.execute('DELETE FROM orders WHERE id=\$1', parameters: [int.parse(id)]);
      return Response.ok(jsonEncode({'message': "O'chirildi"}),
        headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // ─── PARTNERS (Hamkorlar) ─────────────────────────────────────────────────────

  // GET /api/partners
  router.get('/api/partners', (Request request) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      final result = await conn.execute('''
        SELECT id, firma_nomi, firma_turi, shartnoma_raqami, davlati, faolligi, shartnoma_sanasi,
          created_at, yuridik_manzil, inn_kpp, bank_nomi, bank_manzili, hisob_raqami, swift_bik, direktor_ismi
        FROM partners ORDER BY firma_nomi
      ''');
      final partners = result.map((row) => {
        'id': row[0], 'firma_nomi': row[1], 'firma_turi': row[2],
        'shartnoma_raqami': row[3], 'davlati': row[4], 'faolligi': row[5],
        'shartnoma_sanasi': row[6]?.toString(), 'created_at': row[7]?.toString(),
        'yuridik_manzil': row[8], 'inn_kpp': row[9], 'bank_nomi': row[10],
        'bank_manzili': row[11], 'hisob_raqami': row[12], 'swift_bik': row[13],
        'direktor_ismi': row[14],
      }).toList();
      return Response.ok(jsonEncode(partners), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // POST /api/partners
  router.post('/api/partners', (Request request) async {
    try {
      final body = jsonDecode(await request.readAsString());
      final conn = await DatabaseConnection.getConnection();
      final insertResult = await conn.execute(
        '''INSERT INTO partners (firma_nomi, firma_turi, shartnoma_raqami, davlati, faolligi, shartnoma_sanasi,
          yuridik_manzil, inn_kpp, bank_nomi, bank_manzili, hisob_raqami, swift_bik, direktor_ismi)
          VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8, \$9, \$10, \$11, \$12, \$13) RETURNING id''',
        parameters: [
          body['firma_nomi'], body['firma_turi'], body['shartnoma_raqami'],
          body['davlati'], body['faolligi'] ?? true, body['shartnoma_sanasi'],
          body['yuridik_manzil'], body['inn_kpp'], body['bank_nomi'],
          body['bank_manzili'], body['hisob_raqami'], body['swift_bik'], body['direktor_ismi'],
        ],
      );
      final newId = insertResult.first[0];
      final result = await conn.execute('''
        SELECT id, firma_nomi, firma_turi, shartnoma_raqami, davlati, faolligi, shartnoma_sanasi,
          created_at, yuridik_manzil, inn_kpp, bank_nomi, bank_manzili, hisob_raqami, swift_bik, direktor_ismi
        FROM partners WHERE id = \$1
      ''', parameters: [newId]);
      final row = result.first;
      return Response.ok(jsonEncode({
        'id': row[0], 'firma_nomi': row[1], 'firma_turi': row[2],
        'shartnoma_raqami': row[3], 'davlati': row[4], 'faolligi': row[5],
        'shartnoma_sanasi': row[6]?.toString(), 'created_at': row[7]?.toString(),
        'yuridik_manzil': row[8], 'inn_kpp': row[9], 'bank_nomi': row[10],
        'bank_manzili': row[11], 'hisob_raqami': row[12], 'swift_bik': row[13],
        'direktor_ismi': row[14],
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // PUT /api/partners/:id
  router.put('/api/partners/<id>', (Request request, String id) async {
    try {
      final body = jsonDecode(await request.readAsString());
      final conn = await DatabaseConnection.getConnection();
      final updateResult = await conn.execute(
        '''UPDATE partners SET firma_nomi=\$1, firma_turi=\$2, shartnoma_raqami=\$3,
          davlati=\$4, faolligi=\$5, shartnoma_sanasi=\$6, yuridik_manzil=\$7, inn_kpp=\$8,
          bank_nomi=\$9, bank_manzili=\$10, hisob_raqami=\$11, swift_bik=\$12, direktor_ismi=\$13
          WHERE id=\$14 RETURNING id''',
        parameters: [
          body['firma_nomi'], body['firma_turi'], body['shartnoma_raqami'],
          body['davlati'], body['faolligi'], body['shartnoma_sanasi'],
          body['yuridik_manzil'], body['inn_kpp'], body['bank_nomi'],
          body['bank_manzili'], body['hisob_raqami'], body['swift_bik'], body['direktor_ismi'],
          int.parse(id),
        ],
      );
      if (updateResult.isEmpty) {
        return Response(404, body: jsonEncode({'error': 'Topilmadi'}),
          headers: {'Content-Type': 'application/json'});
      }
      final result = await conn.execute('''
        SELECT id, firma_nomi, firma_turi, shartnoma_raqami, davlati, faolligi, shartnoma_sanasi,
          created_at, yuridik_manzil, inn_kpp, bank_nomi, bank_manzili, hisob_raqami, swift_bik, direktor_ismi
        FROM partners WHERE id = \$1
      ''', parameters: [int.parse(id)]);
      final row = result.first;
      return Response.ok(jsonEncode({
        'id': row[0], 'firma_nomi': row[1], 'firma_turi': row[2],
        'shartnoma_raqami': row[3], 'davlati': row[4], 'faolligi': row[5],
        'shartnoma_sanasi': row[6]?.toString(), 'created_at': row[7]?.toString(),
        'yuridik_manzil': row[8], 'inn_kpp': row[9], 'bank_nomi': row[10],
        'bank_manzili': row[11], 'hisob_raqami': row[12], 'swift_bik': row[13],
        'direktor_ismi': row[14],
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // DELETE /api/partners/:id
  router.delete('/api/partners/<id>', (Request request, String id) async {
    try {
      final partnerId = int.tryParse(id);
      if (partnerId == null) {
        return Response(400, body: jsonEncode({'code': 'INVALID_ID', 'error': "Noto'g'ri ID"}),
          headers: {'Content-Type': 'application/json'});
      }
      final conn = await DatabaseConnection.getConnection();
      final existing = await conn.execute('SELECT id FROM partners WHERE id=\$1', parameters: [partnerId]);
      if (existing.isEmpty) {
        return Response(404, body: jsonEncode({'code': 'PARTNER_NOT_FOUND', 'error': 'Hamkor topilmadi'}),
          headers: {'Content-Type': 'application/json'});
      }
      final used = await conn.execute('SELECT 1 FROM orders WHERE partner_id=\$1 LIMIT 1', parameters: [partnerId]);
      if (used.isNotEmpty) {
        return Response(409, body: jsonEncode({'code': 'PARTNER_IN_USE', 'error': 'Hamkor buyurtmalarga bog\u0027langan'}),
          headers: {'Content-Type': 'application/json'});
      }
      await conn.execute('DELETE FROM partners WHERE id=\$1', parameters: [partnerId]);
      return Response.ok(jsonEncode({'message': "O'chirildi"}),
        headers: {'Content-Type': 'application/json'});
    } on ServerException catch (e) {
      if (e.code == '23503') {
        return Response(409, body: jsonEncode({'code': 'PARTNER_IN_USE', 'error': 'Hamkor buyurtmalarga bog\u0027langan'}),
          headers: {'Content-Type': 'application/json'});
      }
      return Response.internalServerError(body: jsonEncode({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}));
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}));
    }
  });

  // GET /api/own-company — Éclair (sotuvchi) rekvizitlari
  router.get('/api/own-company', (Request request) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      final result = await conn.execute('''
        SELECT id, nomi, yuridik_manzil, okpo, okonx, inn, bank_nomi, bank_manzili,
          hisob_raqami, swift_bik, korrespondent_bank, korrespondent_swift, korrespondent_ass, direktor_ismi
        FROM own_company LIMIT 1
      ''');
      if (result.isEmpty) {
        return Response.notFound(jsonEncode({'error': "own_company bo'sh"}),
          headers: {'Content-Type': 'application/json'});
      }
      final row = result.first;
      return Response.ok(jsonEncode({
        'id': row[0], 'nomi': row[1], 'yuridik_manzil': row[2], 'okpo': row[3],
        'okonx': row[4], 'inn': row[5], 'bank_nomi': row[6], 'bank_manzili': row[7],
        'hisob_raqami': row[8], 'swift_bik': row[9], 'korrespondent_bank': row[10],
        'korrespondent_swift': row[11], 'korrespondent_ass': row[12], 'direktor_ismi': row[13],
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // PUT /api/own-company/:id — Éclair rekvizitlarini tahrirlash
  router.post('/api/own-company', (Request request) async {
    try {
      final body = jsonDecode(await request.readAsString()) as Map<String, dynamic>;
      final nomi = (body['nomi'] as String?)?.trim();
      if (nomi == null || nomi.isEmpty) {
        return Response(400, body: jsonEncode({'code': 'COMPANY_NAME_REQUIRED', 'error': 'nomi majburiy'}),
          headers: {'Content-Type': 'application/json'});
      }
      final conn = await DatabaseConnection.getConnection();
      final inserted = await conn.runTx((tx) async {
        final existing = await tx.execute('SELECT id FROM own_company LIMIT 1');
        if (existing.isNotEmpty) return null;
        final result = await tx.execute('''
          INSERT INTO own_company
            (nomi, yuridik_manzil, okpo, okonx, inn, bank_nomi, bank_manzili,
             hisob_raqami, swift_bik, korrespondent_bank, korrespondent_swift, korrespondent_ass, direktor_ismi)
          VALUES (\$1,\$2,\$3,\$4,\$5,\$6,\$7,\$8,\$9,\$10,\$11,\$12,\$13)
          RETURNING id
        ''', parameters: [nomi, body['yuridik_manzil'], body['okpo'], body['okonx'], body['inn'],
          body['bank_nomi'], body['bank_manzili'], body['hisob_raqami'], body['swift_bik'],
          body['korrespondent_bank'], body['korrespondent_swift'], body['korrespondent_ass'], body['direktor_ismi']]);
        return result.first[0];
      });
      if (inserted == null) {
        return Response(409, body: jsonEncode({'code': 'COMPANY_EXISTS', 'error': 'O\u0027z kompaniya allaqachon mavjud'}),
          headers: {'Content-Type': 'application/json'});
      }
      return Response(201, body: jsonEncode({'id': inserted, 'message': 'Qo\u0027shildi'}),
        headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}));
    }
  });

  router.delete('/api/own-company/<id>', (Request request, String id) async {
    try {
      final companyId = int.tryParse(id);
      if (companyId == null) {
        return Response(400, body: jsonEncode({'code': 'INVALID_ID', 'error': "Noto'g'ri ID"}),
          headers: {'Content-Type': 'application/json'});
      }
      final conn = await DatabaseConnection.getConnection();
      final existing = await conn.execute('SELECT id FROM own_company WHERE id=\$1', parameters: [companyId]);
      if (existing.isEmpty) {
        return Response(404, body: jsonEncode({'code': 'COMPANY_NOT_FOUND', 'error': 'Kompaniya topilmadi'}),
          headers: {'Content-Type': 'application/json'});
      }
      await conn.execute('DELETE FROM own_company WHERE id=\$1', parameters: [companyId]);
      return Response.ok(jsonEncode({'message': "O'chirildi"}),
        headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}));
    }
  });

  router.put('/api/own-company/<id>', (Request request, String id) async {
    try {
      final body = jsonDecode(await request.readAsString());
      final conn = await DatabaseConnection.getConnection();
      await conn.execute('''
        UPDATE own_company SET nomi=\$1, yuridik_manzil=\$2, okpo=\$3, okonx=\$4, inn=\$5,
          bank_nomi=\$6, bank_manzili=\$7, hisob_raqami=\$8, swift_bik=\$9,
          korrespondent_bank=\$10, korrespondent_swift=\$11, korrespondent_ass=\$12,
          direktor_ismi=\$13, updated_at=NOW()
        WHERE id=\$14
      ''', parameters: [
        body['nomi'], body['yuridik_manzil'], body['okpo'], body['okonx'], body['inn'],
        body['bank_nomi'], body['bank_manzili'], body['hisob_raqami'], body['swift_bik'],
        body['korrespondent_bank'], body['korrespondent_swift'], body['korrespondent_ass'],
        body['direktor_ismi'], int.parse(id),
      ]);
      return Response.ok(jsonEncode({'message': 'Yangilandi'}),
        headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });



  // ─── SIRYO SETUP ─────────────────────────────────────────────────────────────
  router.get('/api/setup-materials', (Request request) async {
    try {
      final conn = await DatabaseConnection.getConnection();

      // Siryo katalogi
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS raw_materials (
          id SERIAL PRIMARY KEY,
          name VARCHAR(200) NOT NULL,
          code VARCHAR(100),
          unit VARCHAR(20) DEFAULT 'kg',
          created_at TIMESTAMP DEFAULT NOW()
        )
      ''');

      // Kirim lotlari
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS material_incomes (
          id SERIAL PRIMARY KEY,
          raw_material_id INTEGER REFERENCES raw_materials(id) ON DELETE CASCADE,
          netto_kg DECIMAL(12,3) NOT NULL,
          brutto_kg DECIMAL(12,3),
          doc_number VARCHAR(100),
          permit_number TEXT,
          income_date DATE DEFAULT CURRENT_DATE,
          created_at TIMESTAMP DEFAULT NOW()
        )
      ''');
      await conn.execute(
          'ALTER TABLE material_incomes ADD COLUMN IF NOT EXISTS permit_number TEXT');
      await conn.execute(
          "ALTER TABLE material_incomes ADD COLUMN IF NOT EXISTS source TEXT NOT NULL DEFAULT 'import'");

      // Mahsulot-siryo bog'liqlik (1 dona uchun necha gram)
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS product_materials (
          id SERIAL PRIMARY KEY,
          product_barcode VARCHAR(20) NOT NULL,
          raw_material_id INTEGER REFERENCES raw_materials(id) ON DELETE CASCADE,
          grams_per_unit DECIMAL(10,3) NOT NULL,
          UNIQUE(product_barcode, raw_material_id)
        )
      ''');

      // Avtomatik rasxod
      await conn.execute('''
        CREATE TABLE IF NOT EXISTS material_expenses (
          id SERIAL PRIMARY KEY,
          raw_material_id INTEGER REFERENCES raw_materials(id) ON DELETE CASCADE,
          order_id INTEGER REFERENCES orders(id) ON DELETE CASCADE,
          product_barcode VARCHAR(20),
          quantity_kg DECIMAL(12,3) NOT NULL,
          created_at TIMESTAMP DEFAULT NOW()
        )
      ''');

      return Response.ok(
        jsonEncode({'message': 'Siryo jadvallari yaratildi'}),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // ─── RAW MATERIALS CATALOG ───────────────────────────────────────────────────

  router.get('/api/raw-materials-catalog', (Request request) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      final result = await conn.execute('''
        SELECT r.*,
          COALESCE((SELECT SUM(i.netto_kg) FROM material_incomes i WHERE i.raw_material_id = r.id), 0) as total_income,
          COALESCE((SELECT SUM(e.quantity_kg) FROM material_expenses e WHERE e.raw_material_id = r.id), 0) as total_expense
        FROM raw_materials r
        ORDER BY r.name
      ''');
      final list = result.map((row) => {
        'id': row[0], 'name': row[1], 'code': row[2], 'unit': row[3],
        'created_at': row[4]?.toString(),
        'total_income': row[5], 'total_expense': row[6],
        'balance': (double.tryParse(row[5].toString()) ?? 0) - (double.tryParse(row[6].toString()) ?? 0),
      }).toList();
      return Response.ok(jsonEncode(list), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  router.post('/api/raw-materials-catalog', (Request request) async {
    try {
      final body = jsonDecode(await request.readAsString());
      final conn = await DatabaseConnection.getConnection();
      final result = await conn.execute(
        'INSERT INTO raw_materials (name, code, unit) VALUES (\$1, \$2, \$3) RETURNING *',
        parameters: [body['name'], body['code'], body['unit'] ?? 'kg'],
      );
      final row = result.first;
      return Response.ok(jsonEncode({
        'id': row[0], 'name': row[1], 'code': row[2], 'unit': row[3],
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // Static path is registered BEFORE the dynamic DELETE /<id> route below.
  // This router is mounted at the root, so the full path is used here (no mount prefix).
  router.post('/api/raw-materials-catalog/<id>/products/bulk', (Request request, String id) async {
    final rawId = int.tryParse(id);
    if (rawId == null) {
      return Response(400, body: jsonEncode({
        'code': 'INVALID_ID',
        'error': "Noto'g'ri ID",
      }), headers: {'Content-Type': 'application/json'});
    }

    Map<String, dynamic> body;
    try {
      body = jsonDecode(await request.readAsString()) as Map<String, dynamic>;
    } catch (_) {
      return Response(400, body: jsonEncode({
        'code': 'INVALID_BODY',
        'error': "So'rov tanasi noto'g'ri",
      }), headers: {'Content-Type': 'application/json'});
    }

    final validation = prepareBulkAttach(body);
    if (validation.error != null) {
      return Response(400, body: jsonEncode(validation.error),
        headers: {'Content-Type': 'application/json'});
    }
    final payload = validation.payload!;
    final conn = await DatabaseConnection.getConnection();

    try {
      final result = await conn.runTx((tx) async {
        final raw = await tx.execute(
          r'SELECT 1 FROM raw_materials WHERE id = $1', parameters: [rawId]);
        if (raw.isEmpty) throw const FormatException('raw_missing');

        final category = await tx.execute(
          r'SELECT 1 FROM product_categories WHERE id = $1',
          parameters: [payload.categoryId]);
        if (category.isEmpty) throw const FormatException('category_missing');

        final List<String> barcodes;
        if (payload.hasExplicitBarcodes) {
          final found = await tx.execute(r'''
            SELECT DISTINCT barcode FROM products
            WHERE category_id = $1 AND barcode::text = ANY($2::text[])''',
            parameters: [payload.categoryId, payload.barcodes]);
          if (found.length != payload.barcodes.length) {
            throw const FormatException('barcodes_out_of_category');
          }
          barcodes = payload.barcodes;
        } else {
          final found = await tx.execute(r'''
            SELECT DISTINCT barcode FROM products
            WHERE category_id = $1 ORDER BY barcode''',
            parameters: [payload.categoryId]);
          barcodes = found.map((row) => row[0].toString()).toList();
          if (barcodes.isEmpty) throw const FormatException('barcodes_empty');
        }

        final existingRows = await tx.execute(r'''
          SELECT product_barcode FROM product_materials
          WHERE raw_material_id = $1 AND product_barcode::text = ANY($2::text[])''',
          parameters: [rawId, barcodes]);
        final existing = existingRows.map((row) => row[0].toString()).toSet();

        final skippedBarcodes = <String>[];
        var created = 0;
        for (final barcode in barcodes) {
          if (existing.contains(barcode)) {
            skippedBarcodes.add(barcode);
            continue;
          }
          final inserted = await tx.execute(r'''
            INSERT INTO product_materials
              (product_barcode, raw_material_id, grams_per_unit, is_active, active_from)
            VALUES ($1, $2, $3::numeric, $4, $5::date)
            ON CONFLICT (product_barcode, raw_material_id) DO NOTHING
            RETURNING product_barcode''',
            parameters: [
              barcode, rawId, payload.gramsPerUnit, payload.isActive, payload.activeFrom,
            ]);
          if (inserted.isEmpty) {
            skippedBarcodes.add(barcode);
          } else {
            created++;
          }
        }

        return <String, dynamic>{
          'created': created,
          'skipped': skippedBarcodes.length,
          'skipped_barcodes': skippedBarcodes,
          'total': barcodes.length,
        };
      });
      return Response.ok(jsonEncode(result), headers: {'Content-Type': 'application/json'});
    } on FormatException catch (e) {
      switch (e.message) {
        case 'raw_missing':
          return Response(404, body: jsonEncode({
            'code': 'RAW_MATERIAL_NOT_FOUND',
            'error': 'Xom ashyo topilmadi',
          }), headers: {'Content-Type': 'application/json'});
        case 'category_missing':
          return Response(404, body: jsonEncode({
            'code': 'CATEGORY_NOT_FOUND',
            'error': 'Kategoriya topilmadi',
          }), headers: {'Content-Type': 'application/json'});
        case 'barcodes_empty':
          return Response(400, body: jsonEncode({
            'code': 'BARCODES_EMPTY',
            'error': "barcodes bo'sh bo'lishi mumkin emas",
          }), headers: {'Content-Type': 'application/json'});
        default:
          return Response(400, body: jsonEncode({
            'code': 'BARCODES_NOT_IN_CATEGORY',
            'error': 'barcodes shu kategoriyaga tegishli emas',
          }), headers: {'Content-Type': 'application/json'});
      }
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({
        'code': 'INTERNAL_ERROR',
        'error': 'Server xatosi',
      }), headers: {'Content-Type': 'application/json'});
    }
  });

  router.delete('/api/raw-materials-catalog/<id>', (Request request, String id) async {
    return Response(405, body: jsonEncode({
      'code': 'RAW_MATERIAL_DELETE_FORBIDDEN',
      'error': "Xom ashyoni o'chirib bo'lmaydi, faqat tahrirlash mumkin",
    }), headers: {'Content-Type': 'application/json'});
  });
  // ─── MATERIAL INCOMES ────────────────────────────────────────────────────────

  router.get('/api/material-incomes', (Request request) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      final params = request.url.queryParameters;
      String sql = '''
        SELECT i.id, i.raw_material_id, i.netto_kg, i.brutto_kg, i.doc_number,
          i.permit_number, i.income_date, i.created_at,
          r.name as material_name, r.code as material_code, i.source
        FROM material_incomes i
        JOIN raw_materials r ON r.id = i.raw_material_id
        WHERE 1=1
      ''';
      final List<Object?> args = [];
      if (params['material_id'] != null) {
        sql += ' AND i.raw_material_id = \$1';
        args.add(int.parse(params['material_id']!));
      }
      sql += ' ORDER BY i.income_date DESC, i.created_at DESC';
      final result = await conn.execute(sql, parameters: args);
      final list = result.map((row) => {
        'id': row[0], 'raw_material_id': row[1], 'netto_kg': row[2],
        'brutto_kg': row[3], 'doc_number': row[4],
        'permit_number': row[5], 'income_date': row[6]?.toString(),
        'created_at': row[7]?.toString(),
        'material_name': row[8], 'material_code': row[9], 'source': row[10],
      }).toList();
      return Response.ok(jsonEncode(list), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // Coverage: first, before the /<id>/permit route.
  router.get('/api/material-incomes/permit-coverage', (Request request) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      final totals = await conn.execute('''
        SELECT COUNT(*) AS total,
               COUNT(*) FILTER (WHERE permit_id IS NOT NULL) AS with_permit,
               COUNT(*) FILTER (WHERE permit_id IS NULL) AS without_permit
        FROM material_incomes
      ''');
      final items = await conn.execute('''
        SELECT i.id, i.raw_material_id, r.name, i.income_date, i.netto_kg::text
        FROM material_incomes i
        JOIN raw_materials r ON r.id = i.raw_material_id
        WHERE i.permit_id IS NULL
        ORDER BY i.income_date DESC NULLS LAST, i.created_at DESC, i.id
        LIMIT 200
      ''');
      final row = totals.first;
      return Response.ok(jsonEncode({
        'total': (row[0] as num).toInt(),
        'with_permit': (row[1] as num).toInt(),
        'without_permit': (row[2] as num).toInt(),
        'without_permit_items': items.map((item) => {
          'id': (item[0] as num).toInt(),
          'raw_material_id': (item[1] as num).toInt(),
          'raw_material_name': item[2],
          'income_date': item[3]?.toString(),
          'quantity_kg': item[4]?.toString(),
        }).toList(),
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  router.put('/api/material-incomes/<id>/permit', (Request request, String id) async {
    try {
      final body = jsonDecode(await request.readAsString());
      final incomeId = int.tryParse(id);
      if (incomeId == null) {
        return Response(400, body: jsonEncode({'code': 'INVALID_ID', 'error': "Noto'g'ri ID"}),
          headers: {'Content-Type': 'application/json'});
      }

      final dynamic permitValue = body['permit_id'];
      int? permitId;
      if (permitValue != null) {
        if (permitValue is! num ||
            !permitValue.isFinite ||
            permitValue <= 0 ||
            permitValue != permitValue.toInt()) {
          return Response(400, body: jsonEncode({'code': 'INVALID_PERMIT_ID', 'error': 'permit_id musbat butun son yoki null bo\'lishi kerak'}),
            headers: {'Content-Type': 'application/json'});
        }
        permitId = permitValue.toInt();
      }

      final conn = await DatabaseConnection.getConnection();
      final outcome = await conn.runTx((tx) async {
        final income = await tx.execute(r'''
          SELECT id, raw_material_id, netto_kg::text, income_date::text, source
          FROM material_incomes
          WHERE id = $1
          FOR UPDATE
        ''', parameters: [incomeId]);
        if (income.isEmpty) {
          return <String, dynamic>{
            'status': 404,
            'body': {'code': 'INCOME_NOT_FOUND', 'error': 'Kirim topilmadi'},
          };
        }

        if (permitId == null) {
          await tx.execute(
            r'UPDATE material_incomes SET permit_id = NULL, permit_number = NULL WHERE id = $1',
            parameters: [incomeId],
          );
          return <String, dynamic>{
            'status': 200,
            'body': {'id': incomeId, 'permit_id': null, 'warnings': <String>[]},
          };
        }

        final link = await _validatePermitLinkTx(
          tx,
          rawMaterialId: income.first[1],
          nettoKg: income.first[2],
          incomeDate: income.first[3],
          incomeSource: income.first[4]?.toString(),
          excludeIncomeId: incomeId,
          permitId: permitId,
        );
        if (link['status'] != 200) {
          return <String, dynamic>{
            'status': link['status'],
            'body': link['body'],
          };
        }

        final linkedPermitId = link['permit_id'] as int;
        await tx.execute(
          r'UPDATE material_incomes SET permit_id = $1, permit_number = $2 WHERE id = $3',
          parameters: [linkedPermitId, link['permit_number'], incomeId],
        );
        return <String, dynamic>{
          'status': 200,
          'body': {'id': incomeId, 'permit_id': linkedPermitId, 'warnings': <String>[]},
        };
      });

      return Response(outcome['status'] as int, body: jsonEncode(outcome['body']),
        headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}));
    }
  });

  router.post('/api/material-incomes', (Request request) async {
    try {
      final body = jsonDecode(await request.readAsString());
      final rawSource = body['source']?.toString().trim() ?? '';
      final incomeSource = rawSource.isEmpty ? 'import' : rawSource;
      if (incomeSource == 'local') {
        return Response(400, body: jsonEncode({
          'code': 'INCOME_SOURCE_INVALID',
          'error': "Mahalliy kirimlar qabul qilinmaydi. Faqat import kirim ruxsat etiladi",
        }), headers: {'Content-Type': 'application/json'});
      }
      if (incomeSource != 'import') {
        return Response(400, body: jsonEncode({
          'code': 'INCOME_SOURCE_INVALID',
          'error': "Kirim manbasi noto'g'ri. Faqat 'import' bo'lishi kerak",
        }), headers: {'Content-Type': 'application/json'});
      }
      final rawDoc = body['doc_number']?.toString() ?? '';
      final declaration = parseDeclarationNumber(rawDoc);
      if (declaration == null) {
        final required = rawDoc.trim().isEmpty;
        return Response(400, body: jsonEncode({
          'code': required ? 'DECLARATION_NUMBER_REQUIRED' : 'DECLARATION_NUMBER_INVALID',
          'error': required
              ? "Deklaratsiya raqami majburiy. Namuna: 26003/22.06.2026/0051840"
              : "Deklaratsiya raqami formati noto'g'ri. Namuna: 26003/22.06.2026/0051840",
        }), headers: {'Content-Type': 'application/json'});
      }
      final docNumber = declaration.normalized;
      final permitNumberInput = _cleanText(body['permit_number']);
      if (permitNumberInput == null) {
        return Response(400, body: jsonEncode({
          'code': 'PERMIT_NUMBER_REQUIRED',
          'error': "Ruxsatnoma raqami majburiy",
        }), headers: {'Content-Type': 'application/json'});
      }
      final conn = await DatabaseConnection.getConnection();
      final outcome = await conn.runTx((tx) async {
        final postExists = await tx.execute(
          r'SELECT 1 FROM public.customs_posts WHERE code = $1',
          parameters: [declaration.postCode],
        );
        if (postExists.isEmpty) {
          return <String, dynamic>{
            'status': 400,
            'body': {
              'code': 'CUSTOMS_POST_UNKNOWN',
              'error': "Bojxona posti topilmadi: ${declaration.postCode}. Namuna: 26003/22.06.2026/0051840",
            },
          };
        }

        final link = await _validatePermitLinkTx(
          tx,
          rawMaterialId: body['raw_material_id'],
          nettoKg: body['netto_kg'],
          incomeDate: body['income_date'],
          incomeSource: incomeSource,
          excludeIncomeId: null,
          permitNumber: permitNumberInput,
        );
        if (link['status'] != 200) {
          return <String, dynamic>{
            'status': link['status'],
            'body': link['body'],
          };
        }
        final linkedPermitId = link['permit_id'] as int;
        final linkedPermitNumber = link['permit_number']?.toString();

        final result = await tx.execute(
          r'''INSERT INTO material_incomes
            (raw_material_id, netto_kg, brutto_kg, doc_number, permit_number, permit_id, income_date, source)
            VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
            RETURNING id, raw_material_id, netto_kg, brutto_kg, doc_number, permit_number, income_date''',
          parameters: [
            body['raw_material_id'], body['netto_kg'], body['brutto_kg'],
            docNumber, linkedPermitNumber, linkedPermitId, body['income_date'],
            incomeSource,
          ],
        );
        final row = result.first;
        return <String, dynamic>{
          'status': 200,
          'body': {
            'id': row[0], 'raw_material_id': row[1], 'netto_kg': row[2],
            'brutto_kg': row[3], 'doc_number': row[4],
            'permit_number': row[5], 'income_date': row[6]?.toString(),
          },
        };
      });
      return Response(outcome['status'] as int, body: jsonEncode(outcome['body']),
        headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });
  // PUT /api/material-incomes/:id
  router.put('/api/material-incomes/<id>', (Request request, String id) async {
    try {
      final body = jsonDecode(await request.readAsString());
      final nettoKg = double.tryParse(body['netto_kg']?.toString() ?? '');
      final rawDoc = body['doc_number']?.toString() ?? '';
      final conn = await DatabaseConnection.getConnection();
      final incomeId = int.parse(id);
      final sourceResult = await conn.execute(
        r'SELECT source FROM material_incomes WHERE id = $1',
        parameters: [incomeId],
      );
      if (sourceResult.isEmpty) {
        return Response(404, body: jsonEncode({'error': 'Kirim topilmadi'}),
          headers: {'Content-Type': 'application/json'});
      }
      final incomeSource = sourceResult.first[0]?.toString() ?? 'import';
      if (incomeSource == 'local') {
        return Response(409, body: jsonEncode({
          'code': 'INCOME_LOCAL_REMOVED',
          'error': "Mahalliy kirimlar olib tashlangan",
        }), headers: {'Content-Type': 'application/json'});
      }
      final declaration = parseDeclarationNumber(rawDoc);
      final String? docNumber;
      if (declaration == null) {
        final required = rawDoc.trim().isEmpty;
        return Response(400, body: jsonEncode({
          'code': required ? 'DECLARATION_NUMBER_REQUIRED' : 'DECLARATION_NUMBER_INVALID',
          'error': required
              ? "Deklaratsiya raqami majburiy. Namuna: 26003/22.06.2026/0051840"
              : "Deklaratsiya raqami formati noto'g'ri. Namuna: 26003/22.06.2026/0051840",
        }), headers: {'Content-Type': 'application/json'});
      }
      docNumber = declaration.normalized;
      if (nettoKg == null || !nettoKg.isFinite || nettoKg <= 0) {
        return Response(400, body: jsonEncode({'error': "netto_kg musbat son bo'lishi kerak"}),
          headers: {'Content-Type': 'application/json'});
      }
      final postExists = await conn.execute(
        r'SELECT 1 FROM public.customs_posts WHERE code = $1',
        parameters: [declaration.postCode],
      );
      if (postExists.isEmpty) {
        return Response(400, body: jsonEncode({
          'code': 'CUSTOMS_POST_UNKNOWN',
          'error': "Bojxona posti topilmadi: ${declaration.postCode}. Namuna: 26003/22.06.2026/0051840",
        }), headers: {'Content-Type': 'application/json'});
      }
      final outcome = await conn.runTx((tx) async {
        final current = await tx.execute(r'''
          SELECT i.id, i.raw_material_id, i.netto_kg::text, i.brutto_kg,
            i.doc_number, i.permit_number, i.income_date::text, i.permit_id,
            COALESCE((SELECT SUM(x.netto_kg) FROM material_incomes x
              WHERE x.raw_material_id = i.raw_material_id), 0)::text,
            COALESCE((SELECT SUM(e.quantity_kg) FROM material_expenses e
              WHERE e.raw_material_id = i.raw_material_id), 0)::text
          FROM material_incomes i
          WHERE i.id = $1
          FOR UPDATE
        ''', parameters: [int.parse(id)]);
        if (current.isEmpty) {
          return <String, dynamic>{
            'status': 404,
            'body': {'error': 'Kirim topilmadi'},
          };
        }

        final currentRow = current.first;
        final permitId = currentRow[7];
        final requestedPermitNumber = _cleanText(body['permit_number']);
        var permitNumberToWrite = requestedPermitNumber;
        int? linkedPermitId;
        var nettoChanged = false;
        var incomeDateChanged = false;
        if (permitId != null) {
          final requestedRawMaterialId =
              int.tryParse(body['raw_material_id']?.toString() ?? '');
          final currentRawMaterialId = int.tryParse(currentRow[1].toString());
          if (body.containsKey('raw_material_id') &&
              requestedRawMaterialId != currentRawMaterialId) {
            return <String, dynamic>{
              'status': 409,
              'body': {
                'code': 'PERMIT_ATTACHED_FIELD_LOCKED',
                'error': 'Ruxsatnoma biriktirilgan kirimda xom ashyo ID sini o\'zgartirib bo\'lmaydi',
              },
            };
          }
          if (requestedPermitNumber != null &&
              requestedPermitNumber != currentRow[5]?.toString()) {
            return <String, dynamic>{
              'status': 409,
              'body': {
                'code': 'PERMIT_ATTACHED_FIELD_LOCKED',
                'error': 'Ruxsatnoma biriktirilgan kirimda ruxsatnoma raqamini o\'zgartirib bo\'lmaydi',
              },
            };
          }
          permitNumberToWrite = currentRow[5]?.toString();

          final changedFields = await tx.execute(r'''
            SELECT $1::numeric IS DISTINCT FROM $2::numeric,
              $3::date IS DISTINCT FROM $4::date
          ''', parameters: [nettoKg, currentRow[2], body['income_date'], currentRow[6]]);
          nettoChanged = changedFields.first[0] == true;
          incomeDateChanged = changedFields.first[1] == true;

          if (nettoChanged || incomeDateChanged) {
            final permit = await tx.execute(r'''
              SELECT id, permit_date::text, valid_until::text
              FROM customs_permits
              WHERE id = $1
              FOR UPDATE
            ''', parameters: [permitId]);
            if (permit.isEmpty) {
              return <String, dynamic>{
                'status': 409,
                'body': {
                  'code': 'PERMIT_EXPIRED',
                  'error': 'Kirim sanasi ruxsatnoma amal qilish davridan tashqarida',
                },
              };
            }

            final dateCheck = await tx.execute(r'''
              SELECT
                $1::date IS NULL
                OR $3::date IS NULL
                OR ($2::date IS NOT NULL AND $1::date < $2::date)
                OR $1::date > $3::date
            ''', parameters: [body['income_date'], permit.first[1], permit.first[2]]);
            if (dateCheck.first[0] == true) {
              return <String, dynamic>{
                'status': 409,
                'body': {
                  'code': 'PERMIT_EXPIRED',
                  'error': 'Kirim sanasi ruxsatnoma amal qilish davridan tashqarida',
                },
              };
            }

            final materialLimit = await tx.execute(r'''
              SELECT COUNT(*), SUM(net_kg)::text
              FROM permit_materials
              WHERE permit_id = $1 AND raw_material_id = $2
            ''', parameters: [permitId, currentRow[1]]);
            final materialRow = materialLimit.first;
            if ((materialRow[0] as num).toInt() == 0 || materialRow[1] == null) {
              return <String, dynamic>{
                'status': 409,
                'body': {
                  'code': 'PERMIT_MATERIAL_NOT_FOUND',
                  'error': 'Ruxsatnomada shu xom ashyo qatori yoki limiti topilmadi',
                },
              };
            }

            final overLimit = await tx.execute(r'''
              SELECT COALESCE((
                SELECT SUM(other_income.netto_kg)
                FROM material_incomes other_income
                WHERE other_income.permit_id = $1
                  AND other_income.raw_material_id = $2
                  AND other_income.id <> $3
              ), 0)::numeric + $4::numeric > $5::numeric
            ''', parameters: [
              permitId,
              currentRow[1],
              int.parse(id),
              nettoKg,
              materialRow[1].toString(),
            ]);
            if (overLimit.first[0] == true) {
              return <String, dynamic>{
                'status': 409,
                'body': {
                  'code': 'PERMIT_LIMIT_EXCEEDED',
                  'error': 'Kirimlar yig\'indisi ruxsatnoma xom ashyo limitidan oshadi',
                },
              };
            }
          }
        }

        if (permitId == null) {
          if (requestedPermitNumber == null) {
            return <String, dynamic>{
              'status': 400,
              'body': {
                'code': 'PERMIT_NUMBER_REQUIRED',
                'error': "Ruxsatnoma raqami majburiy",
              },
            };
          }
          final link = await _validatePermitLinkTx(
            tx,
            rawMaterialId: currentRow[1],
            nettoKg: nettoKg,
            incomeDate: body['income_date'],
            incomeSource: incomeSource,
            excludeIncomeId: incomeId,
            permitNumber: requestedPermitNumber,
          );
          if (link['status'] != 200) {
            return <String, dynamic>{
              'status': link['status'],
              'body': link['body'],
            };
          }
          linkedPermitId = link['permit_id'] as int;
          permitNumberToWrite = link['permit_number']?.toString();
        }

        final oldNetto = double.tryParse(currentRow[2].toString()) ?? 0;
        final totalIncome = double.tryParse(currentRow[8].toString()) ?? 0;
        final totalExpense = double.tryParse(currentRow[9].toString()) ?? 0;
        if ((permitId == null || nettoChanged) &&
            totalIncome - oldNetto + nettoKg < totalExpense) {
          return <String, dynamic>{
            'status': 400,
            'body': {
              'error': "Kirim miqdori sarflangan miqdordan kam bo'lishi mumkin emas",
            },
          };
        }

        final updateResult = await tx.execute(
          r'''UPDATE material_incomes SET netto_kg=$1, brutto_kg=$2, doc_number=$3,
            permit_number=$4, permit_id=COALESCE($7, permit_id), income_date=$5
            WHERE id=$6
            RETURNING id, raw_material_id, netto_kg, brutto_kg, doc_number, permit_number, income_date''',
          parameters: [
            nettoKg, body['brutto_kg'], docNumber,
            permitNumberToWrite, body['income_date'], int.parse(id),
            linkedPermitId,
          ],
        );
        final row = updateResult.first;
        return <String, dynamic>{
          'status': 200,
          'body': {
            'id': row[0], 'raw_material_id': row[1], 'netto_kg': row[2],
            'brutto_kg': row[3], 'doc_number': row[4],
            'permit_number': row[5], 'income_date': row[6]?.toString(),
          },
        };
      });

      return Response(outcome['status'] as int, body: jsonEncode(outcome['body']),
        headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response(500, body: jsonEncode({'code': 'INTERNAL_ERROR'}),
        headers: {'Content-Type': 'application/json'});
    }
  });

  router.delete('/api/material-incomes/<id>', (Request request, String id) async {
    final incomeId = int.tryParse(id);
    if (incomeId == null) {
      return Response(400, body: jsonEncode({
        'code': 'INVALID_ID',
        'error': "Noto'g'ri ID",
      }), headers: {'Content-Type': 'application/json'});
    }
    final conn = await DatabaseConnection.getConnection();
    final exists = await conn.execute(
      'SELECT 1 FROM material_incomes WHERE id=\$1', parameters: [incomeId]);
    if (exists.isEmpty) {
      return Response(404, body: jsonEncode({
        'code': 'INCOME_NOT_FOUND',
        'error': "Kirim topilmadi",
      }), headers: {'Content-Type': 'application/json'});
    }
    try {
      await conn.execute('DELETE FROM material_incomes WHERE id=\$1', parameters: [incomeId]);
      return Response.ok(jsonEncode({'message': "O'chirildi"}), headers: {'Content-Type': 'application/json'});
    } on ServerException catch (e) {
      if (e.code == '23503') {
        return Response(409, body: jsonEncode({
          'code': 'INCOME_IN_USE',
          'error': "Kirim boshqa yozuvlardan foydalanilmoqda, o'chirib bo'lmaydi",
        }), headers: {'Content-Type': 'application/json'});
      }
      return Response.internalServerError(body: jsonEncode({
        'code': 'INTERNAL_ERROR',
        'error': 'Server xatosi',
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({
        'code': 'INTERNAL_ERROR',
        'error': 'Server xatosi',
      }), headers: {'Content-Type': 'application/json'});
    }
  });

  // ─── PRODUCT MATERIALS ───────────────────────────────────────────────────────

  router.get('/api/product-materials/<barcode>', (Request request, String barcode) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      final result = await conn.execute(
        '''SELECT pm.*, r.name as material_name, r.code as material_code, r.unit
          FROM product_materials pm
          JOIN raw_materials r ON r.id = pm.raw_material_id
          WHERE pm.product_barcode = \$1''',
        parameters: [barcode],
      );
      final list = result.map((row) => {
        'id': row[0], 'product_barcode': row[1], 'raw_material_id': row[2],
        'grams_per_unit': row[3], 'material_name': row[4],
        'material_code': row[5], 'unit': row[6],
      }).toList();
      return Response.ok(jsonEncode(list), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  router.post('/api/product-materials', (Request request) async {
    try {
      final body = jsonDecode(await request.readAsString());
      final conn = await DatabaseConnection.getConnection();
      final result = await conn.execute(
        '''INSERT INTO product_materials (product_barcode, raw_material_id, grams_per_unit, is_active, active_from)
          VALUES (\$1, \$2, \$3, \$4, \$5)
          ON CONFLICT (product_barcode, raw_material_id)
          DO UPDATE SET grams_per_unit = EXCLUDED.grams_per_unit,
            is_active = EXCLUDED.is_active,
            active_from = EXCLUDED.active_from
          RETURNING *''',
        parameters: [
          body['product_barcode'], body['raw_material_id'], body['grams_per_unit'],
          body['is_active'] ?? true, body['active_from'],
        ],
      );
      final row = result.first;
      return Response.ok(jsonEncode({
        'id': row[0], 'product_barcode': row[1],
        'raw_material_id': row[2], 'grams_per_unit': row[3],
        'is_active': row[4], 'active_from': row[5]?.toString(),
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // PUT /api/product-materials/:id
  router.put('/api/product-materials/<id>', (Request request, String id) async {
    try {
      final body = jsonDecode(await request.readAsString());
      final grams = double.tryParse(body['grams_per_unit']?.toString() ?? '');
      if (grams == null || !grams.isFinite || grams <= 0) {
        return Response(400, body: jsonEncode({'error': "grams_per_unit musbat son bo'lishi kerak"}),
          headers: {'Content-Type': 'application/json'});
      }
      final conn = await DatabaseConnection.getConnection();
      final updateResult = await conn.execute(
        '''UPDATE product_materials SET grams_per_unit=\$1 WHERE id=\$2
          RETURNING id, product_barcode, raw_material_id, grams_per_unit, is_active, active_from''',
        parameters: [grams, int.parse(id)],
      );
      if (updateResult.isEmpty) {
        return Response(404, body: jsonEncode({'error': 'Biriktirish topilmadi'}),
          headers: {'Content-Type': 'application/json'});
      }
      final row = updateResult.first;
      return Response.ok(jsonEncode({
        'id': row[0], 'product_barcode': row[1], 'raw_material_id': row[2],
        'grams_per_unit': row[3], 'is_active': row[4],
        'active_from': row[5]?.toString(),
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  router.delete('/api/product-materials/<id>', (Request request, String id) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      await conn.execute('DELETE FROM product_materials WHERE id=\$1', parameters: [int.parse(id)]);
      return Response.ok(jsonEncode({'message': "O'chirildi"}), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });


  // GET /api/product-materials-by-material/:material_id
  router.get('/api/product-materials-by-material/<id>', (Request request, String id) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      final result = await conn.execute('''
        SELECT pm.*, p.name as product_name, p.category
        FROM product_materials pm
        LEFT JOIN products p ON p.barcode = pm.product_barcode
        WHERE pm.raw_material_id = \$1
        ORDER BY pm.product_barcode
      ''', parameters: [int.parse(id)]);
      final list = result.map((row) => {
        'id': row[0], 'product_barcode': row[1], 'raw_material_id': row[2],
        'grams_per_unit': row[3], 'is_active': row[4],
        'active_from': row[5]?.toString(),
        'product_name': row[6], 'category': row[7],
      }).toList();
      return Response.ok(jsonEncode(list), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // ─── MATERIAL EXPENSES (avtomatik) ───────────────────────────────────────────

  router.get('/api/material-expenses', (Request request) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      final params = request.url.queryParameters;
      String sql = '''
        SELECT e.*, r.name as material_name, r.code as material_code,
          o.order_number, o.certification_number,
          p.firma_nomi, p.davlati
        FROM material_expenses e
        JOIN raw_materials r ON r.id = e.raw_material_id
        LEFT JOIN orders o ON o.id = e.order_id
        LEFT JOIN partners p ON p.id = o.partner_id
        WHERE 1=1
      ''';
      final List<Object?> args = [];
      if (params['material_id'] != null) {
        sql += ' AND e.raw_material_id = \$1';
        args.add(int.parse(params['material_id']!));
      }
      sql += ' ORDER BY e.created_at DESC';
      final result = await conn.execute(sql, parameters: args);
      final list = result.map((row) => {
        'id': row[0], 'raw_material_id': row[1], 'order_id': row[2],
        'product_barcode': row[3], 'quantity_kg': row[4],
        'created_at': row[5]?.toString(),
        'expense_date': row[6]?.toString(),
        'material_name': row[7], 'material_code': row[8], 'order_number': row[9],
        'certification_number': row[10], 'firma_nomi': row[11], 'davlati': row[12],
      }).toList();
      return Response.ok(jsonEncode(list), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // POST /api/orders/:id/calculate-expenses — buyurtma saqlanganda chaqiriladi
  router.post('/api/orders/<id>/calculate-expenses', (Request request, String id) async {
    if (Platform.environment['ALLOCATOR_ENABLED'] == 'true') {
      return _calculateExpensesWithAllocator(request, id);
    }
    try {
      final conn = await DatabaseConnection.getConnection();
      final orderId = int.parse(id);

      // Avval eski rasxodlarni o'chiramiz
      await conn.execute('DELETE FROM material_expenses WHERE order_id=\$1', parameters: [orderId]);

      // expense_date: body dan olish, yo'q bo'lsa NOW()
      String? expenseDateStr;
      try {
        final reqBody = await request.readAsString();
        if (reqBody.isNotEmpty) {
          final bodyData = jsonDecode(reqBody);
          expenseDateStr = bodyData['expense_date'];
        }
      } catch (_) {}

      // Buyurtma sanasini olamiz (expense_date berilmasa)
      if (expenseDateStr == null) {
        final orderRes = await conn.execute(
          'SELECT created_at FROM orders WHERE id=\$1', parameters: [orderId]);
        if (orderRes.isNotEmpty) {
          expenseDateStr = orderRes.first[0]?.toString();
        }
      }

      // Buyurtma itemlarini olamiz
      final items = await conn.execute(
        'SELECT barcode, quantity FROM order_items WHERE order_id=\$1 AND found=true AND quantity > 0',
        parameters: [orderId],
      );

      // Buyurtma sanasi (filter uchun)
      final orderDate = expenseDateStr != null
          ? DateTime.tryParse(expenseDateStr)?.toIso8601String().substring(0, 10)
          : null;

      int totalExpenses = 0;
      for (final item in items) {
        final barcode = item[0] as String;
        final qty = (item[1] as num).toInt();

        // Faol va sana shartiga mos siryo bog'liqliklarini olamiz
        String matSql = '''SELECT raw_material_id, grams_per_unit
          FROM product_materials
          WHERE product_barcode=\$1 AND is_active=true''';
        final List<Object?> matArgs = [barcode];

        if (orderDate != null) {
          matSql += ' AND (active_from IS NULL OR active_from <= \$2)';
          matArgs.add(orderDate);
        }

        final materials = await conn.execute(matSql, parameters: matArgs);

        for (final mat in materials) {
          final materialId = mat[0] as int;
          final gramsPerUnit = double.tryParse(mat[1].toString()) ?? 0;
          final quantityKg = (qty * gramsPerUnit) / 1000.0;

          if (quantityKg > 0) {
            if (expenseDateStr != null) {
              await conn.execute(
                '''INSERT INTO material_expenses (raw_material_id, order_id, product_barcode, quantity_kg, expense_date)
                  VALUES (\$1, \$2, \$3, \$4, \$5)''',
                parameters: [materialId, orderId, barcode, quantityKg, expenseDateStr],
              );
            } else {
              await conn.execute(
                '''INSERT INTO material_expenses (raw_material_id, order_id, product_barcode, quantity_kg)
                  VALUES (\$1, \$2, \$3, \$4)''',
                parameters: [materialId, orderId, barcode, quantityKg],
              );
            }
            totalExpenses++;
          }
        }
      }

      return Response.ok(
        jsonEncode({'message': 'Rasxod hisoblandi', 'expense_records': totalExpenses}),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });


  // GET /api/orders/:id/expense-report — dalolatnoma
  router.get('/api/orders/<id>/expense-report', (Request request, String id) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      final orderId = int.parse(id);

      // Buyurtma ma'lumotlari
      final orderRes = await conn.execute(
        '''SELECT o.id, o.order_number, o.partner_id, o.certification_number, o.order_date, o.created_at,
          p.firma_nomi, p.firma_turi, p.shartnoma_raqami, p.davlati
          FROM orders o LEFT JOIN partners p ON p.id = o.partner_id
          WHERE o.id=\$1''', parameters: [orderId]);
      if (orderRes.isEmpty) {
        return Response(404, body: jsonEncode({'error': 'Topilmadi'}),
          headers: {'Content-Type': 'application/json'});
      }
      final order = orderRes.first;

      // Siryo bo'yicha guruhlab rasxodlarni olamiz
      final expRes = await conn.execute('''
        SELECT
          r.id as material_id,
          r.name as material_name,
          r.code as material_code,
          r.unit,
          e.product_barcode,
          p.name as product_name,
          e.quantity_kg,
          oi.quantity as product_qty,
          pm.grams_per_unit,
          e.expense_date
        FROM material_expenses e
        JOIN raw_materials r ON r.id = e.raw_material_id
        LEFT JOIN products p ON p.barcode = e.product_barcode
        LEFT JOIN order_items oi ON oi.order_id = e.order_id AND oi.barcode = e.product_barcode
        LEFT JOIN product_materials pm ON pm.product_barcode = e.product_barcode AND pm.raw_material_id = e.raw_material_id
        WHERE e.order_id = \$1
        ORDER BY r.name, e.product_barcode
      ''', parameters: [orderId]);

      // Siryolar bo'yicha guruhlash
      final Map<int, Map<String, dynamic>> materialsMap = {};
      for (final row in expRes) {
        final matId = row[0] as int;
        if (!materialsMap.containsKey(matId)) {
          materialsMap[matId] = {
            'material_id': matId,
            'material_name': row[1],
            'material_code': row[2],
            'unit': row[3],
            'total_kg': 0.0,
            'items': [],
          };
        }
        final kg = double.tryParse(row[6].toString()) ?? 0;
        materialsMap[matId]!['total_kg'] = (materialsMap[matId]!['total_kg'] as double) + kg;
        (materialsMap[matId]!['items'] as List).add({
          'product_barcode': row[4],
          'product_name': row[5],
          'quantity_kg': row[6],
          'product_qty': row[7],
          'grams_per_unit': row[8],
          'expense_date': row[9]?.toString(),
        });
      }

      return Response.ok(jsonEncode({
        'order': {
          'id': order[0], 'order_number': order[1], 'partner_id': order[2],
          'certification_number': order[3], 'order_date': order[4]?.toString(),
          'created_at': order[5]?.toString(),
          'firma_nomi': order[6], 'firma_turi': order[7],
          'shartnoma_raqami': order[8], 'davlati': order[9],
        },
        'materials': materialsMap.values.toList(),
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // GET /api/orders/:id/invoice-data — Schyot-faktura uchun ma'lumot
  router.get('/api/orders/<id>/invoice-data', (Request request, String id) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      final orderId = int.parse(id);

      final orderRes = await conn.execute('''
        SELECT o.id, o.order_number, o.certification_number, o.order_date,
          p.firma_nomi, p.davlati, p.shartnoma_raqami, p.shartnoma_sanasi,
          p.yuridik_manzil, p.inn_kpp, p.bank_nomi, p.bank_manzili, p.hisob_raqami,
          p.swift_bik, p.direktor_ismi
        FROM orders o
        LEFT JOIN partners p ON p.id = o.partner_id
        WHERE o.id = \$1
      ''', parameters: [orderId]);
      if (orderRes.isEmpty) {
        return Response.notFound(jsonEncode({'error': 'Buyurtma topilmadi'}),
          headers: {'Content-Type': 'application/json'});
      }
      final orderRow = orderRes.first;

      final companyRes = await conn.execute('''
        SELECT nomi, yuridik_manzil, okpo, okonx, inn, bank_nomi, bank_manzili,
          hisob_raqami, swift_bik, korrespondent_bank, korrespondent_swift,
          korrespondent_ass, direktor_ismi
        FROM own_company LIMIT 1
      ''');
      Map<String, dynamic>? seller;
      if (companyRes.isNotEmpty) {
        final c = companyRes.first;
        seller = {
          'nomi': c[0], 'yuridik_manzil': c[1], 'okpo': c[2], 'okonx': c[3], 'inn': c[4],
          'bank_nomi': c[5], 'bank_manzili': c[6], 'hisob_raqami': c[7], 'swift_bik': c[8],
          'korrespondent_bank': c[9], 'korrespondent_swift': c[10], 'korrespondent_ass': c[11],
          'direktor_ismi': c[12],
        };
      }

      final itemsRes = await conn.execute('''
        SELECT oi.barcode, p.name, p.composition_text, oi.quantity, p.pcs_in_box,
          p.price_usd, p.tnved, p.box_netto_kg, p.box_brutto_kg
        FROM order_items oi
        JOIN products p ON p.barcode = oi.barcode
        WHERE oi.order_id = \$1 AND oi.found = true AND oi.quantity > 0
        ORDER BY p.category, p.name
      ''', parameters: [orderId]);

      final items = itemsRes.map((row) {
        final qty = (row[3] as num).toInt();
        final pcsInBox = row[4] != null ? (row[4] as num).toInt() : null;
        final priceUsd = row[5] != null ? double.tryParse(row[5].toString()) ?? 0 : 0.0;
        final boxes = (pcsInBox != null && pcsInBox > 0) ? (qty / pcsInBox).ceil() : null;
        return {
          'barcode': row[0],
          'name': row[1],
          'composition_text': row[2],
          'quantity': qty,
          'pcs_in_box': pcsInBox,
          'boxes': boxes,
          'price_usd': priceUsd,
          'tnved': row[6],
          'box_netto_kg': row[7]?.toString(),
          'box_brutto_kg': row[8]?.toString(),
        };
      }).toList();

      return Response.ok(jsonEncode({
        'order': {
          'id': orderRow[0], 'order_number': orderRow[1], 'certification_number': orderRow[2],
          'order_date': orderRow[3]?.toString(), 'firma_nomi': orderRow[4], 'davlati': orderRow[5],
          'shartnoma_raqami': orderRow[6], 'shartnoma_sanasi': orderRow[7]?.toString(),
          'yuridik_manzil': orderRow[8], 'inn_kpp': orderRow[9], 'bank_nomi': orderRow[10],
          'bank_manzili': orderRow[11], 'hisob_raqami': orderRow[12], 'swift_bik': orderRow[13],
          'direktor_ismi': orderRow[14],
        },
        'seller': seller,
        'items': items,
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // GET /api/orders/:id/tir-data — TIR hujjati uchun ma'lumot
  router.get('/api/orders/<id>/tir-data', (Request request, String id) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      final orderId = int.parse(id);

      final orderRes = await conn.execute('''
        SELECT o.id, o.order_number, o.certification_number, o.order_date,
          p.firma_nomi, p.davlati
        FROM orders o
        LEFT JOIN partners p ON p.id = o.partner_id
        WHERE o.id = \$1
      ''', parameters: [orderId]);
      if (orderRes.isEmpty) {
        return Response.notFound(jsonEncode({'error': 'Buyurtma topilmadi'}),
          headers: {'Content-Type': 'application/json'});
      }
      final orderRow = orderRes.first;

      final itemsRes = await conn.execute('''
        SELECT oi.barcode, oi.quantity, p.pcs_in_box, p.box_brutto_kg, p.tnved,
          c1.name AS main_category_name
        FROM order_items oi
        JOIN products p ON p.barcode = oi.barcode
        LEFT JOIN product_categories c2 ON c2.id = p.category_id
        LEFT JOIN product_categories c1 ON c1.id = c2.parent_id
        WHERE oi.order_id = \$1 AND oi.found = true AND oi.quantity > 0
      ''', parameters: [orderId]);

      int totalBoxes = 0;
      double totalWeightBrutto = 0;
      // tnved -> {boxes, weight, labels}
      final Map<String, Map<String, dynamic>> groups = {};

      for (final row in itemsRes) {
        final qty = (row[1] as num).toInt();
        final pcsInBox = row[2] != null ? (row[2] as num).toInt() : null;
        final boxBrutto = row[3] != null ? double.tryParse(row[3].toString()) : null;
        final tnved = row[4]?.toString() ?? "noma'lum";
        final categoryLabel = row[5]?.toString() ?? "Boshqa";

        if (pcsInBox == null || pcsInBox <= 0) continue;
        final boxes = (qty / pcsInBox).ceil();
        final weight = boxBrutto != null ? boxes * boxBrutto : 0.0;

        totalBoxes += boxes;
        totalWeightBrutto += weight;

        groups.putIfAbsent(tnved, () => {'tnved': tnved, 'boxes': 0, 'weight': 0.0, 'labels': <String>{}});
        groups[tnved]!['boxes'] = (groups[tnved]!['boxes'] as int) + boxes;
        groups[tnved]!['weight'] = (groups[tnved]!['weight'] as double) + weight;
        (groups[tnved]!['labels'] as Set<String>).add(categoryLabel);
      }

      final groupList = groups.values.map((g) => {
        'tnved': g['tnved'],
        'category_label': (g['labels'] as Set<String>).join(', '),
        'boxes': g['boxes'],
        'weight_brutto': double.parse((g['weight'] as double).toStringAsFixed(2)),
      }).toList();

      return Response.ok(jsonEncode({
        'order': {
          'id': orderRow[0], 'order_number': orderRow[1], 'certification_number': orderRow[2],
          'order_date': orderRow[3]?.toString(), 'firma_nomi': orderRow[4], 'davlati': orderRow[5],
        },
        'total_boxes': totalBoxes,
        'total_weight_brutto': double.parse(totalWeightBrutto.toStringAsFixed(2)),
        'groups': groupList,
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // GET /api/orders/:id/dalolatnoma-data — kategoriya bo'yicha guruhlangan xomashyo hisoboti
  router.get('/api/orders/<id>/dalolatnoma-data', (Request request, String id) async {
    try {
      final conn = await DatabaseConnection.getConnection();
      final orderId = int.parse(id);

      final orderRes = await conn.execute(
        '''SELECT o.id, o.order_number, o.partner_id, o.certification_number, o.order_date,
          p.firma_nomi, p.firma_turi, p.shartnoma_raqami, p.davlati, p.shartnoma_sanasi
          FROM orders o LEFT JOIN partners p ON p.id = o.partner_id
          WHERE o.id=\$1''', parameters: [orderId]);
      if (orderRes.isEmpty) {
        return Response(404, body: jsonEncode({'error': 'Topilmadi'}),
          headers: {'Content-Type': 'application/json'});
      }
      final o = orderRes.first;

      final pcsRes = await conn.execute('''
        SELECT COALESCE(p.category, 'Boshqa'), SUM(oi.quantity)
        FROM order_items oi
        LEFT JOIN products p ON p.barcode = oi.barcode
        WHERE oi.order_id = \$1 AND oi.found = true
        GROUP BY COALESCE(p.category, 'Boshqa')
      ''', parameters: [orderId]);
      final Map<String, int> categoryPcs = {
        for (final row in pcsRes) row[0].toString(): (row[1] as num).toInt()
      };

      final matRes = await conn.execute('''
        SELECT COALESCE(p.category, 'Boshqa') as category, r.id, r.name, r.unit, SUM(e.quantity_kg)
        FROM material_expenses e
        LEFT JOIN products p ON p.barcode = e.product_barcode
        JOIN raw_materials r ON r.id = e.raw_material_id
        WHERE e.order_id = \$1
        GROUP BY COALESCE(p.category, 'Boshqa'), r.id, r.name, r.unit
        ORDER BY category, r.name
      ''', parameters: [orderId]);

      final Map<String, List<Map<String, dynamic>>> categoryMaterials = {};
      for (final row in matRes) {
        final cat = row[0].toString();
        categoryMaterials.putIfAbsent(cat, () => []);
        categoryMaterials[cat]!.add({
          'material_id': row[1],
          'material_name': row[2],
          'unit': row[3],
          'total_kg': double.tryParse(row[4].toString()) ?? 0,
        });
      }

      final categories = categoryMaterials.keys.map((cat) => {
        'category': cat,
        'total_pcs': categoryPcs[cat] ?? 0,
        'materials': categoryMaterials[cat],
      }).toList();

      return Response.ok(jsonEncode({
        'order': {
          'id': o[0], 'order_number': o[1], 'partner_id': o[2],
          'certification_number': o[3], 'order_date': o[4]?.toString(),
          'firma_nomi': o[5], 'firma_turi': o[6],
          'shartnoma_raqami': o[7], 'davlati': o[8], 'shartnoma_sanasi': o[9]?.toString(),
        },
        'categories': categories,
      }), headers: {'Content-Type': 'application/json'});
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': e.toString()}));
    }
  });

  // ─── FACTORY HUB MODULE (mounted under /fh) ──────────────────────────────────
  router.mount('/fh/', fhHandler);
  router.mount('/api/permits', permitsRouter.call);
  router.mount('/api/customs-posts', customsPostsRouter.call);

  // ─── CORS HANDLER ────────────────────────────────────────────────────────────
  final handler = (Request request) async {
    if (request.method == 'OPTIONS') {
      return Response.ok('', headers: {
        'Access-Control-Allow-Origin': '*',
        'Access-Control-Allow-Methods': 'GET, POST, PUT, DELETE, OPTIONS',
        'Access-Control-Allow-Headers': 'Content-Type, Authorization, X-Backfill-Token',
      });
    }
    final response = await router(request);
    return response.change(headers: {'Access-Control-Allow-Origin': '*'});
  };

  final port = int.parse(Platform.environment['PORT'] ?? '8080');
  await shelf_io.serve(handler, '0.0.0.0', port);
  print('✅ Server running on http://0.0.0.0:\$port');
}
