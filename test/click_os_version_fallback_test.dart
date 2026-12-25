import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_adto/flutter_adto.dart';
import 'package:flutter_adto/src/adto_impl.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sdk_harness_test.dart' show Harness;

/// In a file of its own: device_info_plus keeps the first answer it gets.
void main() {
  const channel = MethodChannel('dev.fluttercommunity.plus/device_info');
  late Harness h;

  setUp(() async {
    h = Harness();
    await h.setUp();
  });
  tearDown(() async {
    FlutterAdtoImpl.debugIsIOS = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await h.tearDown();
  });

  test(
    'a link click on iOS has a version when the device read fails',
    () async {
      FlutterAdtoImpl.debugIsIOS = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (_) async => throw 'no answer');
      h.initialLink = 'https://demo.adto.app/spring';
      await FlutterAdto().initialize(
        const AdtoConfig(
          apiKey: 'adto_0123456789abcdef0123456789abcdef',
          collect: {},
        ),
      );
      await h.until(() => h.paths.contains('POST /api/v1/clicks'));
      final click = h.requests.singleWhere(
        (r) => r.url.path.endsWith('/clicks'),
      );
      expect(jsonDecode(click.body)['os_version'], matches(r'^\d+(\.\d+)*$'));
    },
  );
}
