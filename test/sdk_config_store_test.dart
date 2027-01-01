import 'dart:convert';
import 'dart:io';

import 'package:flutter_adto/flutter_adto.dart';
import 'package:flutter_adto/src/services/sdk_config_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'killed_write.dart';

/// The server's SDK settings are cached on disk for cache_seconds.
void main() {
  late Directory dir;
  final store = SdkConfigStore();

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('adto_sdk_config');
    store.resetForTest(directoryProvider: () async => dir);
  });
  tearDown(() async {
    store.resetForTest();
    await dir.delete(recursive: true);
  });

  final fixture =
      jsonDecode(File('test/fixtures/wire/sdk-config.json').readAsStringSync())
          as Map<String, dynamic>;

  test('parses the wire shape', () {
    final c = AdtoSdkConfig.fromJson(fixture);
    expect(c.fbAppId, '1234567890');
    expect(c.appleAdsToken, isTrue);
    expect(c.readClipboardOnInstall, isTrue);
    expect(c.linkHosts, [
      'go.acme.app',
      'acme.adto.app',
    ]); // as in the server's fixture
    expect(c.username, 'acme');
    expect(c.environment, AdtoEnvironment.live);
    expect(c.cacheSeconds, 3600);
    expect(
      AdtoSdkConfig.fromJson({...fixture, 'environment': 'test'}).environment,
      AdtoEnvironment.test,
    );
    expect(c.toJson()['environment'], 'live');
  });

  test('the Apple Ads switch is on unless the server says off', () {
    AdtoSdkConfig read(Map<String, dynamic> json) =>
        AdtoSdkConfig.fromJson({...fixture, ...json});
    expect(read({'apple_ads_token': false}).appleAdsToken, isFalse);
    expect(read({'apple_ads_token': null}).appleAdsToken, isTrue);
    expect(
      AdtoSdkConfig.fromJson(
        {...fixture}..remove('apple_ads_token'),
      ).appleAdsToken,
      isTrue,
    );
    // And it survives the cache.
    expect(
      AdtoSdkConfig.fromJson(
        read({'apple_ads_token': false}).toJson(),
      ).appleAdsToken,
      isFalse,
    );
  });

  test("Apple's ad reports: on, and no address, unless the server says so", () {
    final missing = AdtoSdkConfig.fromJson(const {'app_id': 'a'});
    expect(missing.appleAdReports, isTrue);
    expect(missing.appleAdReportsEndpoint, isNull);
    final set = AdtoSdkConfig.fromJson(const {
      'app_id': 'a',
      'apple_ad_reports': false,
      'apple_ad_reports_endpoint': 'https://adto.app',
    });
    for (final c in [set, AdtoSdkConfig.fromJson(set.toJson())]) {
      expect(c.appleAdReports, isFalse);
      expect(c.appleAdReportsEndpoint, 'https://adto.app');
    }
  });

  test(
    'a saved config survives a restart and is fresh for cache_seconds',
    () async {
      final t0 = DateTime(2026, 10, 14, 12);
      await store.save(AdtoSdkConfig.fromJson(fixture), now: t0);
      store.resetForTest(directoryProvider: () async => dir);
      final loaded = await store.load();
      expect(loaded?.fbAppId, '1234567890');
      expect(store.isFresh(now: t0.add(const Duration(minutes: 59))), isTrue);
      expect(store.isFresh(now: t0.add(const Duration(minutes: 61))), isFalse);
    },
  );

  File cache() => File('${dir.path}/${SdkConfigStore.fileName}');

  test('a kill during a write leaves the previous settings whole', () async {
    await store.save(AdtoSdkConfig.fromJson(fixture));
    await killedWhileWriting(
      () => store.save(
        AdtoSdkConfig.fromJson({...fixture, 'fb_app_id': '2222222222'}),
      ),
    );
    store.resetForTest(directoryProvider: () async => dir);
    expect((await store.load())?.fbAppId, '1234567890');
  });

  test('the fetch time is written in UTC', () async {
    final t = DateTime(2026, 10, 14, 12);
    await store.save(AdtoSdkConfig.fromJson(fixture), now: t);
    final json = jsonDecode(await cache().readAsString()) as Map;
    expect(json['fetched_at'], t.toUtc().toIso8601String());
  });

  test('a cache an older SDK wrote in local time is read as local', () async {
    await cache().writeAsString(
      jsonEncode({
        'fetched_at': '2026-10-14T12:00:00.000',
        'config': AdtoSdkConfig.fromJson(fixture).toJson(),
      }),
    );
    final t0 = DateTime(2026, 10, 14, 12);
    await store.load();
    expect(store.isFresh(now: t0.add(const Duration(minutes: 59))), isTrue);
    expect(store.isFresh(now: t0.add(const Duration(minutes: 61))), isFalse);
  });

  test('nothing cached is not fresh', () async {
    expect(await store.load(), isNull);
    expect(store.isFresh(), isFalse);
  });
}
