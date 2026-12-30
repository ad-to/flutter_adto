import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_adto/flutter_adto.dart';
import 'package:flutter_adto/src/adto_impl.dart';
import 'package:flutter_adto/src/services/install_state_store.dart';
import 'package:flutter_adto/src/services/sdk_config_store.dart';
import 'package:flutter_adto/src/version.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'sdk_harness_test.dart' show Harness, config;

/// The Apple Ads token: on by default on iPhone, off when the dashboard says
/// so, and exactly as `collect` says when the app passes one.
void main() {
  late Harness h;
  const settings = '/api/v1/sdk-config';
  const token = 'apple-ads-token';

  AdtoConfig collecting(Set<AdtoCollection> collect) => AdtoConfig(
    apiKey: config.apiKey,
    baseUrl: config.baseUrl,
    linkRootDomain: config.linkRootDomain,
    collect: collect,
  );
  final named = collecting({AdtoCollection.appleSearchAdsToken});

  setUp(() async {
    h = Harness();
    await h.setUp();
    h.attributionToken = token;
    FlutterAdtoImpl.debugIsIOS = true;
    FlutterAdtoImpl.debugOsVersion = 'Version 17.5.1 (Build 21F90)';
  });
  tearDown(() async {
    await FlutterAdto().dispose();
    FlutterAdtoImpl.debugIsIOS = null;
    FlutterAdtoImpl.debugOsVersion = null;
    await h.tearDown();
  });

  Future<void> launch([AdtoConfig with_ = config]) async {
    await FlutterAdto().initialize(with_);
    await h.settle();
  }

  List<Map<String, dynamic>> sent(bool Function(String path) at) => [
    for (final r in h.requests)
      if (at(r.url.path)) jsonDecode(r.body) as Map<String, dynamic>,
  ];
  List<Map<String, dynamic>> installs() =>
      sent((path) => path == '/api/v1/app-installs');
  List<Map<String, dynamic>> claims() =>
      sent((path) => path.endsWith('/claim'));

  File file(String name) => File('${h.dir.path}/$name');
  Map<String, dynamic> savedInstall() =>
      jsonDecode(file(InstallStateStore.fileName).readAsStringSync())
          as Map<String, dynamic>;

  /// The dashboard's switch as the server answers it.
  void dashboard(Object? appleAds) =>
      h.responses[settings] = jsonEncode({
        'app_id': 'app-1',
        if (appleAds != 'missing') 'apple_ads_token': appleAds,
      });

  /// Settings an earlier launch saved.
  void cached(Map<String, Object?> fields) =>
      file(SdkConfigStore.fileName).writeAsStringSync(
        jsonEncode({
          'fetched_at': DateTime.now().toUtc().toIso8601String(),
          'config': {'app_id': 'app-1', 'cache_seconds': 3600, ...fields},
        }),
      );

  /// The install as an earlier launch saved it. Without more it is what a
  /// version without the switch writes.
  void saved(String status, [Map<String, Object?> fields = const {}]) {
    final at = DateTime.now().toUtc().subtract(const Duration(days: 1));
    file(InstallStateStore.fileName).writeAsStringSync(
      jsonEncode({
        'v': 2,
        'status': status,
        'install_attempt_id': '8b1e2b0a-7c1d-4f3e-9a2b-1c2d3e4f5a6b',
        'attempt': 1,
        'created_at': at.toIso8601String(),
        if (status == 'tracked') 'install_id': 'ins_1',
        'referrer_claimed': true,
        'referrer_status': 'not_android',
        'referrer_launches': 0,
        'referrer_sent': false,
        'asa_claimed': false,
        'plugin_version': packageVersion,
        ...fields,
      }),
    );
  }

  void replayed() {
    final verdict =
        jsonDecode(
              File(
                'test/fixtures/wire/install-verdict-organic.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    h.responses['/api/v1/app-installs'] = jsonEncode({
      ...verdict,
      'replayed': true,
    });
  }

  group('who decides on the first launch', () {
    for (final (name, value, sends) in [
      ('has no such setting', 'missing', true),
      ('says null', null, true),
      ('has it on', true, true),
      ('has it off', false, false),
    ]) {
      test(
        'the dashboard $name: ${sends ? 'sent' : 'not even read'}',
        () async {
          dashboard(value);
          await launch();
          expect(installs().single['asa_token'], sends ? token : null);
          expect(h.attributionTokenReads, sends ? 1 : 0);
        },
      );
    }

    for (final (name, fields, sends) in [
      ('saved by an older version', <String, Object?>{}, true),
      (
        'with the switch off',
        <String, Object?>{'apple_ads_token': false},
        false,
      ),
    ]) {
      test('settings $name count before the server answers', () async {
        cached(fields);
        await launch();
        expect(h.paths, isNot(contains('GET $settings')));
        expect(installs().single['asa_token'], sends ? token : null);
      });
    }

    test(
      'without settings it is read: the server drops it if it must',
      () async {
        h.answer =
            (r) async =>
                r.url.path == settings
                    ? http.Response('{}', 503, headers: {'x-request-id': 'r'})
                    : null;
        await launch();
        expect(installs().single['asa_token'], token);
      },
    );

    test('a collect set that names it wins over the switch', () async {
      dashboard(false);
      await launch(named);
      expect(installs().single['asa_token'], token);
    });

    test('a collect set without it wins over the switch', () async {
      dashboard(true);
      await launch(collecting({AdtoCollection.deviceTier}));
      expect(installs().single.containsKey('asa_token'), isFalse);
      expect(h.attributionTokenReads, 0);
    });

    test('Android never reads it, and saves nothing about it', () async {
      FlutterAdtoImpl.debugIsIOS = null;
      FlutterAdtoImpl.debugIsAndroid = true;
      addTearDown(() => FlutterAdtoImpl.debugIsAndroid = null);
      dashboard(true);
      await launch();
      expect(installs().single.containsKey('asa_token'), isFalse);
      expect(savedInstall().containsKey('asa_owed'), isFalse);
      await h.relaunch();
      await launch();
      expect(h.attributionTokenReads, 0);
      expect(claims(), isEmpty);
    });
  });

  group('a later launch', () {
    test('an install an older version registered sends no token', () async {
      saved('tracked');
      for (var i = 0; i < 2; i++) {
        await launch();
        expect(h.attributionTokenReads, 0);
        expect(claims(), isEmpty);
        await h.relaunch();
      }
    });

    test('nor does one whose token went with the registration', () async {
      await launch();
      expect(savedInstall().containsKey('asa_owed'), isFalse);
      await h.relaunch();
      await launch();
      expect(h.attributionTokenReads, 1);
      expect(claims(), isEmpty);
    });

    test('a token that was not ready is claimed once', () async {
      h.attributionToken = null;
      await launch();
      expect(installs().single.containsKey('asa_token'), isFalse);
      expect(savedInstall()['asa_owed'], isTrue);

      h.attributionToken = token;
      await h.relaunch();
      await launch();
      expect(claims().single, {
        'claim_source': 'late_referrer',
        'asa_token': token,
      });
      expect(savedInstall()['asa_claimed'], isTrue);
      expect(savedInstall().containsKey('asa_owed'), isFalse);

      await h.relaunch();
      await launch();
      expect(claims(), isEmpty);
      expect(h.attributionTokenReads, 2);
    });

    test('a claim that failed goes again at the next launch', () async {
      saved('tracked', {'asa_owed': true});
      var down = true;
      h.answer =
          (r) async =>
              down && r.url.path.endsWith('/claim')
                  ? http.Response('{}', 503, headers: {'x-request-id': 'r'})
                  : null;
      await launch();
      expect(claims(), hasLength(1));
      expect(savedInstall()['asa_owed'], isTrue);
      down = false;
      await h.relaunch();
      await launch();
      expect(claims(), hasLength(1));
      expect(savedInstall().containsKey('asa_owed'), isFalse);
    });

    test('the switch counts for a late token too', () async {
      saved('tracked', {'asa_owed': true});
      cached({'apple_ads_token': false});
      await launch();
      expect(h.attributionTokenReads, 0);
      expect(claims(), isEmpty);
    });

    test(
      'an install made with the switch off sends none after it is on',
      () async {
        dashboard(false);
        await launch();
        await h.relaunch();
        cached({'apple_ads_token': true});
        await launch();
        expect(h.attributionTokenReads, 0);
        expect(claims(), isEmpty);
      },
    );

    test(
      'a collect set that names it claims for an older install, as before',
      () async {
        saved('tracked');
        cached({'apple_ads_token': false});
        await launch(named);
        expect(claims().single['asa_token'], token);
        await h.relaunch();
        await launch(named);
        expect(claims(), isEmpty);
      },
    );

    test('a collect set without it claims nothing', () async {
      saved('tracked', {'asa_owed': true});
      await launch(collecting({AdtoCollection.deviceTier}));
      expect(h.attributionTokenReads, 0);
      expect(claims(), isEmpty);
    });
  });

  group('a registration the server had already', () {
    test('that an older version sent owes no token', () async {
      saved('failed');
      replayed();
      await launch();
      expect(installs().single['asa_token'], token);
      await h.relaunch();
      await launch();
      expect(claims(), isEmpty);
    });

    test('that this version sent without its token still owes it', () async {
      h.attributionToken = null;
      h.answer =
          (r) async =>
              r.url.path == '/api/v1/app-installs'
                  ? http.Response('{}', 400, headers: {'x-request-id': 'r'})
                  : null;
      await launch();
      expect(savedInstall()['status'], 'failed');

      h.answer = null;
      h.attributionToken = token;
      replayed();
      await h.relaunch();
      await launch();
      expect(installs(), hasLength(1));
      await h.relaunch();
      await launch();
      expect(claims().single['asa_token'], token);
    });
  });

  group('iOS 16.1 to 16.5, where the read resets conversion values', () {
    setUp(
      () => FlutterAdtoImpl.debugOsVersion = 'Version 16.5.1 (Build 20F75)',
    );

    test('the first try of a new install reads it', () async {
      await launch();
      expect(installs().single['asa_token'], token);
    });

    test('a later launch does not, until iOS is updated', () async {
      saved('tracked', {'asa_owed': true});
      await launch();
      expect(h.attributionTokenReads, 0);
      expect(claims(), isEmpty);
      FlutterAdtoImpl.debugOsVersion = 'Version 16.6 (Build 20G75)';
      await h.relaunch();
      await launch();
      expect(claims().single['asa_token'], token);
    });

    test('a later try does not, and the token stays owed', () async {
      saved('failed');
      await launch();
      expect(installs().single.containsKey('asa_token'), isFalse);
      expect(h.attributionTokenReads, 0);
      expect(savedInstall()['asa_owed'], isTrue);
    });

    test('an app that was there before it had this SDK does not', () async {
      const day = 86400000;
      final made = DateTime.now().millisecondsSinceEpoch - 30 * day;
      h.installDates = {
        'documentsCtime': made,
        'libraryCtime': made,
        'executableCtime': made + 29 * day,
      };
      await launch();
      expect(installs().single['install_state'], 'update');
      expect(h.attributionTokenReads, 0);
    });

    test('a collect set that names it reads it as before', () async {
      saved('tracked');
      await launch(named);
      expect(claims().single['asa_token'], token);
    });
  });

  test('a read that never ends holds the first registration for half a second '
      'and not on top of the other reads', () async {
    dashboard(true);
    h.attributionTokenHold = Completer<void>();
    h.deviceIdHold = Completer<String?>();
    addTearDown(() => h.attributionTokenHold!.complete());
    addTearDown(() => h.deviceIdHold!.complete(null));
    final watch = Stopwatch()..start();
    await FlutterAdto().initialize(config);
    // The device id has 1.5 s. One after the other would be 2 s.
    expect(watch.elapsedMilliseconds, inInclusiveRange(1400, 1950));
    expect(installs(), hasLength(1));
    expect(savedInstall()['asa_owed'], isTrue);
  });

  group('consent', () {
    const waiting = AdtoConfig(
      apiKey: 'adto_0123456789abcdef0123456789abcdef',
      baseUrl: 'https://api.adto.app',
      linkRootDomain: 'adto.app',
      enabled: false,
    );

    test('enabled: false reads and sends nothing until a yes', () async {
      await launch(waiting);
      expect(h.attributionTokenReads, 0);
      expect(h.requests, isEmpty);
      await FlutterAdto().setEnabled(true);
      await h.settle();
      expect(installs().single['asa_token'], token);
    });

    test('a saved no holds a late token back until a yes', () async {
      saved('tracked', {'asa_owed': true});
      await launch(waiting);
      await FlutterAdto().setEnabled(false);
      await h.relaunch();
      await launch();
      expect(h.attributionTokenReads, 0);
      expect(h.requests, isEmpty);
      await FlutterAdto().setEnabled(true);
      await h.relaunch();
      await launch();
      expect(claims().single['asa_token'], token);
    });

    test('a no while the token is read sends none', () async {
      saved('tracked', {'asa_owed': true});
      h.attributionTokenHold = Completer<void>();
      await FlutterAdto().initialize(config);
      await h.until(() => h.attributionTokenReads == 1);
      await FlutterAdto().setEnabled(false);
      h.attributionTokenHold!.complete();
      await h.settle();
      expect(claims(), isEmpty);
      expect(savedInstall()['asa_owed'], isTrue);
    });
  });
}
