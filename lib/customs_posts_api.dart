import 'dart:convert';

import 'package:postgres/postgres.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import 'package:exim_raw_backend/database/connection.dart';

Response _json(Object? body, {int status = 200}) => Response(
      status,
      body: jsonEncode(body),
      headers: {'Content-Type': 'application/json'},
    );

Future<Map<String, dynamic>> _body(Request request) async =>
    jsonDecode(await request.readAsString()) as Map<String, dynamic>;

final RegExp _codePattern = RegExp(r'^[0-9]{5}$');

String? _cleanText(dynamic value) {
  if (value == null) return null;
  final text = value.toString().trim();
  return text.isEmpty ? null : text;
}

String? _parseCode(dynamic value) {
  if (value == null) return null;
  final code = value.toString().trim();
  return _codePattern.hasMatch(code) ? code : null;
}

String? _numToStr(Object? v) => v == null ? null : v.toString();

Map<String, dynamic> _rowToJson(dynamic row) => {
      'code': row[0],
      'name': row[1],
      'department': row[2],
      'transport': row[3],
      'specialization': row[4],
      'address': row[5],
      'note': row[6],
      'created_at': row[7]?.toString(),
    };

Map<String, dynamic>? _parseWriteBody(Map<String, dynamic> body) {
  final name = _cleanText(body['name']);
  if (name == null) return null;
  return {
    'name': name,
    'department': _cleanText(body['department']),
    'transport': _cleanText(body['transport']),
    'specialization': _cleanText(body['specialization']),
    'address': _cleanText(body['address']),
    'note': _cleanText(body['note']),
  };
}

Response _codeInvalid() => _json({
      'code': 'CUSTOMS_POST_CODE_INVALID',
      'error': "Kod 5 xonali raqam bo'lishi kerak",
    }, status: 400);

Response _nameRequired() => _json({
      'code': 'CUSTOMS_POST_NAME_REQUIRED',
      'error': 'Nomi majburiy',
    }, status: 400);

Response _exists() => _json({
      'code': 'CUSTOMS_POST_EXISTS',
      'error': 'Bunday kodli bojxona posti allaqachon mavjud',
    }, status: 409);

Response _notFound() => _json({
      'code': 'CUSTOMS_POST_NOT_FOUND',
      'error': 'Bojxona posti topilmadi',
    }, status: 404);

Response _inUse() => _json({
      'code': 'CUSTOMS_POST_IN_USE',
      'error': "Bojxona posti kirimlarda ishlatilgan, o'chirib bo'lmaydi",
    }, status: 409);

Response _internalError() => _json({
      'code': 'INTERNAL_ERROR',
      'error': 'Server xatosi',
    }, status: 500);

final Router customsPostsRouter = Router()
  ..get('/', (Request request) async {
    try {
      final db = await DatabaseConnection.getConnection();
      final result = await db.execute(r'''
        SELECT code, name, department, transport, specialization,
               address, note, created_at
        FROM public.customs_posts
        ORDER BY code
      ''');
      return _json(result.map(_rowToJson).toList());
    } catch (_) {
      return _internalError();
    }
  })
  ..post('/', (Request request) async {
    try {
      final body = await _body(request);
      final code = _parseCode(body['code']);
      if (code == null) return _codeInvalid();
      final fields = _parseWriteBody(body);
      if (fields == null) return _nameRequired();

      final db = await DatabaseConnection.getConnection();
      final created = await db.runTx((tx) async {
        final existing = await tx.execute(
          r'SELECT 1 FROM public.customs_posts WHERE code = $1',
          parameters: [code],
        );
        if (existing.isNotEmpty) return null;
        final result = await tx.execute(r'''
          INSERT INTO public.customs_posts
            (code, name, department, transport, specialization, address, note)
          VALUES ($1, $2, $3, $4, $5, $6, $7)
          RETURNING code, name, department, transport, specialization,
                    address, note, created_at
        ''', parameters: [
          code,
          fields['name'],
          fields['department'],
          fields['transport'],
          fields['specialization'],
          fields['address'],
          fields['note'],
        ]);
        return result.first;
      });
      if (created == null) return _exists();
      return _json(_rowToJson(created), status: 201);
    } on PgException catch (e) {
      if (e is ServerException && e.code == '23505') return _exists();
      return _internalError();
    } catch (_) {
      return _internalError();
    }
  })
  ..put('/<code>', (Request request, String codeParam) async {
    final code = _parseCode(codeParam);
    if (code == null) return _codeInvalid();
    try {
      final body = await _body(request);
      final fields = _parseWriteBody(body);
      if (fields == null) return _nameRequired();

      final db = await DatabaseConnection.getConnection();
      final updated = await db.execute(r'''
        UPDATE public.customs_posts
        SET name = $1, department = $2, transport = $3,
            specialization = $4, address = $5, note = $6
        WHERE code = $7
        RETURNING code, name, department, transport, specialization,
                  address, note, created_at
      ''', parameters: [
        fields['name'],
        fields['department'],
        fields['transport'],
        fields['specialization'],
        fields['address'],
        fields['note'],
        code,
      ]);
      if (updated.isEmpty) return _notFound();
      return _json(_rowToJson(updated.first));
    } on PgException catch (e) {
      if (e is ServerException && e.code == '23514') return _codeInvalid();
      return _internalError();
    } catch (_) {
      return _internalError();
    }
  })
  ..delete('/<code>', (Request request, String codeParam) async {
    final code = _parseCode(codeParam);
    if (code == null) return _codeInvalid();
    try {
      final db = await DatabaseConnection.getConnection();
      final existing = await db.execute(
        r'SELECT 1 FROM public.customs_posts WHERE code = $1',
        parameters: [code],
      );
      if (existing.isEmpty) return _notFound();

      final used = await db.execute(
        r'''SELECT 1 FROM public.material_incomes
            WHERE doc_number LIKE $1
              AND source = 'import'
            LIMIT 1''',
        parameters: ['$code/%'],
      );
      if (used.isNotEmpty) return _inUse();

      await db.execute(
        r'DELETE FROM public.customs_posts WHERE code = $1',
        parameters: [code],
      );
      return _json({'message': "Bojxona posti o'chirildi"});
    } catch (_) {
      return _internalError();
    }
  })
  ..get('/<code>/balances', (Request request, String codeParam) async {
    final code = _parseCode(codeParam);
    if (code == null) return _codeInvalid();
    try {
      final db = await DatabaseConnection.getConnection();
      final existing = await db.execute(
        r'SELECT 1 FROM public.customs_posts WHERE code = $1',
        parameters: [code],
      );
      if (existing.isEmpty) return _notFound();

      final materialRows = await db.execute(
        Sql.named(r'''
          SELECT r.id AS raw_material_id,
                 r.name,
                 r.code,
                 r.unit,
                 SUM(v.netto_kg) AS netto_kg,
                 SUM(v.spent_kg) AS spent_kg,
                 SUM(v.remaining_kg) AS remaining_kg
          FROM public.v_income_balances v
          JOIN public.material_incomes i ON i.id = v.income_id
          JOIN public.raw_materials r ON r.id = v.raw_material_id
          WHERE i.source = 'import'
            AND split_part(i.doc_number, '/', 1) = @code
          GROUP BY r.id, r.name, r.code, r.unit
          ORDER BY r.name
        '''),
        parameters: {'code': code},
      );

      final incomeRows = await db.execute(
        Sql.named(r'''
          SELECT v.raw_material_id,
                 v.income_id,
                 v.doc_number,
                 v.income_date,
                 i.permit_number,
                 v.netto_kg,
                 v.spent_kg,
                 v.remaining_kg
          FROM public.v_income_balances v
          JOIN public.material_incomes i ON i.id = v.income_id
          WHERE i.source = 'import'
            AND split_part(i.doc_number, '/', 1) = @code
          ORDER BY v.income_date, v.income_id
        '''),
        parameters: {'code': code},
      );

      final incomesByMaterial = <int, List<Map<String, dynamic>>> {};
      for (final row in incomeRows) {
        final cm = row.toColumnMap();
        final matId = cm['raw_material_id'] as int;
        incomesByMaterial.putIfAbsent(matId, () => []).add({
          'income_id': cm['income_id'],
          'doc_number': cm['doc_number'],
          'income_date': cm['income_date']?.toString(),
          'permit_number': cm['permit_number'],
          'netto_kg': _numToStr(cm['netto_kg']),
          'spent_kg': _numToStr(cm['spent_kg']),
          'remaining_kg': _numToStr(cm['remaining_kg']),
        });
      }

      final materials = <Map<String, dynamic>> [];
      for (final row in materialRows) {
        final cm = row.toColumnMap();
        final matId = cm['raw_material_id'] as int;
        materials.add({
          'raw_material_id': matId,
          'name': cm['name'],
          'code': cm['code'],
          'unit': cm['unit'],
          'netto_kg': _numToStr(cm['netto_kg']),
          'spent_kg': _numToStr(cm['spent_kg']),
          'remaining_kg': _numToStr(cm['remaining_kg']),
          'incomes': incomesByMaterial[matId] ?? <Map<String, dynamic>> [],
        });
      }

      return _json({'code': code, 'materials': materials});
    } catch (_) {
      return _internalError();
    }
  });
