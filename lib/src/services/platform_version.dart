/// Major iOS version from `Platform.operatingSystemVersion` ("Version 17.5
/// (Build 21F79)"); 0 when it cannot be parsed. Pure, for the pasteboard
/// gates (iOS 15+ reads, iOS 16+ system alert, iOS 16+ UIPasteControl).
int iosMajorVersion(String operatingSystemVersion) {
  final m = RegExp(
    r'(?:Version\s+)?(\d{1,3})(?:\.\d+)*',
  ).firstMatch(operatingSystemVersion.trim());
  if (m == null) return 0;
  return int.tryParse(m.group(1)!) ?? 0;
}

/// Whether reading the AdServices attribution token on this iOS version
/// resets the SKAdNetwork 4 conversion values the app has set before. Kochava
/// and Singular found it in August 2023; Apple says iOS 16.6 fixes it.
/// Conversion values of that kind exist from iOS 16.1.
bool attributionTokenResetsConversionValues(String operatingSystemVersion) {
  final m = RegExp(r'(\d{1,3})\.(\d{1,3})').firstMatch(operatingSystemVersion);
  if (m == null || m.group(1) != '16') return false;
  final minor = int.parse(m.group(2)!);
  return minor >= 1 && minor < 6;
}
