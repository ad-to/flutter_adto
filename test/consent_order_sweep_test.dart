// Consent ordering: an answer or a link at every point of the file work it can
// race. The state, queue and logout-marker files finish one operation per
// event-loop turn, and a position is "after operation n, m microtasks later",
// so every run of a position interleaves the same way.
@Timeout(Duration(minutes: 5))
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

const _config = AdtoConfig(apiKey: 'adto_0123456789abcdef0123456789abcdef');

/// Microtask positions tried after each file operation.
const _microtasks = 8;

const _timeout = Duration(seconds: 5);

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
          yes = run.answer(true);
        }, during: () => run.comeBack());

        final sdk = FlutterAdto();
        if (clearFails) {
          expect(await yes, _configurationError);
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
          expect(await yes, isNull);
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
          no = run.answer(false);
          yes = run.answer(true);
        }, during: () => run.comeBack());

        final sdk = FlutterAdto();
        expect(await no, _configurationError);
        expect(await yes, _configurationError);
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
          during: () => yes = run.answer(true),
        );

        expect(await yes, isNull);
        run.h.initialLinkHold?.complete();
        await initialized;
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

  /// The file work ran out before the position was reached.
  bool pastTheEnd = false;

  /// Whether the answer or link came after what it races had taken effect.
  bool? late;

  int _done = 0;
  int? _target;
  void Function()? _action;

  String get _state => '${h.dir.path}/.adto_sdk_state.json';
  String get _queue => '${h.dir.path}/.adto_event_queue.jsonl';

  /// The file itself, past [createFile].
  static File _real(String path) => Zone.root.run(() => File(path));

  File createFile(String path) {
    final file = _real(path);
    return path.contains('/.adto_sdk_state.') ||
            path.contains('/.adto_event_queue.') ||
            path.contains('/.adto_logout.')
        ? _SteppedFile(file, this)
        : file;
  }

  /// What an earlier launch left: [saved] and one unsent event.
  Future<void> leave(String saved) async {
    _real(_state).writeAsStringSync(saved);
    _real(_queue).writeAsStringSync(
      '${jsonEncode({'type': 'custom', 'event_name': 'old_event', 'client_event_id': 'old-1', 'client_timestamp': DateTime.now().toUtc().toIso8601String()})}\n',
    );
  }

  /// A logout an earlier launch could only record beside the state.
  void recordLogout() =>
      _real('${h.dir.path}/.adto_logout.json').writeAsStringSync('{}');

  /// A launch while the state can't be read, unlocked again once started.
  Future<void> startLocked() async {
    locked = true;
    await h.relaunch();
    await FlutterAdto().initialize(_config);
    await settle();
    locked = false;
  }

  void comeBack() {
    final binding = TestWidgetsFlutterBinding.instance;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }

  /// The outcome of `setEnabled(enabled)`: null, or the error.
  Future<Object?> answer(bool enabled) => FlutterAdto()
      .setEnabled(enabled)
      .then<Object?>((_) => null, onError: (Object error) => error)
      .timeout(_timeout);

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

  /// One file operation, on its own event-loop turn.
  Future<T> io<T>(T Function() operation) {
    final done = Completer<T>();
    Timer.run(() {
      try {
        done.complete(operation());
      } catch (error, stack) {
        done.completeError(error, stack);
      }
      if (++_done == _target) _after(_hops);
    });
    return done.future;
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 40));

  /// Tracks [name], sends what is queued and waits for the reports.
  Future<void> flushNew(String name) async {
    await FlutterAdto().trackEvent(name);
    await FlutterAdto().flush().timeout(_timeout);
    await settle();
    // A send already under way takes only what was queued when it began.
    await FlutterAdto().flush().timeout(_timeout);
    await settle();
  }

  String get sent => h.requests.map((r) => r.body).join();
}

class _SteppedFile implements File {
  _SteppedFile(this._file, this._run);

  final File _file;
  final _Run _run;

  @override
  String get path => _file.path;

  @override
  Future<bool> exists() => _run.io(_file.existsSync);

  @override
  Future<Uint8List> readAsBytes() => _run.io(() {
    if (_run.locked && path == _run._state) {
      throw FileSystemException('Operation not permitted', path);
    }
    return _file.readAsBytesSync();
  });

  @override
  Future<List<String>> readAsLines({Encoding encoding = utf8}) =>
      _run.io(() => _file.readAsLinesSync(encoding: encoding));

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) => _run.io(() {
    if (_run.failWrites && path == '${_run._state}.tmp') {
      throw FileSystemException('Cannot write', path);
    }
    _file.writeAsStringSync(contents, mode: mode, encoding: encoding);
    return this;
  });

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) => _run.io(() {
    if (_run.failClear && path == '${_run._queue}.tmp') {
      throw FileSystemException('Cannot open', path);
    }
    return _SteppedOutput(_file.openSync(mode: mode), _run);
  });

  @override
  Future<File> rename(String newPath) => _run.io(() {
    _file.renameSync(newPath);
    return _run.createFile(newPath);
  });

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) => _run.io(() {
    _file.deleteSync(recursive: recursive);
    return this;
  });

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SteppedOutput implements RandomAccessFile {
  _SteppedOutput(this._out, this._run);

  final RandomAccessFile _out;
  final _Run _run;

  @override
  Future<RandomAccessFile> writeString(
    String string, {
    Encoding encoding = utf8,
  }) => _run.io(() {
    _out.writeStringSync(string, encoding: encoding);
    return this;
  });

  @override
  Future<RandomAccessFile> flush() => _run.io(() {
    _out.flushSync();
    return this;
  });

  @override
  Future<void> close() => _run.io(_out.closeSync);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
