// Consent ordering: an answer, a link or a return to the app at every point of
// the file work it can race. The SDK's files finish one operation per
// event-loop turn, and a position is "after state, queue or logout-marker
// operation n, m microtasks later", so every run of a position interleaves the
// same way. Nothing waits on the clock: the SDK has settled when no file
// operation or platform call is left, and a future it has not completed by then
// never will.
@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:app_links/app_links.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_adto/flutter_adto.dart';
import 'package:flutter_adto/src/services/sdk_state_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'sdk_harness_test.dart' show Harness;

const _apiKey = 'adto_0123456789abcdef0123456789abcdef';
const _config = AdtoConfig(apiKey: _apiKey);

/// Microtask positions tried after each file operation.
const _microtasks = 8;

/// Event-loop turns with nothing pending after which the SDK has settled, and
/// the turns after which it is stuck. A turn takes microseconds.
const _quietTurns = 3;
const _maxTurns = 5000;

final _configurationError = isA<AdtoError>().having(
  (e) => e.type,
  'type',
  AdtoErrorType.configuration,
);

void main() {
  /// Runs [scenario] with a fresh install at every position, until the file
  /// work runs out before the position is reached. The positions must fall on
  /// both sides of the race the scenario names in [_Run.late].
  Future<void> sweep(Future<void> Function(_Run run) scenario) async {
    var positions = 0;
    final sides = <bool?>{};
    var finished = false;
    for (var operation = 0; !finished; operation++) {
      expect(operation, lessThan(60), reason: 'the file work must end');
      for (var hops = 0; hops < _microtasks; hops++) {
        final run = _Run(operation, hops);
        await run.h.setUp();
        try {
          await IOOverrides.runZoned(
            // The SDK warns on every locked start.
            () => runZoned(
              () => scenario(run),
              zoneSpecification: ZoneSpecification(print: (_, _, _, _) {}),
            ),
            createFile: run.createFile,
          );
        } catch (_) {
          printOnFailure('position: operation $operation, microtask $hops');
          rethrow;
        } finally {
          await run.h.tearDown();
        }
        positions++;
        sides.add(run.late);
        finished = run.pastTheEnd;
      }
    }
    expect(positions, greaterThanOrEqualTo(24));
    expect(sides, {false, true});
  }

  // A recorded logout makes the read save the state before it returns, which
  // is a point of its own for an answer to arrive at.
  for (final (clearFails, loggedOut) in [
    (false, false),
    (false, true),
    (true, false),
    (true, true),
  ]) {
    test('a yes at every point of a foreground read of a saved denial '
        '(${clearFails ? 'the discard fails' : 'the discard works'}'
        '${loggedOut ? ', a logout recorded' : ''})', () {
      return sweep((run) async {
        await run.leave(
          jsonEncode({
            'enabled': false,
            'customer_id': 'old-customer',
            'install_id': 'kept',
          }),
        );
        if (loggedOut) run.recordLogout();
        await run.startLocked();
        run.failClear = clearFails;

        late Future<Object?> yes;
        await run.at(() {
          // Whether the read had taken effect.
          run.late = !SdkStateStore().unreadable;
          yes = run.give(true);
        }, during: () => run.comeBack());

        final sdk = FlutterAdto();
        if (clearFails) {
          expect(await run.finished(yes, 'the yes'), _configurationError);
          expect(await run.answer(true), _configurationError);
          expect(await sdk.isEnabled(), isFalse);
          await run.flushNew('while_off');
          expect(run.h.paths, isEmpty);
          run.failClear = false;
          if (!SdkStateStore().unreadable) {
            // The read applied the denial, and its discard failed: a yes
            // alone does not retry it.
            expect(await run.answer(true), _configurationError);
            expect(await run.answer(false), isNull);
          }
          expect(await run.answer(true), isNull);
        } else {
          expect(await run.finished(yes, 'the yes'), isNull);
        }
        expect(await sdk.isEnabled(), isTrue);
        await run.flushNew('new_event');
        expect(run.sent, contains('new_event'));
        expect(run.sent, isNot(contains('old_event')));
        expect(run.sent, isNot(contains('old-customer')));
        expect(run.sent, isNot(contains('while_off')));
      });
    });
  }

  for (final loggedOut in [false, true]) {
    test('a no with failing writes at every point of a foreground read of a '
        'saved yes${loggedOut ? ', a logout recorded' : ''}', () {
      return sweep((run) async {
        final saved = jsonEncode({
          'enabled': true,
          'customer_id': 'old-customer',
          'install_id': 'kept',
        });
        await run.leave(saved);
        if (loggedOut) run.recordLogout();
        await run.startLocked();

        late Future<Object?> no;
        late Future<Object?> yes;
        var applied = false;
        var before = 0;
        await run.at(() {
          applied = run.late = !SdkStateStore().unreadable;
          before = run.h.started.length;
          run.failWrites = true;
          no = run.give(false);
          yes = run.give(true);
        }, during: () => run.comeBack());

        final sdk = FlutterAdto();
        expect(await run.finished(no, 'the no'), _configurationError);
        expect(await run.finished(yes, 'the yes'), _configurationError);
        expect(await sdk.isEnabled(), isFalse);
        await run.flushNew('while_off');
        expect(await run.answer(true), _configurationError);
        run.failWrites = false;
        // Writable again, the denial still has to be retried first.
        expect(await run.answer(true), _configurationError);
        expect(await run.answer(false), isNull);
        expect(await run.answer(true), isNull);
        await run.flushNew('new_event');

        expect(run.sent, contains('new_event'));
        expect(run.sent, isNot(contains('while_off')));
        // A saved yes that was applied before the no may already have sent.
        final after =
            run.h.started
                .skip(applied ? before : 0)
                .cast<http.Request>()
                .toList();
        expect(
          after.map((r) => r.body).join(),
          isNot(contains('old_event')),
          reason: 'applied before the no: $applied',
        );
        expect(after.map((r) => r.url.path).where(_isLinkReport), isEmpty);
      });
    });
  }

  for (final held in [true, false]) {
    test('a stream link at every point of a yes that is clearing '
        '(launch link read ${held ? 'held' : 'answered'})', () {
      return sweep((run) async {
        await run.leave('');
        await run.h.relaunch();
        if (held) run.h.initialLinkHold = Completer<void>();
        final sdk = FlutterAdto();
        final clicks = <AdtoLinkClick>[];
        final sub = sdk.onLinkClick.listen(clicks.add);
        final initialized = sdk.initialize(_config);
        await run.settle();
        // Subscribed after the SDK, so this sees each link just after it did.
        bool? onAtArrival;
        final arrivals = AppLinks().uriLinkStream.listen(
          (_) => onAtArrival = SdkStateStore().enabled,
        );

        late Future<Object?> yes;
        await run.at(
          () => run.h.emitLink('https://demo.adto.app/summer'),
          during: () => yes = run.give(true),
        );

        expect(await run.finished(yes, 'the yes'), isNull);
        run.h.initialLinkHold?.complete();
        await run.finished(initialized, 'initialize');
        await run.flushNew('new_event');
        await arrivals.cancel();
        await sub.cancel();

        expect(onAtArrival, isNotNull);
        run.late = onAtArrival;
        expect(clicks.map((c) => c.slug), contains('summer'));
        expect(run.sent, isNot(contains('old_event')));
        // A link that arrived before the yes took effect is never reported.
        if (onAtArrival == false) {
          expect(run.h.paths.where(_isLinkReport), isEmpty);
        }
      });
    });
  }

  test('a stream link at every point of a foreground read that recovers a '
      'saved yes, behind a launch link read that is held', () {
    return sweep((run) async {
      await run.leave(
        jsonEncode({
          'enabled': true,
          'customer_id': 'old-customer',
          'install_id': 'kept',
        }),
      );
      run.h.initialLink = 'https://demo.adto.app/launch';
      run.h.initialLinkHold = Completer<void>();
      run.locked = true;
      await run.h.relaunch();
      final sdk = FlutterAdto();
      final clicks = <AdtoLinkClick>[];
      final sub = sdk.onLinkClick.listen(clicks.add);
      final initialized = sdk.initialize(_config);
      await run.settle();
      run.h.emitLink('https://demo.adto.app/early');
      await run.settle();
      run.locked = false;
      // Subscribed after the SDK, so this sees each link just after it did.
      bool? unreadAtArrival;
      final arrivals = AppLinks().uriLinkStream.listen(
        (_) => unreadAtArrival = SdkStateStore().unreadable,
      );

      await run.at(
        () => run.h.emitLink('https://demo.adto.app/summer'),
        during: run.comeBack,
      );

      expect(await sdk.isEnabled(), isTrue);
      run.h.initialLinkHold!.complete();
      await run.finished(initialized, 'initialize');
      await run.flushNew('new_event');
      await arrivals.cancel();
      await sub.cancel();

      expect(unreadAtArrival, isNotNull);
      run.late = !unreadAtArrival!;
      expect(
        clicks.map((c) => c.slug),
        containsAll(['launch', 'early', 'summer']),
      );
      expect(run.reported('launch'), isFalse);
      expect(run.reported('early'), isFalse);
      // Reported only if it arrived once the yes had been read.
      expect(run.reported('summer'), run.late);
      // Queued under that yes, the old event goes out with the new one.
      expect(run.sent, contains('old_event'));
      expect(run.sent, contains('new_event'));
    });
  });

  for (final enabled in [true, false]) {
    test('a second return to the app at every point of a held foreground read '
        'that is refused (a saved ${enabled ? 'yes' : 'denial'})', () {
      return sweep((run) async {
        await run.leave(
          jsonEncode({
            'enabled': enabled,
            'customer_id': 'old-customer',
            'install_id': 'kept',
          }),
        );
        await run.startLocked();
        run.locked = true;
        run.holdNext((op, path) => op == 'read' && path == run._state);

        await run.at(() {
          // Whether the first read had been refused.
          run.late = run.releases > 0;
          run.locked = false;
          run.comeBack();
        }, during: run.comeBack);

        final sdk = FlutterAdto();
        expect(SdkStateStore().unreadable, isFalse);
        expect(await sdk.isEnabled(), enabled);
        if (!enabled) {
          await run.flushNew('while_off');
          expect(run.h.paths, isEmpty);
          expect(await run.answer(true), isNull);
        }
        await run.flushNew('new_event');
        expect(await sdk.isEnabled(), isTrue);
        expect(run.sent, contains('new_event'));
        expect(run.sent, isNot(contains('while_off')));
        expect(
          run.sent,
          enabled ? contains('old_event') : isNot(contains('old_')),
        );
      });
    });
  }

  // Before the first choice, so that events and a link report are waiting. The
  // first state write fails, so the first no retries, and one of the writes
  // after it is held: that retry (2), the next answer's (3) or, after two noes,
  // the yes's own (4). The answers not given at once arrive at the swept
  // position, so a yes can also have taken effect before the last no.
  for (final (answers, atOnce, held) in [
    for (final held in [2, 3, 4])
      for (final atOnce in [1, 2]) ([false, false, true], atOnce, held),
    for (final held in [2, 3])
      for (final atOnce in [1, 2]) ([false, true, false], atOnce, held),
  ]) {
    final names = answers.map((yes) => yes ? 'yes' : 'no').join(', ');
    test('$names, the first write failing and state write $held held, with '
        'the last ${3 - atOnce} at every point', () {
      return sweep((run) async {
        await run.leave('{}');
        await run.h.relaunch();
        final sdk = FlutterAdto();
        await run.finished(
          sdk.initialize(const AdtoConfig(apiKey: _apiKey, enabled: false)),
          'initialize',
        );
        run.h.emitLink('https://demo.adto.app/early');
        await run.settle();
        await run.finished(sdk.trackEvent('before'), 'trackEvent');

        run.failNextWrite = true;
        var writes = 0;
        run.holdNext(
          (op, path) =>
              op == 'write' && path == '${run._state}.tmp' && ++writes == held,
        );
        // An event of the app's as soon as a yes has taken effect.
        Future<void>? accepted;
        run.onTurn = () {
          if (SdkStateStore().enabled) {
            accepted ??= sdk.trackEvent('after_yes');
          }
        };

        // Whether the yes comes before the swept position.
        final yesGiven = answers.take(atOnce).contains(true);
        final given = <Future<Object?>>[];
        await run.at(() {
          // Whether the yes had taken effect, if it was given; else
          // whether the first denial had been saved.
          run.late = yesGiven ? SdkStateStore().enabled : run.stateWrites > 0;
          given.addAll(answers.skip(atOnce).map(run.give));
        }, during: () => given.addAll(answers.take(atOnce).map(run.give)));

        expect(run.failNextWrite, isFalse);
        expect(run.releases, 1);
        for (final (i, answer) in given.indexed) {
          expect(await run.finished(answer, 'answer ${i + 1}'), isNull);
        }
        final last = answers.last;
        expect(await sdk.isEnabled(), last);
        expect(run.saved['enabled'], last);
        if (last) {
          // No older answer's cleanup deletes what the yes let in.
          expect(accepted, isNotNull);
          await run.finished(accepted!, 'trackEvent');
        } else {
          final left = run.h.requests.length;
          await run.flushNew('while_off');
          expect(run.h.requests, hasLength(left));
          expect(await run.answer(true), isNull);
          expect(await sdk.isEnabled(), isTrue);
        }
        run.onTurn = null;
        await run.flushNew('new_event');

        expect(run.sent, contains('new_event'));
        if (last) expect(run.sent, contains('after_yes'));
        expect(run.sent, isNot(contains('old_event')));
        expect(run.sent, isNot(contains('"before"')));
        expect(run.sent, isNot(contains('while_off')));
        expect(run.reported('early'), isFalse);
      });
    });
  }
}

bool _isLinkReport(String path) =>
    path.contains('/resolve/') ||
    path.contains('/clicks') ||
    path.contains('/app-opens');

/// One install and one position to act at.
class _Run {
  _Run(this._operation, this._hops);

  final h = Harness();
  final int _operation;
  final int _hops;

  bool locked = false;
  bool failClear = false;
  bool failWrites = false;

  /// The next write of the state file fails, and only that one.
  bool failNextWrite = false;

  /// The writes of the state file that went through.
  int stateWrites = 0;

  /// The file work ran out before the position was reached.
  bool pastTheEnd = false;

  /// Whether the answer or link came after what it races had taken effect.
  bool? late;

  /// Runs on every turn while the SDK settles.
  void Function()? onTurn;

  int _done = 0;
  int? _target;
  void Function()? _action;

  /// The file operations asked for and not finished, the held one aside.
  int _pending = 0;

  bool Function(String op, String path)? _holds;
  void Function()? _held;
  bool _atHold = false;

  /// The held operations let go so far.
  int releases = 0;

  String get _state => '${h.dir.path}/.adto_sdk_state.json';
  String get _queue => '${h.dir.path}/.adto_event_queue.jsonl';

  /// The file itself, past [createFile].
  static File _real(String path) => Zone.root.run(() => File(path));

  File createFile(String path) {
    final file = _real(path);
    return path.startsWith(h.dir.path) ? _SteppedFile(file, this) : file;
  }

  /// What an earlier launch left: [saved] and one unsent event.
  Future<void> leave(String saved) async {
    _real(_state).writeAsStringSync(saved);
    _real(_queue).writeAsStringSync(
      '${jsonEncode({'type': 'custom', 'event_name': 'old_event', 'client_event_id': 'old-1', 'client_timestamp': DateTime.now().toUtc().toIso8601String()})}\n',
    );
  }

  Map<String, dynamic> get saved =>
      jsonDecode(_real(_state).readAsStringSync()) as Map<String, dynamic>;

  /// A logout an earlier launch could only record beside the state.
  void recordLogout() =>
      _real('${h.dir.path}/.adto_logout.json').writeAsStringSync('{}');

  /// A launch while the state can't be read, unlocked again once started.
  Future<void> startLocked() async {
    locked = true;
    await h.relaunch();
    await finished(FlutterAdto().initialize(_config), 'initialize');
    locked = false;
  }

  void comeBack() {
    final binding = TestWidgetsFlutterBinding.instance;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }

  /// Holds the next operation [matches] names until nothing else is left to
  /// do. Being held is a position of its own, before it is let go.
  void holdNext(bool Function(String op, String path) matches) =>
      _holds = matches;

  /// Calls `setEnabled(enabled)`; completes with null, or the error.
  Future<Object?> give(bool enabled) => FlutterAdto()
      .setEnabled(enabled)
      .then<Object?>((_) => null, onError: (Object error) => error);

  Future<Object?> answer(bool enabled) =>
      finished(give(enabled), 'setEnabled($enabled)');

  /// [future], once the SDK has settled. Fails at once if it has not completed
  /// by then, because nothing is left that could complete it.
  Future<T> finished<T>(Future<T> future, String what) async {
    var completed = false;
    future.whenComplete(() => completed = true).ignore();
    await settle();
    if (!completed) fail('Stuck: $what never completed ($_where)');
    return future;
  }

  String get _where =>
      'position: operation $_operation, microtask $_hops; '
      '$_pending file operations and ${_platformCalls()} platform calls '
      'pending';

  int _platformCalls() =>
      TestDefaultBinaryMessengerBinding
          .instance
          .defaultBinaryMessenger
          .pendingMessageCount -
      h.initialLinkWaiting;

  /// Starts [during] and calls [action] at this run's position in its file
  /// work, or after all of it.
  Future<void> at(
    void Function() action, {
    required void Function() during,
  }) async {
    var acted = false;
    _action = () {
      acted = true;
      _action = null;
      action();
    };
    _target = _done + _operation;
    during();
    if (_operation == 0) _after(_hops);
    await settle();
    if (!acted) {
      pastTheEnd = true;
      _action!();
      await settle();
    }
  }

  void _after(int hops) {
    if (hops > 0) {
      scheduleMicrotask(() => _after(hops - 1));
    } else {
      _action?.call();
    }
  }

  void _step() {
    if (++_done == _target) _after(_hops);
  }

  /// One file operation, on its own event-loop turn.
  Future<T> io<T>(String op, String path, T Function() operation) {
    final done = Completer<T>();
    void run() {
      try {
        done.complete(operation());
      } catch (error, stack) {
        done.completeError(error, stack);
      }
      _pending--;
      // The positions are those of the files consent is made of.
      if (path.contains('/.adto_sdk_state.') ||
          path.contains('/.adto_event_queue.') ||
          path.contains('/.adto_logout.')) {
        _step();
      }
    }

    void start() {
      _pending++;
      Timer.run(run);
    }

    if (_holds?.call(op, path) ?? false) {
      _holds = null;
      _held = start;
    } else {
      start();
    }
    return done.future;
  }

  /// Turns the event loop until nothing is pending.
  Future<void> settle() async {
    var quiet = 0;
    for (var turn = 0; quiet < _quietTurns; turn++) {
      if (turn == _maxTurns) fail('Stuck: the SDK never settled ($_where)');
      await Future<void>.delayed(Duration.zero);
      onTurn?.call();
      quiet = _pending == 0 && _platformCalls() == 0 ? quiet + 1 : 0;
      final held = _held;
      if (quiet < _quietTurns || held == null) continue;
      quiet = 0;
      if (!_atHold) {
        _atHold = true;
        _step();
      } else {
        _held = null;
        _atHold = false;
        releases++;
        held();
      }
    }
  }

  /// Tracks [name], sends what is queued and waits for the reports.
  Future<void> flushNew(String name) async {
    await finished(FlutterAdto().trackEvent(name), 'trackEvent');
    await finished(FlutterAdto().flush(), 'flush');
    // A send already under way takes only what was queued when it began.
    await finished(FlutterAdto().flush(), 'flush');
  }

  String get sent => h.requests.map((r) => r.body).join();

  /// Whether the link to [slug] was resolved, or its click or open sent.
  bool reported(String slug) => h.requests.any(
    (r) =>
        _isLinkReport(r.url.path) &&
        (r.url.path.endsWith('/$slug') || r.body.contains('"slug":"$slug"')),
  );
}

class _SteppedFile implements File {
  _SteppedFile(this._file, this._run);

  final File _file;
  final _Run _run;

  @override
  String get path => _file.path;

  Future<T> _io<T>(String op, T Function() operation) =>
      _run.io(op, path, operation);

  @override
  Future<bool> exists() => _io('exists', _file.existsSync);

  @override
  Future<Uint8List> readAsBytes() {
    // As things were when the read was asked for, however long it is held.
    final refused = _run.locked && path == _run._state;
    return _io('read', () {
      if (refused) throw FileSystemException('Operation not permitted', path);
      return _file.readAsBytesSync();
    });
  }

  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      _io('read', () => _file.readAsStringSync(encoding: encoding));

  @override
  Future<List<String>> readAsLines({Encoding encoding = utf8}) =>
      _io('read', () => _file.readAsLinesSync(encoding: encoding));

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) => _io('write', () {
    if (path == '${_run._state}.tmp') {
      final once = _run.failNextWrite;
      _run.failNextWrite = false;
      if (once || _run.failWrites) {
        throw FileSystemException('Cannot write', path);
      }
    }
    _file.writeAsStringSync(contents, mode: mode, encoding: encoding);
    if (path == '${_run._state}.tmp') _run.stateWrites++;
    return this;
  });

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      _io('open', () {
        if (_run.failClear && path == '${_run._queue}.tmp') {
          throw FileSystemException('Cannot open', path);
        }
        return _SteppedOutput(_file.openSync(mode: mode), path, _run);
      });

  @override
  Future<File> rename(String newPath) => _io('rename', () {
    _file.renameSync(newPath);
    return _run.createFile(newPath);
  });

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      _io('delete', () {
        _file.deleteSync(recursive: recursive);
        return this;
      });

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SteppedOutput implements RandomAccessFile {
  _SteppedOutput(this._out, this._path, this._run);

  final RandomAccessFile _out;
  final String _path;
  final _Run _run;

  Future<T> _io<T>(String op, T Function() operation) =>
      _run.io(op, _path, operation);

  @override
  Future<RandomAccessFile> writeString(
    String string, {
    Encoding encoding = utf8,
  }) => _io('append', () {
    _out.writeStringSync(string, encoding: encoding);
    return this;
  });

  @override
  Future<RandomAccessFile> flush() => _io('flush', () {
    _out.flushSync();
    return this;
  });

  @override
  Future<void> close() => _io('close', _out.closeSync);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
