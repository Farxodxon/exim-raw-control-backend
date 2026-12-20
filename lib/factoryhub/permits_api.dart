import 'dart:convert';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:postgres/postgres.dart';
import 'package:exim_raw_backend/database/connection.dart';
import 'package:exim_raw_backend/tnved_match.dart';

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
class _PermitMaterialInUse implements Exception {}
class _ProductTnvedMissing implements Exception {
  final String barcode;
  _ProductTnvedMissing(this.barcode);
}
class _ProductTnvedNotInPermit implements Exception {
  final String barcode;
  final String tnved;
  _ProductTnvedNotInPermit(this.barcode, this.tnved);
}

final permitsRouter = Router()
  ..get('/', (Request request) async {
    try {
      final db = await DatabaseConnection.getConnection();
      final result = await db.execute(r'''
        SELECT p.id, p.permit_number, p.permit_date, p.valid_until,
               (SELECT COUNT(*) FROM permit_materials pm
                  WHERE pm.permit_id = p.id
                    AND pm.section IS DISTINCT FROM 'local') AS materials_count,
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
  ..post('/<id>/lines', (Request request, String id) async {
    final permitId = int.tryParse(id);
    if (permitId == null) return _json({'code': 'INVALID_ID', 'error': "Noto'g'ri ID"}, status: 400);
    try {
      final body = await _body(request);
      final lineName = (body['line_name'] as String?)?.trim();
      if (lineName == null || lineName.isEmpty) {
        return _json({'code': 'LINE_NAME_REQUIRED', 'error': 'line_name majburiy'}, status: 400);
      }
      num? nonNegative(dynamic value) {
        if (value == null) return null;
        final parsed = num.tryParse(value.toString());
        if (parsed == null || parsed < 0) return null;
        return parsed;
      }
      final qty = body['qty_pcs'];
      final netKg = nonNegative(body['net_kg']);
      final valueUsd = nonNegative(body['value_usd']);
      if (qty != null && (qty is! num || !qty.isFinite || qty < 0 || qty != qty.toInt())) {
        return _json({'code': 'QTY_PCS_INVALID', 'error': 'qty_pcs >= 0 bo\u0027lishi kerak'}, status: 400);
      }
      if (body.containsKey('net_kg') && body['net_kg'] != null && netKg == null) {
        return _json({'code': 'NET_KG_INVALID', 'error': 'net_kg >= 0 bo\u0027lishi kerak'}, status: 400);
      }
      if (body.containsKey('value_usd') && body['value_usd'] != null && valueUsd == null) {
        return _json({'code': 'VALUE_USD_INVALID', 'error': 'value_usd >= 0 bo\u0027lishi kerak'}, status: 400);
      }
      final db = await DatabaseConnection.getConnection();
      final created = await db.runTx((tx) async {
        final permit = await tx.execute(r'Select id FROM customs_permits WHERE id = $1', parameters: [permitId]);
        if (permit.isEmpty) return null;
        final result = await tx.execute(r'''INSERT INTO permit_product_lines
          (permit_id, line_name, tnved, qty_pcs, net_kg, value_usd)
          VALUES ($1, $2, $3, $4, $5::numeric, $6::numeric)
          RETURNING id''', parameters: [permitId, lineName, body['tnved'], qty, netKg?.toString(), valueUsd?.toString()]);
        return _asInt(result.first[0]);
      });
      if (created == null) return _json({'code': 'PERMIT_NOT_FOUND', 'error': 'Ruxsatnoma topilmadi'}, status: 404);
      return _json({'id': created, 'line_name': lineName, 'message': 'Mahsulot qatori qo\u0027shildi'}, status: 201);
    } on PgException catch (e) {
      if (e is ServerException && e.code == '23505') {
        return _json({'code': 'PERMIT_LINE_EXISTS', 'error': 'Bu nomli mahsulot qatori allaqachon mavjud'}, status: 409);
      }
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    } catch (e) {
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    }
  })
  ..put('/<id>/lines/<rowId>', (Request request, String id, String rowId) async {
    final permitId = int.tryParse(id);
    final lineId = int.tryParse(rowId);
    if (permitId == null || lineId == null) return _json({'code': 'INVALID_ID', 'error': "Noto'g'ri ID"}, status: 400);
    try {
      final body = await _body(request);
      final lineName = (body['line_name'] as String?)?.trim();
      if (lineName == null || lineName.isEmpty) return _json({'code': 'LINE_NAME_REQUIRED', 'error': 'line_name majburiy'}, status: 400);
      num? nonNegative(dynamic value) {
        if (value == null) return null;
        final parsed = num.tryParse(value.toString());
        return parsed == null || parsed < 0 ? null : parsed;
      }
      final qty = body['qty_pcs'];
      final netKg = nonNegative(body['net_kg']);
      final valueUsd = nonNegative(body['value_usd']);
      if (qty != null && (qty is! num || !qty.isFinite || qty < 0 || qty != qty.toInt())) return _json({'code': 'QTY_PCS_INVALID', 'error': 'qty_pcs >= 0 bo\u0027lishi kerak'}, status: 400);
      if (body.containsKey('net_kg') && body['net_kg'] != null && netKg == null) return _json({'code': 'NET_KG_INVALID', 'error': 'net_kg >= 0 bo\u0027lishi kerak'}, status: 400);
      if (body.containsKey('value_usd') && body['value_usd'] != null && valueUsd == null) return _json({'code': 'VALUE_USD_INVALID', 'error': 'value_usd >= 0 bo\u0027lishi kerak'}, status: 400);
      final db = await DatabaseConnection.getConnection();
      final updated = await db.runTx((tx) async {
        final row = await tx.execute(r'Select id FROM permit_product_lines WHERE permit_id = $1 AND id = $2', parameters: [permitId, lineId]);
        if (row.isEmpty) return false;
        await tx.execute(r'''UPDATE permit_product_lines SET line_name=$1, tnved=$2, qty_pcs=$3, net_kg=$4::numeric, value_usd=$5::numeric
          WHERE permit_id=$6 AND id=$7''', parameters: [lineName, body['tnved'], qty, netKg?.toString(), valueUsd?.toString(), permitId, lineId]);
        return true;
      });
      if (!updated) return _json({'code': 'PERMIT_LINE_NOT_FOUND', 'error': 'Mahsulot qatori topilmadi'}, status: 404);
      return _json({'message': 'Mahsulot qatori yangilandi'});
    } on PgException catch (e) {
      if (e is ServerException && e.code == '23505') return _json({'code': 'PERMIT_LINE_EXISTS', 'error': 'Bu nomli mahsulot qatori allaqachon mavjud'}, status: 409);
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    } catch (e) {
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    }
  })
  ..delete('/<id>/lines/<rowId>', (Request request, String id, String rowId) async {
    final permitId = int.tryParse(id);
    final lineId = int.tryParse(rowId);
    if (permitId == null || lineId == null) return _json({'code': 'INVALID_ID', 'error': "Noto'g'ri ID"}, status: 400);
    try {
      final db = await DatabaseConnection.getConnection();
      final deleted = await db.runTx((tx) async {
        final row = await tx.execute(r'Select id FROM permit_product_lines WHERE permit_id = $1 AND id = $2', parameters: [permitId, lineId]);
        if (row.isEmpty) return false;
        await tx.execute(r'DELETE FROM permit_product_lines WHERE permit_id = $1 AND id = $2', parameters: [permitId, lineId]);
        return true;
      });
      if (!deleted) return _json({'code': 'PERMIT_LINE_NOT_FOUND', 'error': 'Mahsulot qatori topilmadi'}, status: 404);
      return _json({'message': 'Mahsulot qatori o\u0027chirildi'});
    } catch (e) {
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    }
  })
  ..post('/<id>/materials', (Request request, String id) async {
    final permitId = int.tryParse(id);
    if (permitId == null) return _json({'code': 'INVALID_ID', 'error': "Noto'g'ri ID"}, status: 400);
    try {
      final body = await _body(request);
      final name = (body['name'] as String?)?.trim();
      if (name == null || name.isEmpty) return _json({'code': 'MATERIAL_NAME_REQUIRED', 'error': 'name majburiy'}, status: 400);
      final section = body['section'];
      if (section != null && section != 'import' && section != 'local') return _json({'code': 'MATERIAL_SECTION_INVALID', 'error': "section 'import' yoki 'local' bo'lishi kerak"}, status: 400);
      final netKg = body['net_kg'];
      final valueUsd = body['value_usd'];
      if (netKg != null && (num.tryParse(netKg.toString()) == null || num.parse(netKg.toString()) < 0)) return _json({'code': 'NET_KG_INVALID', 'error': 'net_kg >= 0 bo\u0027lishi kerak'}, status: 400);
      if (valueUsd != null && (num.tryParse(valueUsd.toString()) == null || num.parse(valueUsd.toString()) < 0)) return _json({'code': 'VALUE_USD_INVALID', 'error': 'value_usd >= 0 bo\u0027lishi kerak'}, status: 400);
      final rawId = body['raw_material_id'] == null ? null : (body['raw_material_id'] as num?)?.toInt();
      if (body['raw_material_id'] != null && rawId == null) return _json({'code': 'INVALID_RAW_MATERIAL_ID', 'error': 'raw_material_id noto\u0027g\u0027ri'}, status: 400);
      final db = await DatabaseConnection.getConnection();
      final created = await db.runTx((tx) async {
        final permit = await tx.execute(r'Select id FROM customs_permits WHERE id = $1', parameters: [permitId]);
        if (permit.isEmpty) return null;
        if (rawId != null) {
          final raw = await tx.execute(r'Select id FROM raw_materials WHERE id = $1', parameters: [rawId]);
          if (raw.isEmpty) throw const FormatException('raw_missing');
        }
        final lineNoValue = body['line_no'];
        final lineNo = lineNoValue == null ? null : (lineNoValue as num?)?.toInt();
        if (lineNoValue != null && (lineNo == null || lineNo <= 0)) throw const FormatException('line_invalid');
        final result = await tx.execute(r'''INSERT INTO permit_materials
          (permit_id, line_no, name, tnved, net_kg, value_usd, section, raw_material_id)
          VALUES ($1,$2,$3,$4,$5::numeric,$6::numeric,$7,$8) RETURNING id''', parameters: [permitId, lineNo, name, body['tnved'], netKg?.toString(), valueUsd?.toString(), section, rawId]);
        return _asInt(result.first[0]);
      });
      if (created == null) return _json({'code': 'PERMIT_NOT_FOUND', 'error': 'Ruxsatnoma topilmadi'}, status: 404);
      return _json({'id': created, 'message': 'Xom ashyo qatori qo\u0027shildi'}, status: 201);
    } on FormatException catch (e) {
      if (e.message == 'raw_missing') return _json({'code': 'RAW_MATERIAL_NOT_FOUND', 'error': 'Xom ashyo topilmadi'}, status: 400);
      return _json({'code': 'MATERIAL_LINE_INVALID', 'error': 'line_no musbat butun son bo\u0027lishi kerak'}, status: 400);
    } on PgException catch (e) {
      if (e is ServerException && e.code == '23505') return _json({'code': 'MATERIAL_LINE_EXISTS', 'error': 'Bu line_no allaqachon mavjud'}, status: 409);
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    } catch (e) {
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    }
  })
  ..put('/<id>/materials/<rowId>', (Request request, String id, String rowId) async {
    final permitId = int.tryParse(id);
    final materialId = int.tryParse(rowId);
    if (permitId == null || materialId == null) return _json({'code': 'INVALID_ID', 'error': "Noto'g'ri ID"}, status: 400);
    try {
      final body = await _body(request);
      final name = (body['name'] as String?)?.trim();
      if (name == null || name.isEmpty) return _json({'code': 'MATERIAL_NAME_REQUIRED', 'error': 'name majburiy'}, status: 400);
      final section = body['section'];
      if (section != null && section != 'import' && section != 'local') return _json({'code': 'MATERIAL_SECTION_INVALID', 'error': "section 'import' yoki 'local' bo'lishi kerak"}, status: 400);
      final netKg = body['net_kg'];
      final valueUsd = body['value_usd'];
      if (netKg != null && (num.tryParse(netKg.toString()) == null || num.parse(netKg.toString()) < 0)) return _json({'code': 'NET_KG_INVALID', 'error': 'net_kg >= 0 bo\u0027lishi kerak'}, status: 400);
      if (valueUsd != null && (num.tryParse(valueUsd.toString()) == null || num.parse(valueUsd.toString()) < 0)) return _json({'code': 'VALUE_USD_INVALID', 'error': 'value_usd >= 0 bo\u0027lishi kerak'}, status: 400);
      final rawId = body['raw_material_id'] == null ? null : (body['raw_material_id'] as num?)?.toInt();
      if (body['raw_material_id'] != null && rawId == null) return _json({'code': 'INVALID_RAW_MATERIAL_ID', 'error': 'raw_material_id noto\u0027g\u0027ri'}, status: 400);
      final db = await DatabaseConnection.getConnection();
      final updated = await db.runTx((tx) async {
        final row = await tx.execute(r'Select raw_material_id FROM permit_materials WHERE permit_id=$1 AND id=$2', parameters: [permitId, materialId]);
        if (row.isEmpty) return false;
        if (rawId != null) {
          final raw = await tx.execute(r'Select id FROM raw_materials WHERE id=$1', parameters: [rawId]);
          if (raw.isEmpty) throw const FormatException('raw_missing');
        }
        final oldRawId = row.first[0] == null ? null : _asInt(row.first[0]);
        if (oldRawId != null && oldRawId != rawId) {
          final used = await tx.execute(r'Select 1 FROM material_incomes WHERE permit_id=$1 AND raw_material_id=$2 LIMIT 1', parameters: [permitId, oldRawId]);
          if (used.isNotEmpty) throw _PermitMaterialInUse();
        }
        final lineNoValue = body['line_no'];
        final lineNo = lineNoValue == null ? null : (lineNoValue as num?)?.toInt();
        if (lineNoValue != null && (lineNo == null || lineNo <= 0)) throw const FormatException('line_invalid');
        await tx.execute(r'''UPDATE permit_materials SET line_no=$1,name=$2,tnved=$3,net_kg=$4::numeric,value_usd=$5::numeric,section=$6,raw_material_id=$7
          WHERE permit_id=$8 AND id=$9''', parameters: [lineNo, name, body['tnved'], netKg?.toString(), valueUsd?.toString(), section, rawId, permitId, materialId]);
        return true;
      });
      if (!updated) return _json({'code': 'PERMIT_MATERIAL_NOT_FOUND', 'error': 'Xom ashyo qatori topilmadi'}, status: 404);
      return _json({'message': 'Xom ashyo qatori yangilandi'});
    } on _PermitMaterialInUse {
      return _json({'code': 'PERMIT_MATERIAL_IN_USE', 'error': 'Xom ashyo kirimlarga bog\u0027langan, o\u0027zgartirib bo\u0027lmaydi'}, status: 409);
    } on FormatException catch (e) {
      if (e.message == 'raw_missing') return _json({'code': 'RAW_MATERIAL_NOT_FOUND', 'error': 'Xom ashyo topilmadi'}, status: 400);
      return _json({'code': 'MATERIAL_LINE_INVALID', 'error': 'line_no musbat butun son bo\u0027lishi kerak'}, status: 400);
    } on PgException catch (e) {
      if (e is ServerException && e.code == '23505') return _json({'code': 'MATERIAL_LINE_EXISTS', 'error': 'Bu line_no allaqachon mavjud'}, status: 409);
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    } catch (e) {
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    }
  })
  ..delete('/<id>/materials/<rowId>', (Request request, String id, String rowId) async {
    final permitId = int.tryParse(id);
    final materialId = int.tryParse(rowId);
    if (permitId == null || materialId == null) return _json({'code': 'INVALID_ID', 'error': "Noto'g'ri ID"}, status: 400);
    try {
      final db = await DatabaseConnection.getConnection();
      final deleted = await db.runTx((tx) async {
        final row = await tx.execute(r'Select raw_material_id FROM permit_materials WHERE permit_id=$1 AND id=$2', parameters: [permitId, materialId]);
        if (row.isEmpty) return false;
        final rawId = row.first[0] == null ? null : _asInt(row.first[0]);
        if (rawId != null) {
          final used = await tx.execute(r'Select 1 FROM material_incomes WHERE permit_id=$1 AND raw_material_id=$2 LIMIT 1', parameters: [permitId, rawId]);
          if (used.isNotEmpty) throw _PermitMaterialInUse();
        }
        await tx.execute(r'DELETE FROM permit_materials WHERE permit_id=$1 AND id=$2', parameters: [permitId, materialId]);
        return true;
      });
      if (!deleted) return _json({'code': 'PERMIT_MATERIAL_NOT_FOUND', 'error': 'Xom ashyo qatori topilmadi'}, status: 404);
      return _json({'message': 'Xom ashyo qatori o\u0027chirildi'});
    } on _PermitMaterialInUse {
      return _json({'code': 'PERMIT_MATERIAL_IN_USE', 'error': 'Xom ashyo kirimlarga bog\u0027langan, o\u0027chirib bo\u0027lmaydi'}, status: 409);
    } catch (e) {
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    }
  })
  ..post('/<id>/products', (Request request, String id) async {
    final permitId = int.tryParse(id);
    if (permitId == null) return _json({'code': 'INVALID_ID', 'error': "Noto'g'ri ID"}, status: 400);
    try {
      final body = await _body(request);
      final barcode = (body['product_barcode'] as String?)?.trim();
      if (barcode == null || barcode.isEmpty) return _json({'code': 'PRODUCT_BARCODE_REQUIRED', 'error': 'product_barcode majburiy'}, status: 400);
      final lineId = body['line_id'] == null ? null : (body['line_id'] as num?)?.toInt();
      if (body['line_id'] != null && lineId == null) return _json({'code': 'INVALID_PRODUCT_LINE_ID', 'error': 'line_id noto\u0027g\u0027ri'}, status: 400);
      final db = await DatabaseConnection.getConnection();
      final created = await db.runTx((tx) async {
        final permit = await tx.execute(r'Select id FROM customs_permits WHERE id=$1', parameters: [permitId]);
        if (permit.isEmpty) return null;
        final product = await tx.execute(r'Select tnved FROM products WHERE barcode=$1', parameters: [barcode]);
        if (product.isEmpty) throw const FormatException('product_missing');
        final productTnved = product.first[0] == null ? null : product.first[0].toString();
        if (productTnved == null || productTnved.trim().isEmpty) {
          throw _ProductTnvedMissing(barcode);
        }
        final lines = await tx.execute(r'SELECT tnved FROM permit_product_lines WHERE permit_id=$1', parameters: [permitId]);
        final permitTnveds = lines.map((r) => r[0] == null ? null : r[0].toString());
        if (!tnvedMatchesPermit(productTnved, permitTnveds)) {
          throw _ProductTnvedNotInPermit(barcode, productTnved);
        }
        if (lineId != null) {
          final line = await tx.execute(r'Select 1 FROM permit_product_lines WHERE permit_id=$1 AND id=$2', parameters: [permitId, lineId]);
          if (line.isEmpty) throw _InvalidPermitProductLine();
        }
        final result = await tx.execute(r'INSERT INTO permit_products (permit_id, product_barcode, line_id) VALUES ($1,$2,$3) RETURNING id', parameters: [permitId, barcode, lineId]);
        return _asInt(result.first[0]);
      });
      if (created == null) return _json({'code': 'PERMIT_NOT_FOUND', 'error': 'Ruxsatnoma topilmadi'}, status: 404);
      return _json({'id': created, 'message': 'Mahsulot qo\u0027shildi'}, status: 201);
    } on _ProductTnvedMissing catch (e) {
      return _json({'code': 'PRODUCT_TNVED_MISSING', 'error': 'product_barcode ${e.barcode} uchun TN VED kiritilmagan'}, status: 400);
    } on _ProductTnvedNotInPermit catch (e) {
      return _json({'code': 'PRODUCT_TNVED_NOT_IN_PERMIT', 'error': 'product_barcode ${e.barcode} TN VED ${e.tnved} ruxsatnoma qatorlarida mavjud emas'}, status: 409);
    } on _InvalidPermitProductLine {
      return _json({'code': 'INVALID_PRODUCT_LINE_ID', 'error': 'line_id bu ruxsatnomaga tegishli emas'}, status: 400);
    } on FormatException catch (e) {
      if (e.message == 'product_missing') return _json({'code': 'PRODUCT_NOT_FOUND', 'error': 'Mahsulot topilmadi'}, status: 400);
      return _json({'code': 'INVALID_PRODUCT_LINE_ID', 'error': 'line_id noto\u0027g\u0027ri'}, status: 400);
    } on PgException catch (e) {
      if (e is ServerException && e.code == '23505') return _json({'code': 'PERMIT_PRODUCT_EXISTS', 'error': 'Bu mahsulot allaqachon mavjud'}, status: 409);
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    } catch (e) {
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    }
  })
  ..put('/<id>/products/<rowId>', (Request request, String id, String rowId) async {
    final permitId = int.tryParse(id);
    final productId = int.tryParse(rowId);
    if (permitId == null || productId == null) return _json({'code': 'INVALID_ID', 'error': "Noto'g'ri ID"}, status: 400);
    try {
      final body = await _body(request);
      final barcode = (body['product_barcode'] as String?)?.trim();
      if (barcode == null || barcode.isEmpty) return _json({'code': 'PRODUCT_BARCODE_REQUIRED', 'error': 'product_barcode majburiy'}, status: 400);
      final lineId = body['line_id'] == null ? null : (body['line_id'] as num?)?.toInt();
      if (body['line_id'] != null && lineId == null) return _json({'code': 'INVALID_PRODUCT_LINE_ID', 'error': 'line_id noto\u0027g\u0027ri'}, status: 400);
      final db = await DatabaseConnection.getConnection();
      final updated = await db.runTx((tx) async {
        final row = await tx.execute(r'Select id FROM permit_products WHERE permit_id=$1 AND id=$2', parameters: [permitId, productId]);
        if (row.isEmpty) return false;
        final product = await tx.execute(r'Select tnved FROM products WHERE barcode=$1', parameters: [barcode]);
        if (product.isEmpty) throw const FormatException('product_missing');
        final productTnved = product.first[0] == null ? null : product.first[0].toString();
        if (productTnved == null || productTnved.trim().isEmpty) {
          throw _ProductTnvedMissing(barcode);
        }
        final lines = await tx.execute(r'SELECT tnved FROM permit_product_lines WHERE permit_id=$1', parameters: [permitId]);
        final permitTnveds = lines.map((r) => r[0] == null ? null : r[0].toString());
        if (!tnvedMatchesPermit(productTnved, permitTnveds)) {
          throw _ProductTnvedNotInPermit(barcode, productTnved);
        }
        if (lineId != null) {
          final line = await tx.execute(r'Select 1 FROM permit_product_lines WHERE permit_id=$1 AND id=$2', parameters: [permitId, lineId]);
          if (line.isEmpty) throw _InvalidPermitProductLine();
        }
        await tx.execute(r'UPDATE permit_products SET product_barcode=$1,line_id=$2 WHERE permit_id=$3 AND id=$4', parameters: [barcode, lineId, permitId, productId]);
        return true;
      });
      if (!updated) return _json({'code': 'PERMIT_PRODUCT_NOT_FOUND', 'error': 'Mahsulot topilmadi'}, status: 404);
      return _json({'message': 'Mahsulot yangilandi'});
    } on _ProductTnvedMissing catch (e) {
      return _json({'code': 'PRODUCT_TNVED_MISSING', 'error': 'product_barcode ${e.barcode} uchun TN VED kiritilmagan'}, status: 400);
    } on _ProductTnvedNotInPermit catch (e) {
      return _json({'code': 'PRODUCT_TNVED_NOT_IN_PERMIT', 'error': 'product_barcode ${e.barcode} TN VED ${e.tnved} ruxsatnoma qatorlarida mavjud emas'}, status: 409);
    } on _InvalidPermitProductLine {
      return _json({'code': 'INVALID_PRODUCT_LINE_ID', 'error': 'line_id bu ruxsatnomaga tegishli emas'}, status: 400);
    } on FormatException {
      return _json({'code': 'PRODUCT_NOT_FOUND', 'error': 'Mahsulot topilmadi'}, status: 400);
    } on PgException catch (e) {
      if (e is ServerException && e.code == '23505') return _json({'code': 'PERMIT_PRODUCT_EXISTS', 'error': 'Bu mahsulot allaqachon mavjud'}, status: 409);
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    } catch (e) {
      return _json({'code': 'INTERNAL_ERROR', 'error': 'Server xatosi'}, status: 500);
    }
  })
  ..delete('/<id>/products/<rowId>', (Request request, String id, String rowId) async {
    final permitId = int.tryParse(id);
    final productId = int.tryParse(rowId);
    if (permitId == null || productId == null) return _json({'code': 'INVALID_ID', 'error': "Noto'g'ri ID"}, status: 400);
    try {
      final db = await DatabaseConnection.getConnection();
      final deleted = await db.runTx((tx) async {
        final row = await tx.execute(r'Select id FROM permit_products WHERE permit_id=$1 AND id=$2', parameters: [permitId, productId]);
        if (row.isEmpty) return false;
        await tx.execute(r'DELETE FROM permit_products WHERE permit_id=$1 AND id=$2', parameters: [permitId, productId]);
        return true;
      });
      if (!deleted) return _json({'code': 'PERMIT_PRODUCT_NOT_FOUND', 'error': 'Mahsulot topilmadi'}, status: 404);
      return _json({'message': 'Mahsulot o\u0027chirildi'});
    } catch (e) {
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
      final hasMaterials = body.containsKey('materials');
      final hasProducts = body.containsKey('products');
      final materials = body['materials'] as List<dynamic>? ?? <dynamic>[];
      final products = body['products'] as List<dynamic>? ?? <dynamic>[];

      final db = await DatabaseConnection.getConnection();
      if (hasMaterials || hasProducts) {
        final linkedIncomes = await db.execute(
          r'Select 1 FROM material_incomes WHERE permit_id = $1 LIMIT 1',
          parameters: [permitId],
        );
        if (linkedIncomes.isNotEmpty) {
          return _json({
            'code': 'PERMIT_CHILDREN_LOCKED',
            'error': "Kirimlar bog'langan ruxsatnomada qatorlarni to'liq almashtirib bo'lmaydi; qatorlarni alohida tahrirlang",
          }, status: 409);
        }
      }
      final updated = await db.runTx((tx) async {
        final existing = await tx.execute(r'Select id FROM customs_permits WHERE id = $1', parameters: [permitId]);
        if (existing.isEmpty) return false;

        final previousLineIds = <String, int?>{};
        if (hasProducts) {
          // Read barcode -> line_id before deleting product rows.
          final currentProducts = await tx.execute(
            r'SELECT product_barcode, line_id FROM permit_products WHERE permit_id = $1',
            parameters: [permitId],
          );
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

          // TNVED tekshiruvi: faqat yangi yozuvlar (majburiy permit_products qo'shish).
          final permitLines = await tx.execute(
            r'SELECT tnved FROM permit_product_lines WHERE permit_id = $1',
            parameters: [permitId],
          );
          final permitTnveds = permitLines.map((r) => r[0] == null ? null : r[0].toString());
          for (final rawProduct in products) {
            final product = rawProduct as Map<String, dynamic>;
            final barcode = (product['product_barcode'] as String).trim();
            final prod = await tx.execute(
              r'Select tnved FROM products WHERE barcode = $1',
              parameters: [barcode],
            );
            if (prod.isEmpty) continue;
            final productTnved = prod.first[0] == null ? null : prod.first[0].toString();
            if (productTnved == null || productTnved.trim().isEmpty) {
              throw _ProductTnvedMissing(barcode);
            }
            if (!tnvedMatchesPermit(productTnved, permitTnveds)) {
              throw _ProductTnvedNotInPermit(barcode, productTnved);
            }
          }
        }

        await tx.execute(r'''
          UPDATE customs_permits
          SET permit_number = $1, permit_date = $2::date, valid_until = $3::date,
              contract_ids = $4::text[], notes = $5
          WHERE id = $6
        ''', parameters: [permitNumber, permitDate, validUntil, contractIds, notes, permitId]);

        if (hasMaterials) {
          await tx.execute(r'DELETE FROM permit_materials WHERE permit_id = $1', parameters: [permitId]);
        }
        if (hasProducts) {
          await tx.execute(r'DELETE FROM permit_products WHERE permit_id = $1', parameters: [permitId]);
        }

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
    } on _ProductTnvedMissing catch (e) {
      return _json({'code': 'PRODUCT_TNVED_MISSING', 'error': 'product_barcode ${e.barcode} uchun TN VED kiritilmagan'}, status: 400);
    } on _ProductTnvedNotInPermit catch (e) {
      return _json({'code': 'PRODUCT_TNVED_NOT_IN_PERMIT', 'error': 'product_barcode ${e.barcode} TN VED ${e.tnved} ruxsatnoma qatorlarida mavjud emas'}, status: 409);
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
