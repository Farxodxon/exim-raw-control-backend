/// BYuD (deklaratsiya) raqamini tekshirish va tahlil qilish.

/// Tahlil natijasi: normallashgan raqam, bojxona posti kodi va sana.
class DeclarationNumber {
  const DeclarationNumber({
    required this.normalized,
    required this.postCode,
    required this.date,
  });

  /// Barcha bo'shliqlar olib tashlangan raqam.
  final String normalized;

  /// Raqam boshidagi 5 xonali bojxona posti kodi.
  final String postCode;

  /// Raqam tarkibidagi haqiqiy sana.
  final DateTime date;
}

final RegExp _declarationPattern = RegExp(
  r'^([0-9]{5})/([0-9]{2})\.([0-9]{2})\.([0-9]{4})/([0-9]{7})$',
);

final RegExp _whitespacePattern = RegExp(r'\s+');

/// [input] dan barcha bo'shliqlarni olib tashlab, BYuD formatini tekshiradi.
///
/// Format: `26003/22.06.2026/0051840`
/// (`^[0-9]{5}/[0-9]{2}\.[0-9]{2}\.[0-9]{4}/[0-9]{7}$`).
/// Sana haqiqiy kalendar sanasi bo'lishi shart (masalan, `31.02` rad etiladi).
/// Noto'g'ri bo'lsa `null` qaytaradi.
DeclarationNumber? parseDeclarationNumber(String? input) {
  if (input == null) return null;
  final normalized = input.replaceAll(_whitespacePattern, '');
  final match = _declarationPattern.firstMatch(normalized);
  if (match == null) return null;

  final day = int.parse(match.group(2)!);
  final month = int.parse(match.group(3)!);
  final year = int.parse(match.group(4)!);
  if (month < 1 || month > 12 || day < 1 || day > 31) return null;

  final date = DateTime.utc(year, month, day);
  if (date.year != year || date.month != month || date.day != day) {
    return null;
  }

  return DeclarationNumber(
    normalized: normalized,
    postCode: match.group(1)!,
    date: date,
  );
}
