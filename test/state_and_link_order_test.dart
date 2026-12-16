// Review of ad-to/flutter_adto#40 (fix/review-dec15, f6fd2e6).
//
// Each test here is a finding: it fails on the PR head and describes the
// behaviour the docs (lib/flutter_adto.dart setEnabled / identify, README
// "Ask for consent first") promise. Run:
//   flutter test test/review_pr40_test.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_adto/flutter_adto.dart';
import 'package:flutter_adto/src/services/sdk_state_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sdk_harness_test.dart';

const _waiting = AdtoConfig(
  apiKey: 'adto_0123456789abcdef0123456789abcdef',
  baseUrl: 'https://api.adto.app',
  linkRootDomain: 'adto.app',
  enabled: false,
);

const _config = AdtoConfig(
  apiKey: 'adto_0123456789abcdef0123456789abcdef',
  baseUrl: 'https://api.adto.app',
  linkRootDomain: 'adto.app',
);

List<Map> _sentEvents(Harness h) => [
  for (final r in h.requests.where((r) => r.url.path == '/api/v1/events'))
    for (final e in (jsonDecode(r.body)['events'] as List)) e as Map,
];

void main() {
  late Harness h;
  setUp(() async {
    h = Harness();
    await h.setUp();
  });
  tearDown(() => h.tearDown());

  // Finding 1 (low-medium): lib/src/adto_impl.dart identify(), the
  // `identifyKey: _sdkState.enabled ? identifyKey : null` argument.
  //
  // Events queued while collection is off are now held and sent on consent,
  // so the identify event IS sent; not recording lastIdentify means every
  // repeat identify while off queues another identify event. The public doc
  // promises "A repeat call with the same customerId ... is skipped, so
  // calling this on every launch is safe".
  test('a repeat identify while collection is off is skipped, '
      'not queued once per call', () async {
    await FlutterAdto().initialize(_waiting);
    await FlutterAdto().identify(customerId: 'cust-1', name: 'Ada');
    await FlutterAdto().identify(customerId: 'cust-1', name: 'Ada');
    await FlutterAdto().identify(customerId: 'cust-1', name: 'Ada');
    await FlutterAdto().setEnabled(true);
    await h.settle();
    final identifies =
        _sentEvents(h).where((e) => e['type'] == 'identify').toList();
    expect(identifies, hasLength(1));
  });

  // Finding 2 (low): lib/src/adto_impl.dart handleUrl() adds the click to
  // _linkClickController itself and skips the _linkDelivery chain that
  // _deliverLink uses "so a slow launch link cannot route the app back
  // after a later tap". An in-app tap emitted ahead of an earlier, slower
  // stream link does exactly that to an app routing on onLinkClick.
  test(
    'handleUrl emits after an earlier stream link still resolving',
    () async {
      await FlutterAdto().initialize(_config);
      final resolveSlow = Completer<void>();
      h.answer = (request) async {
        if (request.url.path.endsWith('/resolve/demo/slow')) {
          await resolveSlow.future;
        }
        return null;
      };
      final emitted = <String>[];
      final sub = FlutterAdto().onLinkClick.listen((c) => emitted.add(c.slug));
      h.emitLink('https://demo.adto.app/slow');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await FlutterAdto().handleUrl('https://demo.adto.app/inapp');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(emitted, isEmpty);
      resolveSlow.complete();
      await h.settle();
      await sub.cancel();
      expect(emitted, ['slow', 'inapp']);
    },
  );

  // Finding 3 (low, a doc/behaviour question): lib/src/adto_impl.dart
  // setEnabled(false) bumps _consentGeneration and clears _parkedLinks even
  // when collection is already off. Parked links only exist while off, so
  // the clear only ever fires in this redundant case: a link the person
  // tapped before they answered is dropped by a no-op setEnabled(false)
  // (an app writing setEnabled(switchValue) on a consent screen does this),
  // although setEnabled's doc says enabling again "reports the held links".
  // The PR's own test 'a revoke drops the held link report' encodes the
  // opposite for the same sequence (never enabled, false, true).
  test('setEnabled(false) while already off keeps the held link '
      'for the next consent', () async {
    h.initialLink = 'https://demo.adto.app/spring';
    await FlutterAdto().initialize(_waiting);
    await h.settle();
    await FlutterAdto().setEnabled(false); // no change: already off
    await FlutterAdto().setEnabled(true);
    await h.settle();
    expect(h.paths, contains('POST /api/v1/clicks'));
    expect(h.paths, contains('POST /api/v1/app-opens'));
  });

  // Finding 4 (medium, pre-existing on main but in the consent path this PR
  // hardens): lib/src/services/sdk_state_store.dart _persist() writes the
  // whole state with File.writeAsString (open-truncate, write, close) and
  // nothing serialises concurrent writers. setEnabled(true) alone starts
  // two within a few ms (enabled, then install_id after the install POST),
  // a link open adds last_open. Two handles truncate; the shorter write
  // landing last leaves the longer one's tail: the file is no longer JSON,
  // _read() swallows it, and the next launch loses `enabled` (so
  // config.enabled, true by default, applies), the customer id and the
  // install id. The event queue file got an atomic, serialised writer in
  // this PR; the state file that carries the consent choice did not.
  test('overlapping state writes cannot lose the consent choice', () async {
    final statePath = '${h.dir.path}/.adto_sdk_state.json';
    // Writer 0 is the `enabled` write, which setEnabled awaits alone.
    // Writers 1 and 2 (install_id after the install POST, last_open from
    // the held link's report) run concurrently: writer 1 truncates, then
    // waits until writer 2 has written and closed, then writes its own
    // (shorter) content over the start of writer 2's — two writeAsString
    // calls interleaving on the I/O thread.
    final thirdClosed = Completer<void>();
    var writers = 0;
    Future<void> beforeWrite(int index) async {
      if (index == 1) {
        await thirdClosed.future.timeout(const Duration(seconds: 5));
      }
    }

    File createFile(String path) {
      final real = Zone.root.run(() => File(path));
      if (path != statePath) return real;
      return _TruncateFirstFile(real, beforeWrite, (index) {
        if (index == 2) thirdClosed.complete();
      }, () => writers++);
    }

    await IOOverrides.runZoned(() async {
      // The store must take the wrapped file, so reset it in the zone.
      await SdkStateStore().resetForTest(directoryProvider: () async => h.dir);
      h.initialLink = 'https://demo.adto.app/spring';
      await FlutterAdto().initialize(_waiting);
      await h.settle();
      // enabled (awaited alone); then install_id and the held link's
      // last_open within a few ms of each other.
      await FlutterAdto().setEnabled(true);
      await h.settle();
    }, createFile: createFile);

    // What the next launch reads back must still be the whole state.
    final text = await File(statePath).readAsString();
    expect(
      () => jsonDecode(text),
      returnsNormally,
      reason: 'state file after two overlapping writes: $text',
    );
    expect((jsonDecode(text) as Map)['enabled'], isTrue);
  });
}

/// A File whose writeAsString truncates, then (for writer 1 only) waits
/// until writer 2 has closed, then writes: the shape of two writeAsString
/// calls interleaving on the I/O thread.
class _TruncateFirstFile implements File {
  _TruncateFirstFile(
    this._inner,
    this._beforeWrite,
    this._afterClose,
    this._next,
  );
  final File _inner;
  final Future<void> Function(int index) _beforeWrite;
  final void Function(int index) _afterClose;
  final int Function() _next;

  @override
  String get path => _inner.path;
  @override
  Future<bool> exists() => _inner.exists();
  @override
  Future<File> delete({bool recursive = false}) async {
    await _inner.delete(recursive: recursive);
    return this;
  }

  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      _inner.readAsString(encoding: encoding);
  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    final index = _next();
    final out = await _inner.open(mode: mode); // truncates now
    await _beforeWrite(index); // the other writer truncates meanwhile
    await out.writeString(contents, encoding: encoding);
    await out.close();
    _afterClose(index);
    return this;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}
