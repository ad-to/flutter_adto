import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_adto/flutter_adto.dart';
import 'package:flutter_adto/src/services/event_queue_service.dart';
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

  test('a repeat identify while collection is off is skipped, '
      'not queued once per call', () async {
    await FlutterAdto().initialize(_waiting);
    await FlutterAdto().identify(customerId: 'cust-1', name: 'Ada');
    await FlutterAdto().identify(customerId: 'cust-1', name: 'Ada');
    await FlutterAdto().identify(customerId: 'cust-1', name: 'Ada');
    await FlutterAdto().setEnabled(true);
    await h.until(() => _sentEvents(h).isNotEmpty);
    final identifies =
        _sentEvents(h).where((e) => e['type'] == 'identify').toList();
    expect(identifies, hasLength(1));
  });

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

  test(
    'pending identify uses the latest identity, including after a switch back',
    () async {
      await FlutterAdto().initialize(_waiting);
      for (final id in ['A', 'B', 'A', 'A']) {
        await FlutterAdto().identify(customerId: id);
      }
      await FlutterAdto().trackEvent('cart');
      await FlutterAdto().setEnabled(true);
      await h.until(() => _sentEvents(h).isNotEmpty);
      expect(_sentEvents(h).map((e) => e['customer_id']), ['A', 'B', 'A', 'A']);
    },
  );

  test('pending identify checks the saved queue on restart', () async {
    await FlutterAdto().initialize(_waiting);
    await FlutterAdto().identify(customerId: 'A');
    await h.relaunch();
    await FlutterAdto().initialize(_waiting);
    await FlutterAdto().identify(customerId: 'A');
    await FlutterAdto().setEnabled(true);
    await h.until(() => _sentEvents(h).isNotEmpty);
    expect(_sentEvents(h), hasLength(1));
  });

  test('a pending identify that changes only the gender is kept, '
      'including a change back', () async {
    await FlutterAdto().initialize(_waiting);
    for (final gender in [
      AdtoGender.female,
      AdtoGender.male,
      AdtoGender.female,
      AdtoGender.female,
      null,
      null,
    ]) {
      await FlutterAdto().identify(customerId: 'A', gender: gender);
    }
    await FlutterAdto().setEnabled(true);
    await h.until(() => _sentEvents(h).isNotEmpty);
    expect(_sentEvents(h).map((e) => e['gender']), ['f', 'm', 'f', null]);
  });

  test('a pending identify that changes the sign-in method or the gender is '
      'kept, including a change back', () async {
    await FlutterAdto().initialize(_waiting);
    for (final (method, gender) in [
      (AdtoSignInMethod.google, AdtoGender.female),
      (AdtoSignInMethod.google, AdtoGender.female),
      (AdtoSignInMethod.google, AdtoGender.male),
      (AdtoSignInMethod.apple, AdtoGender.male),
      (AdtoSignInMethod.google, AdtoGender.male),
      (AdtoSignInMethod.unknown, AdtoGender.male),
      (AdtoSignInMethod.unknown, AdtoGender.male),
    ]) {
      await FlutterAdto().identify(
        customerId: 'A',
        gender: gender,
        signInMethod: method,
      );
    }
    await FlutterAdto().setEnabled(true);
    await h.until(() => _sentEvents(h).isNotEmpty);
    expect(_sentEvents(h).map((e) => (e['sign_in_method'], e['gender'])), [
      ('google', 'f'),
      ('google', 'm'),
      ('apple', 'm'),
      ('google', 'm'),
      (null, 'm'),
    ]);
  });

  test(
    'switching customers and back while pending keeps each gender',
    () async {
      await FlutterAdto().initialize(_waiting);
      for (final (id, gender) in [
        ('A', AdtoGender.female),
        ('B', AdtoGender.male),
        ('A', AdtoGender.female),
        ('A', AdtoGender.female),
      ]) {
        await FlutterAdto().identify(customerId: id, gender: gender);
      }
      await FlutterAdto().trackEvent('cart');
      await FlutterAdto().setEnabled(true);
      await h.until(() => _sentEvents(h).isNotEmpty);
      expect(_sentEvents(h).map((e) => (e['customer_id'], e['gender'])), [
        ('A', 'f'),
        ('B', 'm'),
        ('A', 'f'),
        ('A', null), // the cart event: a gender goes on identify only
      ]);
    },
  );

  test(
    'a pending gender is compared with the saved queue on restart',
    () async {
      await FlutterAdto().initialize(_waiting);
      await FlutterAdto().identify(customerId: 'A', gender: AdtoGender.female);
      await h.relaunch();
      await FlutterAdto().initialize(_waiting);
      await FlutterAdto().identify(customerId: 'A', gender: AdtoGender.female);
      await FlutterAdto().identify(customerId: 'A', gender: AdtoGender.male);
      await FlutterAdto().setEnabled(true);
      await h.until(() => _sentEvents(h).isNotEmpty);
      expect(_sentEvents(h).map((e) => e['gender']), ['f', 'm']);
    },
  );

  test('a no discards a pending identify with its gender', () async {
    await FlutterAdto().initialize(_waiting);
    await FlutterAdto().identify(customerId: 'A', gender: AdtoGender.female);
    final queue = File('${h.dir.path}/.adto_event_queue.jsonl');
    expect(await queue.readAsString(), contains('"gender":"f"'));
    await FlutterAdto().setEnabled(false);
    await FlutterAdto().identify(customerId: 'A', gender: AdtoGender.male);
    expect(await queue.readAsString(), isEmpty);
    await FlutterAdto().setEnabled(true);
    await h.settle();
    expect(_sentEvents(h), isEmpty);
  });

  test('opt-out forgets the gender, so the same identify is sent again '
      'after a new yes', () async {
    final state = File('${h.dir.path}/.adto_sdk_state.json');
    Future<Map> saved() async => jsonDecode(await state.readAsString()) as Map;
    Future<void> identify() =>
        FlutterAdto().identify(customerId: 'A', gender: AdtoGender.female);

    await FlutterAdto().initialize(_config);
    await identify();
    await FlutterAdto().flush();
    await h.settle();
    expect(_sentEvents(h).single['gender'], 'f');
    expect(jsonDecode((await saved())['last_identify'] as String).last, 'f');

    // One more identify is still being saved as the opt-out arrives.
    final inFlight = FlutterAdto().identify(
      customerId: 'A',
      gender: AdtoGender.male,
    );
    await FlutterAdto().setEnabled(false);
    await inFlight;
    await identify();
    expect(SdkStateStore().lastIdentify, isNull);
    expect((await saved()).keys, isNot(contains('last_identify')));
    expect((await saved()).keys, isNot(contains('customer_id')));

    await h.relaunch();
    await FlutterAdto().initialize(_config);
    await identify();
    await FlutterAdto().setEnabled(true);
    await h.settle();
    expect(_sentEvents(h), isEmpty);
    await identify();
    await FlutterAdto().flush();
    await h.until(() => _sentEvents(h).isNotEmpty);
    expect(_sentEvents(h).single['gender'], 'f');
  });

  test('an identify with a gender is ignored while the saved choice '
      'cannot be read', () async {
    final state = File('${h.dir.path}/.adto_sdk_state.json');
    await state.writeAsString('');
    await h.relaunch();
    await FlutterAdto().initialize(_config);
    await FlutterAdto().identify(customerId: 'A', gender: AdtoGender.female);
    expect(EventQueueService().pendingCount, 0);
    expect(await state.readAsString(), isEmpty);
    await FlutterAdto().setEnabled(true);
    await h.settle();
    expect(_sentEvents(h), isEmpty);
  });

  test('a slow handleUrl emits before a later platform link', () async {
    await FlutterAdto().initialize(_config);
    final slow = Completer<void>();
    final fast = Completer<void>();
    h.answer = (request) async {
      if (request.url.path.endsWith('/resolve/demo/slow')) await slow.future;
      if (request.url.path.endsWith('/resolve/demo/fast')) fast.complete();
      return null;
    };
    final emitted = <String>[];
    final sub = FlutterAdto().onLinkClick.listen((c) => emitted.add(c.slug));
    final inApp = FlutterAdto().handleUrl('https://demo.adto.app/slow');
    h.emitLink('https://demo.adto.app/fast');
    await fast.future;
    await pumpEventQueue();
    slow.complete();
    await inApp;
    await pumpEventQueue();
    await sub.cancel();
    expect(emitted, ['slow', 'fast']);
  });

  test('denial drops pending link reports and ignores later ones', () async {
    h.initialLink = 'https://demo.adto.app/spring';
    await FlutterAdto().initialize(_waiting);
    await h.settle();
    await FlutterAdto().setEnabled(false);
    await FlutterAdto().handleUrl('https://demo.adto.app/summer');
    await FlutterAdto().setEnabled(true);
    await h.settle();
    expect(h.paths, isNot(contains('POST /api/v1/clicks')));
    expect(h.paths, isNot(contains('POST /api/v1/app-opens')));
  });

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
