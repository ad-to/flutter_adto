import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'install_state_store.dart' show uuidV4;
import 'sdk_storage.dart';

/// What the server said about one batch.
enum EventSendOutcome {
  /// Accepted: the batch leaves the queue.
  sent,

  /// Transient failure (network, 5xx, 401/408/429): the batch stays at the
  /// head and is retried on the next tick.
  retry,

  /// Rejected for good (other 4xx — malformed events): the batch is
  /// discarded so it can never wedge the queue head (Branch drops 400–451).
  drop,
}

/// Sends one batch of queued events.
typedef EventBatchSender =
    Future<EventSendOutcome> Function(List<Map<String, Object?>> batch);

/// Durable post-install event queue.
///
/// Events (identify / lead / conversion / custom) are appended to a JSONL
/// file in the SDK's backup-excluded storage directory (see
/// [SdkStorage]) and delivered in batches to POST /api/v1/events. Constants
/// follow values battle-tested by comparable SDKs: flush at 20
/// events or every 30 s, at most 1000 queued events, batches of 100, 32 KB
/// ceiling per serialized event. Delivery is at-least-once; a failed batch
/// stays at the head of the queue for the next tick unless the server
/// rejected it for good ([EventSendOutcome.drop]).
///
/// Each event is stamped with a `client_event_id` when it is queued and
/// persisted with it, so a resend is byte-identical and the server stores it
/// once. Events older than [eventTtl] (by `client_timestamp`) are dropped
/// unsent: the server deduplicates for as long as it keeps an event, and it
/// drops events older than 7 days, as the queue does.
///
/// Pure Dart (dart:io) so it is unit-testable with a temp directory and a
/// mock sender — no platform channel and no HTTP import here.
class EventQueueService {
  EventQueueService._internal();
  static final EventQueueService _instance = EventQueueService._internal();

  /// Singleton instance (matches the other SDK services).
  factory EventQueueService() => _instance;

  static const String _queueFileName = '.adto_event_queue.jsonl';

  static const int _flushThreshold = 20;
  static const Duration _flushInterval = Duration(seconds: 30);
  static const int _maxQueueSize = 1000;
  static const int _maxBatchSize = 100;
  static const int _maxEventBytes = 32 * 1024;

  /// How long an undelivered event is kept.
  static const Duration eventTtl = Duration(days: 7);

  final List<Map<String, Object?>> _queue = [];
  File? _file;
  Future<void>? _loading;

  /// Whether the persisted queue has been read (or discarded by [clear]).
  bool _loaded = false;
  Timer? _timer;
  EventBatchSender? _sender;
  Future<void>? _flushing;
  bool _flushAfterRestart = false;
  int _droppedEvents = 0;
  int _droppedBatches = 0;

  /// Moves on every [clear], so a load or a send that started before it
  /// cannot bring the cleared events back or remove newer ones.
  int _epoch = 0;

  /// Writes of the queue file, one at a time and in order.
  Future<void> _writes = Future.value();

  /// Called after the first line of each write of the queue file: a test
  /// throws from it to stand for the process dying mid-write.
  @visibleForTesting
  void Function()? debugAfterFirstLine;

  /// For tests and dispose: inject the directory + sender and reset state.
  @visibleForTesting
  Future<void> resetForTest({
    Future<Directory> Function()? directoryProvider,
    EventBatchSender? sender,
    bool keepFile = false,
  }) async {
    _timer?.cancel();
    _timer = null;
    _queue.clear();
    _file = null;
    _loading = null;
    _loaded = false;
    _sender = sender;
    _flushing = null;
    _flushAfterRestart = false;
    _droppedEvents = 0;
    _droppedBatches = 0;
    _epoch++;
    _writes = Future.value();
    debugAfterFirstLine = null;
    if (directoryProvider != null) {
      final dir = await directoryProvider();
      _file = File('${dir.path}/$_queueFileName');
      // keepFile: a simulated restart, whose first use reads the file.
      if (keepFile) return;
      _loading = Future.value(); // the test dir starts empty by definition
      _loaded = true;
      for (final f in [_file!, _tempFile(_file!)]) {
        if (await f.exists()) await f.delete();
      }
    }
  }

  /// Begin periodic flushing. Safe to call repeatedly.
  void start({required EventBatchSender sender}) {
    // Enabling collection requests a fresh flush even when the previous
    // sender is still waiting for an install or an HTTP response.
    if (_sender == null && _flushing != null) _flushAfterRestart = true;
    _sender = sender;
    _timer ??= Timer.periodic(_flushInterval, (_) => flush());
  }

  /// Number of events currently queued (visible for tests/diagnostics).
  int get pendingCount => _queue.length;

  /// The most recent queued event matching [test], or null when none does.
  /// Expired events do not count. Until the queue an earlier launch left has
  /// been read (see [ensureLoaded]) it answers null, so the caller sends
  /// instead of skipping: a repeat is harmless, a lost event is not.
  Map<String, Object?>? lastQueued(
    bool Function(Map<String, Object?> event) test,
  ) {
    if (!_loaded) return null;
    // An expired event is dropped before the next send, so it does not
    // count: a repeat of it must be queued, not skipped.
    final cutoff = DateTime.now().subtract(eventTtl);
    for (var i = _queue.length - 1; i >= 0; i--) {
      final event = _queue[i];
      if (!_isExpired(event, cutoff) && test(event)) return event;
    }
    return null;
  }

  /// Read the events an earlier launch left, once. Initialization waits for
  /// it, so the queue is in memory before the app can call anything. A file
  /// that cannot be read does not fail the caller: it only leaves
  /// [lastQueued] answering null, as before.
  Future<void> ensureLoaded() => _ensureFile().then((_) {}, onError: (_) {});

  /// Events discarded (oversized or evicted under the size cap).
  @visibleForTesting
  int get droppedCount => _droppedEvents;

  /// Batches the server rejected for good.
  @visibleForTesting
  int get droppedBatchCount => _droppedBatches;

  /// Stop sending, keeping queued events (and new ones) on disk for the
  /// next [start]; a flush called while stopped sends nothing.
  void stop() {
    _timer?.cancel();
    _timer = null;
    _sender = null;
    _flushAfterRestart = false;
  }

  /// Discard every queued event, in memory and on disk, including those
  /// an earlier launch left and a batch being sent (it stays sent or
  /// unsent, but is not removed again).
  Future<void> clear() async {
    _epoch++;
    _queue.clear();
    // What an earlier launch left is discarded unread.
    _loading = Future.value();
    _loaded = true;
    _file ??= File('${(await SdkStorage().directory()).path}/$_queueFileName');
    await _persist();
  }

  /// Load persisted events once per process. Concurrent callers share one
  /// read, so an enqueue racing the first load can't persist over it.
  Future<void> _ensureFile() => _loading ??= _load();

  Future<void> _load() async {
    final epoch = _epoch;
    _file ??= File('${(await SdkStorage().directory()).path}/$_queueFileName');
    // Corrupt lines are dropped — a half-written tail line must never wedge
    // the queue.
    if (await _file!.exists()) {
      final lines = await _file!.readAsLines();
      final persisted = <Map<String, Object?>>[];
      for (final line in lines) {
        if (line.trim().isEmpty) continue;
        try {
          final decoded = jsonDecode(line);
          if (decoded is Map<String, Object?>) persisted.add(decoded);
        } catch (_) {}
      }
      // Cleared while the file was read.
      if (epoch != _epoch) return;
      _queue.insertAll(0, persisted);
    }
    if (epoch == _epoch) _loaded = true;
  }

  /// Queue one event. Oversized events, and events that are not JSON, are
  /// dropped (counted) and never throw to or block the caller. Triggers a
  /// flush once the threshold is reached.
  Future<void> enqueue(Map<String, Object?> input) async {
    final event = {
      ...input,
      'client_event_id': input['client_event_id'] ?? uuidV4(),
    };
    final String encoded;
    try {
      encoded = jsonEncode(event);
    } catch (_) {
      _droppedEvents++;
      return;
    }
    if (utf8.encode(encoded).length > _maxEventBytes) {
      _droppedEvents++;
      return;
    }
    final epoch = _epoch;
    await _ensureFile();
    if (epoch != _epoch) return;
    _queue.add(event);
    while (_queue.length > _maxQueueSize) {
      _queue.removeAt(0); // oldest events go first under pressure
      _droppedEvents++;
    }
    await _persist();
    if (_queue.length >= _flushThreshold) {
      unawaited(flush());
    }
  }

  /// Try to deliver up to [_maxBatchSize] events. A transient failure keeps
  /// the batch queued, a permanent rejection discards it; concurrent calls
  /// coalesce.
  Future<void> flush() {
    if (_sender == null) return Future.value();
    return _flushing ??= _flush().whenComplete(() {
      _flushing = null;
      if (_flushAfterRestart) {
        _flushAfterRestart = false;
        return flush();
      }
    });
  }

  Future<void> _flush() async {
    final epoch = _epoch;
    try {
      // The file first: events an earlier launch queued are in it, not yet
      // in memory, until something loads it.
      await _ensureFile();
      await _dropExpired();
      final sender = _sender;
      if (sender == null || _flushAfterRestart || epoch != _epoch) return;
      final batch = _queue.take(_maxBatchSize).toList();
      if (batch.isEmpty) return;
      final outcome = await sender(batch);
      // Cleared while it was sent: the batch is no longer at the head.
      if (epoch != _epoch) return;
      switch (outcome) {
        case EventSendOutcome.sent:
        case EventSendOutcome.drop:
          if (outcome == EventSendOutcome.drop) _droppedBatches++;
          // Enqueues at capacity may have evicted some or all of the batch
          // during the send. Remove only the original entries still here.
          final completed = Set<Map<String, Object?>>.identity()..addAll(batch);
          _queue.removeWhere(completed.contains);
          await _persist();
        case EventSendOutcome.retry:
          break;
      }
    } catch (_) {
      // Sender errors mean "retry later" — the batch stays queued.
    }
  }

  static bool _isExpired(Map<String, Object?> event, DateTime cutoff) {
    final at = event['client_timestamp'];
    final parsed = at is String ? DateTime.tryParse(at) : null;
    return parsed != null && parsed.isBefore(cutoff);
  }

  /// Drop events queued longer than [eventTtl] ago (counted as dropped).
  Future<void> _dropExpired() async {
    final cutoff = DateTime.now().subtract(eventTtl);
    final before = _queue.length;
    _queue.removeWhere((event) => _isExpired(event, cutoff));
    final expired = before - _queue.length;
    if (expired > 0) {
      _droppedEvents += expired;
      await _persist();
    }
  }

  static File _tempFile(File file) => File('${file.path}.tmp');

  /// Write the queue to a temporary file, then rename it over the queue
  /// file: the rename is atomic, so a process killed mid-write leaves the
  /// previous queue whole instead of a truncated file. Writes run one at
  /// a time and each writes the queue as it is when it runs, so the last
  /// one leaves the latest queue.
  Future<void> _persist() {
    final file = _file;
    if (file == null) return Future.value();
    final write = _writes.then((_) => _write(file));
    _writes = write;
    return write;
  }

  Future<void> _write(File file) async {
    final temp = _tempFile(file);
    RandomAccessFile? out;
    try {
      final lines = [for (final event in _queue) jsonEncode(event)];
      out = await temp.open(mode: FileMode.write);
      if (lines.isNotEmpty) {
        await out.writeString('${lines.first}\n');
        debugAfterFirstLine?.call();
        if (lines.length > 1) {
          await out.writeString('${lines.skip(1).join('\n')}\n');
        }
      }
      await out.flush(); // on disk before it replaces the queue file
      await out.close();
      out = null;
      await temp.rename(file.path);
    } catch (_) {
      // Persistence is best-effort; the in-memory queue still flushes.
      try {
        await out?.close();
      } catch (_) {}
    }
  }
}
