import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_adto/flutter_adto.dart';
import 'package:flutter_adto/src/adto_impl.dart';
import 'package:flutter_adto/src/services/sdk_config_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'sdk_harness_test.dart' show Harness, config;

/// What happens while the SDK still waits: an app that does not await a
/// logout, and answers that arrive after the user said no.
void main() {
  late Harness h;
  setUp(() async {
    h = Harness();
    await h.setUp();
  });
  tearDown(() => h.tearDown());

  /// Each sent event, as its name (or type) and its customer.
  List<(Object?, Object?)> sentEvents() => [
    for (final r in h.requests)
      if (r.url.path == '/api/v1/events')
        for (final e in (jsonDecode(r.body) as Map)['events'] as List)
          ((e as Map)['event_name'] ?? e['type'], e['customer_id']),
  ];

  /// Hold the answers to [path], then answer [reply] (or as usual).
  Completer<void> hold(String path, [http.Response? reply]) {
    final release = Completer<void>();
    h.answer = (request) async {
      if (request.url.path != path) return null;
      await release.future;
      return reply;
    };
    return release;
  }

  Future<void> start() async {
    await FlutterAdto().initialize(config);
    await h.settle();
  }

  group('a logout the app does not await', () {
    test('leaves the events tracked after it without the customer, and the '
        'earlier ones with it', () async {
      await start();
      await FlutterAdto().identify(customerId: 'c1');
      await FlutterAdto().trackEvent('before');
      final loggedOut = FlutterAdto().logout();
      final tracked = FlutterAdto().trackEvent('after');
      await Future.wait([loggedOut, tracked]);
      await FlutterAdto().flush();
      await h.settle();
      expect(sentEvents(), [
        ('identify', 'c1'),
        ('before', 'c1'),
        ('after', null),
      ]);
    });

    for (final next in ['c2', 'c1']) {
      test('keeps the customer of an identify ($next) made while it still '
          'sends', () async {
        await start();
        await FlutterAdto().identify(customerId: 'c1');
        final release = hold('/api/v1/events');
        final loggedOut = FlutterAdto().logout();
        await h.settle();
        final identified = FlutterAdto().identify(customerId: next);
        await h.settle();
        release.complete();
        await Future.wait([loggedOut, identified]);
        h.answer = null;
        await FlutterAdto().trackEvent('after');
        await FlutterAdto().flush();
        await h.settle();
        expect(sentEvents(), [
          ('identify', 'c1'),
          ('identify', next),
          ('after', next),
        ]);
      });
    }

    test('sends nothing more after a no given while it still sends, and '
        'saves no customer', () async {
      await start();
      await FlutterAdto().identify(customerId: 'c1');
      final release = hold('/api/v1/events');
      final loggedOut = FlutterAdto().logout();
      await h.settle();
      await FlutterAdto().setEnabled(false);
      release.complete();
      await loggedOut;
      await h.settle();
      expect(sentEvents(), [('identify', 'c1')]);
      final state = File('${h.dir.path}/.adto_sdk_state.json');
      expect(jsonDecode(state.readAsStringSync()), {
        'enabled': false,
        'install_id': isNotNull,
      });
    });
  });

  group('attribution asked for before a no', () {
    /// A later launch, which holds no verdict and so asks the server.
    Future<void> laterLaunch() async {
      await start();
      await h.relaunch();
      await start();
      expect(FlutterAdto().currentAppInstall, isNull);
    }

    test('does not register the install again after a yes, when the server '
        'knows no such install', () async {
      await laterLaunch();
      // A recovery rewrites this record before it registers again, which
      // takes longer than the pause below.
      final record = File('${h.dir.path}/.adto_install.json');
      final registered = record.readAsStringSync();
      final release = hold(
        '/api/v1/attribution',
        http.Response(
          '{"error":{"code":"install_not_found","message":"","request_id":"r"}}',
          404,
        ),
      );
      final asked = FlutterAdto().getAttributionData();
      await h.settle();
      await FlutterAdto().setEnabled(false);
      await FlutterAdto().setEnabled(true);
      release.complete();
      expect(await asked, isNull);
      await h.settle();
      expect(h.paths, contains('GET /api/v1/attribution'));
      expect(record.readAsStringSync(), registered);
      expect(h.paths, isNot(contains('POST /api/v1/app-installs')));
    });

    test('does not save the install id of an answer that lands after the '
        'no', () async {
      await laterLaunch();
      final verdict =
          jsonDecode(
                File(
                  'test/fixtures/wire/install-verdict-organic.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>;
      verdict['install_id'] = 'answered-late';
      final release = hold(
        '/api/v1/attribution',
        http.Response(jsonEncode(verdict), 200),
      );
      final asked = FlutterAdto().getAttributionData();
      await h.settle();
      await FlutterAdto().setEnabled(false);
      final state = File('${h.dir.path}/.adto_sdk_state.json');
      final saved = state.readAsStringSync();
      release.complete();
      expect((await asked)?.installId, 'answered-late');
      await h.settle();
      expect(state.readAsStringSync(), saved);
    });
  });

  test('settings that answer after a no are not saved', () async {
    final release = hold(
      '/api/v1/sdk-config',
      http.Response(
        File('test/fixtures/wire/sdk-config.json').readAsStringSync(),
        200,
      ),
    );
    final initialized = FlutterAdto().initialize(config);
    await h.until(() => h.paths.contains('GET /api/v1/sdk-config'));
    await FlutterAdto().setEnabled(false);
    release.complete();
    await initialized;
    await h.settle();
    expect(File('${h.dir.path}/.adto_sdk_config.json').existsSync(), isFalse);
    expect(SdkConfigStore().config, isNull);
  });

  test('a no while the OS version is read for a link click sends no '
      'click', () async {
    const channel = MethodChannel('dev.fluttercommunity.plus/device_info');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final read = Completer<Object?>();
    var reads = 0;
    messenger.setMockMethodCallHandler(channel, (_) {
      reads++;
      return read.future;
    });
    FlutterAdtoImpl.debugIsIOS = true;
    addTearDown(() {
      FlutterAdtoImpl.debugIsIOS = null;
      messenger.setMockMethodCallHandler(channel, null);
    });
    h.initialLink = 'https://demo.adto.app/spring';
    final initialized = FlutterAdto().initialize(
      AdtoConfig(apiKey: config.apiKey, collect: const {}),
    );
    await h.until(() => reads > 0);
    await FlutterAdto().setEnabled(false);
    read.complete(null);
    await initialized;
    await h.settle();
    expect(h.paths, isNot(contains('POST /api/v1/clicks')));
  });
}
