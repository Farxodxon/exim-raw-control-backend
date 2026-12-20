// Pure validation and dedup for bulk product-material attach.
// No database access here: only request-shape checks.

class BulkAttachPayload {
  const BulkAttachPayload({
    required this.categoryId,
    required this.gramsPerUnit,
    required this.activeFrom,
    required this.isActive,
    required this.hasExplicitBarcodes,
    required this.barcodes,
  });

  final int categoryId;

  // Exact decimal text, kept as a string so 9.445 is never rounded.
  final String gramsPerUnit;
  final String? activeFrom;
  final bool isActive;
  final bool hasExplicitBarcodes;

  // Deduplicated, input order preserved.
  final List<String> barcodes;
}

class BulkAttachValidation {
  const BulkAttachValidation({this.payload, this.error});

  final BulkAttachPayload? payload;
  final Map<String, dynamic>? error;

  bool get isValid => error == null && payload != null;
}

BulkAttachValidation _fail(String code, String error) =>
    BulkAttachValidation(error: {'code': code, 'error': error});

final RegExp _datePattern = RegExp(r'^\d{4}-\d{2}-\d{2}$');
final RegExp _decimalPattern = RegExp(r'^[+-]?\d+(?:\.\d+)?$');

int? _positiveInt(dynamic value) {
  if (value is! num || !value.isFinite) return null;
  final n = value.toInt();
  return n > 0 && value == n ? n : null;
}

// Returns the original numeric text when valid, null otherwise.
// product_materials.grams_per_unit is DECIMAL(10,3), so at most 3
// fractional digits are accepted to avoid silent rounding by PostgreSQL.
String? _gramsText(dynamic value) {
  if (value == null) return null;
  final text = value.toString().trim();
  if (!_decimalPattern.hasMatch(text)) return null;
  final parsed = num.tryParse(text);
  if (parsed == null || !parsed.isFinite || parsed <= 0) return null;

  final dot = text.indexOf('.');
  if (dot >= 0) {
    var fraction = text.substring(dot + 1);
    while (fraction.endsWith('0')) {
      fraction = fraction.substring(0, fraction.length - 1);
    }
    if (fraction.length > 3) return null;
  }
  return text.startsWith('+') ? text.substring(1) : text;
}

BulkAttachValidation prepareBulkAttach(Map<String, dynamic> body) {
  final categoryId = _positiveInt(body['category_id']);
  if (categoryId == null) {
    return _fail('INVALID_CATEGORY_ID', "category_id musbat butun son bo'lishi kerak");
  }

  final grams = _gramsText(body['grams_per_unit']);
  if (grams == null) {
    return _fail('GRAMS_PER_UNIT_INVALID', "grams_per_unit musbat son bo'lishi kerak");
  }

  String? activeFrom;
  final rawDate = body['active_from'];
  if (rawDate != null) {
    final text = rawDate.toString().trim();
    if (text.isNotEmpty) {
      if (!_datePattern.hasMatch(text)) {
        return _fail('ACTIVE_FROM_INVALID', "active_from YYYY-MM-DD formatida bo'lishi kerak");
      }
      final parsed = DateTime.tryParse(text);
      final parts = text.split('-').map(int.parse).toList();
      if (parsed == null ||
          parsed.year != parts[0] ||
          parsed.month != parts[1] ||
          parsed.day != parts[2]) {
        return _fail('ACTIVE_FROM_INVALID', "active_from noto'g'ri sana");
      }
      activeFrom = text;
    }
  }

  final rawIsActive = body['is_active'] ?? true;
  if (rawIsActive is! bool) {
    return _fail('IS_ACTIVE_INVALID', "is_active bool bo'lishi kerak");
  }

  final rawBarcodes = body['barcodes'];
  final hasExplicitBarcodes = rawBarcodes != null;
  final barcodes = <String>[];
  if (hasExplicitBarcodes) {
    if (rawBarcodes is! List) {
      return _fail('BARCODES_INVALID', "barcodes ro'yxat bo'lishi kerak");
    }
    if (rawBarcodes.isEmpty) {
      return _fail('BARCODES_EMPTY', "barcodes bo'sh bo'lishi mumkin emas");
    }
    final seen = <String>{};
    for (final item in rawBarcodes) {
      final barcode = item?.toString().trim() ?? '';
      if (barcode.isEmpty) {
        return _fail('PRODUCT_BARCODE_REQUIRED', 'barcode majburiy');
      }
      if (seen.add(barcode)) barcodes.add(barcode);
    }
  }

  return BulkAttachValidation(
    payload: BulkAttachPayload(
      categoryId: categoryId,
      gramsPerUnit: grams,
      activeFrom: activeFrom,
      isActive: rawIsActive,
      hasExplicitBarcodes: hasExplicitBarcodes,
      barcodes: List<String>.unmodifiable(barcodes),
    ),
  );
}
