import 'dart:convert';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:postgres/postgres.dart';
import 'package:exim_raw_backend/database/connection.dart';

Response _json(Object? body, {int status = 200}) => Response(
      status,
      body: jsonEncode(body),
      headers: {'Content-Type': 'application/json'},
    );

Future<Map<String, dynamic>> _body(Request request) async =>
    jsonDecode(await request.readAsString()) as Map<String, dynamic>;

String? _optionalDate(dynamic value) {
  if (value == null) return null;
  final text = value.toString().trim();
  return text.isEmpty ? null : text;
}

Map<String, dynamic>? _validateBody(Map<String, dynamic> body) {
  final permitNumber = (body['permit_number'] as String?)?.trim();
  if (permitNumber == null || permitNumber.isEmpty) {
    return {'code': 'PERMIT_NUMBER_REQUIRED', 'error': 'permit_number majburiy'};
  }

  final permitDate = _optionalDate(body['permit_date']);
  final validUntil = _optionalDate(body['valid_until']);
  if (permitDate != null && validUntil != null) {
    final d1 = DateTime.tryParse(permitDate);
    final d2 = DateTime.tryParse(validUntil);
    if (d1 != null && d2 != null && d2.isBefore(d1)) {
      return {
        'code': 'PERMIT_DATE_INVALID',
        'error': "valid_until permit_date dan kichik bo'lishi mumkin emas",
      };
    }
  }

  final materialsRaw = body['materials'];
  final materials = materialsRaw is List<dynamic> ? materialsRaw : <dynamic>[];
  final seenLineNos = <int>{};
  for (var i = 0; i < materials.length; i++) {
    final item = materials[i];
    if (item is! Map) {
      return {'code': 'VALIDATION_ERROR', 'error': "Material qatori noto'g'ri"};
    }
    final name = (item['name'] as String?)?.trim();
    if (name == null || name.isEmpty) {
      return {'code': 'MATERIAL_NAME_REQUIRED', 'error': 'material.name majburiy'};
    }
    final section = item['section'] as String?;
    if (section != null && section != 'import' && section != 'local') {
      return {'code': 'MATERIAL_SECTION_INVALID', 'error': "section 'import' yoki 'local' bo'lishi kerak"};
    }
    final netKg = item['net_kg'];
    if (netKg != null) {
      final parsed = num.tryParse(netKg.toString());
      if (parsed == null || parsed < 0) {
        return {'code': 'MATERIAL_NET_KG_INVALID', 'error': "net_kg >= 0 bo'lishi kerak"};
      }
    }
    if (item.containsKey('line_no') && item['line_no'] != null) {
      final lineNo = (item['line_no'] as num?)?.toInt();
      if (lineNo == null || lineNo <= 0 || !seenLineNos.add(lineNo)) {
        return {'code': 'MATERIAL_LINE_INVALID', 'error': "line_no musbat va takrorsiz bo'lishi kerak"};
      }
    }
  }

  final productsRaw = body['products'];
  final products = productsRaw is List<dynamic> ? productsRaw : <dynamic>[];
  final seenBarcodes = <String>{};
  for (final item in products) {
    if (item is! Map) {
      return {'code': 'VALIDATION_ERROR', 'error': "Mahsulot qatori noto'g'ri"};
    }
    final barcode = (item['product_barcode'] as String?)?.trim();
    if (barcode == null || barcode.isEmpty) {
      return {'code': 'PRODUCT_BARCODE_REQUIRED', 'error': 'product_barcode majburiy'};
    }
    if (!seenBarcodes.add(barcode)) {
      return {'code': 'PRODUCT_BARCODE_DUPLICATE', 'error': 'product_barcode takrorlanmasligi kerak'};
    }
    if (item.containsKey('line_id') && item['line_id'] != null) {
      final lineId = item['line_id'];
      if (lineId is! num || !lineId.isFinite || lineId <= 0 || lineId != lineId.toInt()) {
        return {'code': 'INVALID_PRODUCT_LINE_ID', 'error': "line_id musbat butun son bo'lishi kerak"};
      }
    }
  }

  return null;
}

int _asInt(dynamic value) => (value as num).toInt();

int? _productLineId(Map<String, dynamic> product) =>
    product['line_id'] == null ? null : (product['line_id'] as num).toInt();

class _InvalidPermitProductLine implements Exception {}

final permitsRouter = Router()
  ..get('/', (Request request) async {
    try {
      final db = await DatabaseConnection.getConnection();
      final result = await db.execute(r'''
        SELECT p.id, p.permit_number, p.permit_date, p.valid_until,
               (SELECT COUNT(*) FROM permit_materials pm WHERE pm.permit_id = p.id) AS materials_count,
               (SELECT COUNT(*) FROM permit_products pp WHERE pp.permit_id = p.id) AS products_count,
               (SELECT COUNT(*) FROM material_incomes i WHERE i.permit_id = p.id) AS linked_incomes_count
        FROM customs_permits p
        ORDER BY p.id DESC
      ''');
      return _json({'permits': result.map((row) => {
        'id': _asInt(row[0]),
        'permit_number': row[1],
        'permit_date': row[2]?.toString(),
        'valid_until': row[3]?.toString(),
        'materials_count': _asInt(row[4]),
        'products_count': _asInt(row[5]),
        'linked_incomes_count': _asInt(row[6]),
      }).toList()});
    } catch (e) {
      print('permits GET xato: $e');
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    }
  })
  ..get('/<id>', (Request request, String id) async {
    final permitId = int.tryParse(id);
    if (permitId == null) return _json({'code': 'INVALID_ID', 'error': "Noto'g'ri ID"}, status: 400);
    try {
      final db = await DatabaseConnection.getConnection();
      final permit = await db.execute(r'''
        SELECT id, permit_number, permit_date, valid_until, contract_ids, notes, created_at
        FROM customs_permits WHERE id = $1
      ''', parameters: [permitId]);
      if (permit.isEmpty) return _json({'code': 'PERMIT_NOT_FOUND', 'error': 'Ruxsatnoma topilmadi'}, status: 404);

      final materials = await db.execute(r'''
        SELECT id, permit_id, line_no, name, tnved, net_kg, value_usd, section, raw_material_id
        FROM permit_materials WHERE permit_id = $1 ORDER BY line_no NULLS LAST, id
      ''', parameters: [permitId]);
      final products = await db.execute(r'''
        SELECT id, permit_id, product_barcode, line_id
        FROM permit_products WHERE permit_id = $1 ORDER BY id
      ''', parameters: [permitId]);
      final productLines = await db.execute(r'''
        SELECT id, line_name, tnved, qty_pcs, net_kg, value_usd
        FROM permit_product_lines WHERE permit_id = $1 ORDER BY id
      ''', parameters: [permitId]);
      final p = permit.first;
      return _json({
        'id': _asInt(p[0]),
        'permit_number': p[1],
        'permit_date': p[2]?.toString(),
        'valid_until': p[3]?.toString(),
        'contract_ids': p[4] ?? <dynamic>[],
        'notes': p[5],
        'created_at': p[6]?.toString(),
        'materials': materials.map((r) => {
          'id': _asInt(r[0]), 'permit_id': _asInt(r[1]), 'line_no': r[2] == null ? null : _asInt(r[2]),
          'name': r[3], 'tnved': r[4], 'net_kg': r[5]?.toString(),
          'value_usd': r[6]?.toString(), 'section': r[7],
          'raw_material_id': r[8] == null ? null : _asInt(r[8]),
        }).toList(),
        'products': products.map((r) => {
          'id': _asInt(r[0]), 'permit_id': _asInt(r[1]), 'product_barcode': r[2],
          'line_id': r[3] == null ? null : _asInt(r[3]),
        }).toList(),
        'product_lines': productLines.map((r) => {
          'id': _asInt(r[0]), 'line_name': r[1], 'tnved': r[2],
          'qty_pcs': r[3] == null ? null : _asInt(r[3]),
          'net_kg': r[4]?.toString(), 'value_usd': r[5]?.toString(),
        }).toList(),
      });
    } catch (e) {
      print('permit GET xato: $e');
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    }
  })
  ..post('/', (Request request) async {
    try {
      final body = await _body(request);
      final validation = _validateBody(body);
      if (validation != null) return _json(validation, status: 400);

      final permitNumber = (body['permit_number'] as String).trim();
      final permitDate = _optionalDate(body['permit_date']);
      final validUntil = _optionalDate(body['valid_until']);
      final contractIdsRaw = body['contract_ids'];
      final contractIds = contractIdsRaw is List ? contractIdsRaw.map((e) => e.toString()).toList() : <String>[];
      final notes = body['notes'] as String?;
      final materials = body['materials'] as List<dynamic>? ?? <dynamic>[];
      final products = body['products'] as List<dynamic>? ?? <dynamic>[];

      final db = await DatabaseConnection.getConnection();
      final inserted = await db.runTx((tx) async {
        final existing = await tx.execute(
          r'Select id FROM customs_permits WHERE permit_number = $1',
          parameters: [permitNumber],
        );
        if (existing.isNotEmpty) return null;

        final result = await tx.execute(r'''
          INSERT INTO customs_permits
            (permit_number, permit_date, valid_until, contract_ids, notes)
          VALUES ($1, $2::date, $3::date, $4::text[], $5)
          RETURNING id
        ''', parameters: [permitNumber, permitDate, validUntil, contractIds, notes]);
        final permitId = _asInt(result.first[0]);

        for (var i = 0; i < materials.length; i++) {
          final item = materials[i] as Map<String, dynamic>;
          final lineNoValue = item['line_no'];
          final lineNo = lineNoValue == null ? i + 1 : (lineNoValue as num).toInt();
          await tx.execute(r'''
            INSERT INTO permit_materials
              (permit_id, line_no, name, tnved, net_kg, value_usd, section, raw_material_id)
            VALUES ($1, $2, $3, $4, $5::numeric, $6::numeric, $7, $8)
          ''', parameters: [permitId, lineNo, (item['name'] as String).trim(), item['tnved'] as String?,
            item['net_kg']?.toString(), item['value_usd']?.toString(), item['section'] as String?, item['raw_material_id'] as int?]);
        }

        for (final item in products) {
          final product = item as Map<String, dynamic>;
          final lineId = _productLineId(product);
          if (lineId != null) {
            final line = await tx.execute(
              r'SELECT 1 FROM permit_product_lines WHERE permit_id = $1 AND id = $2',
              parameters: [permitId, lineId],
            );
            if (line.isEmpty) throw _InvalidPermitProductLine();
          }
          await tx.execute(r'''
            INSERT INTO permit_products (permit_id, product_barcode, line_id)
            VALUES ($1, $2, $3)
          ''', parameters: [permitId, (product['product_barcode'] as String).trim(), lineId]);
        }
        return permitId;
      });

      if (inserted == null) {
        return _json({'code': 'PERMIT_NUMBER_EXISTS', 'error': 'permit_number allaqachon mavjud'}, status: 409);
      }
      return _json({'id': inserted, 'message': 'Ruxsatnoma yaratildi'}, status: 201);
    } on _InvalidPermitProductLine {
      return _json({'code': 'INVALID_PRODUCT_LINE_ID', 'error': 'line_id bu ruxsatnomaga tegishli emas'}, status: 400);
    } on PgException catch (e) {
      if (e is ServerException && e.code == '23505') {
        return _json({'code': 'PERMIT_NUMBER_EXISTS', 'error': 'permit_number allaqachon mavjud'}, status: 409);
      }
      print('permit POST PG xato: $e');
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    } catch (e) {
      print('permit POST xato: $e');
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    }
  })
  ..put('/<id>', (Request request, String id) async {
    final permitId = int.tryParse(id);
    if (permitId == null) return _json({'code': 'INVALID_ID', 'error': "Noto'g'ri ID"}, status: 400);
    try {
      final body = await _body(request);
      final validation = _validateBody(body);
      if (validation != null) return _json(validation, status: 400);

      final permitNumber = (body['permit_number'] as String).trim();
      final permitDate = _optionalDate(body['permit_date']);
      final validUntil = _optionalDate(body['valid_until']);
      final contractIdsRaw = body['contract_ids'];
      final contractIds = contractIdsRaw is List ? contractIdsRaw.map((e) => e.toString()).toList() : <String>[];
      final notes = body['notes'] as String?;
      final materials = body['materials'] as List<dynamic>? ?? <dynamic>[];
      final products = body['products'] as List<dynamic>? ?? <dynamic>[];

      final db = await DatabaseConnection.getConnection();
      final updated = await db.runTx((tx) async {
        final existing = await tx.execute(r'Select id FROM customs_permits WHERE id = $1', parameters: [permitId]);
        if (existing.isEmpty) return false;

        // Read barcode -> line_id before deleting product rows.
        final currentProducts = await tx.execute(
          r'SELECT product_barcode, line_id FROM permit_products WHERE permit_id = $1',
          parameters: [permitId],
        );
        final previousLineIds = <String, int?>{};
        for (final row in currentProducts) {
          previousLineIds[row[0] as String] = row[1] == null ? null : _asInt(row[1]);
        }

        // Validate explicitly supplied links before any writes in this transaction.
        for (final rawProduct in products) {
          final product = rawProduct as Map<String, dynamic>;
          if (product.containsKey('line_id')) {
            final lineId = _productLineId(product);
            if (lineId != null) {
              final line = await tx.execute(
                r'SELECT 1 FROM permit_product_lines WHERE permit_id = $1 AND id = $2',
                parameters: [permitId, lineId],
              );
              if (line.isEmpty) throw _InvalidPermitProductLine();
            }
          }
        }

        await tx.execute(r'''
          UPDATE customs_permits
          SET permit_number = $1, permit_date = $2::date, valid_until = $3::date,
              contract_ids = $4::text[], notes = $5
          WHERE id = $6
        ''', parameters: [permitNumber, permitDate, validUntil, contractIds, notes, permitId]);

        await tx.execute(r'DELETE FROM permit_materials WHERE permit_id = $1', parameters: [permitId]);
        await tx.execute(r'DELETE FROM permit_products WHERE permit_id = $1', parameters: [permitId]);

        for (var i = 0; i < materials.length; i++) {
          final item = materials[i] as Map<String, dynamic>;
          final lineNoValue = item['line_no'];
          final lineNo = lineNoValue == null ? i + 1 : (lineNoValue as num).toInt();
          await tx.execute(r'''
            INSERT INTO permit_materials
              (permit_id, line_no, name, tnved, net_kg, value_usd, section, raw_material_id)
            VALUES ($1, $2, $3, $4, $5::numeric, $6::numeric, $7, $8)
          ''', parameters: [permitId, lineNo, (item['name'] as String).trim(), item['tnved'] as String?,
            item['net_kg']?.toString(), item['value_usd']?.toString(), item['section'] as String?, item['raw_material_id'] as int?]);
        }
        for (final item in products) {
          final product = item as Map<String, dynamic>;
          final barcode = (product['product_barcode'] as String).trim();
          final lineId = product.containsKey('line_id')
              ? _productLineId(product)
              : previousLineIds[barcode];
          await tx.execute(
            r'INSERT INTO permit_products (permit_id, product_barcode, line_id) VALUES ($1, $2, $3)',
            parameters: [permitId, barcode, lineId],
          );
        }
        return true;
      });

      if (!updated) return _json({'code': 'PERMIT_NOT_FOUND', 'error': 'Ruxsatnoma topilmadi'}, status: 404);
      return _json({'message': 'Ruxsatnoma yangilandi'});
    } on _InvalidPermitProductLine {
      return _json({'code': 'INVALID_PRODUCT_LINE_ID', 'error': 'line_id bu ruxsatnomaga tegishli emas'}, status: 400);
    } on PgException catch (e) {
      if (e is ServerException && e.code == '23505') {
        return _json({'code': 'PERMIT_NUMBER_EXISTS', 'error': 'permit_number allaqachon mavjud'}, status: 409);
      }
      print('permit PUT PG xato: $e');
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    } catch (e) {
      print('permit PUT xato: $e');
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    }
  })
  ..delete('/<id>', (Request request, String id) async {
    final permitId = int.tryParse(id);
    if (permitId == null) return _json({'code': 'INVALID_ID', 'error': "Noto'g'ri ID"}, status: 400);
    try {
      final db = await DatabaseConnection.getConnection();
      final existing = await db.execute(r'Select id FROM customs_permits WHERE id = $1', parameters: [permitId]);
      if (existing.isEmpty) return _json({'code': 'PERMIT_NOT_FOUND', 'error': 'Ruxsatnoma topilmadi'}, status: 404);
      final used = await db.execute(r'Select 1 FROM material_incomes WHERE permit_id = $1 LIMIT 1', parameters: [permitId]);
      if (used.isNotEmpty) {
        return _json({'code': 'PERMIT_IN_USE', 'error': "Ruxsatnoma kirimlarga bog'langan"}, status: 409);
      }
      await db.execute(r'DELETE FROM customs_permits WHERE id = $1', parameters: [permitId]);
      return _json({'message': "Ruxsatnoma o'chirildi"});
    } catch (e) {
      print('permit DELETE xato: $e');
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    }
  });
