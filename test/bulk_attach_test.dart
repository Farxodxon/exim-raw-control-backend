import 'package:test/test.dart';

import 'package:exim_raw_backend/bulk_attach.dart';

Map<String, dynamic> _body(Map<String, dynamic> overrides) => <String, dynamic>{
      'category_id': 7,
      'grams_per_unit': 9.445,
      'active_from': null,
      'is_active': true,
      ...overrides,
    };

void main() {
  group('prepareBulkAttach', () {
    test('keeps 9.445 grams without rounding', () {
      final result = prepareBulkAttach(_body({'grams_per_unit': 9.445}));
      expect(result.error, isNull);
      expect(result.payload!.gramsPerUnit, '9.445');
      expect(num.parse(result.payload!.gramsPerUnit), 9.445);
    });

    test('dedups barcodes and preserves order', () {
      final result = prepareBulkAttach(_body({
        'barcodes': ['111', '111', '222', '333', '222'],
      }));
      expect(result.error, isNull);
      expect(result.payload!.barcodes, ['111', '222', '333']);
      expect(result.payload!.hasExplicitBarcodes, isTrue);
    });

    test('rejects an explicit empty barcodes list', () {
      final result = prepareBulkAttach(_body({'barcodes': <String>[]}));
      expect(result.payload, isNull);
      expect(result.error!['code'], 'BARCODES_EMPTY');
    });

    test('rejects invalid grams_per_unit values', () {
      for (final grams in <dynamic>[0, -1, 'abc', null, 9.4455]) {
        final result = prepareBulkAttach(_body({'grams_per_unit': grams}));
        expect(result.payload, isNull, reason: 'grams=$grams');
        expect(result.error!['code'], 'GRAMS_PER_UNIT_INVALID',
            reason: 'grams=$grams');
      }
    });

    test('accepts null active_from and rejects bad dates', () {
      final nullDate = prepareBulkAttach(_body({'active_from': null}));
      expect(nullDate.error, isNull);
      expect(nullDate.payload!.activeFrom, isNull);

      for (final date in <dynamic>['2024-1-1', '2024-02-30', '01-01-2024']) {
        final result = prepareBulkAttach(_body({'active_from': date}));
        expect(result.payload, isNull, reason: 'date=$date');
        expect(result.error!['code'], 'ACTIVE_FROM_INVALID',
            reason: 'date=$date');
      }
    });

    test('rejects a missing or invalid category_id', () {
      for (final categoryId in <dynamic>[null, 0, -3, '7', 7.5]) {
        final result = prepareBulkAttach(_body({'category_id': categoryId}));
        expect(result.payload, isNull, reason: 'category=$categoryId');
        expect(result.error!['code'], 'INVALID_CATEGORY_ID',
            reason: 'category=$categoryId');
      }
    });

    test('absent barcodes means all products in the category', () {
      final result = prepareBulkAttach(_body({}));
      expect(result.error, isNull);
      expect(result.payload!.hasExplicitBarcodes, isFalse);
      expect(result.payload!.barcodes, isEmpty);
    });
  });
}
