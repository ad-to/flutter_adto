import 'dart:collection';

/// Decides whether an incoming link URL is a NEW open or a repeat delivery
///. Replaces the earlier 10 s window for the cold-start link.
///
/// Two repeat shapes exist:
///  - the cold-start URL: delivered by `getInitialLink` AND `uriLinkStream`
///    (app_links keeps the launch link and replays it on the stream as soon
///    as Dart listens, which can be before `getInitialLink` answers), and
///    returned by `getInitialLink()` for the whole process (so a host app
///    calling it on a later screen must not re-log the click). Branch marks
///    the intent `branch_used`, AppsFlyer sets `af_consumed`: once per
///    process, no window. A URL the stream already delivered in this
///    process is the same open when `getInitialLink` returns it, however
///    late (app_links also reports the first link of a process as its
///    initial one when the app was started without one).
///  - an identical URL delivered twice within seconds by the two iOS entry
///    points (UIScene vs AppDelegate) or the Android double delivery: a
///    short window.
///
/// Pure (clock injectable) so the rules are unit-testable.
class LinkDeduper {
  LinkDeduper({this.window = const Duration(seconds: 10)});

  /// How long an identical stream delivery counts as the same open.
  final Duration window;

  /// How many stream deliveries are remembered for the cold-start check.
  static const int _maxDelivered = 100;

  // app_links keeps the first platform link for the whole process,
  // even after it falls out of both short-lived caches.
  String? _firstStreamLink;
  final Set<String> _consumedInitial = <String>{};
  final Map<String, DateTime> _recent = <String, DateTime>{};
  final LinkedHashSet<String> _delivered = LinkedHashSet<String>();

  /// Whether [key] (the URL) should be processed. [initial] marks the
  /// cold-start delivery (`getInitialLink`).
  bool shouldProcess(
    String key, {
    required bool initial,
    bool inApp = false,
    DateTime? now,
  }) {
    final t = now ?? DateTime.now();
    _recent.removeWhere((_, seen) => t.difference(seen) > window);
    if (initial) {
      if (!_consumedInitial.add(key)) return false; // once per process
      // The stream delivered it first: the same open.
      if (_firstStreamLink == key ||
          _delivered.contains(key) ||
          _recent.containsKey(key)) {
        return false;
      }
      _recent[key] = t;
      return true;
    }
    if (!inApp) _firstStreamLink ??= key;
    _remember(key);
    if (_recent.containsKey(key)) return false; // echo inside the window
    _recent[key] = t;
    return true;
  }

  void _remember(String key) {
    _delivered
      ..remove(key)
      ..add(key);
    while (_delivered.length > _maxDelivered) {
      _delivered.remove(_delivered.first);
    }
  }

  /// Whether [key] was already consumed as the cold-start link.
  bool wasConsumedInitial(String key) => _consumedInitial.contains(key);
}
