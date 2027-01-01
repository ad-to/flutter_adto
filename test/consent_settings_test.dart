import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_adto/flutter_adto.dart';
import 'package:flutter_adto/src/adto_impl.dart';
import 'package:flutter_adto/src/services/install_state_store.dart';
import 'package:flutter_adto/src/services/sdk_config_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'sdk_harness_test.dart' show Harness, config;

/// A yes that starts collection waits for the dashboard's settings as the
/// first launch does, so a switch that is off there counts for the first
/// pasteboard read and the first Apple Ads token too.
void main() {
  late Harness h;
  const settings = '/api/v1/sdk-config';
  const copied = 'https://demo.adto.app/spring?adto_click=abcdefgh1234';
  const waiting = AdtoConfig(
    apiKey: 'adto_0123456789abcdef0123456789abcdef',
    baseUrl: 'https://api.adto.app',
    linkRootDomain: 'adto.app',
    enabled: false,
  );

  /// The settings requests that wait for their answer, in order.
  late List<Completer<http.Response?>> asked;

  http.Response dashboard({required bool reads}) => http.Response(
    jsonEncode({
      'app_id': 'app-1',
      'read_clipboard_on_install': reads,
      'apple_ads_token': reads,
      'cache_seconds': 3600,
    }),
    200,
    headers: {'content-type': 'application/json', 'x-request-id': 'r'},
  );

  setUp(() async {
    h = Harness();
    await h.setUp();
    final now = DateTime.now().millisecondsSinceEpoch;
    h
      ..deviceId = 'device-1'
      ..pasteboardUrl = copied
      ..attributionToken = 'apple-ads-token'
      ..installDates = {
        'executableCtime': now - 86400000,
        'libraryCtime': now,
        'documentsCtime': now,
        'keychainFirstInstall': now,
      };
    FlutterAdtoImpl.debugIsIOS = true;
    FlutterAdtoImpl.debugOsVersion = 'Version 17.5.1 (Build 21F90)';
    asked = [];
    h.answer = (r) async {
      if (r.url.path != settings) return null;
      final answer = Completer<http.Response?>();
      asked.add(answer);
      return answer.future;
    };
  });
  tearDown(() async {
    for (final answer in asked) {
      if (!answer.isCompleted) answer.complete(dashboard(reads: false));
    }
    await FlutterAdto().dispose();
    FlutterAdtoImpl.debugIsIOS = null;
    FlutterAdtoImpl.debugOsVersion = null;
    await h.tearDown();
  });

  List<Map<String, dynamic>> installs() => [
    for (final r in h.requests)
      if (r.url.path == '/api/v1/app-installs')
        jsonDecode(r.body) as Map<String, dynamic>,
  ];
  File file(String name) => File('${h.dir.path}/$name');

  void nothingRead() {
    expect(h.pasteboardReads, 0);
    expect(h.attributionTokenReads, 0);
    expect(installs(), isEmpty);
  }

  /// Time to do something wrong, while an answer is held back. Not
  /// `settle`, which on a slow machine takes longer than the SDK waits.
  Future<void> pause() =>
      Future<void>.delayed(const Duration(milliseconds: 300));

  Future<void> sayYes() async {
    await FlutterAdto().setEnabled(true);
    await h.until(() => asked.isNotEmpty);
    await pause();
  }

  test('a switch that is off counts for the first read after a yes', () async {
    await FlutterAdto().initialize(waiting);
    await sayYes();
    nothingRead();
    asked.single.complete(dashboard(reads: false));
    await h.until(() => installs().isNotEmpty);
    expect(h.pasteboardReads, 0);
    expect(h.attributionTokenReads, 0);
    expect(installs().single.containsKey('clipboard_url'), isFalse);
    expect(installs().single.containsKey('asa_token'), isFalse);
  });

  test('a switch that is on lets it read, once', () async {
    await FlutterAdto().initialize(waiting);
    await sayYes();
    nothingRead();
    asked.single.complete(dashboard(reads: true));
    await h.until(() => installs().isNotEmpty);
    await h.settle();
    expect(h.pasteboardReads, 1);
    expect(installs().single['clipboard_url'], copied);
    expect(installs().single['asa_token'], 'apple-ads-token');
  });

  test('what needs no settings starts at once', () async {
    h.initialLink = 'https://demo.adto.app/summer';
    await FlutterAdto().initialize(waiting);
    await FlutterAdto().trackEvent('before');
    await sayYes();
    const atOnce = [
      'POST /api/v1/clicks',
      'POST /api/v1/app-opens',
      'POST /api/v1/device-ping',
    ];
    await h.until(() => atOnce.every(h.paths.contains));
    expect(h.paths, containsAll(atOnce));
    // The events wait for the install, to carry its id. Neither they nor the
    // app coming back start it early.
    TestWidgetsFlutterBinding.instance
      ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
      ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    unawaited(FlutterAdto().flush());
    await pause();
    expect(h.paths, isNot(contains('POST /api/v1/events')));
    nothingRead();
    asked.single.complete(dashboard(reads: false));
    await h.until(() => h.paths.contains('POST /api/v1/events'));
    expect(installs(), hasLength(1));
    final batch = h.requests.singleWhere((r) => r.url.path == '/api/v1/events');
    expect((jsonDecode(batch.body) as Map)['install_id'], isNotNull);
  });

  test('without an answer it registers after 2.5 seconds', () async {
    await FlutterAdto().initialize(waiting);
    final since = Stopwatch()..start();
    await FlutterAdto().setEnabled(true);
    await h.until(() => installs().isNotEmpty);
    expect(since.elapsedMilliseconds, greaterThan(2400));
    expect(installs().single['clipboard_url'], copied);
    // The late answer is still kept for the next launch.
    asked.single.complete(dashboard(reads: false));
    await h.settle();
    expect(SdkConfigStore().config?.readClipboardOnInstall, isFalse);
  });

  test('without a connection it does not wait', () async {
    h.answer =
        (r) async =>
            r.url.path == settings
                ? throw const SocketException('no network')
                : null;
    await FlutterAdto().initialize(waiting);
    final since = Stopwatch()..start();
    await FlutterAdto().setEnabled(true);
    await h.until(() => installs().isNotEmpty);
    expect(since.elapsedMilliseconds, lessThan(2000));
  });

  test('saved settings count at once, also old ones', () async {
    file(SdkConfigStore.fileName).writeAsStringSync(
      jsonEncode({
        'fetched_at':
            DateTime.now()
                .toUtc()
                .subtract(const Duration(days: 3))
                .toIso8601String(),
        'config': {
          'app_id': 'app-1',
          'cache_seconds': 3600,
          'read_clipboard_on_install': false,
          'apple_ads_token': false,
        },
      }),
    );
    await FlutterAdto().initialize(waiting);
    final since = Stopwatch()..start();
    await sayYes();
    await h.until(() => installs().isNotEmpty);
    // Asked again, but not waited for.
    expect(asked.single.isCompleted, isFalse);
    expect(since.elapsedMilliseconds, lessThan(2400));
    expect(installs(), hasLength(1));
    expect(h.pasteboardReads, 0);
    expect(h.attributionTokenReads, 0);
  });

  test('a no while it waits: nothing is read, sent or used up', () async {
    await FlutterAdto().initialize(waiting);
    await sayYes();
    await FlutterAdto().setEnabled(false);
    asked.single.complete(dashboard(reads: true));
    await h.settle();
    nothingRead();
    expect(SdkConfigStore().config, isNull);
    expect(file(InstallStateStore.fileName).existsSync(), isFalse);

    // The next yes asks again, and its answer counts.
    await FlutterAdto().setEnabled(true);
    await h.until(() => asked.length == 2);
    await pause();
    nothingRead();
    asked.last.complete(dashboard(reads: true));
    await h.until(() => installs().isNotEmpty);
    await h.settle();
    expect(installs().single['attempt'], 1);
    expect(installs().single['clipboard_url'], copied);
    expect(installs().single['asa_token'], 'apple-ads-token');
  });

  for (final (name, start) in [
    ('the first launch', config),
    ('an earlier yes', waiting),
  ]) {
    test('a no and a yes while $name waits: the last yes counts', () async {
      final started = FlutterAdto().initialize(start);
      if (start == waiting) {
        await started;
        await FlutterAdto().setEnabled(true);
      }
      await h.until(() => asked.length == 1);
      await FlutterAdto().setEnabled(false);
      await FlutterAdto().setEnabled(true);
      await h.until(() => asked.length == 2);
      // The answer to the first question is not used, and starts nothing.
      asked.first.complete(dashboard(reads: true));
      await pause();
      nothingRead();
      asked.last.complete(dashboard(reads: false));
      await started;
      await h.until(() => installs().isNotEmpty);
      await h.settle();
      expect(installs(), hasLength(1));
      expect(h.pasteboardReads, 0);
      expect(h.attributionTokenReads, 0);
    });
  }
}
