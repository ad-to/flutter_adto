import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../version.dart';
import 'sdk_storage.dart';

/// Install sentinel v2 — the SDK's record of the first-launch
/// install registration, in the backup-excluded storage directory.
///
/// What changed from the earlier `.adto_install_tracked` file and why:
///  - `install_attempt_id`: a client idempotency key sent with every attempt
///    of the install POST. The old pending/failed retry was at-least-once
///    with nothing to dedupe on, so a launch that died after the server
///    wrote the row produced a second install. Branch sends a
///    `branch_sdk_request_unique_id`, AppsFlyer a `request_id`; the worker
///    now keys the row on this id and replays return the stored verdict.
///  - `package_first_install_ts`: the package manager's first-install time
///    (Android) / the container creation date (iOS) at the time the sentinel
///    was written. A restored backup that still carries the file is detected
///    because the value no longer matches — the flow starts over instead of
///    silently skipping the install (the directory is also excluded from
///    backup, this is the second line of defence).
///  - `attempt` + `abandoned`: tries are counted (the server stores the
///    count) and the SDK stops trying once the install is [maxAge] old.
///    Retries in the same session (adto_impl.dart) count too, so the limit
///    is an age, not a number of tries.
///  - `referrer_claimed` / `referrer_status` / `referrer_launches`: the Play
///    referrer is re-read on later launches until it is definitive, and the
///    "claimed" flag is written only after the server acknowledged the
///    claim (Adjust's ActivityState install-referrer flag is set only after
///    the sdk_click is sent).
///  - `referrer_sent`: the server has a referrer from this install. A
///    referrer whose status is not final is sent only while it has none.
///  - `asa_owed`: a new install whose Apple Ads token the server is not known
///    to have. Without an app that names the token in `collect`, only such an
///    install sends it. Written once, in the write that starts the first try of
///    a new iOS install ([InstallStateStore.begin]), kept over tries and
///    launches, and settled when the registration ends. Nothing else makes it,
///    so a file of an older version, an update and an install the server lost
///    never have it.
///
/// Pure JSON, best-effort I/O (never throws into app code), test-injectable
/// directory like the other stores. Each write replaces the file in one step
/// (a cut file would read as "no sentinel" and register the install again).
/// Times are written in UTC; older SDKs wrote local time without a zone,
/// which still reads as local.
enum InstallStatus { pending, tracked, failed, abandoned }

class InstallState {
  const InstallState({
    required this.status,
    required this.installAttemptId,
    required this.attempt,
    required this.createdAt,
    this.attemptedAt,
    this.trackedAt,
    this.lastAttemptAt,
    this.lastError,
    this.installId,
    this.packageFirstInstallTs,
    this.referrerClaimed = false,
    this.referrerStatus,
    this.referrerLaunches = 0,
    this.referrerSent = false,
    this.asaClaimed = false,
    this.asaOwed = false,
    this.recoveredFrom,
    this.pluginVersion = packageVersion,
  });

  final InstallStatus status;
  final String installAttemptId;
  final int attempt;

  /// When the install flow first started on this device (attempt 1).
  final DateTime createdAt;
  final DateTime? attemptedAt;
  final DateTime? trackedAt;
  final DateTime? lastAttemptAt;
  final String? lastError;
  final String? installId;
  final int? packageFirstInstallTs;
  final bool referrerClaimed;
  final String? referrerStatus;
  final int referrerLaunches;

  /// The server acknowledged a registration or a claim that carried a
  /// referrer. False in a file written without it.
  final bool referrerSent;

  /// Apple Search Ads token delivered (or not applicable) — same ack-gated
  /// pattern as the referrer, Branch retries the token every open until
  /// obtained.
  final bool asaClaimed;

  /// This SDK saw the install begin, and the server is not known to have its
  /// Apple Ads token. False in a file written without it.
  final bool asaOwed;

  /// The install id the server answered `install_not_found` for; this
  /// registration replaces it.
  final String? recoveredFrom;
  final String pluginVersion;

  static const int version = 2;

  InstallState copyWith({
    InstallStatus? status,
    int? attempt,
    DateTime? attemptedAt,
    DateTime? trackedAt,
    DateTime? lastAttemptAt,
    String? lastError,
    bool clearLastError = false,
    String? installId,
    int? packageFirstInstallTs,
    bool? referrerClaimed,
    String? referrerStatus,
    int? referrerLaunches,
    bool? referrerSent,
    bool? asaClaimed,
    bool? asaOwed,
  }) {
    return InstallState(
      status: status ?? this.status,
      installAttemptId: installAttemptId,
      attempt: attempt ?? this.attempt,
      createdAt: createdAt,
      attemptedAt: attemptedAt ?? this.attemptedAt,
      trackedAt: trackedAt ?? this.trackedAt,
      lastAttemptAt: lastAttemptAt ?? this.lastAttemptAt,
      lastError: clearLastError ? null : (lastError ?? this.lastError),
      installId: installId ?? this.installId,
      packageFirstInstallTs:
          packageFirstInstallTs ?? this.packageFirstInstallTs,
      referrerClaimed: referrerClaimed ?? this.referrerClaimed,
      referrerStatus: referrerStatus ?? this.referrerStatus,
      referrerLaunches: referrerLaunches ?? this.referrerLaunches,
      referrerSent: referrerSent ?? this.referrerSent,
      asaClaimed: asaClaimed ?? this.asaClaimed,
      asaOwed: asaOwed ?? this.asaOwed,
      recoveredFrom: recoveredFrom,
      pluginVersion: pluginVersion,
    );
  }

  Map<String, dynamic> toJson() => {
    'v': version,
    'status': status.name,
    'install_attempt_id': installAttemptId,
    'attempt': attempt,
    'created_at': _utc(createdAt),
    if (attemptedAt != null) 'attempted_at': _utc(attemptedAt!),
    if (trackedAt != null) 'tracked_at': _utc(trackedAt!),
    if (lastAttemptAt != null) 'last_attempt_at': _utc(lastAttemptAt!),
    if (lastError != null) 'last_error': lastError,
    if (installId != null) 'install_id': installId,
    if (packageFirstInstallTs != null)
      'package_first_install_ts': packageFirstInstallTs,
    'referrer_claimed': referrerClaimed,
    if (referrerStatus != null) 'referrer_status': referrerStatus,
    'referrer_launches': referrerLaunches,
    'referrer_sent': referrerSent,
    'asa_claimed': asaClaimed,
    if (asaOwed) 'asa_owed': true,
    if (recoveredFrom != null) 'recovered_from': recoveredFrom,
    'plugin_version': pluginVersion,
  };

  static String _utc(DateTime time) => time.toUtc().toIso8601String();

  /// Null for anything that is not a well-formed v2 sentinel.
  static InstallState? fromJson(Map<String, dynamic> json) {
    if (json['v'] != version) return null;
    final status = InstallStatus.values.cast<InstallStatus?>().firstWhere(
      (s) => s!.name == json['status'],
      orElse: () => null,
    );
    final id = json['install_attempt_id'];
    final createdAt = DateTime.tryParse(json['created_at'] as String? ?? '');
    if (status == null || id is! String || id.isEmpty || createdAt == null) {
      return null;
    }
    DateTime? date(String key) => DateTime.tryParse(json[key] as String? ?? '');
    return InstallState(
      status: status,
      installAttemptId: id,
      attempt: (json['attempt'] as num?)?.toInt() ?? 1,
      createdAt: createdAt,
      attemptedAt: date('attempted_at'),
      trackedAt: date('tracked_at'),
      lastAttemptAt: date('last_attempt_at'),
      lastError: json['last_error'] as String?,
      installId: json['install_id'] as String?,
      packageFirstInstallTs:
          (json['package_first_install_ts'] as num?)?.toInt(),
      referrerClaimed: json['referrer_claimed'] == true,
      referrerStatus: json['referrer_status'] as String?,
      referrerLaunches: (json['referrer_launches'] as num?)?.toInt() ?? 0,
      referrerSent: json['referrer_sent'] == true,
      asaClaimed: json['asa_claimed'] == true,
      asaOwed: json['asa_owed'] == true,
      recoveredFrom: json['recovered_from'] as String?,
      pluginVersion: json['plugin_version'] as String? ?? packageVersion,
    );
  }
}

/// What [InstallStateStore.begin] decided for this launch.
enum InstallDecisionKind {
  /// Run the install registration now (fresh install, or a retry).
  start,

  /// A recent `pending` claim belongs to a try that is probably still in
  /// flight (another isolate, a killed-and-restarted process inside the
  /// claim window): skip it for now.
  inFlight,

  /// The install was registered before.
  alreadyTracked,

  /// The install is [InstallStateStore.maxAge] old and still not
  /// registered: the SDK stopped trying.
  abandoned,
}

class InstallDecision {
  const InstallDecision(this.kind, this.state);
  final InstallDecisionKind kind;
  final InstallState? state;
}

/// RFC 4122 v4 from `Random.secure()` — no dependency needed.
String uuidV4([Random? random]) {
  final r = random ?? Random.secure();
  final b = List<int>.generate(16, (_) => r.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

class InstallStateStore {
  InstallStateStore._internal();
  static final InstallStateStore _instance = InstallStateStore._internal();

  factory InstallStateStore() => _instance;

  static const String fileName = '.adto_install.json';

  /// How long a `pending` claim holds off another try before it is taken to
  /// belong to a try that never finished (the app was closed). The longest
  /// try (the reads, two 15 s posts and a back-off of at most 10 s) ends
  /// within a minute.
  static const Duration pendingClaimTtl = Duration(seconds: 90);

  /// How long after the first try the SDK keeps trying: an install that
  /// old is abandoned client-side and the server never hears about it. An
  /// older SDK abandoned after ten tries instead; such an install younger
  /// than this is tried again.
  static const Duration maxAge = Duration(days: 14);

  /// How many later launches re-read a non-definitive referrer.
  static const int maxReferrerLaunches = 5;

  File? _file;
  InstallState? _current;

  /// [load] found a file that it could not read: a sign of an install that was
  /// here before.
  bool _unreadable = false;

  /// The last write failed, so the file is older than [current].
  bool _unsaved = false;
  Future<Directory> Function()? _directoryProvider;
  Future<Object?> _writes = Future.value();

  /// The in-memory copy after [load] / [begin] (null until then).
  InstallState? get current => _current;

  @visibleForTesting
  Future<void> resetForTest({
    Future<Directory> Function()? directoryProvider,
    bool keepFile = false,
  }) async {
    await _writes;
    _writes = Future.value();
    _file = null;
    _current = null;
    _unsaved = false;
    _directoryProvider = directoryProvider;
    if (directoryProvider != null && !keepFile) {
      final f = File('${(await directoryProvider()).path}/$fileName');
      if (await f.exists()) await f.delete();
    }
  }

  Future<File> _fileRef() async {
    if (_file == null) {
      final dir =
          await (_directoryProvider?.call() ?? SdkStorage().directory());
      _file = File('${dir.path}/$fileName');
    }
    return _file!;
  }

  /// Read the sentinel. [packageFirstInstallTs] (when known) must match the
  /// stored value — a mismatch is a restored backup from a previous install
  /// of the app, treated as "no sentinel" (and the stale file is removed).
  /// Any unreadable file is also "no sentinel": with the idempotency key a
  /// repeated POST is harmless, whereas skipping an install is a lost
  /// attribution.
  Future<InstallState?> load({int? packageFirstInstallTs}) async {
    _unreadable = false;
    _unsaved = false;
    try {
      final file = await _fileRef();
      if (!await file.exists()) return _current = null;
      final decoded = jsonDecode(await file.readAsString());
      final state =
          decoded is Map<String, dynamic>
              ? InstallState.fromJson(decoded)
              : null;
      if (state == null) {
        _unreadable = true;
        return _current = null;
      }
      if (packageFirstInstallTs != null &&
          state.packageFirstInstallTs != null &&
          state.packageFirstInstallTs != packageFirstInstallTs) {
        try {
          await file.delete();
        } catch (_) {}
        return _current = null;
      }
      return _current = state;
    } catch (_) {
      _unreadable = true;
      return _current = null;
    }
  }

  /// Decide what this launch does and claim the attempt (`pending`) when it
  /// should run. [isNewIosInstall]: the phone shows that the app is new on it
  /// (install_classifier.dart); with no saved registration either, the install
  /// gets its `asa_owed` in this same write, so no crash can lose it, and none
  /// when that write fails. [now] is injectable for tests.
  Future<InstallDecision> begin({
    int? packageFirstInstallTs,
    bool isNewIosInstall = false,
    DateTime? now,
  }) async {
    final t = (now ?? DateTime.now()).toUtc();
    // What this process could not save counts more than the older file. What it
    // did save may have changed there since: another isolate writes it too.
    final last = _current;
    final existing =
        _unsaved &&
                last != null &&
                (packageFirstInstallTs == null ||
                    last.packageFirstInstallTs == null ||
                    last.packageFirstInstallTs == packageFirstInstallTs)
            ? last
            : await load(packageFirstInstallTs: packageFirstInstallTs);
    if (existing == null) {
      var fresh = InstallState(
        status: InstallStatus.pending,
        installAttemptId: uuidV4(),
        attempt: 1,
        createdAt: t,
        attemptedAt: t,
        packageFirstInstallTs: packageFirstInstallTs,
        asaOwed: isNewIosInstall && !_unreadable,
      );
      // The next launch must know of this try before it reads the token by
      // default: on some iOS versions only the first one may (adto_impl.dart).
      if (!await _persist(fresh) && fresh.asaOwed) {
        fresh = fresh.copyWith(asaOwed: false);
        _current = fresh;
      }
      return InstallDecision(InstallDecisionKind.start, fresh);
    }
    switch (existing.status) {
      case InstallStatus.tracked:
        return InstallDecision(InstallDecisionKind.alreadyTracked, existing);
      case InstallStatus.abandoned:
        // Given up by an older SDK after ten tries: tried again while young.
        return _retry(existing, t);
      case InstallStatus.pending:
        final attemptedAt = existing.attemptedAt;
        if (attemptedAt != null &&
            t.difference(attemptedAt) < pendingClaimTtl &&
            !t.isBefore(attemptedAt)) {
          return InstallDecision(InstallDecisionKind.inFlight, existing);
        }
        // The claim outlived any try: the app was closed before an answer.
        return _retry(existing.copyWith(lastError: 'interrupted'), t);
      case InstallStatus.failed:
        return _retry(existing, t);
    }
  }

  /// The server no longer knows [lostInstallId] (a database restore,
  /// a retention purge, a build pointed at a fresh database). Reset the
  /// sentinel so the next registration runs with a NEW attempt id, names the
  /// lost id as `recovered_from` and reports `install_state: reinstall`; the
  /// server never fingerprints it. A second signal for the same id is a
  /// no-op. Returns whether a recovery was started.
  Future<bool> beginRecovery(String lostInstallId, {DateTime? now}) async {
    final existing = _current ?? await load();
    if (existing?.recoveredFrom == lostInstallId) return false;
    final t = (now ?? DateTime.now()).toUtc();
    await _persist(
      InstallState(
        status: InstallStatus.failed,
        installAttemptId: uuidV4(),
        attempt: 0,
        createdAt: t,
        packageFirstInstallTs: existing?.packageFirstInstallTs,
        referrerClaimed: existing?.referrerClaimed ?? false,
        referrerStatus: existing?.referrerStatus,
        recoveredFrom: lostInstallId,
      ),
    );
    return true;
  }

  Future<InstallDecision> _retry(InstallState existing, DateTime now) async {
    if (now.difference(existing.createdAt) >= maxAge) {
      final gone =
          existing.status == InstallStatus.abandoned
              ? existing
              : existing.copyWith(
                status: InstallStatus.abandoned,
                lastAttemptAt: now,
              );
      if (!identical(gone, existing)) await _persist(gone);
      return InstallDecision(InstallDecisionKind.abandoned, gone);
    }
    final next = existing.copyWith(
      status: InstallStatus.pending,
      attempt: existing.attempt + 1,
      attemptedAt: now,
    );
    await _persist(next);
    return InstallDecision(InstallDecisionKind.start, next);
  }

  /// The server accepted the install. [asaClaimed]: with its Apple Ads token.
  /// [asaOpen]: without it, or it is not known, and the token was wanted; a new
  /// install then still owes it.
  Future<InstallState?> markTracked({
    required String? installId,
    required bool referrerClaimed,
    String? referrerStatus,
    bool referrerSent = false,
    bool asaClaimed = false,
    bool asaOpen = false,
    DateTime? now,
  }) async {
    final s = _current;
    if (s == null) return null;
    final next = s.copyWith(
      status: InstallStatus.tracked,
      trackedAt: now ?? DateTime.now(),
      installId: installId,
      referrerClaimed: referrerClaimed,
      referrerStatus: referrerStatus,
      referrerSent: referrerSent,
      asaClaimed: asaClaimed || s.asaClaimed,
      asaOwed: s.asaOwed && asaOpen,
      clearLastError: true,
    );
    await _persist(next);
    return next;
  }

  /// The try failed for [reason] (install_failure.dart): a later try, in
  /// this session or a later launch, reports it as `previous_error`.
  Future<InstallState?> markFailed(String reason, {DateTime? now}) async {
    final s = _current;
    if (s == null) return null;
    final next = s.copyWith(
      status: InstallStatus.failed,
      lastAttemptAt: now ?? DateTime.now(),
      lastError: reason.length > 512 ? reason.substring(0, 512) : reason,
    );
    await _persist(next);
    return next;
  }

  /// Ack-gated: call only after the server returned 200 for the claim (or
  /// 404 — nothing left to upgrade).
  Future<InstallState?> markReferrerClaimed(String? status) async {
    final s = _current;
    if (s == null) return null;
    final next = s.copyWith(referrerClaimed: true, referrerStatus: status);
    await _persist(next);
    return next;
  }

  /// Ack-gated like [markReferrerClaimed], for a referrer whose status is
  /// not final: it does not go again, and the question stays open.
  Future<InstallState?> markReferrerSent() async {
    final s = _current;
    if (s == null) return null;
    final next = s.copyWith(referrerSent: true);
    await _persist(next);
    return next;
  }

  Future<InstallState?> bumpReferrerLaunches() async {
    final s = _current;
    if (s == null) return null;
    final next = s.copyWith(referrerLaunches: s.referrerLaunches + 1);
    await _persist(next);
    return next;
  }

  /// The server has the Apple Ads token of the registration
  /// [installAttemptId], or no longer knows that install. Nothing changes when
  /// another registration has taken its place since.
  Future<InstallState?> markAsaClaimed(String installAttemptId) async {
    final s = _current;
    if (s == null || s.installAttemptId != installAttemptId) return s;
    final next = s.copyWith(asaClaimed: true, asaOwed: false);
    await _persist(next);
    return next;
  }

  /// Writes run one at a time, in the order asked for. Best effort: whether it
  /// was saved, and the in-memory state drives this process either way.
  Future<bool> _persist(InstallState state) {
    _current = state;
    final result = _writes.then((_) async {
      try {
        await writeAtomically(await _fileRef(), jsonEncode(state.toJson()));
        _unsaved = false;
      } catch (_) {
        _unsaved = true;
      }
      return !_unsaved;
    });
    _writes = result;
    return result;
  }
}
