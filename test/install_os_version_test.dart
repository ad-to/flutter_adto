import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_adto/flutter_adto.dart';
import 'package:flutter_adto/src/adto_impl.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sdk_harness_test.dart' show Harness;

/// The OS version goes out without the device tier: the plain one, and none
/// of the hardware beside it.
void main() {
  const config = AdtoConfig(
    apiKey: 'adto_0123456789abcdef0123456789abcdef',
    collect: {},
  );
  const channel = MethodChannel('dev.fluttercommunity.plus/device_info');
  late Harness h;

  setUp(() async {
    h = Harness();
    await h.setUp();
  });
  tearDown(() async {
    FlutterAdtoImpl.debugIsAndroid = null;
    FlutterAdtoImpl.debugIsIOS = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await h.tearDown();
  });

  Future<Map> installFrom(Map<String, Object?> deviceInfo) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => deviceInfo);
    await FlutterAdto().initialize(config);
    await h.until(() => h.paths.contains('POST /api/v1/app-installs'));
    final install = h.requests.singleWhere(
      (r) => r.url.path == '/api/v1/app-installs',
    );
    return jsonDecode(install.body) as Map;
  }

  test('Android sends its version without the device tier', () async {
    FlutterAdtoImpl.debugIsAndroid = true;
    final body = await installFrom(_android);
    expect(body['os_version'], '14');
    expect(body, isNot(contains('device_model')));
    expect(body, isNot(contains('os_build')));
  });

  test('iOS sends its version without the device tier', () async {
    FlutterAdtoImpl.debugIsIOS = true;
    final body = await installFrom(_ios);
    expect(body['os_version'], '17.5');
    expect(body, isNot(contains('device_model')));
  });
}

const _android = <String, Object?>{
  'version': {
    'codename': 'REL',
    'incremental': '1',
    'previewSdkInt': 0,
    'release': '14',
    'sdkInt': 34,
  },
  'board': 'b',
  'bootloader': 'b',
  'brand': 'google',
  'device': 'd',
  'display': 'AP4A.250105.002',
  'fingerprint': 'f',
  'hardware': 'h',
  'host': 'h',
  'id': 'AP4A.250105.002',
  'manufacturer': 'Google',
  'model': 'Pixel 9',
  'product': 'p',
  'tags': 't',
  'time': 0,
  'type': 'user',
  'isPhysicalDevice': true,
  'freeDiskSize': 1,
  'totalDiskSize': 1,
  'isLowRamDevice': false,
  'physicalRamSize': 1,
  'availableRamSize': 1,
};

const _ios = <String, Object?>{
  'name': 'iPhone',
  'systemName': 'iOS',
  'systemVersion': '17.5',
  'model': 'iPhone',
  'modelName': 'iPhone 15',
  'localizedModel': 'iPhone',
  'identifierForVendor': 'v',
  'freeDiskSize': 1,
  'totalDiskSize': 1,
  'isPhysicalDevice': true,
  'physicalRamSize': 1,
  'availableRamSize': 1,
  'isiOSAppOnMac': false,
  'isiOSAppOnVision': false,
  'utsname': {
    'sysname': 'Darwin',
    'nodename': 'iPhone',
    'release': '23.5.0',
    'version': 'v',
    'machine': 'iPhone16,1',
  },
};
