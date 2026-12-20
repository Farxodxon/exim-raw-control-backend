import 'package:exim_raw_backend/factoryhub/expense_allocator.dart';
import 'package:test/test.dart';

void main() {
  group('AllocationShortage', () {
    test('code is PERMIT_EXHAUSTED', () {
      final e = AllocationShortage(
        expenseId: 1,
        requiredMg: 1000,
        availableMg: 600,
      );
      expect(e.code, 'PERMIT_EXHAUSTED');
      expect(e.missingMg, 400);
      expect(e.toString(), contains('PERMIT_EXHAUSTED'));
    });
  });

  group('AllocationTnvedMismatch', () {
    test('code is PERMIT_TNVED_MISMATCH', () {
      final e = AllocationTnvedMismatch(
        expenseId: 7,
        productBarcode: '1234567890123',
        productTnved: '3305900009',
      );
      expect(e.code, 'PERMIT_TNVED_MISMATCH');
      expect(e.productBarcode, '1234567890123');
      expect(e.productTnved, '3305900009');
      expect(e.toString(), contains('PERMIT_TNVED_MISMATCH'));
      expect(e.toString(), contains('1234567890123'));
      expect(e.toString(), contains('3305900009'));
    });

    test('is instance of AllocationShortage', () {
      final e = AllocationTnvedMismatch(
        expenseId: 7,
        productBarcode: '1234567890123',
        productTnved: '3305900009',
      );
      expect(e, isA<AllocationShortage>());
    });

    test('productTnved can be null', () {
      final e = AllocationTnvedMismatch(
        expenseId: 7,
        productBarcode: '1234567890123',
        productTnved: null,
      );
      expect(e.productTnved, isNull);
      expect(e.code, 'PERMIT_TNVED_MISMATCH');
    });
  });

  group('shortage cause classification', () {
    AllocationShortage classify({
      required int expenseId,
      required String productBarcode,
      required String? productTnved,
      required bool candidatesWithoutTnved,
      required bool candidatesWithTnved,
      required int requiredMg,
      required int availableMg,
    }) {
      if (candidatesWithoutTnved && !candidatesWithTnved) {
        return AllocationTnvedMismatch(
          expenseId: expenseId,
          productBarcode: productBarcode,
          productTnved: productTnved,
        );
      }
      return AllocationShortage(
        expenseId: expenseId,
        requiredMg: requiredMg,
        availableMg: availableMg,
      );
    }

    test('TN VED mismatch when candidates exist without but not with', () {
      final e = classify(
        expenseId: 3,
        productBarcode: '999',
        productTnved: '3305900009',
        candidatesWithoutTnved: true,
        candidatesWithTnved: false,
        requiredMg: 1000,
        availableMg: 0,
      );
      expect(e, isA<AllocationTnvedMismatch>());
      expect(e.code, 'PERMIT_TNVED_MISMATCH');
      expect((e as AllocationTnvedMismatch).productBarcode, '999');
    });

    test('PERMIT_EXHAUSTED when no candidates without TN VED', () {
      final e = classify(
        expenseId: 3,
        productBarcode: '999',
        productTnved: '3305900009',
        candidatesWithoutTnved: false,
        candidatesWithTnved: false,
        requiredMg: 1000,
        availableMg: 0,
      );
      expect(e, isA<AllocationShortage>());
      expect(e.code, 'PERMIT_EXHAUSTED');
      expect(e is! AllocationTnvedMismatch, isTrue);
    });

    test('PERMIT_EXHAUSTED when candidates exist with TN VED but not enough', () {
      final e = classify(
        expenseId: 3,
        productBarcode: '999',
        productTnved: '3305900009',
        candidatesWithoutTnved: true,
        candidatesWithTnved: true,
        requiredMg: 1000,
        availableMg: 300,
      );
      expect(e, isA<AllocationShortage>());
      expect(e.code, 'PERMIT_EXHAUSTED');
      expect(e.missingMg, 700);
    });
  });
}
