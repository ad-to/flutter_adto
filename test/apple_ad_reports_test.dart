import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_adto/flutter_adto.dart';
import 'package:flutter_adto/src/adto_impl.dart';
import 'package:flutter_adto/src/services/sdk_config_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'sdk_harness_test.dart' show Harness, config;

/// Apple's copies of ad reports: what the install says about the two lines in
/// the Info.plist, and the hint for the developer when they are missing.
void main() {
  late Harness h;
  late List<String> printed;
  const settings = '/api/v1/sdk-config';
  const adto = {
    'NSAdvertisingAttributionReportEndpoint': 'https://adto.app',
    'AttributionCopyEndpoint': 'https://adto.app',
  };
  const foreign = {
    'NSAdvertisingAttributionReportEndpoint': 'https://tool.example.com',
  };
  const skAdNetworkLine = '''
<key>NSAdvertisingAttributionReportEndpoint</key>
<string>https://adto.app</string>''';
  const adAttributionKitLine = '''
<key>AttributionCopyEndpoint</key>
<string>https://adto.app</string>''';
  const lines = '''
<key>NSAdvertisingAttributionReportEndpoint</key>
<string>https://adto.app</string>
<key>AttributionCopyEndpoint</key>
<string>https://adto.app</string>''';

  AdtoConfig with_({bool debug = true, bool enabled = true}) => AdtoConfig(
    apiKey: config.apiKey,
    baseUrl: config.baseUrl,
    linkRootDomain: config.linkRootDomain,
    enableDebugLogging: debug,
    enabled: enabled,
  );

  setUp(() async {
    h = Harness();
    await h.setUp();
    h.adReportEndpoints = {};
    printed = [];
    FlutterAdtoImpl.debugIsIOS = true;
  });
  tearDown(() async {
    await FlutterAdto().dispose();
    FlutterAdtoImpl.debugIsIOS = null;
    FlutterAdtoImpl.debugIsAndroid = null;
    await h.tearDown();
  });

  /// Runs [body] and keeps what the SDK prints.
  Future<T> heard<T>(Future<T> Function() body) => runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      print: (_, _, _, line) => printed.add(line),
    ),
  );

  Future<void> launch({bool debug = true, bool enabled = true}) =>
      heard(() async {
        await FlutterAdto().initialize(with_(debug: debug, enabled: enabled));
        await h.settle();
      });

  List<String> hints() => [
    for (final line in printed)
      if (line.contains("Apple's ad reports")) line,
  ];

  /// What the server answers about the reports, on top of an app.
  String answer([Map<String, Object?> fields = const {}]) =>
      jsonEncode({'app_id': 'app-1', ...fields});
  const wanted = {
    'apple_ad_reports': true,
    'apple_ad_reports_endpoint': 'https://adto.app',
  };

  /// Settings an earlier launch saved, [age] ago.
  void cached(Map<String, Object?> fields, {Duration age = Duration.zero}) =>
      File('${h.dir.path}/${SdkConfigStore.fileName}').writeAsStringSync(
        jsonEncode({
          'fetched_at': DateTime.now().toUtc().subtract(age).toIso8601String(),
          'config': {'app_id': 'app-1', 'cache_seconds': 3600, ...fields},
        }),
      );

  Map<String, dynamic> install() =>
      jsonDecode(
            h.requests
                .singleWhere((r) => r.url.path == '/api/v1/app-installs')
                .body,
          )
          as Map<String, dynamic>;

  group('the install', () {
    for (final (keys, word) in [
      (adto, 'adto'),
      ({...adto, ...foreign}, 'partial'),
      ({'AttributionCopyEndpoint': 'https://adto.app'}, 'partial'),
      (foreign, 'other'),
      (<String, Object?>{}, 'none'),
    ]) {
      test('says "$word"', () async {
        h.adReportEndpoints = keys;
        await launch(debug: false);
        expect(install()['apple_ad_reports_endpoint'], word);
      });
    }

    test('never names the other address, and no request does', () async {
      h.adReportEndpoints = foreign;
      h.responses[settings] = answer(wanted);
      await launch();
      expect(install()['apple_ad_reports_endpoint'], 'other');
      for (final request in h.requests) {
        expect('${request.url} ${request.body}', isNot(contains('tool.')));
      }
    });

    test('says nothing when the keys could not be read', () async {
      h.adReportEndpoints = null;
      await launch(debug: false);
      expect(h.adReportReads, 1);
      expect(install(), isNot(contains('apple_ad_reports_endpoint')));
    });

    test('does not wait for a read that hangs', () async {
      h.adReportHold = Completer();
      final watch = Stopwatch()..start();
      await launch(debug: false);
      await h.until(() => h.paths.contains('POST /api/v1/app-installs'));
      // Less than the 1.5 seconds that the other reads have.
      expect(watch.elapsedMilliseconds, lessThan(1400));
      expect(install(), isNot(contains('apple_ad_reports_endpoint')));
      h.adReportHold!.complete();
    });

    test('says nothing on Android, and nothing is read there', () async {
      FlutterAdtoImpl.debugIsIOS = false;
      FlutterAdtoImpl.debugIsAndroid = true;
      h.adReportEndpoints = adto;
      h.responses[settings] = answer(wanted);
      await launch();
      expect(install(), isNot(contains('apple_ad_reports_endpoint')));
      expect(h.adReportReads, 0);
      expect(hints(), isEmpty);
    });
  });

  group('the hint', () {
    test(
      'has the lines to paste, the file, and the way to turn it off',
      () async {
        h.responses[settings] = answer(wanted);
        await launch();
        expect(hints(), hasLength(1));
        expect(hints().single, contains('\n$lines\n'));
        expect(hints().single, contains('ios/Runner/Info.plist'));
        expect(hints().single, contains('dashboard'));
        expect(hints().single, isNot(contains('another tool')));
      },
    );

    test(
      'says what replacing another address does, without naming it',
      () async {
        h.adReportEndpoints = foreign;
        h.responses[settings] = answer(wanted);
        await launch();
        expect(hints(), hasLength(1));
        expect(hints().single, contains('go to another tool'));
        expect(hints().single, contains("stops that tool's reports"));
        expect(hints().single, contains('\n$lines\n'));
        expect(hints().single, contains('dashboard'));
        expect(printed.join(), isNot(contains('tool.example.com')));
      },
    );

    for (final (keys, line, name, no) in [
      (
        {'AttributionCopyEndpoint': 'https://adto.app'},
        skAdNetworkLine,
        'NSAdvertisingAttributionReportEndpoint',
        'AttributionCopyEndpoint',
      ),
      (
        {
          'NSAdvertisingAttributionReportEndpoint': 'https://adto.app',
          'AttributionCopyEndpoint': ' ',
        },
        adAttributionKitLine,
        'AttributionCopyEndpoint',
        'NSAdvertisingAttributionReportEndpoint',
      ),
    ]) {
      test('has only the line that is missing: $name', () async {
        h.adReportEndpoints = keys;
        h.responses[settings] = answer(wanted);
        await launch();
        expect(hints(), hasLength(1));
        expect(hints().single, contains('only in part'));
        expect(hints().single, contains('\n$line\n'));
        expect(hints().single, isNot(contains(no)));
        expect(hints().single, contains('ios/Runner/Info.plist'));
        expect(hints().single, contains('dashboard'));
        expect(hints().single, isNot(contains('tool')));
        expect((await FlutterAdto().diagnostics()).warnings, hints());
      });
    }

    test('says who gets the other part, and how to change that', () async {
      h.adReportEndpoints = {...adto, ...foreign};
      h.responses[settings] = answer(wanted);
      await launch();
      expect(hints(), hasLength(1));
      expect(hints().single, contains('only in part'));
      expect(hints().single, contains('another tool gets these reports'));
      expect(hints().single, contains("stops that tool's reports"));
      expect(hints().single, contains('\n$skAdNetworkLine\n'));
      expect(hints().single, isNot(contains('AttributionCopyEndpoint')));
      expect(hints().single, contains('dashboard'));
      expect(printed.join(), isNot(contains('tool.example.com')));
    });

    test('is not there when both keys have the address of AdTo', () async {
      h.adReportEndpoints = {
        ...adto,
        'AttributionCopyEndpoint': 'https://www.adto.app/',
      };
      h.responses[settings] = answer(wanted);
      await launch();
      expect(hints(), isEmpty);
      expect((await FlutterAdto().diagnostics()).warnings, isEmpty);
    });

    for (final (name, fields) in <(String, Map<String, Object?>)>[
      ('does not say that the setup has begun', {}),
      ('says null', {'apple_ad_reports_endpoint': null}),
      ('has no address', {'apple_ad_reports_endpoint': ' '}),
      ('has the reports off', {...wanted, 'apple_ad_reports': false}),
    ]) {
      test('is not there when the server $name', () async {
        h.responses[settings] = answer(fields);
        await launch();
        expect(hints(), isEmpty);
        expect((await FlutterAdto().diagnostics()).warnings, isEmpty);
      });
    }

    test('is not there when the keys could not be read', () async {
      h.adReportEndpoints = null;
      h.responses[settings] = answer(wanted);
      await launch();
      expect(hints(), isEmpty);
      expect((await FlutterAdto().diagnostics()).warnings, isEmpty);
    });

    test('is printed with debug logging only', () async {
      h.responses[settings] = answer(wanted);
      await launch(debug: false);
      final report = await heard(() => FlutterAdto().diagnostics());
      expect(printed, isEmpty);
      // The app asked, so it gets the answer.
      expect(report.warnings.single, contains(lines));
    });

    test('is printed once in a launch, also next to diagnostics', () async {
      h.responses[settings] = answer(wanted);
      await launch();
      for (var i = 0; i < 2; i++) {
        final report = await heard(() => FlutterAdto().diagnostics());
        expect(report.warnings.single, contains(lines));
      }
      await heard(() => FlutterAdto().setEnabled(false));
      await heard(() => FlutterAdto().setEnabled(true));
      await h.settle();
      expect(hints(), hasLength(1));

      await h.relaunch();
      await launch();
      expect(hints(), hasLength(2));
    });

    test('comes from fresh saved settings, without a request', () async {
      cached(wanted);
      await launch();
      expect(h.paths, isNot(contains('GET $settings')));
      expect(hints(), hasLength(1));
    });

    test('follows the new settings, not old ones', () async {
      cached(wanted, age: const Duration(hours: 2));
      h.responses[settings] = answer({'apple_ad_reports_endpoint': null});
      await launch();
      expect(hints(), isEmpty);
    });

    test('is not there for an answer that comes after a no', () async {
      // Old settings: the start does not wait for the new ones.
      cached({}, age: const Duration(hours: 2));
      final asked = Completer<http.Response?>();
      h.answer = (r) async => r.url.path == settings ? asked.future : null;
      await launch();
      await heard(() => FlutterAdto().setEnabled(false));
      asked.complete(
        http.Response(
          answer(wanted),
          200,
          headers: {'content-type': 'application/json', 'x-request-id': 'r'},
        ),
      );
      await heard(h.settle);
      expect(hints(), isEmpty);
    });

    test('does not hold up the start', () async {
      h.adReportHold = Completer();
      cached({...wanted});
      h.responses[settings] = answer(wanted);
      // Collection off: no install waits for its own read.
      final watch = Stopwatch()..start();
      await heard(() => FlutterAdto().initialize(with_(enabled: false)));
      expect(watch.elapsedMilliseconds, lessThan(400));
      expect(hints(), isEmpty);
      h.adReportHold!.complete();
      await h.settle();
      expect(hints(), hasLength(1));
    });
  });
}
