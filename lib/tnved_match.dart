// TNVED kodi moslashuvi: faqat raqamlar qoldiriladi, keyin aniq tenglik.
String? normalizeTnved(String? value) {
  if (value == null) return null;
  final digits = value.replaceAll(RegExp(r'[^0-9]'), '');
  return digits.isEmpty ? null : digits;
}

bool tnvedMatchesPermit(String? productTnved, Iterable<String?> permitTnveds) {
  final product = normalizeTnved(productTnved);
  if (product == null) return false;
  return permitTnveds.any((permit) => normalizeTnved(permit) == product);
}
