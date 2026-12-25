import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'sdk_storage.dart';

/// Persisted SDK identity/preferences: the tenant's customer id set
/// by `identify()` (stamped onto later events until logout or opt-out), the
/// `enabled` flag (`setEnabled`) that stops all collection while false, the
/// install id, the link that last opened the app, and the day of the last
/// device ping.
///
/// Same file-per-fact pattern as the install sentinel: a JSON file in the
/// SDK's backup-excluded storage directory ([SdkStorage] — a
/// restored backup must not resurrect another install's customer id),
/// best-effort except when saving a denial. A file that exists but can't be
/// read, or that names no choice because it is damaged, turns collection off
/// and is left as it is (see [SdkStateStore.unreadable]).
/// The AdTo link that last opened the app, stamped on every later
/// event so the server can credit a re-engagement.
class LastOpen {
  const LastOpen({
    required this.slug,
    this.clickId,
    required this.openedAt,
    this.clockGapMs,
  });

  final String slug;
  final String? clickId;

  /// When the link opened the app, on the phone's clock.
  final DateTime openedAt;

  /// The server's clock minus the phone's when the link opened the app, in
  /// milliseconds (ServerClock); null when no answer had told it yet.
  final int? clockGapMs;

  Map<String, Object?> toJson() => {
    'slug': slug,
    if (clickId != null) 'click_id': clickId,
    'opened_at': openedAt.toUtc().toIso8601String(),
    if (clockGapMs != null) 'clock_gap_ms': clockGapMs,
  };

  static LastOpen? fromJson(Object? json) {
    if (json is! Map) return null;
    final slug = json['slug'];
    final at = DateTime.tryParse(_string(json['opened_at']) ?? '');
    if (slug is! String || slug.isEmpty || at == null) return null;
    return LastOpen(
      slug: slug,
      clickId: validClickId(json['click_id']),
      openedAt: at,
      clockGapMs:
          json['clock_gap_ms'] is int ? json['clock_gap_ms'] as int : null,
    );
  }
}

String? _string(Object? value) => value is String ? value : null;

/// The top-level `enabled` of a state file that does not parse, or null. A
/// write cut short keeps the start of what it was writing, so this is that
/// write's choice. The text is walked, so that a key in a nested value or
/// inside a string is never taken, and only an object is looked into.
bool? _savedChoice(String text) {
  if (!RegExp(r'^\s*\{').hasMatch(text)) return null;
  // Each string (one cut short runs to the end) and bracket, in order.
  final token = RegExp(r'"[^"\\]*(?:\\[\s\S][^"\\]*)*"?|[{}\[\]]');
  final value = RegExp(r'\s*:\s*(true|false)');
  var depth = 0;
  for (final match in token.allMatches(text)) {
    switch (match.group(0)) {
      case '{' || '[':
        depth++;
      case '}' || ']':
        // The object is over: what trails it is not part of it.
        if (--depth == 0) return null;
      case '"enabled"' when depth == 1:
        final choice = value.matchAsPrefix(text, match.end)?.group(1);
        if (choice != null) return choice == 'true';
    }
  }
  return null;
}

/// A click id as the server writes it (`CLICK_ID_RE` in the server's
/// util.ts), or null. A link's malformed `adto_click` is never kept
/// or sent; the server once refused every event that named one.
String? validClickId(Object? id) =>
    id is String && RegExp(r'^[A-Za-z0-9_-]{8,32}$').hasMatch(id) ? id : null;

class SdkStateStore {
  SdkStateStore._internal();
  static final SdkStateStore _instance = SdkStateStore._internal();

  factory SdkStateStore() => _instance;

  static const String _stateFileName = '.adto_sdk_state.json';

  /// Its presence records a logout made while the state could not be read.
  static const String _logoutFileName = '.adto_logout.json';

  File? _file;
  String? _customerId;
  bool? _enabled;
  bool _unreadable = false;
  bool _corrupt = false;
  bool _logoutPending = false;
  bool _legacyContext = false;

  /// Moves on every [setEnabled], so a read that was under way can't undo it.
  int _answers = 0;

  /// A yes came while the choice was unread: no read is applied after it.
  bool _answeredUnread = false;
  String? _installId;
  String? _lastIdentify;
  LastOpen? _lastOpen;
  String? _pingDay;
  Future<void>? _loading;
  bool _loaded = false;
  Future<void> _writes = Future.value();

  /// Getters read the in-memory copy: call [load] (initialize does) first.
  String? get customerId => _customerId;

  /// Collection consent: the app's last `setEnabled` choice, which survives
  /// restarts; until it made one, [defaultEnabled] (`AdtoConfig.enabled`).
  /// False while [unreadable].
  bool get enabled => !_unreadable && (_enabled ?? defaultEnabled);

  /// Activity is ignored: an explicit opt-out, or a saved choice that can't
  /// be read and may be one. A false default waits for the choice instead.
  bool get denied => _unreadable || _enabled == false;

  /// A state file exists but its choice could not be read, so the saved
  /// choice is unknown. Nothing is written over it until [setEnabled] gives a
  /// fresh answer; the next app start, or [reload], reads it again.
  bool get unreadable => _unreadable;

  /// [unreadable] because the file is damaged, not because reading it failed.
  bool get corrupt => _unreadable && _corrupt;

  /// `AdtoConfig.enabled`, set by initialize.
  bool defaultEnabled = true;

  /// The install verdict's id, persisted after the first-launch install
  /// POST so later launches can stamp event batches and app-opens
  /// without a server round-trip.
  String? get installId => _installId;

  /// Fingerprint of the last identify event queued for [customerId], so a
  /// repeat identify with unchanged fields is skipped.
  String? get lastIdentify => _lastIdentify;

  /// The link that last opened the app (null until one did).
  LastOpen? get lastOpen => _lastOpen;

  /// The UTC day ('YYYY-MM-DD') of the last device ping the server took. It
  /// keeps one row per device per day, so one ping a day is enough.
  String? get pingDay => _pingDay;

  @visibleForTesting
  Future<void> resetForTest({
    Future<Directory> Function()? directoryProvider,
    bool simulateRestart = false,
  }) async {
    _file = null;
    _customerId = null;
    _enabled = null;
    _unreadable = false;
    _corrupt = false;
    _logoutPending = false;
    _legacyContext = false;
    _answeredUnread = false;
    defaultEnabled = true;
    _installId = null;
    _lastIdentify = null;
    _lastOpen = null;
    _pingDay = null;
    _loading = null;
    _loaded = false;
    await _writes;
    _writes = Future.value();
    if (directoryProvider != null) {
      final dir = await directoryProvider();
      _file = File('${dir.path}/$_stateFileName');
      // A simulated restart keeps the file and leaves it for load() to read.
      if (simulateRestart) return;
      _loaded = true;
      _loading = Future.value(); // the test dir starts empty by definition
      for (final file in [_file!, await _logoutRef()]) {
        if (await file.exists()) await file.delete();
      }
    }
  }

  Future<File> _fileRef() async {
    if (_file == null) {
      final dir = await SdkStorage().directory();
      _file = File('${dir.path}/$_stateFileName');
    }
    return _file!;
  }

  /// Beside the state file.
  Future<File> _logoutRef() async {
    final path = (await _fileRef()).path;
    final folder = path.substring(0, path.length - _stateFileName.length);
    return File('$folder$_logoutFileName');
  }

  /// Read the persisted state once per process. Concurrent callers share
  /// one read, so a setter racing the first load can't be overwritten by it.
  Future<void> load() =>
      _loading ??= _read().whenComplete(() => _loaded = true);

  /// Read an [unreadable] state again. True if this read made it readable;
  /// false if it still can't be read, or the app answered first. [onApplied]
  /// runs as what was read takes effect, before anything else can see it.
  Future<bool> reload({void Function()? onApplied}) async =>
      _unreadable && !_answeredUnread && await _read(onApplied: onApplied);

  /// The app is saying yes over an unreadable choice, and owes the deletion of
  /// what was stored before the yes is saved. A saved yes, read now or later
  /// in this process, must not turn collection on in its place.
  void answerUnreadable() => _answeredUnread = true;

  Future<bool> _read({void Function()? onApplied}) async {
    final answers = _answers;
    var loggedOut = false;
    var failed = false;
    List<int>? bytes;
    try {
      // A folder that can't be resolved is a failed read, whatever it
      // throws: it says nothing about what is saved there.
      final file = await _fileRef();
      loggedOut = await _logoutRecorded();
      // No exists() check first: it also answers false when the file can't
      // be looked at, which must not pass for "nothing saved". Bytes, so
      // that text cut inside a character is damage, not a failed read.
      try {
        bytes = await file.readAsBytes();
      } on PathNotFoundException {
        // Nothing saved.
      }
    } catch (_) {
      failed = true;
    }
    if (answers != _answers || _answeredUnread) return false;
    if (failed) {
      _unreadable = true;
      _corrupt = false;
    } else if (bytes == null) {
      _unreadable = false;
    } else {
      _restore(bytes, loggedOut: loggedOut || _logoutPending);
    }
    if (_unreadable) {
      // A logout the storage could not take when it was made.
      if (_logoutPending) await _serialized(_writeLogout);
      return false;
    }
    onApplied?.call();
    // Save the state without the customer who logged out.
    if (loggedOut || _logoutPending) await _persist();
    return true;
  }

  /// Take the state from [bytes], in one step so no caller sees half of it.
  void _restore(List<int> bytes, {required bool loggedOut}) {
    // Leniently, so that a bad byte does not pass for text that doesn't parse:
    // the choice is searched for only where the JSON itself is broken. A
    // byte-order mark is not part of it.
    final text = utf8
        .decode(bytes, allowMalformed: true)
        .replaceFirst(RegExp('^\uFEFF+'), '');
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      final choice = _savedChoice(text);
      _unreadable = choice == null;
      _corrupt = choice == null;
      if (choice == null) return;
      _enabled = choice;
      // The damaged file may still hold the customer: rewrite it under a no.
      _legacyContext = _enabled == false;
      return;
    }
    if (decoded is! Map<String, dynamic> ||
        (decoded.containsKey('enabled') && decoded['enabled'] is! bool)) {
      _unreadable = true;
      _corrupt = true;
      return;
    }
    _unreadable = false;
    _enabled = decoded['enabled'] as bool?;
    if (denied) {
      // Never restore customer context saved by older SDKs under denial.
      _legacyContext =
          decoded.containsKey('customer_id') ||
          decoded.containsKey('last_identify') ||
          decoded.containsKey('last_open');
    } else {
      if (!loggedOut) {
        _customerId = _string(decoded['customer_id']);
        _lastIdentify = _string(decoded['last_identify']);
      }
      _lastOpen = LastOpen.fromJson(decoded['last_open']);
    }
    _installId = _string(decoded['install_id']);
    _pingDay = _string(decoded['ping_day']);
  }

  /// Whether a logout is recorded. The marker is read, not asked about:
  /// exists() also answers false when it can't be looked at. Only a missing
  /// one means no logout, so that the customer can't come back by mistake.
  Future<bool> _logoutRecorded() async {
    final marker = await _logoutRef();
    try {
      await marker.readAsBytes();
    } on PathNotFoundException {
      return false;
    } catch (_) {}
    return true;
  }

  /// Record a logout made while the state is [unreadable], or a denial that
  /// could not be saved: the state file, which holds the choice, is left alone. The next read that succeeds drops
  /// the customer. If even this can't be written (no storage directory), it
  /// is kept for this process.
  Future<void> recordLogout() {
    _logoutPending = true;
    return _serialized(_writeLogout);
  }

  Future<void> _writeLogout() async {
    try {
      final marker = await _logoutRef();
      final temp = File('${marker.path}.tmp');
      await temp.writeAsString('{}', flush: true);
      await temp.rename(marker.path);
    } catch (_) {}
  }

  /// Remove pre-upgrade context without rewriting every saved denial.
  Future<void> clearLegacyContext() async {
    if (!_legacyContext) return;
    await _persist(denial: true);
    _legacyContext = false;
  }

  /// Set the customer id; [identifyKey] is the fingerprint of the identify
  /// event queued with it (null when none was queued, e.g. on logout).
  Future<void> setCustomerId(String? customerId, {String? identifyKey}) async {
    if (!_loaded) await load();
    if (denied) return;
    _customerId = customerId;
    _lastIdentify = identifyKey;
    await _persist();
  }

  /// Compare and update together so overlapping calls see each other.
  Future<bool> setEnabled(bool enabled) async {
    // After initialization the choice must take effect before the first
    // await, including for a tracking call in the same event-loop turn.
    if (!_loaded) await load();
    final changed = this.enabled != enabled;
    _answers++;
    // After an unreadable read this writes a file without `install_id` or
    // `ping_day`, which were never parsed. The install sentinel still has the
    // install id, and the cost is at most one extra device ping.
    _unreadable = false;
    _enabled = enabled;
    // The atomic replacement records the denial without customer fields.
    // Keep memory intact until that replacement succeeds.
    await _persist(denial: !enabled);
    if (!enabled) {
      _customerId = null;
      _lastIdentify = null;
      _lastOpen = null;
    }
    return changed;
  }

  Future<void> setInstallId(String? installId) async {
    await load();
    if (_installId == installId) return;
    _installId = installId;
    await _persist();
  }

  /// The server took a device ping on [day] (UTC, 'YYYY-MM-DD').
  Future<void> setPingDay(String day) async {
    await load();
    if (_pingDay == day) return;
    _pingDay = day;
    await _persist();
  }

  /// Remember the link that just opened the app.
  Future<void> setLastOpen(LastOpen open) async {
    if (!_loaded) await load();
    if (denied) return;
    _lastOpen = open;
    await _persist();
  }

  /// The server refused [refused] (404 or 410: a paused, expired,
  /// deleted or unknown link), so the open before it, [previous], stands
  /// again, unless a newer open has replaced [refused] meanwhile.
  Future<void> undoLastOpen(LastOpen refused, LastOpen? previous) async {
    await load();
    if (!identical(_lastOpen, refused)) return;
    _lastOpen = previous;
    await _persist();
  }

  /// Run [action] after the writes already queued.
  Future<void> _serialized(Future<void> Function() action) {
    final done = _writes.then((_) => action());
    // A failed denial must not poison subsequent writes.
    _writes = done.catchError((Object _) {});
    return done;
  }

  /// Writes run one at a time, and each writes the state as it is when it
  /// runs, so the last one leaves the latest state. Each goes to a
  /// temporary file that is then renamed over the state file: the rename is
  /// atomic, so two writes close together, or a process killed mid-write,
  /// never leave a mixed or truncated file that would lose the consent
  /// choice, the customer id or the install id.
  Future<void> _persist({bool denial = false}) {
    return _serialized(() async {
      // The file may hold a denial this process could not read.
      if (_unreadable) return;
      try {
        await _write();
      } catch (_) {
        if (denial) await _write(); // Retry once before reporting failure.
      }
    });
  }

  Future<void> _write() async {
    final file = await _fileRef();
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(
      jsonEncode({
        // First, so that a damaged file is more likely to keep it.
        if (_enabled != null) 'enabled': _enabled,
        if (!denied && _customerId != null) 'customer_id': _customerId,
        if (_installId != null) 'install_id': _installId,
        if (!denied && _lastIdentify != null) 'last_identify': _lastIdentify,
        if (!denied && _lastOpen != null) 'last_open': _lastOpen!.toJson(),
        if (_pingDay != null) 'ping_day': _pingDay,
      }),
      flush: true,
    );
    await temp.rename(file.path);
    // The saved state no longer names a customer who logged out.
    _logoutPending = false;
    try {
      await (await _logoutRef()).delete();
    } on FileSystemException {
      // No logout was recorded.
    }
  }
}
