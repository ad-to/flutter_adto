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
}
