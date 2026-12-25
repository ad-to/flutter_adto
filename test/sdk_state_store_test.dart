import 'dart:io';

import 'package:flutter_adto/src/services/sdk_state_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory tempDir;
  final store = SdkStateStore();

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('adto_state_test');
    await store.resetForTest(directoryProvider: () async => tempDir);
  });

  tearDown(() async {
    await store.resetForTest();
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  });

  test('persisted state survives a restart once loaded', () async {
    await store.setCustomerId('user-42');
    await store.setEnabled(false);
    await store.setInstallId('install-1');

    await store.resetForTest(
      directoryProvider: () async => tempDir,
      simulateRestart: true,
    );
    expect(store.customerId, isNull, reason: 'getters read memory only');

    await store.load();
    expect(store.customerId, isNull);
    expect(store.enabled, isFalse);
    expect(store.installId, 'install-1');
  });

  test(
    'a setter racing the first load keeps the other persisted fields',
    () async {
      await store.setCustomerId('user-42');
      await store.setEnabled(true);

      await store.resetForTest(
        directoryProvider: () async => tempDir,
        simulateRestart: true,
      );
      await Future.wait([store.load(), store.setInstallId('install-2')]);

      await store.resetForTest(
        directoryProvider: () async => tempDir,
        simulateRestart: true,
      );
      await store.load();
      expect(store.customerId, 'user-42');
      expect(store.enabled, isTrue);
      expect(store.installId, 'install-2');
    },
  );

  test('the last identify survives restart until opt-out or logout', () async {
    await store.setCustomerId('user-42', identifyKey: 'k1');

    await store.resetForTest(
      directoryProvider: () async => tempDir,
      simulateRestart: true,
    );
    await store.load();
    expect(store.lastIdentify, 'k1');

    await store.setEnabled(false);
    expect(store.lastIdentify, isNull);
    expect(store.customerId, isNull);

    await store.setEnabled(true);
    await store.setCustomerId('user-42', identifyKey: 'k2');
    await store.setCustomerId(null);
    expect(store.lastIdentify, isNull);
  });

  test(
    'without a stored choice the config default applies; a choice wins',
    () async {
      store.defaultEnabled = false;
      expect(store.enabled, isFalse);
      await store.setEnabled(true);
      await store.resetForTest(
        directoryProvider: () async => tempDir,
        simulateRestart: true,
      );
      await store.load();
      store.defaultEnabled = false;
      expect(store.enabled, isTrue);
    },
  );

  test('collection is enabled by default and the choice persists', () async {
    expect(store.enabled, isTrue);
    await store.setEnabled(false);
    await store.resetForTest(
      directoryProvider: () async => tempDir,
      simulateRestart: true,
    );
    await store.load();
    expect(store.enabled, isFalse);

    await store.setEnabled(true);
    await store.resetForTest(
      directoryProvider: () async => tempDir,
      simulateRestart: true,
    );
    await store.load();
    expect(store.enabled, isTrue);
  });

  test('the ping day survives a restart', () async {
    await store.setPingDay('2026-10-18');
    await store.resetForTest(
      directoryProvider: () async => tempDir,
      simulateRestart: true,
    );
    await store.load();
    expect(store.pingDay, '2026-10-18');
  });

  test('only a file that exists and cannot be read is unreadable', () async {
    final file = File('${tempDir.path}/.adto_sdk_state.json');
    Future<void> restart() async {
      await store.resetForTest(
        directoryProvider: () async => tempDir,
        simulateRestart: true,
      );
      await store.load();
    }

    await restart();
    expect(store.unreadable, isFalse, reason: 'nothing saved');
    expect(store.enabled, isTrue);

    // Another field of the wrong type does not hide a readable choice.
    await file.writeAsString('{"enabled":true,"customer_id":7}');
    await restart();
    expect(store.unreadable, isFalse);
    expect(store.enabled, isTrue);

    await file.writeAsString('');
    await restart();
    expect(store.unreadable, isTrue);
    expect(store.enabled, isFalse);
    await store.setInstallId('install-1');
    expect(await file.readAsString(), isEmpty);

    // A fresh answer is written, and reads back.
    await store.setEnabled(true);
    expect(store.unreadable, isFalse);
    await restart();
    expect(store.unreadable, isFalse);
    expect(store.enabled, isTrue);

    // Something other than a file in its place cannot be read either.
    await file.delete();
    await Directory(file.path).create();
    await restart();
    expect(store.unreadable, isTrue);
  });
}
