@TestOn('!windows')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// `tool/check_r8_keeps.sh` reads the class names the reader asks for from a
/// module's source: `android/`, or the folder given after the APK.
void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('adto_r8');
    // An APK with nothing in it, so every name asked for is reported missing.
    final analyzer = File('${temp.path}/apkanalyzer')
      ..writeAsStringSync('#!/bin/sh\n');
    await Process.run('chmod', ['+x', analyzer.path]);
  });
  tearDown(() => temp.delete(recursive: true));

  Future<String> check(List<String> arguments) async {
    final result = await Process.run(
      'bash',
      ['tool/check_r8_keeps.sh', ...arguments],
      environment: {'PATH': '${temp.path}:${Platform.environment['PATH']}'},
    );
    expect(result.exitCode, 1, reason: '${result.stderr}');
    return result.stdout as String;
  }

  test('reads the reader in android/ without a module folder', () async {
    expect(
      await check(['app.apk']),
      contains(
        'missing from the APK: C com.miui.referrer.api.GetAppsReferrerClient',
      ),
    );
  });

  test('reads the reader in the module folder it is given', () async {
    final source = File('${temp.path}/module/src/main/InstallReferrers.kt');
    await source.create(recursive: true);
    await source.writeAsString(
      [
        for (final name in ['A', 'B']) ...[
          '        clientClass = "com.example.$name",',
          '        listenerClass = "com.example.${name}Listener",',
        ],
      ].join('\n'),
    );
    expect(
      await check(['app.apk', '${temp.path}/module']),
      contains('missing from the APK: C com.example.BListener'),
    );
  });
}
