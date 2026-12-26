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

  /// Transient failure (network, 5xx, 401/408/429, an answer that is not
  /// AdTo's): the batch stays at the head and is retried on the next tick, or
  /// by a [EventQueueService.flush] call before it.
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
/// rejected it for good ([EventSendOutcome.drop]). Until that tick, new
/// events do not send it again.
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
  Timer? _timer;
  EventBatchSender? _sender;
  Future<void>? _flushing;
  bool _flushAfterRestart = false;

  /// The last batch has to be sent again. New events do not start that before
  /// the next tick, or each of them would.
  bool _waitsForTick = false;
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
    _sender = sender;
    _flushing = null;
    _flushAfterRestart = false;
    _waitsForTick = false;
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
    _waitsForTick = false;
    _timer ??= Timer.periodic(_flushInterval, (_) {
      _waitsForTick = false;
      flush();
    });
  }

  /// Number of events currently queued (visible for tests/diagnostics).
  int get pendingCount => _queue.length;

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
    try {
      _file ??= File(
        '${(await SdkStorage().directory()).path}/$_queueFileName',
      );
    } catch (_) {
      // Without a file nothing was deleted, and later events need one.
      _loading = null;
      rethrow;
    }
    await _persist(clearing: true);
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
  }

  /// Queue one event. Oversized events, and events that are not JSON, are
  /// dropped (counted) and never throw to or block the caller. Triggers a
  /// flush once the threshold is reached, unless the last batch was kept.
  Future<void> enqueue(
    Map<String, Object?> input, {
    bool deduplicateIdentify = false,
  }) async {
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
    // Pending consent has no durable identify fingerprint. Compare with
    // the latest queued identity after loading, in the same turn as append.
    if (deduplicateIdentify) {
      final last =
          _queue.reversed.where((e) => e['type'] == 'identify').firstOrNull;
      if (last != null &&
          last['customer_id'] == event['customer_id'] &&
          last['name'] == event['name'] &&
          last['email'] == event['email'] &&
          last['phone'] == event['phone'] &&
          last['gender'] == event['gender'] &&
          last['sign_in_method'] == event['sign_in_method']) {
        return;
      }
    }
    _queue.add(event);
    while (_queue.length > _maxQueueSize) {
      _queue.removeAt(0); // oldest events go first under pressure
      _droppedEvents++;
    }
    await _persist();
    if (_queue.length >= _flushThreshold && !_waitsForTick) {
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
      EventSendOutcome outcome;
      try {
        outcome = await sender(batch);
      } catch (_) {
        outcome = EventSendOutcome.retry;
      }
      // Cleared while it was sent: the batch is no longer at the head.
      if (epoch != _epoch) return;
      _waitsForTick = outcome == EventSendOutcome.retry;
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
      // The file could not be read or written: what is queued stays.
    }
  }

  /// Drop events queued longer than [eventTtl] ago (counted as dropped).
  Future<void> _dropExpired() async {
    final cutoff = DateTime.now().subtract(eventTtl);
    final before = _queue.length;
    _queue.removeWhere((event) {
      final at = event['client_timestamp'];
      final parsed = at is String ? DateTime.tryParse(at) : null;
      return parsed != null && parsed.isBefore(cutoff);
    });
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
  Future<void> _persist({bool clearing = false}) {
    final file = _file;
    if (file == null) return Future.value();
    final write = _writes.then((_) => _write(file));
    // Regular delivery is best-effort. Consent cleanup must report errors
    // to its caller without preventing the next write from running.
    _writes = write.catchError((Object _) {});
    return clearing ? write : _writes;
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
      try {
        await out?.close();
      } catch (_) {}
      rethrow;
    }
  }
}
