/// Where the app's Info.plist lets Apple send copies of its ad reports
/// (SKAdNetwork and AdAttributionKit). The words are the server's.
///
/// Only the word leaves the phone or reaches a log, never another address.
enum AdReportEndpoint {
  /// Both keys have the address of AdTo.
  adto,

  /// One key has the address of AdTo. The other one is missing or has another
  /// address.
  partial,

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

  /// Apple uses only the domain of the address. So AdTo's is every https
  /// address on adto.app or a host below it, whatever else is in it.
  static final _adto = RegExp(
    r'^\s*https://([a-z0-9_-]+\.)*adto\.app(:\d+)?([/?#].*)?\s*$',
    caseSensitive: false,
  );

  /// What the texts under [keys] say. A blank one counts as missing.
  static AdReportEndpoint of(Map<String, String> infoPlist) {
    final found = [
      for (final key in keys)
        if (!_isMissing(infoPlist[key])) _adto.hasMatch(infoPlist[key]!),
    ];
    if (found.isEmpty) return none;
    if (!found.contains(true)) return other;
    return found.length == keys.length && !found.contains(false)
        ? adto
        : partial;
  }

  static bool _isMissing(String? text) => text == null || text.trim().isEmpty;

  /// What the developer can do so that AdTo gets the reports. Null when it
  /// gets all of them.
  static String? hint(Map<String, String> infoPlist) {
    switch (of(infoPlist)) {
      case adto:
        return null;
      case partial:
        final key = keys.firstWhere(
          (key) => !_adto.hasMatch(infoPlist[key] ?? ''),
        );
        return _isMissing(infoPlist[key])
            ? "Apple's ad reports reach AdTo only in part: one of the two lines "
                'is not in ios/Runner/Info.plist. Paste it there, at the top '
                'level:\n\n'
                '${_lines([key])}\n\n'
                "Then build the app again. If you don't want these reports, "
                'turn them off in the AdTo dashboard.'
            : "Apple's ad reports reach AdTo only in part: ios/Runner/Info.plist "
                'has another address under $key, so another tool gets these '
                'reports. To send them to AdTo, have this line there instead. '
                "That stops that tool's reports:\n\n"
                '${_lines([key])}\n\n'
                'Then build the app again. To keep the other tool, leave its '
                'address there. This hint ends when you turn the reports off in '
                'the AdTo dashboard.';
      case other:
        return "Apple's ad reports go to another tool: ios/Runner/Info.plist "
            "has another address than AdTo's. To send them to AdTo, have these "
            "lines there instead, at the top level. That stops that tool's "
            'reports:\n\n'
            '${_lines(keys)}\n\n'
            'Then build the app again. To keep the other tool, turn these '
            'reports off in the AdTo dashboard.';
      case none:
        return "Apple's ad reports do not reach AdTo yet: ios/Runner/Info.plist "
            'does not name its address. Paste these lines there, at the top '
            'level:\n\n'
            '${_lines(keys)}\n\n'
            "Then build the app again. If you don't want these reports, turn "
            'them off in the AdTo dashboard.';
    }
  }

  static String _lines(List<String> keys) => [
    for (final key in keys) '<key>$key</key>\n<string>$address</string>',
  ].join('\n');
}
