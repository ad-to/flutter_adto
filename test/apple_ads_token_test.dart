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

  // An app from the store: its build is a little older than its folders.
  const day = 86400000;
  final made = DateTime.now().millisecondsSinceEpoch - 60000;
  Map<String, Object?> dates({int builtDaysLater = -3, int? firstSeen}) => {
    'executableCtime': made + builtDaysLater * day,
    'libraryCtime': made,
    'documentsCtime': made,
    'keychainFirstInstall': firstSeen ?? made,
  };

  setUp(() async {
    h = Harness();
    await h.setUp();
    h.attributionToken = token;
    h.installDates = dates();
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

  /// Settings an earlier launch saved, [age] ago.
  void cached(Map<String, Object?> fields, {Duration age = Duration.zero}) =>
      file(SdkConfigStore.fileName).writeAsStringSync(
        jsonEncode({
          'fetched_at': DateTime.now().toUtc().subtract(age).toIso8601String(),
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
        'attempted_at': at.toIso8601String(),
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

  String verdict({bool replayed = false}) => jsonEncode({
    ...jsonDecode(
          File(
            'test/fixtures/wire/install-verdict-organic.json',
          ).readAsStringSync(),
        )
        as Map<String, dynamic>,
    if (replayed) 'replayed': true,
  });
  const server = {'content-type': 'application/json', 'x-request-id': 'r'};
  void replayed() =>
      h.responses['/api/v1/app-installs'] = verdict(replayed: true);

  /// The server no longer knows the install, which an event batch tells.
  Future<void> lose() async {
    h.responses['/api/v1/events'] = jsonEncode({
      'accepted': 1,
      'duplicates': 0,
      'rejected': <Object>[],
      'code': 'install_not_found',
      'action': 'reregister',
    });
    await FlutterAdto().trackEvent('after_restore');
    await FlutterAdto().flush();
    await h.until(
      () =>
          savedInstall()['recovered_from'] != null &&
          savedInstall()['status'] == 'tracked',
    );
  }

  /// The answer to a late claim is saved.
  Future<void> claimed() =>
      h.until(() => savedInstall()['asa_claimed'] == true);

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
      await claimed();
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
      await claimed();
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
        await claimed();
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

  group('a phone that had the app before', () {
    void updated() => h.installDates = dates(builtDaysLater: 2);
    final cases = <(String, void Function())>[
      ('a registration that failed', () => saved('failed')),
      ('one that the end of the app cut short', () => saved('pending')),
      ('one that an older version gave up', () => saved('abandoned')),
      (
        'a file that cannot be read',
        () => file(InstallStateStore.fileName).writeAsStringSync('{"v":2'),
      ),
      (
        'a file of a version that wrote another one',
        () => file(InstallStateStore.fileName).writeAsStringSync('{"v":1}'),
      ),
      ('an update that brings the SDK', updated),
      (
        'such an update after a reinstall',
        () =>
            h.installDates = dates(
              builtDaysLater: 2,
              firstSeen: made - 90 * day,
            ),
      ),
      ('no install dates', () => h.installDates = null),
      (
        'no date of the build',
        () => h.installDates = dates()..remove('executableCtime'),
      ),
      (
        'a Documents folder from long before the build',
        () => h.installDates = dates()..['documentsCtime'] = made - 90 * day,
      ),
    ];
    for (final (name, arrange) in cases) {
      test('$name: no token by default, now or later', () async {
        arrange();
        await launch();
        expect(installs().single.containsKey('asa_token'), isFalse);
        expect(savedInstall()['status'], 'tracked');
        expect(savedInstall().containsKey('asa_owed'), isFalse);
        await h.relaunch();
        await launch();
        expect(claims(), isEmpty);
        expect(h.attributionTokenReads, 0);
      });

      test('$name: the token when collect names it', () async {
        arrange();
        await launch(named);
        expect(installs().single['asa_token'], token);
        expect(savedInstall()['asa_claimed'], isTrue);
      });
    }

    test('a try that fails creates no claim for a later launch', () async {
      saved('failed');
      h.attributionToken = null;
      h.answer =
          (r) async =>
              r.url.path == '/api/v1/app-installs'
                  ? http.Response('{}', 400, headers: server)
                  : null;
      await launch();
      expect(savedInstall()['status'], 'failed');
      expect(savedInstall().containsKey('asa_owed'), isFalse);
      h.answer = null;
      h.attributionToken = token;
      replayed();
      await h.relaunch();
      await launch();
      await h.relaunch();
      await launch();
      expect(claims(), isEmpty);
      expect(h.attributionTokenReads, 0);
    });

    test('an install the server lost sends none by default', () async {
      await launch();
      h.requests.clear();
      await lose();
      expect(installs().single['recovered_from'], isNotNull);
      expect(installs().single.containsKey('asa_token'), isFalse);
      expect(h.attributionTokenReads, 1);
      expect(savedInstall().containsKey('asa_owed'), isFalse);
    });

    test('and the token when collect names it', () async {
      await launch(named);
      h.requests.clear();
      await lose();
      expect(installs().single['recovered_from'], isNotNull);
      expect(installs().single['asa_token'], token);
    });

    test('a reinstall counts as new', () async {
      h.installDates = dates(firstSeen: made - 90 * day);
      await launch();
      expect(installs().single['install_state'], 'reinstall');
      expect(installs().single['asa_token'], token);
    });
  });

  group('the mark of a new install', () {
    test('is saved before the request, and a crash keeps it', () async {
      final sentNow = Completer<void>();
      final release = Completer<void>();
      h.answer = (r) async {
        if (r.url.path != '/api/v1/app-installs') return null;
        sentNow.complete();
        await release.future;
        return null;
      };
      final done = FlutterAdto().initialize(config);
      await sentNow.future;
      expect(savedInstall()['status'], 'pending');
      expect(savedInstall()['asa_owed'], isTrue);
      release.complete();
      await done;
      // The app is closed there, and opened a day later.
      h.answer = null;
      await h.relaunch();
      saved('pending', {'asa_owed': true});
      await launch();
      expect(installs().single['asa_token'], token);
      expect(installs().single['attempt'], 2);
    });

    test('goes with the token, in the write that says tracked', () async {
      await launch();
      expect(savedInstall()['asa_claimed'], isTrue);
      expect(savedInstall().containsKey('asa_owed'), isFalse);
      // So a collect set that names it later has nothing to send.
      await h.relaunch();
      await launch(named);
      expect(claims(), isEmpty);
    });

    test('goes with it also when a no came before the answer', () async {
      final sentNow = Completer<void>();
      final release = Completer<void>();
      h.answer = (r) async {
        if (r.url.path != '/api/v1/app-installs') return null;
        sentNow.complete();
        await release.future;
        return null;
      };
      final done = FlutterAdto().initialize(config);
      await sentNow.future;
      await FlutterAdto().setEnabled(false);
      release.complete();
      await done;
      await h.settle();
      expect(savedInstall()['status'], 'tracked');
      expect(savedInstall()['asa_claimed'], isTrue);
      expect(savedInstall().containsKey('asa_owed'), isFalse);
    });

    test('goes when the install is accepted with the switch off', () async {
      saved('failed', {'asa_owed': true});
      cached({'apple_ads_token': false});
      await launch();
      expect(installs().single.containsKey('asa_token'), isFalse);
      expect(savedInstall().containsKey('asa_owed'), isFalse);
      cached({'apple_ads_token': true});
      await h.relaunch();
      await launch();
      expect(claims(), isEmpty);
      expect(h.attributionTokenReads, 0);
    });

    for (final (name, carried) in [
      ('without its token', false),
      ('with its token', true),
    ]) {
      test('stays when a second request $name is answered with the '
          'verdict on the first', () async {
        if (!carried) h.attributionToken = null;
        var posts = 0;
        h.answer =
            (r) async =>
                r.url.path == '/api/v1/app-installs' && ++posts == 1
                    ? throw http.ClientException('gone')
                    : null;
        replayed();
        await launch();
        expect(posts, 2);
        expect(savedInstall()['status'], 'tracked');
        expect(savedInstall()['asa_owed'], isTrue);
        expect(savedInstall()['asa_claimed'], isFalse);
        h.attributionToken = token;
        await h.relaunch();
        await launch();
        await claimed();
        expect(claims().single['asa_token'], token);
        await h.relaunch();
        await launch();
        expect(claims(), isEmpty);
      });
    }

    test('an answer about the install before it does not touch it', () async {
      saved('tracked', {'asa_owed': true});
      final release = Completer<void>();
      h.answer = (r) async {
        if (r.url.path.endsWith('/claim')) await release.future;
        return null;
      };
      await launch(named);
      expect(claims(), hasLength(1));
      h.attributionToken = null;
      await lose();
      expect(savedInstall()['recovered_from'], isNotNull);
      release.complete();
      await h.settle();
      expect(savedInstall()['asa_claimed'], isFalse);
    });

    test(
      'and a token that was read for it is not claimed for the new one',
      () async {
        saved('tracked');
        final first = h.attributionTokenHold = Completer<void>();
        await FlutterAdto().initialize(named);
        await h.until(() => h.attributionTokenReads == 1);
        // The new registration has no token of its own, so it still wants one.
        h.attributionToken = null;
        h.attributionTokenHold = null;
        await lose();
        h.attributionToken = token;
        first.complete();
        await h.settle();
        expect(claims(), isEmpty);
        expect(savedInstall()['asa_claimed'], isFalse);
      },
    );

    test('without the date of Documents the other two decide', () async {
      h.installDates = dates()..remove('documentsCtime');
      await launch();
      expect(installs().single['asa_token'], token);
    });
  });

  group('when the start of the first try cannot be saved', () {
    late Directory blocked;
    setUp(() async {
      FlutterAdtoImpl.debugOsVersion = 'Version 16.5 (Build 20F66)';
      blocked =
          await Directory(
            '${file(InstallStateStore.fileName).path}.tmp',
          ).create();
    });

    test('that try does not read the token, and still registers', () async {
      await launch();
      expect(installs(), hasLength(1));
      expect(installs().single.containsKey('asa_token'), isFalse);
      expect(h.attributionTokenReads, 0);
      // Nothing was read, so the launch after it is the first to do so.
      await blocked.delete();
      await h.relaunch();
      await launch();
      expect(installs().single['asa_token'], token);
      expect(h.attributionTokenReads, 1);
    });

    test(
      'a retry in the same process is the next try of the same install',
      () async {
        FlutterAdtoImpl.installRetryWaits = [const Duration(milliseconds: 60)];
        var posts = 0;
        h.answer =
            (r) async =>
                r.url.path == '/api/v1/app-installs' && ++posts <= 2
                    ? http.Response('{}', 503, headers: server)
                    : null;
        await launch();
        await h.until(() => installs().length == 3);
        expect(installs().map((b) => b['attempt']), [1, 1, 2]);
        expect({
          for (final b in installs()) b['install_attempt_id'],
        }, hasLength(1));
        expect(h.attributionTokenReads, 0);
      },
    );

    test('a collect set that names it reads it as before', () async {
      await launch(named);
      expect(installs().single['asa_token'], token);
    });
  });

  group('an answer from something in between', () {
    test('without an install id is no registration', () async {
      h.answer =
          (r) async =>
              r.url.path == '/api/v1/app-installs'
                  ? http.Response('{"ok":true}', 200)
                  : null;
      await launch();
      await h.until(() => savedInstall()['status'] == 'failed');
      expect(savedInstall()['last_error'], 'connection');
      expect(savedInstall()['asa_claimed'], isFalse);
      expect(savedInstall()['asa_owed'], isTrue);
      h.answer = null;
      await h.relaunch();
      await launch();
      expect(installs().single['asa_token'], token);
      expect(savedInstall()['asa_claimed'], isTrue);
    });

    test('without an install id does not settle a late token', () async {
      for (final answer in ['{"ok":true}', '{"install_id":" "}']) {
        saved('tracked', {'asa_owed': true});
        h.answer =
            (r) async =>
                r.url.path.endsWith('/claim')
                    ? http.Response(answer, 200, headers: server)
                    : null;
        await launch();
        expect(claims(), hasLength(1), reason: answer);
        expect(savedInstall()['asa_owed'], isTrue, reason: answer);
        expect(savedInstall()['asa_claimed'], isFalse, reason: answer);
        h.answer = null;
        await h.relaunch();
        await launch();
        await claimed();
        expect(claims(), hasLength(1), reason: answer);
        expect(savedInstall().containsKey('asa_owed'), isFalse);
        await h.relaunch();
      }
    });

    test('a 404 settles a late token only when the server sent it', () async {
      saved('tracked', {'asa_owed': true});
      var headers = const <String, String>{};
      h.answer =
          (r) async =>
              r.url.path.endsWith('/claim')
                  ? http.Response('not here', 404, headers: headers)
                  : null;
      await launch();
      expect(claims(), hasLength(1));
      expect(savedInstall()['asa_owed'], isTrue);
      expect(savedInstall()['asa_claimed'], isFalse);
      headers = server;
      await h.relaunch();
      await launch();
      await claimed();
      expect(claims(), hasLength(1));
      expect(savedInstall().containsKey('asa_owed'), isFalse);
    });
  });

  group('the switch changes during a try', () {
    const stale = Duration(days: 1);
    late Completer<void> refreshed;

    /// Starts with the switch at [from]; the server says the other thing
    /// once [flip] is called.
    void start({required bool from}) {
      cached({'apple_ads_token': from}, age: stale);
      refreshed = Completer<void>();
      dashboard(!from);
      final before = h.answer;
      h.answer = (r) async {
        if (r.url.path == settings) await refreshed.future;
        return before?.call(r);
      };
    }

    Future<void> flip(bool to) async {
      if (!refreshed.isCompleted) refreshed.complete();
      await h.until(
        () => file(
          SdkConfigStore.fileName,
        ).readAsStringSync().contains('"apple_ads_token":$to'),
      );
    }

    test('off to on: not read, and not claimed later', () async {
      start(from: false);
      h.deviceIdHold = Completer<String?>();
      final done = FlutterAdto().initialize(config);
      await h.until(() => h.paths.contains('GET $settings'));
      await h.settle();
      await flip(true);
      h.deviceIdHold!.complete(null);
      await done;
      expect(installs().single.containsKey('asa_token'), isFalse);
      expect(savedInstall().containsKey('asa_owed'), isFalse);
      await h.relaunch();
      await launch();
      expect(claims(), isEmpty);
      expect(h.attributionTokenReads, 0);
    });

    test('on to off: read, and then not sent', () async {
      start(from: true);
      h.deviceIdHold = Completer<String?>();
      final done = FlutterAdto().initialize(config);
      await h.until(() => h.attributionTokenReads == 1);
      await flip(false);
      h.deviceIdHold!.complete(null);
      await done;
      expect(installs().single.containsKey('asa_token'), isFalse);
      expect(savedInstall().containsKey('asa_owed'), isFalse);
      expect(savedInstall()['asa_claimed'], isFalse);
      cached({'apple_ads_token': true});
      await h.relaunch();
      await launch();
      expect(claims(), isEmpty);
    });

    for (final (name, refusal) in [
      ('a busy server', http.Response('busy', 503, headers: server)),
      (
        'a refusal of the clock',
        http.Response(
          '{"error":{"code":"stale_timestamp"}}',
          401,
          headers: {
            ...server,
            'date': HttpDate.format(
              DateTime.now().add(const Duration(hours: 1)),
            ),
          },
        ),
      ),
    ]) {
      test('on to off after $name: the second request has none', () async {
        var posts = 0;
        h.answer = (r) async {
          if (r.url.path != '/api/v1/app-installs' || ++posts > 1) return null;
          await flip(false);
          return refusal;
        };
        start(from: true);
        await launch();
        expect(installs().map((b) => b['asa_token']), [token, null]);
        expect(savedInstall()['status'], 'tracked');
        expect(savedInstall().containsKey('asa_owed'), isFalse);
        expect(savedInstall()['asa_claimed'], isFalse);
      });
    }

    test('on to off while a late token is read: no claim', () async {
      saved('tracked', {'asa_owed': true});
      start(from: true);
      h.attributionTokenHold = Completer<void>();
      await FlutterAdto().initialize(config);
      await h.until(() => h.attributionTokenReads == 1);
      await flip(false);
      h.attributionTokenHold!.complete();
      await h.settle();
      expect(claims(), isEmpty);
      expect(savedInstall()['asa_owed'], isTrue);
    });
  });

  group('a registration the server had already', () {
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
      await claimed();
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
      await claimed();
      expect(claims().single['asa_token'], token);
    });

    test('without install dates nothing says that it is new', () async {
      h.installDates = null;
      await launch();
      expect(h.attributionTokenReads, 0);
      expect(installs().single.containsKey('asa_token'), isFalse);
    });

    for (final version in ['', 'unknown', 'Version 16', '16.x', '17.x']) {
      test('nor is it read late on "$version"', () async {
        FlutterAdtoImpl.debugOsVersion = version;
        saved('tracked', {'asa_owed': true});
        await launch();
        expect(h.attributionTokenReads, 0);
        expect(savedInstall()['asa_owed'], isTrue);
      });
    }

    test('a later try does not, and the token stays owed', () async {
      saved('failed', {'asa_owed': true});
      await launch();
      expect(installs().single.containsKey('asa_token'), isFalse);
      expect(h.attributionTokenReads, 0);
      expect(savedInstall()['asa_owed'], isTrue);
    });

    test('a collect set that names it reads it as before', () async {
      saved('tracked');
      await launch(named);
      await claimed();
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
      await claimed();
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
