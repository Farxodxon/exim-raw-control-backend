import 'package:exim_raw_backend/tnved_match.dart';
import 'package:test/test.dart';

void main() {
  group('normalizeTnved', () {
    test('NULL va bo\'shtirnoq null qaytaradi', () {
      expect(normalizeTnved(null), isNull);
      expect(normalizeTnved(''), isNull);
      expect(normalizeTnved('   '), isNull);
    });
    test('bo\'shliq, nuqta va tire olib tashlanadi', () {
      expect(normalizeTnved('3305 9000 09'), '3305900009');
      expect(normalizeTnved('33.0590.0009'), '3305900009');
      expect(normalizeTnved('33-05-9000-09'), '3305900009');
    });
    test('faqat raqamlar o\'zgarmas qoladi', () {
      expect(normalizeTnved('3305900009'), '3305900009');
    });
  });

  group('tnvedMatchesPermit', () {
    test('product TNVED NULL/bo\'sh -> mos emas', () {
      expect(tnvedMatchesPermit(null, ['3305900009']), isFalse);
      expect(tnvedMatchesPermit('', ['3305900009']), isFalse);
      expect(tnvedMatchesPermit('   ', ['3305900009']), isFalse);
    });
    test('bo\'sh ruxsatnomada mos emas', () {
      expect(tnvedMatchesPermit('3305900009', <String?>[]), isFalse);
      expect(tnvedMatchesPermit('3305900009', [null, '']), isFalse);
    });
    test('aniq tenglik (normalizatsiya bilan)', () {
      expect(tnvedMatchesPermit('3305 9000 09', ['3305900009']), isTrue);
      expect(tnvedMatchesPermit('33.0590.0009', ['33-05-9000-09']), isTrue);
    });
    test('mos emas', () {
      expect(tnvedMatchesPermit('3305900009', ['3305900010']), isFalse);
      expect(
          tnvedMatchesPermit('1234567890', ['3305900009', '3305900010']),
          isFalse);
    });
    test('kod ruxsatnomada ko\'p qatrada bor', () {
      expect(
          tnvedMatchesPermit(
              '3305900009', ['1111111111', '3305900009', '2222222222']),
          isTrue);
      expect(
          tnvedMatchesPermit('33 05 90 00 09', ['111', '3305900009', '222']),
          isTrue);
    });
  });
}
