import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_adto/src/services/event_queue_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory tempDir;
  late EventQueueService queue;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('adto_queue_test');
    queue = EventQueueService();
    await queue.resetForTest(
      directoryProvider: () async => tempDir,
      sender: null,
    );
  });

  tearDown(() async {
    await queue.resetForTest();
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  });

  Map<String, Object?> ev(String name) => {
    'type': 'custom',
    'event_name': name,
  };

  test('enqueue persists to disk (one JSONL line per event, FIFO)', () async {
    await queue.enqueue(ev('a'));
    await queue.enqueue(ev('b'));
    expect(queue.pendingCount, 2);

    // Persistence contract: a fresh process reading this file must rebuild
    // exactly this queue (the load path runs once per process in _ensureFile).
    final file = File('${tempDir.path}/.adto_event_queue.jsonl');
    expect(await file.exists(), isTrue);
    final lines = await file.readAsLines();
    expect(lines, hasLength(2));
    expect(jsonDecode(lines.first)['event_name'], 'a');
    expect(jsonDecode(lines.last)['event_name'], 'b');
  });

  test('flush sends one batch and removes it only on success', () async {
    var shouldSucceed = false;
    final batches = <List<Map<String, Object?>>>[];
    await queue.resetForTest(
      directoryProvider: () async => tempDir,
      sender: (batch) async {
        batches.add(List.of(batch));
        return shouldSucceed ? EventSendOutcome.sent : EventSendOutcome.retry;
      },
    );

    await queue.enqueue(ev('x'));
    await queue.enqueue(ev('y'));
    await queue.flush();
    expect(batches, hasLength(1)); // failed send
    expect(queue.pendingCount, 2); // nothing removed

    shouldSucceed = true;
    await queue.flush();
    expect(batches, hasLength(2));
    expect(queue.pendingCount, 0);
    // Batch order preserved (FIFO)
    expect(batches.last.map((e) => e['event_name']), ['x', 'y']);
  });

  test('oversized events are dropped, not queued', () async {
    await queue.enqueue({
      'type': 'custom',
      'event_name': 'huge',
      'metadata': {'blob': 'x' * 40 * 1024},
    });
    expect(queue.pendingCount, 0);
    expect(queue.droppedCount, 1);
  });

  test('queue is capped at 1000 events, oldest evicted first', () async {
    for (var i = 0; i < 1005; i++) {
      await queue.enqueue(ev('e$i'));
    }
    expect(queue.pendingCount, 1000);
    expect(queue.droppedCount, 5);
    // Every enqueue rewrites the JSONL file (O(n²) I/O by design — the queue
    // is tiny in practice); on a loaded CI box this exceeds the default
    // 30 s, and an abandoned test's enqueues would leak into the next ones.
  }, timeout: const Timeout(Duration(minutes: 3)));

  test(
    'stopped, the queue keeps events on disk and sends none until start',
    () async {
      final sent = <List<Map<String, Object?>>>[];
      Future<EventSendOutcome> sender(List<Map<String, Object?>> batch) async {
        sent.add(batch);
        return EventSendOutcome.sent;
      }

      queue.start(sender: sender);
      queue.stop();
      await queue.enqueue(ev('held'));
      await queue.flush();
      expect(sent, isEmpty);
      expect(queue.pendingCount, 1);
      final file = File('${tempDir.path}/.adto_event_queue.jsonl');
      expect(
        (await file.readAsLines()).where((l) => l.isNotEmpty),
        hasLength(1),
      );

      queue.start(sender: sender);
      await queue.flush();
      expect(sent.single.single['event_name'], 'held');
      expect(queue.pendingCount, 0);
    },
  );

  test('stop during a flush prevents a send that has not started', () async {
    await queue.enqueue(ev('held'));
    var sends = 0;
    queue.start(
      sender: (_) async {
        sends++;
        return EventSendOutcome.sent;
      },
    );
    final flushing = queue.flush();
    queue.stop();
    await flushing;
    expect(sends, 0);
    expect(queue.pendingCount, 1);
  });

  test('a concurrent flush waits for the same send', () async {
    await queue.enqueue(ev('pending'));
    final answer = Completer<EventSendOutcome>();
    var sends = 0;
    queue.start(
      sender: (_) async {
        sends++;
        return answer.future;
      },
    );
    final flushing = queue.flush();
    var finished = false;
    final second = queue.flush().then((_) => finished = true);
    await pumpEventQueue();
    final premature = finished;
    answer.complete(EventSendOutcome.sent);
    await Future.wait([flushing, second]);
    expect(premature, isFalse);
    expect(sends, 1);
    expect(queue.pendingCount, 0);
  });

  for (final outcome in [EventSendOutcome.sent, EventSendOutcome.drop]) {
    test(
      'full queue keeps unsent events after a ${outcome.name} batch',
      () async {
        final file = File('${tempDir.path}/.adto_event_queue.jsonl');
        await file.writeAsString(
          List.generate(1000, (i) => jsonEncode(ev('e$i'))).join('\n'),
        );
        final started = Completer<void>();
        final answer = Completer<EventSendOutcome>();
        final sent = <String>[];
        await queue.resetForTest(
          directoryProvider: () async => tempDir,
          keepFile: true,
          sender: (batch) async {
            sent.addAll(batch.map((e) => e['event_name'] as String));
            started.complete();
            return answer.future;
          },
        );
        final flushing = queue.flush();
        await started.future;
        // The cap evicts part of the batch while the sender is waiting.
        await queue.enqueue(ev('new'));
        answer.complete(outcome);
        await flushing;

        expect(sent, List.generate(100, (i) => 'e$i'));
        expect(queue.pendingCount, 901);
        expect(
          queue.droppedBatchCount,
          outcome == EventSendOutcome.drop ? 1 : 0,
        );
        expect(
          (await file.readAsLines()).map(
            (line) => jsonDecode(line)['event_name'],
          ),
          [...List.generate(900, (i) => 'e${i + 100}'), 'new'],
        );
      },
    );
  }

  test('batch is capped at 100 events per flush', () async {
    final sizes = <int>[];
    await queue.resetForTest(
      directoryProvider: () async => tempDir,
      sender: (batch) async {
        sizes.add(batch.length);
        return EventSendOutcome.sent;
      },
    );
    for (var i = 0; i < 150; i++) {
      await queue.enqueue(ev('e$i'));
    }
    // Enqueue-triggered flushes fire unawaited; the explicit flush picks up
    // whatever remains — total delivered is 150 across batches of ≤100.
    await queue.flush();
    // The unawaited threshold flush may have run first; just assert the cap
    // held on every observed batch and nothing is lost.
    for (final n in sizes) {
      expect(n, lessThanOrEqualTo(100));
    }
    expect(sizes.reduce((a, b) => a + b) + queue.pendingCount, 150);
  });

  test(
    'a batch the server rejected for good is dropped, not retried',
    () async {
      var calls = 0;
      await queue.resetForTest(
        directoryProvider: () async => tempDir,
        sender: (batch) async {
          calls++;
          return EventSendOutcome.drop;
        },
      );
      await queue.enqueue(ev('bad'));
      await queue.flush();
      expect(calls, 1);
      expect(
        queue.pendingCount,
        0,
        reason: 'a 400 must not wedge the queue head',
      );
      expect(queue.droppedBatchCount, 1);
      final file = File('${tempDir.path}/.adto_event_queue.jsonl');
      expect((await file.readAsLines()).where((l) => l.isNotEmpty), isEmpty);
    },
  );

  test(
    'a flush after a restart sends the events an earlier launch queued',
    () async {
      await queue.enqueue(ev('held'));
      // A new process: nothing in memory until the file is read.
      await queue.resetForTest(
        directoryProvider: () async => tempDir,
        keepFile: true,
      );
      final sent = <List<Map<String, Object?>>>[];
      queue.start(
        sender: (batch) async {
          sent.add(batch);
          return EventSendOutcome.sent;
        },
      );
      await queue.flush();
      expect(sent, hasLength(1));
      expect(sent.single.single['event_name'], 'held');
      expect(queue.pendingCount, 0);
    },
  );

  test('a transient failure keeps the batch for the next tick', () async {
    await queue.resetForTest(
      directoryProvider: () async => tempDir,
      sender: (batch) async => EventSendOutcome.retry,
    );
    await queue.enqueue(ev('later'));
    await queue.flush();
    expect(queue.pendingCount, 1);
    expect(queue.droppedBatchCount, 0);
  });

  group('after a batch that has to be sent again', () {
    late List<int> sent;
    late EventSendOutcome outcome;
    late void Function() tick;
    Completer<void>? held;

    Future<EventSendOutcome> send(List<Map<String, Object?>> batch) async {
      sent.add(batch.length);
      final answer = outcome;
      await held?.future;
      return answer;
    }

    /// Start the queue, keeping hold of its periodic send.
    void start() => runZoned(
      () => queue.start(sender: send),
      zoneSpecification: ZoneSpecification(
        createPeriodicTimer: (self, parent, zone, period, run) {
          final timer = parent.createPeriodicTimer(zone, period, run);
          tick = () => run(timer);
          return timer;
        },
      ),
    );

    /// A pause for the send an event may have started to end.
    Future<void> settle() =>
        Future<void>.delayed(const Duration(milliseconds: 20));

    Future<void> addEach(int count) async {
      for (var i = 0; i < count; i++) {
        await queue.enqueue(ev('e'));
        await settle();
      }
    }

    setUp(() {
      sent = [];
      outcome = EventSendOutcome.retry;
      held = null;
      start();
    });

    test('new events wait for the next tick, or each would send it '
        'again', () async {
      await addEach(60);
      expect(sent, [20]);
      tick();
      await settle();
      expect(sent, [20, 60]);
      await addEach(1);
      expect(sent, [20, 60], reason: 'the tick\'s send was kept too');

      // The app's own call does not wait.
      outcome = EventSendOutcome.sent;
      await queue.flush();
      expect(sent, [20, 60, 61]);
      await addEach(20);
      expect(sent, [20, 60, 61, 20], reason: 'a success ends the wait');
    });

    test('a start ends the wait', () async {
      await addEach(20);
      queue.stop();
      start();
      await addEach(1);
      expect(sent, [20, 21]);
    });

    test('a batch sent before an opt-out sets no wait after it', () async {
      final answer = held = Completer<void>();
      await addEach(20);
      queue.stop();
      await queue.clear();
      start();
      answer.complete();
      await settle();
      held = null;
      await addEach(20);
      expect(sent, [20, 20]);
    });
  });

  group('per-event ids and the queue TTL', () {
    final uuid = RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
    );

    test(
      'every queued event gets a client_event_id, resent unchanged',
      () async {
        final sent = <String>[];
        var outcome = EventSendOutcome.retry;
        await queue.resetForTest(
          directoryProvider: () async => tempDir,
          sender: (batch) async {
            sent.add(jsonEncode(batch));
            return outcome;
          },
        );
        await queue.enqueue(ev('a'));
        await queue.flush(); // lost response: the batch stays
        outcome = EventSendOutcome.sent;
        await queue.flush();
        expect(sent, hasLength(2));
        expect(sent[1], sent[0], reason: 'a resend is byte-identical');
        final id = (jsonDecode(sent[0]) as List).first['client_event_id'];
        expect(id, matches(uuid));
        expect(queue.pendingCount, 0);
      },
    );

    test(
      'the id survives a restart (it is persisted with the event)',
      () async {
        await queue.enqueue(ev('a'));
        final line =
            (await File(
                  '${tempDir.path}/.adto_event_queue.jsonl',
                ).readAsLines())
                .single;
        expect(jsonDecode(line)['client_event_id'], matches(uuid));
      },
    );

    test('an id the caller set is kept', () async {
      await queue.enqueue({...ev('a'), 'client_event_id': 'mine-0001'});
      final line =
          (await File('${tempDir.path}/.adto_event_queue.jsonl').readAsLines())
              .single;
      expect(jsonDecode(line)['client_event_id'], 'mine-0001');
    });

    test('events older than the 7-day TTL are dropped, never sent', () async {
      final sent = <List<Map<String, Object?>>>[];
      await queue.resetForTest(
        directoryProvider: () async => tempDir,
        sender: (batch) async {
          sent.add(batch);
          return EventSendOutcome.sent;
        },
      );
      final old = DateTime.now().subtract(const Duration(days: 8));
      await queue.enqueue({
        ...ev('stale'),
        'client_timestamp': old.toIso8601String(),
      });
      await queue.enqueue({
        ...ev('fresh'),
        'client_timestamp': DateTime.now().toIso8601String(),
      });
      await queue.flush();
      expect(sent.single.map((e) => e['event_name']), ['fresh']);
      expect(queue.droppedCount, 1);
      expect(EventQueueService.eventTtl, const Duration(days: 7));
    });
  });

  group('the queue file', () {
    File queueFile() => File('${tempDir.path}/.adto_event_queue.jsonl');

    Future<List<String>> reloaded() async {
      await queue.resetForTest(
        directoryProvider: () async => tempDir,
        keepFile: true,
      );
      await queue.flush(); // no sender: loads the file, sends nothing
      await queue.enqueue(ev('probe'));
      final names = [
        for (final line in await queueFile().readAsLines())
          jsonDecode(line)['event_name'] as String,
      ];
      return names..remove('probe');
    }

    test(
      'a write cut off mid-way leaves the queue that was on disk whole',
      () async {
        await queue.enqueue(ev('a'));
        await queue.enqueue(ev('b'));
        // The process dies after the first line of the next write.
        queue.debugAfterFirstLine = () => throw StateError('killed');
        await queue.enqueue(ev('c'));
        expect(await reloaded(), ['a', 'b']);
      },
    );

    test('concurrent enqueues all reach the file, in order', () async {
      await Future.wait([
        for (var i = 0; i < 30; i++) queue.enqueue(ev('e$i')),
      ]);
      final lines = await queueFile().readAsLines();
      expect(lines.map((l) => jsonDecode(l)['event_name']), [
        for (var i = 0; i < 30; i++) 'e$i',
      ]);
      expect(File('${queueFile().path}.tmp').existsSync(), isFalse);
    });
  });

  group('clear', () {
    test('an enqueue waiting for the file cannot undo a clear', () async {
      final adding = queue.enqueue(ev('old'));
      await queue.clear();
      await adding;
      expect(queue.pendingCount, 0);
      final file = File('${tempDir.path}/.adto_event_queue.jsonl');
      expect(await file.readAsLines(), isEmpty);
    });

    test('discards the queue in memory and on disk', () async {
      await queue.enqueue(ev('a'));
      await queue.clear();
      expect(queue.pendingCount, 0);
      final file = File('${tempDir.path}/.adto_event_queue.jsonl');
      expect(await file.readAsLines(), isEmpty);
    });

    test('discards what an earlier launch left, unread', () async {
      await queue.enqueue(ev('earlier'));
      await queue.resetForTest(
        directoryProvider: () async => tempDir,
        keepFile: true,
      );
      await queue.clear();
      final sent = <List<Map<String, Object?>>>[];
      queue.start(
        sender: (batch) async {
          sent.add(batch);
          return EventSendOutcome.sent;
        },
      );
      await queue.flush();
      expect(sent, isEmpty);
    });

    test(
      'a batch in flight when the queue is cleared does not remove newer events',
      () async {
        final answer = Completer<EventSendOutcome>();
        await queue.resetForTest(
          directoryProvider: () async => tempDir,
          sender: (_) => answer.future,
        );
        await queue.enqueue(ev('old'));
        final sending = queue.flush();
        await Future<void>.delayed(Duration.zero);
        await queue.clear();
        await queue.enqueue(ev('new'));
        answer.complete(EventSendOutcome.sent);
        await sending;
        expect(queue.pendingCount, 1);
      },
    );
  });

  test(
    'an event that is not JSON is dropped and counted, never thrown',
    () async {
      await queue.enqueue({...ev('nan'), 'revenue': double.nan});
      await queue.enqueue({
        ...ev('object'),
        'metadata': {'at': Object()},
      });
      expect(queue.pendingCount, 0);
      expect(queue.droppedCount, 2);
    },
  );
}
