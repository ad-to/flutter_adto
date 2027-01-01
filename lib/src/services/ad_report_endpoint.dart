/// Where the app's Info.plist lets Apple send copies of its ad reports
/// (SKAdNetwork and AdAttributionKit). The words are the server's.
///
/// Only the word leaves the phone or reaches a log, never another address.
enum AdReportEndpoint {
  /// At least one key has the address of AdTo.
  adto,

  /// A key has an address, and none has that of AdTo.
  other,

  /// Neither key has one.
  none;

  /// Apple's two keys, at the top level of the Info.plist: the first is for
  /// SKAdNetwork, the second for AdAttributionKit.
  static const keys = [
    'NSAdvertisingAttributionReportEndpoint',
    'AttributionCopyEndpoint',
  ];
  static const address = 'https://adto.app';

  /// What the texts under [keys] say. A blank one counts as missing.
  static AdReportEndpoint of(Map<String, String> infoPlist) {
    final found = [
      for (final key in keys)
        if (infoPlist[key]?.trim().isNotEmpty ?? false) infoPlist[key]!,
    ];
    if (found.isEmpty) return none;
    return found.any(_isAdto) ? adto : other;
  }

  /// Also with a slash at the end or capital letters. Nothing else may differ.
  static bool _isAdto(String text) {
    final lower = text.toLowerCase();
    return lower == address || lower == '$address/';
  }

  /// What the developer can do so that AdTo gets the reports. Null when it
  /// does.
  String? get hint => switch (this) {
    adto => null,
    none =>
      "Apple's ad reports do not reach AdTo yet: ios/Runner/Info.plist does not "
          'name its address. Paste these lines there, at the top level:\n\n'
          '$_lines\n\n'
          "Then build the app again. If you don't want these reports, turn them "
          'off in the AdTo dashboard.',
    other =>
      "Apple's ad reports go to another tool: ios/Runner/Info.plist has another "
          "address than AdTo's. To send them to AdTo, have these lines there "
          "instead, at the top level. That stops that tool's reports:\n\n"
          '$_lines\n\n'
          'Then build the app again. To keep the other tool, turn these reports '
          'off in the AdTo dashboard.',
  };

  static final _lines = [
    for (final key in keys) '<key>$key</key>\n<string>$address</string>',
  ].join('\n');
}
