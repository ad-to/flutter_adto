import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_adto/flutter_adto.dart';
import 'package:flutter_adto/src/services/event_queue_service.dart';
import 'package:flutter_adto/src/services/sdk_state_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sdk_harness_test.dart' show Harness;

void main() {
  const key = 'adto_0123456789abcdef0123456789abcdef';
  const config = AdtoConfig(apiKey: key);
  final storageError = throwsA(
    isA<AdtoError>().having((e) => e.type, 'type', AdtoErrorType.configuration),
  );
  late Harness h;
  late File state;
  late File queue;

  setUp(() async {
    h = Harness();
    await h.setUp();
    state = File('${h.dir.path}/.adto_sdk_state.json');
    queue = File('${h.dir.path}/.adto_event_queue.jsonl');
  });
  tearDown(() => h.tearDown());

  Future<void> expectSilent() async {
    final sdk = FlutterAdto();
    expect(await sdk.isEnabled(), isFalse);
    await sdk.trackEvent('denied');
    await sdk.flush();
    await h.settle();
    expect(h.paths, isEmpty);
  }

  Future<void> restartDenied() async {
    await h.relaunch();
    await FlutterAdto().initialize(config);
    await expectSilent();
    expect(EventQueueService().pendingCount, 0);
    expect(await queue.readAsString(), isEmpty);
    expect(SdkStateStore().customerId, isNull);
    await FlutterAdto().setEnabled(true);
    await h.settle();
    expect(h.paths, isNot(contains('POST /api/v1/events')));
  }

  test(
    'failed denial retries once, reports an error and stops delivery',
    () async {
      final sdk = FlutterAdto();
      await sdk.initialize(config);
      await h.settle();
      await sdk.trackEvent('before');
      h.requests.clear();
      var attempts = 0;
      await IOOverrides.runZoned(
        () async {
          final denial = sdk.setEnabled(false);
          expect(SdkStateStore().denied, isTrue);
          await expectLater(denial, storageError);
        },
        createFile: (path) {
          if (path == '${state.path}.tmp') {
            attempts++;
            throw const FileSystemException('state unavailable');
          }
          return Zone.root.run(() => File(path));
        },
      );
      expect(attempts, 2);
      await expectLater(sdk.setEnabled(true), storageError);
      await expectSilent();
      expect(await queue.readAsString(), contains('before'));
      await sdk.setEnabled(false);
      expect(await queue.readAsString(), isEmpty);
    },
  );

  test('a transient denial failure recovers before a racing enable', () async {
    final sdk = FlutterAdto();
    await sdk.initialize(const AdtoConfig(apiKey: key, enabled: false));
    await sdk.trackEvent('before');
    var failed = false;
    bool? savedAtClear;
    await IOOverrides.runZoned(
      () async {
        await Future.wait([sdk.setEnabled(false), sdk.setEnabled(true)]);
      },
      createFile: (path) {
        if (path == '${state.path}.tmp' && !failed) {
          failed = true;
          throw const FileSystemException('transient');
        }
        if (path == '${queue.path}.tmp' && state.existsSync()) {
          savedAtClear =
              jsonDecode(state.readAsStringSync())['enabled'] as bool?;
        }
        return Zone.root.run(() => File(path));
      },
    );
    expect(savedAtClear, isFalse);
    expect(await sdk.isEnabled(), isTrue);
    await h.settle();
    expect(h.paths, isNot(contains('POST /api/v1/events')));
  });

  test('a kill at the first queue write leaves a durable denial', () async {
    final sdk = FlutterAdto();
    await sdk.initialize(const AdtoConfig(apiKey: key, enabled: false));
    await sdk.identify(customerId: 'before');
    // Capture exactly the files a new process would see when cleanup starts.
    late String stateAtKill;
    late String queueAtKill;
    await IOOverrides.runZoned(
      () async {
        await sdk.setEnabled(false);
      },
      createFile: (path) {
        if (path == '${queue.path}.tmp') {
          stateAtKill = state.readAsStringSync();
          queueAtKill = queue.readAsStringSync();
        }
        return Zone.root.run(() => File(path));
      },
    );
    expect(jsonDecode(stateAtKill)['enabled'], isFalse);
    expect(queueAtKill, contains('before'));
    await state.writeAsString(stateAtKill);
    await queue.writeAsString(queueAtKill);
    await restartDenied();
  });

  test(
    'failed queue cleanup reports an error and startup discards leftovers',
    () async {
      final sdk = FlutterAdto();
      await sdk.initialize(const AdtoConfig(apiKey: key, enabled: false));
      await sdk.trackEvent('before');
      final blocked = await Directory('${queue.path}.tmp').create();
      await expectLater(sdk.setEnabled(false), storageError);
      expect(jsonDecode(await state.readAsString())['enabled'], isFalse);
      await expectLater(sdk.setEnabled(true), storageError);
      await expectSilent();
      expect(await queue.readAsString(), contains('before'));
      await h.relaunch();
      await expectLater(FlutterAdto().initialize(config), storageError);
      expect(EventQueueService().pendingCount, 0);
      expect(h.paths, isEmpty);
      await blocked.delete();
      await File('${queue.path}.tmp').writeAsString('{"partial":');
      await restartDenied();
      expect(await File('${queue.path}.tmp').exists(), isFalse);
    },
  );

  group('a saved choice that cannot be read', () {
    const link = 'https://demo.adto.app/spring';
    final savedDenial = jsonEncode({'enabled': false, 'install_id': 'kept'});
    final damaged = {
      'truncated': '{"enabled":false',
      'not an object': '[false]',
      'enabled of the wrong type': '{"enabled":"false","customer_id":"old"}',
      'enabled null': '{"enabled":null}',
    };
    late String leftover;

    /// What an earlier launch left: [saved] and one unsent event.
    Future<void> leave(String saved) async {
      leftover =
          '${jsonEncode({'type': 'custom', 'event_name': 'old_event', 'client_event_id': 'old-1', 'client_timestamp': DateTime.now().toUtc().toIso8601String()})}\n';
      await state.writeAsString(saved);
      await queue.writeAsString(leftover);
    }

    /// Runs [body] while reading the state file fails, as under iOS file
    /// protection. Writes to it would still go through.
    Future<void> whileUnreadable(Future<void> Function() body) =>
        IOOverrides.runZoned(
          () async {
            await h.relaunch();
            await body();
          },
          createFile:
              (path) =>
                  path == state.path
                      ? _UnreadableFile(path)
                      : Zone.root.run(() => File(path)),
        );

    /// A session that must send nothing and leave the disk as it was.
    Future<void> expectClosedSession(String saved) async {
      final sdk = FlutterAdto();
      final clicks = <AdtoLinkClick>[];
      final sub = sdk.onLinkClick.listen(clicks.add);
      final printed = <String>[];
      await runZoned(
        () => sdk.initialize(
          const AdtoConfig(apiKey: key, enableDebugLogging: true),
        ),
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line),
        ),
      );
      await h.settle();
      expect(
        printed.where((line) => line.startsWith('Warning:')),
        hasLength(1),
      );
      expect(await sdk.isEnabled(), isFalse);
      await sdk.identify(customerId: 'during');
      await sdk.trackEvent('during');
      await sdk.trackScreenView('during');
      await sdk.trackConversion(revenue: 1);
      await sdk.handleUrl('https://demo.adto.app/summer');
      await sdk.logout();
      await sdk.flush();
      // Writes other parts of the SDK make must not replace the file either.
      await SdkStateStore().setInstallId('other');
      await SdkStateStore().setPingDay('2026-12-20');
      await h.settle();
      await sub.cancel();

      expect(h.paths, isEmpty);
      expect(clicks.map((c) => c.slug), contains('spring'));
      expect(await queue.readAsString(), leftover);
      expect(await state.readAsString(), saved);
    }

    test('a read error: nothing sent, saved data left as it was', () async {
      await leave(savedDenial);
      h.initialLink = link;
      await whileUnreadable(() => expectClosedSession(savedDenial));
    });

    for (final MapEntry(key: name, value: saved) in damaged.entries) {
      test(
        'a damaged file ($name): nothing sent, saved data left as it was',
        () async {
          await leave(saved);
          h.initialLink = link;
          await h.relaunch();
          await expectClosedSession(saved);
        },
      );
    }

    test('the next start reads again and honours the denial', () async {
      await leave(savedDenial);
      h.initialLink = link;
      await whileUnreadable(() => expectClosedSession(savedDenial));
      h.initialLink = null;
      await h.relaunch();
      await FlutterAdto().initialize(config);
      await expectSilent();
      expect(jsonDecode(await state.readAsString())['enabled'], isFalse);
      expect(await queue.readAsString(), isEmpty);
    });

    test('setEnabled(true) sends new events and nothing from before', () async {
      await leave(savedDenial);
      h.initialLink = link;
      await whileUnreadable(() async {
        final sdk = FlutterAdto();
        await sdk.initialize(config);
        await h.settle();
        await sdk.handleUrl('https://demo.adto.app/summer');
        expect(h.paths, isEmpty);
        await sdk.setEnabled(true);
        expect(await sdk.isEnabled(), isTrue);
        await sdk.trackEvent('new_event');
        await sdk.flush();
        await h.settle();
      });
      final events = h.requests.where((r) => r.url.path == '/api/v1/events');
      final sent = events.map((r) => r.body).join();
      expect(sent, contains('new_event'));
      expect(sent, isNot(contains('old_event')));
      expect(sent, isNot(contains('during')));
      expect(
        h.paths.where((p) => p.contains('click') || p.contains('app-opens')),
        isEmpty,
        reason: 'links opened before the answer are not reported',
      );
      expect(jsonDecode(await state.readAsString())['enabled'], isTrue);
    });

    test('setEnabled(false) saves the denial and clears the queue', () async {
      await leave('{');
      await h.relaunch();
      await FlutterAdto().initialize(config);
      await FlutterAdto().setEnabled(false);
      expect(jsonDecode(await state.readAsString())['enabled'], isFalse);
      expect(await queue.readAsString(), isEmpty);
      await expectSilent();
    });

    test(
      'setEnabled(true) stays off if the old queue cannot be deleted',
      () async {
        await leave('{');
        await h.relaunch();
        await FlutterAdto().initialize(config);
        final blocked = await Directory('${queue.path}.tmp').create();
        await expectLater(FlutterAdto().setEnabled(true), storageError);
        await expectSilent();
        expect(await state.readAsString(), '{');
        await blocked.delete();
        await FlutterAdto().setEnabled(true);
        await h.settle();
        expect(await FlutterAdto().isEnabled(), isTrue);
        expect(h.paths, isNot(contains('POST /api/v1/events')));
      },
    );

    test('a first install, with nothing saved, collects as before', () async {
      expect(await state.exists(), isFalse);
      await h.relaunch();
      await FlutterAdto().initialize(config);
      await FlutterAdto().trackEvent('first');
      await FlutterAdto().flush();
      await h.settle();
      expect(await FlutterAdto().isEnabled(), isTrue);
      expect(h.paths, contains('POST /api/v1/app-installs'));
      expect(h.paths, contains('POST /api/v1/events'));
    });
  });
}

/// A state file that is there but cannot be read.
class _UnreadableFile implements File {
  _UnreadableFile(this.path);

  @override
  final String path;

  @override
  Future<bool> exists() async => true;

  @override
  Future<String> readAsString({Encoding encoding = utf8}) async =>
      throw FileSystemException('Operation not permitted', path);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
