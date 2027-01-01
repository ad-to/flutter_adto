import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_adto/flutter_adto.dart';
import 'package:flutter_adto/src/adto_impl.dart';
import 'package:flutter_adto/src/services/device_identity_service.dart';
import 'package:flutter_adto/src/services/device_settings_service.dart';
import 'package:flutter_adto/src/services/event_queue_service.dart';
import 'package:flutter_adto/src/services/install_failure.dart';
import 'package:flutter_adto/src/services/install_state_store.dart';
import 'package:flutter_adto/src/services/sdk_config_store.dart';
import 'package:flutter_adto/src/services/sdk_state_store.dart';
import 'package:flutter_adto/src/services/sdk_storage.dart';
import 'package:flutter_adto/src/version.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// The SDK driven end to end with its platform plugins faked and a
/// recording HTTP client, so behaviour that spans services can be tested:
/// what the SDK sends, and what it must not send.
class Harness {
  final requests = <http.Request>[];

  /// [requests] as the SDK handed them to the client. [requests] fills a few
  /// microtasks later, which matters to a test of what left before an answer.
  final started = <http.BaseRequest>[];
  late Directory dir;
  String? initialLink;

  /// Replay [initialLink] on the link stream as soon as the SDK listens, as
  /// app_links 7 does on both platforms (it holds the launch link until
  /// Dart first listens).
  bool replayInitialLinkOnListen = false;

  /// When set, getInitialLink answers only once this completes.
  Completer<void>? initialLinkHold;

  /// The getInitialLink calls that are waiting for [initialLinkHold].
  int initialLinkWaiting = 0;

  /// Whether the SDK listens to the link stream.
  bool get listeningToLinks => _linkSink != null;
  MockStreamHandlerEventSink? _linkSink;

  /// Deliver [url] on the link stream, as app_links does for a link that
  /// opens the running app. Lost while the SDK does not listen yet, as
  /// with app_links before 7.2.2 (it kept only the launch link until Dart
  /// listened) or when the host app listened first.
  void emitLink(String url) => _linkSink?.success(url);

  /// What the native getLaunchInfo answers for a launch from recents.
  bool launchedFromHistory = false;

  /// What the native getDeviceId answers (null: nothing).
  String? deviceId;

  /// What the native getAdReportEndpoints answers: Apple's two Info.plist
  /// keys for copies of ad reports (null: no such method). [adReportReads]
  /// counts the reads; with [adReportHold] one answers only once it completes.
  Map<String, Object?>? adReportEndpoints;
  Completer<void>? adReportHold;
  int adReportReads = 0;

  /// What the native getInstallReferrers answers (null: no reader), how
  /// often it was asked, and when set, what the answer waits for.
  Map<String, Object?>? installReferrers;
  int installReferrerReads = 0;
  Completer<void>? installReferrersHold;

  /// What the native getMetaReferrer answers (null: no record).
  Map<String, Object?>? metaReferrer;

  /// What the native getAttributionToken answers (null: no token), how often
  /// it was asked, and when set, what the answer waits for.
  String? attributionToken;
  int attributionTokenReads = 0;
  Completer<void>? attributionTokenHold;

  /// What the native getInstallDates answers (null: nothing).
  Map<String, Object?>? installDates;

  /// Whether the app's package info answers. Off for a test that fakes
  /// package_info_plus's channel itself; the plugin keeps the first answer
  /// it gets for the whole file, so such a test needs a file of its own.
  bool mockPackageInfo = true;

  /// What the native getDomainVerification answers (null: below Android 12).
  Map<String, String>? domainVerification;

  /// When set, getDeviceId answers only once this completes (a read that
  /// hangs).
  Completer<String?>? deviceIdHold;

  /// Canned answers by path, ahead of the defaults.
  final responses = <String, String>{};

  /// The server's clock: when set, every answer carries its Date header.
  DateTime Function()? serverClock;

  /// Answers ahead of [responses], for a reply that waits or depends on the
  /// request (null: fall through).
  Future<http.Response?> Function(http.Request request)? answer;

  /// What the native pasteboardChangeCount answers (null: no counter). A
  /// clearPasteboard call is counted in [pasteboardClears] and moves it.
  int? pasteboardChangeCount;
  int pasteboardClears = 0;

  /// What the pasteboard holds for the first-launch read (null: no URL),
  /// and how often the SDK read it.
  String? pasteboardUrl;
  int pasteboardReads = 0;

  Iterable<String> get paths =>
      requests.map((r) => '${r.method} ${r.url.path}');

  /// The display and accessibility settings the SDK reads; set its test
  /// values (text scale, brightness, accessibility features) in a test.
  TestPlatformDispatcher get platformDispatcher =>
      TestWidgetsFlutterBinding.instance.platformDispatcher;

  Future<void> setUp() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    DeviceSettingsService().overrideForTest(platformDispatcher);
    dir = await Directory.systemTemp.createTemp('adto_harness');
    Future<Directory> provider() async => dir;
    SdkStorage().overrideForTest(provider);
    await SdkStateStore().resetForTest(directoryProvider: provider);
    await InstallStateStore().resetForTest(directoryProvider: provider);
    await EventQueueService().resetForTest(directoryProvider: provider);
    SdkConfigStore().resetForTest(directoryProvider: provider);
    DeviceIdentityService().resetForTest();
    if (mockPackageInfo) {
      PackageInfo.setMockInitialValues(
        appName: 'Harness',
        packageName: 'app.adto.harness',
        version: '1.0.0',
        buildNumber: '1',
        buildSignature: '',
      );
    }
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    // The SDK's own native channel: every read answers "nothing" but the
    // device id and the pasteboard's counter when a test sets them.
    messenger.setMockMethodCallHandler(_identifiers, (call) async {
      switch (call.method) {
        case 'getLaunchInfo':
          return launchedFromHistory ? {'fromHistory': true} : null;
        case 'getDeviceId':
          return deviceIdHold != null ? deviceIdHold!.future : deviceId;
        case 'getDomainVerification':
          return domainVerification;
        case 'getMetaReferrer':
          return metaReferrer;
        case 'getInstallReferrers':
          installReferrerReads++;
          await installReferrersHold?.future;
          return installReferrers;
        case 'getAttributionToken':
          attributionTokenReads++;
          await attributionTokenHold?.future;
          return attributionToken;
        case 'getInstallDates':
          return installDates;
        case 'getAdReportEndpoints':
          adReportReads++;
          await adReportHold?.future;
          return adReportEndpoints;
        case 'pasteboardChangeCount':
          return pasteboardChangeCount;
        case 'pasteboardHasUrl':
          return pasteboardUrl != null;
        case 'readPasteboardUrl':
          pasteboardReads++;
          return pasteboardUrl;
        case 'clearPasteboard':
          pasteboardClears++;
          pasteboardChangeCount = (pasteboardChangeCount ?? 0) + 1;
          return true;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(
      const MethodChannel('com.llfbandit.app_links/messages'),
      (call) async {
        if (call.method != 'getInitialLink') return null;
        final hold = initialLinkHold;
        if (hold != null && !hold.isCompleted) {
          initialLinkWaiting++;
          await hold.future;
          initialLinkWaiting--;
        }
        return initialLink;
      },
    );
    messenger.setMockStreamHandler(
      const EventChannel('com.llfbandit.app_links/events'),
      MockStreamHandler.inline(
        onListen: (_, sink) {
          _linkSink = sink;
          final launch = initialLink;
          if (replayInitialLinkOnListen && launch != null) sink.success(launch);
        },
        onCancel: (_) => _linkSink = null,
      ),
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/connectivity'),
      (_) async => ['wifi'],
    );
    final organic =
        File(
          'test/fixtures/wire/install-verdict-organic.json',
        ).readAsStringSync();
    final server = MockClient((request) async {
      requests.add(request);
      final answered = await answer?.call(request);
      if (answered != null) return answered;
      // Every answer of AdTo's names its request.
      final json = {
        'content-type': 'application/json',
        'x-request-id': 'r-${requests.length}',
        if (serverClock != null) 'date': HttpDate.format(serverClock!()),
      };
      final canned = responses[request.url.path];
      if (canned != null) return http.Response(canned, 200, headers: json);
      if (request.url.path == '/api/v1/app-installs') {
        return http.Response(organic, 200, headers: json);
      }
      if (request.url.path.endsWith('/claim')) {
        final verdict = jsonDecode(organic) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({...verdict, 'claim': 'unchanged'}),
          200,
          headers: json,
        );
      }
      if (request.url.path.startsWith('/api/v1/resolve/')) {
        return http.Response(
          File('test/fixtures/wire/resolution.json').readAsStringSync(),
          200,
          headers: json,
        );
      }
      return http.Response('{"ok":true}', 200, headers: json);
    });
    _client = _RecordingClient(server, started);
    FlutterAdtoImpl.resetForTest(httpClient: _client);
    // The replaced SDK stops listening for links; let that finish before
    // the next one listens (app_links forgets a subscription made while
    // its cancel is under way).
    await pumpEventQueue();
  }

  late http.Client _client;

  /// A later launch of the app: a fresh SDK object, and stores that start
  /// from what the earlier launch left on disk.
  Future<void> relaunch() async {
    Future<Directory> provider() async => dir;
    await SdkStateStore().resetForTest(
      directoryProvider: provider,
      simulateRestart: true,
    );
    await InstallStateStore().resetForTest(
      directoryProvider: provider,
      keepFile: true,
    );
    await EventQueueService().resetForTest(
      directoryProvider: provider,
      keepFile: true,
    );
    SdkConfigStore().resetForTest(directoryProvider: provider);
    DeviceIdentityService().resetForTest();
    FlutterAdtoImpl.resetForTest(httpClient: _client);
    // The replaced SDK stops listening for links; let that finish before
    // the next one listens (app_links forgets a subscription made while
    // its cancel is under way).
    await pumpEventQueue();
    requests.clear();
    started.clear();
  }

  Future<void> tearDown() async {
    SdkStorage().overrideForTest(null);
    platformDispatcher.clearAllTestValues();
    DeviceSettingsService().overrideForTest(null);
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  }

  /// Let fire-and-forget work (click logs, opens, pings) reach the client.
  ///
  /// Most of that work waits for a few file writes, which can take longer than
  /// any fixed pause on a busy machine. So after the pause come more writes of
  /// the same kind than the SDK makes in a row: they are slow when its are.
  Future<void> settle() async {
    await Future<void>.delayed(const Duration(milliseconds: 300));
    // The root zone: a test may stand in for files in its own.
    await Zone.root.run(() async {
      final probes = await Directory.systemTemp.createTemp('adto_settle');
      final temp = File('${probes.path}/probe.tmp');
      for (var i = 0; i < 20; i++) {
        await temp.writeAsString('{}', flush: true);
        await temp.rename('${probes.path}/probe');
      }
      await probes.delete(recursive: true);
    });
  }

  /// Wait for [done], at most 10 seconds: a slow machine can need longer
  /// than any fixed pause. The test's own expectations say what went wrong.
  Future<void> until(bool Function() done) async {
    final waited = Stopwatch()..start();
    while (!done() && waited.elapsed < const Duration(seconds: 10)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  /// Deliver [url] as the native paste control (UIPasteControl) does.
  Future<void> paste(String url) async {
    final done = Completer<ByteData?>();
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          _identifiers.name,
          _identifiers.codec.encodeMethodCall(
            MethodCall('onPasteControlUrl', {'url': url}),
          ),
          done.complete,
        );
    await done.future;
  }
}

const _identifiers = MethodChannel('adto_device_identifiers');

class _RecordingClient extends http.BaseClient {
  _RecordingClient(this._inner, this._started);

  final http.Client _inner;
  final List<http.BaseRequest> _started;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    _started.add(request);
    return _inner.send(request);
  }
}

const config = AdtoConfig(
  apiKey: 'adto_0123456789abcdef0123456789abcdef',
  baseUrl: 'https://api.adto.app',
  linkRootDomain: 'adto.app',
);

/// The UTC day the SDK remembers a ping by.
String utcDay(DateTime at) => at.toUtc().toIso8601String().substring(0, 10);

void main() {
  late Harness h;
  setUp(() async {
    h = Harness();
    await h.setUp();
  });
  tearDown(() => h.tearDown());

  test(
    'enabled (default): the first launch registers the install, signed and identified',
    () async {
      await FlutterAdto().initialize(config);
      await h.settle();
      final installs = h.requests.where(
        (r) => r.url.path == '/api/v1/app-installs',
      );
      expect(installs, hasLength(1));
      final r = installs.single;
      expect(r.headers['x-adto-sdk'], 'flutter_adto/$packageVersion');
      expect(r.headers['x-adto-signature'], startsWith('v1='));
      expect(FlutterAdto().currentAppInstall?.matched, isFalse);
    },
  );

  test('a tapped link is logged as a click and an app open', () async {
    h.initialLink = 'https://demo.adto.app/spring';
    await FlutterAdto().initialize(config);
    await h.settle();
    expect(h.paths, contains('POST /api/v1/clicks'));
    expect(h.paths, contains('POST /api/v1/app-opens'));
  });

  group('onLinkClick with no listener', () {
    const launch = 'https://demo.adto.app/spring';
    const later = 'https://demo.adto.app/summer';

    Future<void> start() async {
      h.initialLink = launch;
      h.replayInitialLinkOnListen = true;
      await FlutterAdto().initialize(config);
      await h.settle();
    }

    /// Holds the resolution of [slug] back until the returned one completes.
    Completer<void> stallResolve(String slug) {
      final gate = Completer<void>();
      h.answer = (request) async {
        final path = request.url.path;
        if (path.startsWith('/api/v1/resolve/') && path.endsWith('/$slug')) {
          await gate.future;
        }
        return null;
      };
      return gate;
    }

    /// The SDK's clock, moved by the returned function.
    void Function(Duration) fakeClock() {
      var now = DateTime.utc(2026);
      FlutterAdtoImpl.instance.linkNow = () => now;
      return (by) => now = now.add(by);
    }

    String? heldSlug() => FlutterAdtoImpl.instance.debugHeldClick?.slug;

    Future<List<AdtoLinkClick>> listen() async {
      final clicks = <AdtoLinkClick>[];
      final sub = FlutterAdto().onLinkClick.listen(clicks.add);
      expect(clicks, isEmpty, reason: 'delivery stays asynchronous');
      await pumpEventQueue();
      await sub.cancel();
      return clicks;
    }

    test('the first late listener gets the launch link, once', () async {
      await start();
      expect((await listen()).single.slug, 'spring');
      expect(await listen(), isEmpty);
    });

    test('cancelling before delivery keeps the click', () async {
      await start();
      final cancelled = <AdtoLinkClick>[];
      await FlutterAdto().onLinkClick.listen(cancelled.add).cancel();
      await pumpEventQueue();
      expect(cancelled, isEmpty);
      expect((await listen()).single.slug, 'spring');
    });

    test('a repeat after the early listener leaves is skipped', () async {
      final clicks = <AdtoLinkClick>[];
      final sub = FlutterAdto().onLinkClick.listen(clicks.add);
      await start();
      await sub.cancel();
      expect(clicks.single.slug, 'spring');
      h.emitLink(launch);
      await h.settle();
      expect(await listen(), isEmpty);
    });

    test('a held link is still delivered just before 60 seconds', () async {
      final advance = fakeClock();
      await start();
      advance(const Duration(milliseconds: 59999));
      expect((await listen()).single.slug, 'spring');
    });

    test('a held link expires at 60 seconds', () async {
      final advance = fakeClock();
      await start();
      advance(const Duration(seconds: 60));
      expect(await listen(), isEmpty);
      expect(heldSlug(), isNull);
      expect((await FlutterAdto().getInitialLink())?.slug, 'spring');
    });

    test('the 60 seconds start when the click is held', () async {
      final advance = fakeClock();
      final resolve = stallResolve('spring');
      h.initialLink = launch;
      await FlutterAdto().initialize(config);
      advance(const Duration(seconds: 30));
      resolve.complete();
      await h.settle();
      advance(const Duration(seconds: 59));
      expect((await listen()).single.slug, 'spring');
    });

    test('a later tap on the same URL is a new click', () async {
      var now = DateTime.utc(2026);
      FlutterAdtoImpl.instance.linkNow = () => now;
      await start();
      final initial = await FlutterAdto().getInitialLink();
      now = now.add(const Duration(seconds: 11));
      h.emitLink(launch);
      await h.settle();
      final next = (await listen()).single;
      expect(next.originalUrl, launch);
      expect(next, isNot(same(initial)));
    });

    test('a handleUrl click is not held and drops an older one', () async {
      await start();
      expect(heldSlug(), 'spring');
      expect((await FlutterAdto().handleUrl(later))?.slug, 'summer');
      await h.settle();
      expect(heldSlug(), isNull);
      expect(await listen(), isEmpty);
    });

    test(
      'a handleUrl repeat of an older link drops a newer held one',
      () async {
        await start();
        h.emitLink(later);
        await h.settle();
        expect((await FlutterAdto().handleUrl(launch))?.slug, 'spring');
        expect(await listen(), isEmpty);
      },
    );

    test('a slow handleUrl does not replace a newer held link', () async {
      await start();
      final resolve = stallResolve('winter');
      final inApp = FlutterAdto().handleUrl('https://demo.adto.app/winter');
      h.emitLink(later);
      await h.settle();
      resolve.complete();
      expect((await inApp)?.slug, 'winter');
      await pumpEventQueue();
      expect((await listen()).single.slug, 'summer');
    });

    test(
      'a launch link still resolving does not replace a later tap',
      () async {
        final resolve = stallResolve('spring');
        h.initialLink = launch;
        await FlutterAdto().initialize(config);
        h.emitLink(later);
        await pumpEventQueue();
        resolve.complete();
        await h.settle();
        expect((await listen()).single.slug, 'summer');
      },
    );

    test(
      'a link older than a handleUrl click is not held when it resolves',
      () async {
        final resolve = stallResolve('spring');
        h.initialLink = launch;
        await FlutterAdto().initialize(config);
        await FlutterAdto().handleUrl(later);
        resolve.complete();
        await h.settle();
        expect(heldSlug(), isNull);
        expect(await listen(), isEmpty);
      },
    );

    test('a late launch link is not held after a newer one was delivered to a '
        'listener that left', () async {
      h.initialLink = launch;
      h.initialLinkHold = Completer<void>();
      final clicks = <AdtoLinkClick>[];
      final sub = FlutterAdto().onLinkClick.listen(clicks.add);
      // Returns once the platform read of the launch link has stalled.
      await FlutterAdto().initialize(config);
      h.emitLink(later);
      await h.settle();
      await sub.cancel();
      expect(clicks.single.slug, 'summer');
      h.initialLinkHold!.complete();
      await h.settle();
      expect(h.paths.where((p) => p == 'POST /api/v1/clicks'), hasLength(2));
      expect(heldSlug(), isNull);
      expect(await listen(), isEmpty);
    });

    test('an older launch read does not erase a newer same-URL tap', () async {
      final advance = fakeClock();
      final resolve = Completer<void>();
      var stalled = false;
      h.answer = (request) async {
        if (!stalled && request.url.path.startsWith('/api/v1/resolve/')) {
          stalled = true;
          await resolve.future;
        }
        return null;
      };
      h.initialLink = launch;
      await FlutterAdto().initialize(config);
      final initial = FlutterAdto().getInitialLink();
      await pumpEventQueue();
      advance(const Duration(seconds: 11));
      h.emitLink(launch);
      await h.settle();
      resolve.complete();
      final read = await initial;
      await h.settle();
      final next = (await listen()).single;
      expect(next, isNot(same(read)));
    });

    test('a launch from recents is not held for a late listener', () async {
      FlutterAdtoImpl.debugIsAndroid = true;
      addTearDown(() => FlutterAdtoImpl.debugIsAndroid = null);
      h.launchedFromHistory = true;
      await start();
      expect(heldSlug(), isNull);
      expect(await listen(), isEmpty);
      expect(await FlutterAdto().getInitialLink(), isNull);
    });

    test('a launch link read while resolving is not held afterwards', () async {
      h.initialLink = launch;
      final resolve = Completer<void>();
      h.answer = (request) async {
        if (request.url.path.startsWith('/api/v1/resolve/')) {
          await resolve.future;
        }
        return null;
      };
      await FlutterAdto().initialize(config);
      final initial = FlutterAdto().getInitialLink();
      await pumpEventQueue();
      resolve.complete();
      expect((await initial)?.slug, 'spring');
      await pumpEventQueue();
      expect(await listen(), isEmpty);
    });

    test('replaying a parked report does not route its link again', () async {
      h.initialLink = launch;
      await FlutterAdto().initialize(
        const AdtoConfig(
          apiKey: 'adto_0123456789abcdef0123456789abcdef',
          enabled: false,
        ),
      );
      expect(h.paths, isEmpty);
      expect((await listen()).single.slug, 'spring');
      await FlutterAdto().setEnabled(true);
      await h.settle();
      expect(h.paths, contains('POST /api/v1/clicks'));
      expect(await listen(), isEmpty);
    });

    test('getInitialLink consumes the held click only once', () async {
      await start();
      final initial = await FlutterAdto().getInitialLink();
      expect(initial?.slug, 'spring');
      expect(await listen(), isEmpty);
      expect(await FlutterAdto().getInitialLink(), same(initial));
    });

    test(
      'reading the launch link leaves the latest tap for the listener',
      () async {
        await start();
        h.emitLink(later);
        await h.settle();
        expect((await FlutterAdto().getInitialLink())?.slug, 'spring');
        expect((await listen()).single.slug, 'summer');
      },
    );

    test('errors and sensitive links do not replace a held click', () async {
      await start();
      h.emitLink('https://example.org/not-adto');
      h.emitLink('$later?access_token=secret');
      await h.settle();
      expect((await listen()).single.slug, 'spring');
    });

    test('dispose drops a held click', () async {
      await start();
      expect(heldSlug(), 'spring');
      await FlutterAdto().dispose();
      expect(heldSlug(), isNull);
    });

    test(
      'a link still resolving at dispose is never delivered or held',
      () async {
        final resolve = stallResolve('spring');
        h.initialLink = launch;
        await FlutterAdto().initialize(config);
        final clicks = <AdtoLinkClick>[];
        final sub = FlutterAdto().onLinkClick.listen(clicks.add);
        final disposed = FlutterAdto().dispose();
        resolve.complete();
        await disposed;
        await h.settle();
        await sub.cancel();
        expect(clicks, isEmpty);
        expect(heldSlug(), isNull);
      },
    );
  });

  group('the launch link replayed on the stream', () {
    const launch = 'https://demo.adto.app/spring';

    int count(String path) => h.paths.where((p) => p == path).length;

    test(
      'is one click, one open and one onLinkClick when the replay comes first',
      () async {
        h.initialLink = launch;
        h.replayInitialLinkOnListen = true;
        // getInitialLink answers after the stream's replay has arrived.
        h.initialLinkHold = Completer<void>();
        final emitted = <AdtoLinkClick>[];
        final sub = FlutterAdto().onLinkClick.listen(emitted.add);
        final init = FlutterAdto().initialize(config);
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(h.listeningToLinks, isTrue);
        h.initialLinkHold!.complete();
        await init;
        await h.settle();
        await sub.cancel();

        expect(count('POST /api/v1/clicks'), 1);
        expect(count('POST /api/v1/app-opens'), 1);
        expect(emitted, hasLength(1));
        // The host's own getInitialLink() resolves to the same click.
        expect(await FlutterAdto().getInitialLink(), same(emitted.single));
        await h.settle();
        expect(count('POST /api/v1/clicks'), 1);
      },
    );

    test(
      'is one click, one open and one onLinkClick when it comes at once',
      () async {
        h.initialLink = launch;
        h.replayInitialLinkOnListen = true;
        final emitted = <AdtoLinkClick>[];
        final sub = FlutterAdto().onLinkClick.listen(emitted.add);
        await FlutterAdto().initialize(config);
        await h.settle();
        await sub.cancel();

        expect(count('POST /api/v1/clicks'), 1);
        expect(count('POST /api/v1/app-opens'), 1);
        expect(emitted, hasLength(1));
      },
    );
  });

  test(
    'a link that arrives while the first launch loads its settings is delivered',
    () async {
      final settings = Completer<void>();
      h.answer = (request) async {
        if (request.url.path == '/api/v1/sdk-config') await settings.future;
        return null;
      };
      final emitted = <AdtoLinkClick>[];
      final sub = FlutterAdto().onLinkClick.listen(emitted.add);
      final init = FlutterAdto().initialize(config);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      h.emitLink('https://demo.adto.app/summer');
      settings.complete();
      await init;
      await h.settle();
      await sub.cancel();

      expect(emitted.map((c) => c.slug), ['summer']);
      expect(h.paths, contains('POST /api/v1/clicks'));
    },
  );

  test(
    'a stalled initial link read releases the links held during startup',
    () async {
      h.initialLinkHold = Completer<void>();
      final emitted = FlutterAdto().onLinkClick.first;
      final init = FlutterAdto().initialize(config);
      await h.settle();
      h.emitLink('https://demo.adto.app/summer');
      try {
        await init.timeout(const Duration(seconds: 3));
        expect((await emitted).slug, 'summer');
      } finally {
        h.initialLinkHold!.complete();
        await init;
      }
    },
  );

  test(
    'reading the initial link during setup does not consume its stream event',
    () async {
      h.initialLink = 'https://demo.adto.app/spring';
      final settings = Completer<void>();
      final started = Completer<void>();
      h.answer = (request) async {
        if (request.url.path == '/api/v1/sdk-config') {
          started.complete();
          await settings.future;
        }
        return null;
      };
      final emitted = <AdtoLinkClick>[];
      final sub = FlutterAdto().onLinkClick.listen(emitted.add);
      final init = FlutterAdto().initialize(config);
      await started.future;
      final initial = FlutterAdto().getInitialLink();
      await pumpEventQueue();
      settings.complete();
      await init;
      final click = await initial;
      await h.settle();
      await sub.cancel();
      expect(emitted.single, same(click));
      expect(h.paths.where((p) => p == 'POST /api/v1/clicks'), hasLength(1));
    },
  );

  test(
    'a platform link read just before its stream replay still emits once',
    () async {
      await FlutterAdto().initialize(config);
      final emitted = <AdtoLinkClick>[];
      final sub = FlutterAdto().onLinkClick.listen(emitted.add);
      h.initialLink = 'https://demo.adto.app/late';
      final initial = await FlutterAdto().getInitialLink();
      h.emitLink(h.initialLink!);
      await h.settle();
      await sub.cancel();
      expect(emitted.single, same(initial));
      expect(h.paths.where((p) => p == 'POST /api/v1/clicks'), hasLength(1));
    },
  );

  test('held links follow the launch link even if it resolves last', () async {
    h.initialLink = 'https://demo.adto.app/spring';
    h.initialLinkHold = Completer<void>();
    final launch = Completer<void>();
    h.answer = (request) async {
      if (request.url.path.endsWith('/resolve/demo/spring')) {
        await launch.future;
      }
      return null;
    };
    final emitted = <AdtoLinkClick>[];
    final sub = FlutterAdto().onLinkClick.listen(emitted.add);
    final init = FlutterAdto().initialize(config);
    await h.settle();
    h.emitLink('https://demo.adto.app/summer');
    await pumpEventQueue();
    h.initialLinkHold!.complete();
    await init;
    await h.settle();
    expect(h.paths, contains('GET /api/v1/resolve/demo/summer'));
    launch.complete();
    await h.settle();
    await sub.cancel();
    expect(emitted.map((e) => e.slug), ['spring', 'summer']);
  });

  test('a held link keeps the time it reached the stream', () async {
    h.initialLinkHold = Completer<void>();
    final emitted = FlutterAdto().onLinkClick.first;
    final init = FlutterAdto().initialize(config);
    await h.settle();
    h.emitLink('https://demo.adto.app/summer');
    await pumpEventQueue();
    final beforeRelease = DateTime.now();
    h.initialLinkHold!.complete();
    await init;
    expect((await emitted).receivedAt.isAfter(beforeRelease), isFalse);
  });

  const custom = AdtoConfig(
    apiKey: 'adto_0123456789abcdef0123456789abcdef',
    baseUrl: 'https://api.adto.app',
    linkRootDomain: 'adto.app',
    linkDomains: ['go.acme.app'],
  );

  test(
    'a custom domain shares four seconds between account lookup and resolution',
    () async {
      await FlutterAdto().initialize(custom);
      h.answer = (request) async {
        if (request.url.path == '/api/v1/sdk-config') {
          await Future<void>.delayed(const Duration(seconds: 1));
          return http.Response('{"username":"acme"}', 200);
        }
        if (request.url.path.startsWith('/api/v1/resolve/')) {
          await Completer<void>().future;
        }
        return null;
      };
      final result = FlutterAdto().onLinkClick.first;
      h.emitLink('https://go.acme.app/spring');
      final click = await result.timeout(const Duration(milliseconds: 4600));
      expect(click.username, 'acme');
      expect(click.linkResolution, isNull);
      expect(h.paths, contains('GET /api/v1/resolve/acme/spring'));
    },
  );

  test(
    'revoking consent during account lookup prevents link resolution',
    () async {
      await FlutterAdto().initialize(custom);
      final started = Completer<void>();
      final settings = Completer<void>();
      h.answer = (request) async {
        if (request.url.path == '/api/v1/sdk-config') {
          started.complete();
          await settings.future;
          return http.Response('{"username":"acme"}', 200);
        }
        return null;
      };
      final result = FlutterAdto().onLinkClick.first;
      h.emitLink('https://go.acme.app/spring');
      await started.future;
      await FlutterAdto().setEnabled(false);
      settings.complete();
      expect((await result).slug, 'spring');
      expect(h.paths.where((p) => p.contains('/resolve/')), isEmpty);
    },
  );

  test(
    'a link waiting for device details sends no reports after revocation',
    () async {
      await FlutterAdto().initialize(config);
      h.deviceIdHold = Completer<String?>();
      final result = FlutterAdto().onLinkClick.first;
      h.emitLink('https://demo.adto.app/spring');
      await result;
      await FlutterAdto().setEnabled(false);
      h.deviceIdHold!.complete('device');
      await h.settle();
      expect(h.paths, isNot(contains('POST /api/v1/app-opens')));
      expect(h.paths, isNot(contains('POST /api/v1/clicks')));
    },
  );

  test(
    'a malformed held link cannot block initialization or the next link',
    () async {
      h.initialLinkHold = Completer<void>();
      final emitted = <AdtoLinkClick>[];
      final sub = FlutterAdto().onLinkClick.listen(emitted.add);
      final init = FlutterAdto().initialize(config);
      await h.settle();
      h.emitLink('https://demo.adto.app/bad?value=%FF');
      h.emitLink('https://demo.adto.app/good');
      await pumpEventQueue();
      h.initialLinkHold!.complete();
      await init;
      await h.settle();
      await sub.cancel();
      expect(emitted.map((e) => e.slug), contains('good'));
    },
  );

  test(
    'a device ping waiting for its identifier respects revocation',
    () async {
      await FlutterAdto().initialize(config);
      await h.relaunch();
      h.deviceIdHold = Completer<String?>();
      await FlutterAdto().initialize(config);
      await FlutterAdto().setEnabled(false);
      h.deviceIdHold!.complete('device');
      await h.settle();
      expect(h.paths, isNot(contains('POST /api/v1/device-ping')));
    },
  );

  group('a link whose resolution is slow', () {
    test(
      'does not hold initialize(); the click still reaches onLinkClick resolved',
      () async {
        h.initialLink = 'https://demo.adto.app/spring';
        final resolve = Completer<void>();
        h.answer = (request) async {
          if (request.url.path.startsWith('/api/v1/resolve/')) {
            await resolve.future;
          }
          return null;
        };
        final emitted = <AdtoLinkClick>[];
        final sub = FlutterAdto().onLinkClick.listen(emitted.add);
        final sw = Stopwatch()..start();
        await FlutterAdto().initialize(config);
        expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
        await h.settle();
        // Reported at once; emitted with its resolution, as before.
        expect(h.paths, contains('POST /api/v1/clicks'));
        expect(emitted, isEmpty);
        resolve.complete();
        await h.settle();
        await sub.cancel();
        expect(emitted.single.linkResolution, isNotNull);
      },
    );

    test('reaches onLinkClick without a resolution after 4 seconds', () async {
      h.initialLink = 'https://demo.adto.app/spring';
      h.answer = (request) async {
        if (request.url.path.startsWith('/api/v1/resolve/')) {
          await Completer<void>().future; // never answers
        }
        return null;
      };
      final emitted = <AdtoLinkClick>[];
      final sub = FlutterAdto().onLinkClick.listen(emitted.add);
      await FlutterAdto().initialize(config);
      await Future<void>.delayed(const Duration(milliseconds: 3500));
      expect(emitted, isEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 1000));
      await sub.cancel();
      expect(emitted.single.slug, 'spring');
      expect(emitted.single.linkResolution, isNull);
      expect(emitted.single.error, isNull);
    }, timeout: const Timeout(Duration(seconds: 30)));
  });

  test(
    'a link that opens the app on a later launch sends the device id with the open',
    () async {
      h.deviceId = 'device-1';
      await FlutterAdto().initialize(config);
      await h.settle();
      expect(h.paths, contains('POST /api/v1/app-installs'));

      await h.relaunch();
      h.initialLink = 'https://demo.adto.app/spring';
      await FlutterAdto().initialize(config);
      await h.settle();
      expect(h.paths, isNot(contains('POST /api/v1/app-installs')));
      final open = h.requests.singleWhere(
        (r) => r.url.path == '/api/v1/app-opens',
      );
      final body = jsonDecode(open.body) as Map<String, dynamic>;
      expect(body['device_id'], 'device-1');
      expect(body['install_id'], '00000002-0000-4000-8000-000000000000');
    },
  );

  test(
    'an open on a later launch is still sent when the device id read hangs',
    () async {
      await FlutterAdto().initialize(config);
      await h.settle();

      await h.relaunch();
      h.deviceIdHold = Completer<String?>();
      h.initialLink = 'https://demo.adto.app/spring';
      await FlutterAdto().initialize(config);
      await Future<void>.delayed(const Duration(milliseconds: 2500));
      final open = h.requests.singleWhere(
        (r) => r.url.path == '/api/v1/app-opens',
      );
      expect((jsonDecode(open.body) as Map).containsKey('device_id'), isFalse);
      h.deviceIdHold!.complete(null);
    },
  );

  test(
    'an open on a later launch carries no device id when the device tier is off',
    () async {
      const noDevice = AdtoConfig(
        apiKey: 'adto_0123456789abcdef0123456789abcdef',
        baseUrl: 'https://api.adto.app',
        linkRootDomain: 'adto.app',
        collect: {},
      );
      h.deviceId = 'device-1';
      await FlutterAdto().initialize(noDevice);
      await h.settle();

      await h.relaunch();
      h.initialLink = 'https://demo.adto.app/spring';
      await FlutterAdto().initialize(noDevice);
      await h.settle();
      final open = h.requests.singleWhere(
        (r) => r.url.path == '/api/v1/app-opens',
      );
      expect((jsonDecode(open.body) as Map).containsKey('device_id'), isFalse);
    },
  );

  test(
    'the click report carries the adto_* and utm_* values, never the rest of the URL',
    () async {
      h.initialLink =
          'https://demo.adto.app/spring?adto_campaign=chat&utm_source=mail&email=ana%40example.com#top';
      await FlutterAdto().initialize(config);
      await h.settle();
      final click = h.requests.singleWhere(
        (r) => r.url.path == '/api/v1/clicks',
      );
      final body = jsonDecode(click.body) as Map<String, dynamic>;
      expect(body['link_params'], {'adto_campaign': 'chat'});
      expect(body['utm_source'], 'mail');
      expect(click.body, isNot(contains('email')));
      expect(click.body, isNot(contains('example.com')));
      expect(click.body, isNot(contains('original_url')));
    },
  );

  test(
    'a link on the custom domain is the account\'s, named by the server settings',
    () async {
      h.responses['/api/v1/sdk-config'] =
          File('test/fixtures/wire/sdk-config.json').readAsStringSync();
      h.initialLink = 'https://go.acme.app/spring';
      await FlutterAdto().initialize(
        const AdtoConfig(
          apiKey: 'adto_0123456789abcdef0123456789abcdef',
          baseUrl: 'https://api.adto.app',
          linkRootDomain: 'adto.app',
          linkDomains: ['go.acme.app'],
        ),
      );
      await h.settle();
      expect(h.paths, contains('POST /api/v1/clicks'));
      expect(h.paths, contains('POST /api/v1/app-opens'));
      expect(h.paths, contains('GET /api/v1/resolve/acme/spring'));
    },
  );

  test(
    'before the server names the account, a custom-domain link still counts',
    () async {
      // No sdk-config answer: the account stays unknown.
      h.initialLink = 'https://go.acme.app/spring';
      await FlutterAdto().initialize(
        const AdtoConfig(
          apiKey: 'adto_0123456789abcdef0123456789abcdef',
          baseUrl: 'https://api.adto.app',
          linkRootDomain: 'adto.app',
          linkDomains: ['go.acme.app'],
        ),
      );
      await h.settle();
      expect(h.paths, contains('POST /api/v1/clicks'));
      expect(h.paths, contains('POST /api/v1/app-opens'));
      expect(h.paths.where((p) => p.contains('/resolve/')), isEmpty);
    },
  );

  test(
    'handleUrl routes an in-app link once, as an open and not a click',
    () async {
      await FlutterAdto().initialize(config);
      await h.settle();
      final emitted = <AdtoLinkClick>[];
      final sub = FlutterAdto().onLinkClick.listen(emitted.add);
      final click = await FlutterAdto().handleUrl(
        'https://demo.adto.app/spring?utm_source=chat',
      );
      final again = await FlutterAdto().handleUrl(
        'https://demo.adto.app/spring?utm_source=chat',
      );
      await h.settle();
      await sub.cancel();
      expect(click?.slug, 'spring');
      expect(click?.inApp, isTrue);
      expect(again?.slug, 'spring');
      expect(emitted, hasLength(1));
      expect(h.paths, contains('POST /api/v1/app-opens'));
      expect(h.paths, isNot(contains('POST /api/v1/clicks')));

      // Not an AdTo link, or a sign-in callback: the app opens it itself.
      expect(
        await FlutterAdto().handleUrl('https://example.com/article'),
        isNull,
      );
      expect(await FlutterAdto().handleUrl('not a url'), isNull);
    },
  );

  test(
    'setEnabled(false) persisted: no request at all, then enabling registers the install',
    () async {
      // A previous launch turned collection off.
      await SdkStateStore().setEnabled(false);
      h.initialLink = 'https://demo.adto.app/spring';

      await FlutterAdto().initialize(config);
      await FlutterAdto().trackEvent('opened_cart');
      await FlutterAdto().identify(customerId: 'cust-1', email: 'a@b.c');
      await h.settle();

      expect(h.paths, isEmpty, reason: 'collection off: no request');
      expect(await FlutterAdto().isEnabled(), isFalse);

      await FlutterAdto().setEnabled(true);
      await h.settle();
      expect(h.paths, contains('POST /api/v1/app-installs'));
      expect(await FlutterAdto().isEnabled(), isTrue);
    },
  );

  group('consent mode', () {
    const waiting = AdtoConfig(
      apiKey: 'adto_0123456789abcdef0123456789abcdef',
      baseUrl: 'https://api.adto.app',
      linkRootDomain: 'adto.app',
      enabled: false,
    );

    test(
      'enabled: false sends nothing: launch link, events, identify, attribution pull, in-app link',
      () async {
        h.initialLink = 'https://demo.adto.app/spring?adto_screen=sale';
        final emitted = <AdtoLinkClick>[];
        final sub = FlutterAdto().onLinkClick.listen(emitted.add);
        await FlutterAdto().initialize(waiting);
        await FlutterAdto().trackEvent('opened_cart');
        await FlutterAdto().identify(customerId: 'cust-1');
        expect(await FlutterAdto().getAttributionData(), isNull);
        final inApp = await FlutterAdto().handleUrl(
          'https://demo.adto.app/summer',
        );
        await FlutterAdto().flush();
        await h.settle();
        await sub.cancel();

        expect(h.paths, isEmpty);
        expect(await FlutterAdto().isEnabled(), isFalse);
        // The app still routes: the links arrive as parsed, without the server's details.
        expect(emitted.map((c) => c.slug), contains('spring'));
        expect(
          emitted.firstWhere((c) => c.slug == 'spring').linkResolution,
          isNull,
        );
        expect(inApp?.slug, 'summer');
        expect(EventQueueService().pendingCount, greaterThanOrEqualTo(2));
      },
    );

    test(
      'consent given: the install registers, the held events go, the launch link is reported',
      () async {
        h.initialLink = 'https://demo.adto.app/spring';
        await FlutterAdto().initialize(waiting);
        await FlutterAdto().trackEvent('opened_cart');
        await h.settle();
        expect(h.paths, isEmpty);

        await FlutterAdto().setEnabled(true);
        await h.settle();
        expect(h.paths, contains('POST /api/v1/app-installs'));
        expect(h.paths, contains('POST /api/v1/clicks'));
        expect(h.paths, contains('POST /api/v1/app-opens'));
        final events = h.requests.where((r) => r.url.path == '/api/v1/events');
        expect(events, isNotEmpty);
        final names = [
          for (final r in events)
            for (final e in (jsonDecode(r.body)['events'] as List))
              (e as Map)['event_name'],
        ];
        expect(names, contains('opened_cart'));
        final click = h.requests.firstWhere(
          (r) => r.url.path == '/api/v1/clicks',
        );
        expect(jsonDecode(click.body)['slug'], 'spring');
      },
    );

    test(
      'denial clears pending and in-flight activity on disk and survives restart',
      () async {
        final sdk = FlutterAdto();
        await sdk.initialize(waiting);
        await sdk.identify(customerId: 'before');
        await sdk.trackEvent('before_revoke');
        final identifying = sdk.identify(customerId: 'in-flight');
        final screen = sdk.trackScreenView('private');
        await sdk.setEnabled(false);
        await Future.wait([identifying, screen]);
        await sdk.identify(customerId: 'denied', email: 'denied@example.org');
        await sdk.trackConversion(revenue: 2);
        await sdk.trackScreenView('denied');
        await sdk.trackEvent('denied');
        expect(EventQueueService().pendingCount, 0);
        expect(
          await File('${h.dir.path}/.adto_event_queue.jsonl').readAsString(),
          isEmpty,
        );
        expect(SdkStateStore().customerId, isNull);
        await h.relaunch();
        await FlutterAdto().initialize(config);
        expect(await FlutterAdto().isEnabled(), isFalse);
        await FlutterAdto().identify(customerId: 'still-denied');
        await FlutterAdto().trackEvent('still-denied');
        await FlutterAdto().setEnabled(true);
        await h.settle();
        expect(h.paths, isNot(contains('POST /api/v1/events')));
        expect(SdkStateStore().customerId, isNull);
      },
    );

    test(
      'an upgrade clears the queue left by an older opted-out SDK',
      () async {
        await File('${h.dir.path}/.adto_sdk_state.json').writeAsString(
          jsonEncode({
            'enabled': false,
            'customer_id': 'legacy',
            'last_identify': 'old-key',
          }),
        );
        await EventQueueService().enqueue({
          'type': 'custom',
          'event_name': 'legacy',
        });
        await h.relaunch();
        await FlutterAdto().initialize(config);
        await FlutterAdto().setEnabled(true);
        await h.settle();
        expect(h.paths, isNot(contains('POST /api/v1/events')));
        expect(SdkStateStore().customerId, isNull);
        expect(SdkStateStore().lastIdentify, isNull);
      },
    );

    test(
      'revocation forgets the customer, screen and open before fresh events',
      () async {
        h.initialLink = 'https://demo.adto.app/spring';
        final sdk = FlutterAdto();
        await sdk.initialize(config);
        await sdk.identify(customerId: 'old');
        await sdk.trackScreenView('old');
        await sdk.setEnabled(false);
        await sdk.trackScreenView('hidden');
        await sdk.setEnabled(true);
        await sdk.trackScreenView('new');
        await sdk.flush();
        final events = [
          for (final r in h.requests.where(
            (r) => r.url.path == '/api/v1/events',
          ))
            ...(jsonDecode(r.body)['events'] as List).cast<Map>(),
        ];
        expect(events.single['event_name'], 'new');
        expect(events.single['customer_id'], isNull);
        expect(events.single['metadata'], isNull);
        expect(events.single['open_slug'], isNull);
      },
    );

    test(
      'a pending install read cannot send stale data after consent changes',
      () async {
        final started = Completer<void>();
        final release = Completer<void>();
        final init = FlutterAdto().initialize(
          AdtoConfig(
            apiKey: config.apiKey,
            advertisingIdProvider: () async {
              if (started.isCompleted) {
                return const AdtoAdvertisingId(id: 'fresh');
              }
              started.complete();
              await release.future;
              return const AdtoAdvertisingId(id: 'old');
            },
          ),
        );
        await started.future;
        await FlutterAdto().setEnabled(false);
        await FlutterAdto().setEnabled(true);
        release.complete();
        await init;
        final install = h.requests.singleWhere(
          (r) => r.url.path == '/api/v1/app-installs',
        );
        expect(jsonDecode(install.body)['ad_id'], 'fresh');
      },
    );

    test('opting out during install backoff cancels the next POST', () async {
      final started = Completer<void>();
      h.answer = (r) async {
        if (r.url.path != '/api/v1/app-installs' || started.isCompleted) {
          return null;
        }
        started.complete();
        return http.Response('busy', 503, headers: {'retry-after': '1'});
      };
      final init = FlutterAdto().initialize(config);
      await started.future;
      await pumpEventQueue();
      await FlutterAdto().setEnabled(false);
      await init;
      expect(
        h.requests.where((r) => r.url.path == '/api/v1/app-installs'),
        hasLength(1),
      );
    });

    test('denial during replay cannot restore a parked report', () async {
      h.initialLink = 'https://go.acme.app/spring';
      await FlutterAdto().initialize(
        AdtoConfig(
          apiKey: config.apiKey,
          enabled: false,
          linkDomains: const ['go.acme.app'],
        ),
      );
      final started = Completer<void>();
      final release = Completer<void>();
      h.answer = (r) async {
        if (r.url.path != '/api/v1/sdk-config') return null;
        if (!started.isCompleted) started.complete();
        await release.future;
        return http.Response('{"username":"acme"}', 200);
      };
      await FlutterAdto().setEnabled(true);
      await started.future;
      await FlutterAdto().setEnabled(false);
      release.complete();
      await h.settle();
      await FlutterAdto().setEnabled(true);
      await h.settle();
      expect(h.paths, isNot(contains('POST /api/v1/clicks')));
      expect(h.paths, isNot(contains('POST /api/v1/app-opens')));
    });

    test('the stored choice wins over the config on later launches', () async {
      await SdkStateStore().setEnabled(true);
      await FlutterAdto().initialize(waiting);
      await h.settle();
      expect(await FlutterAdto().isEnabled(), isTrue);
      expect(h.paths, contains('POST /api/v1/app-installs'));
    });
  });

  test(
    'a refund rides as a conversion with its transaction, top level',
    () async {
      await FlutterAdto().initialize(config);
      await FlutterAdto().trackConversion(
        revenue: 4.99,
        currency: 'EUR',
        productId: 'pro_monthly',
        transactionId: '2000000123',
        originalTransactionId: '2000000100',
        store: AdtoStore.appStore,
        purchaseType: AdtoPurchaseType.subscription,
        transactionType: AdtoTransactionType.refund,
      );
      await FlutterAdto().flush();
      await h.settle();
      final batch = h.requests.lastWhere((r) => r.url.path == '/api/v1/events');
      final event =
          ((jsonDecode(batch.body) as Map)['events'] as List).single as Map;
      expect(event, {
        'type': 'conversion',
        'event_name': 'refund',
        'revenue': 4.99,
        'currency': 'EUR',
        'product_id': 'pro_monthly',
        'transaction_id': '2000000123',
        'original_transaction_id': '2000000100',
        'store': 'app_store',
        'purchase_type': 'subscription',
        'transaction_type': 'refund',
        'client_timestamp': isA<String>(),
        'client_event_id': isA<String>(),
        'session_id': isA<String>(),
      });
    },
  );

  test('screen views ride the event queue with the previous screen', () async {
    await FlutterAdto().initialize(config);
    await FlutterAdto().trackScreenView('home');
    await FlutterAdto().trackScreenView('  ');
    await FlutterAdto().trackScreenView(
      'product',
      params: {
        'id': 42,
        'promo': true,
        'label': 'x' * 300,
        'nested': {'a': 1},
        'missing': null,
        'ratio': double.nan,
      },
    );
    await FlutterAdto().flush();
    await h.settle();
    final events = [
      for (final r in h.requests.where((r) => r.url.path == '/api/v1/events'))
        ...((jsonDecode(r.body) as Map)['events'] as List).cast<Map>(),
    ];
    expect(events, hasLength(2));
    expect(events[0]['type'], 'screen_view');
    expect(events[0]['event_name'], 'home');
    expect(events[0].containsKey('metadata'), isFalse);
    expect(events[1]['event_name'], 'product');
    expect(events[1]['metadata'], {
      'previous_screen': 'home',
      'params': {'id': 42, 'promo': true, 'label': 'x' * 256},
    });
  });

  group('identify', () {
    /// The identify events the server received, in order.
    List<Map> identifyEvents() => [
      for (final r in h.requests.where((r) => r.url.path == '/api/v1/events'))
        for (final e in (jsonDecode(r.body)['events'] as List).cast<Map>())
          if (e['type'] == 'identify') e,
    ];

    test(
      'the event carries the gender as f or m, and none without one',
      () async {
        await FlutterAdto().initialize(config);
        await FlutterAdto().identify(
          customerId: 'cust-1',
          gender: AdtoGender.female,
        );
        await FlutterAdto().identify(
          customerId: 'cust-2',
          gender: AdtoGender.male,
        );
        await FlutterAdto().identify(customerId: 'cust-3');
        await FlutterAdto().flush();
        await h.settle();
        final events = identifyEvents();
        expect(events.map((e) => e['customer_id']), [
          'cust-1',
          'cust-2',
          'cust-3',
        ]);
        expect(events[0]['gender'], 'f');
        expect(events[1]['gender'], 'm');
        expect(events[2].containsKey('gender'), isFalse);
      },
    );

    test(
      'a repeat identify with the same gender is skipped; a changed one is sent',
      () async {
        await FlutterAdto().initialize(config);
        await FlutterAdto().identify(
          customerId: 'cust-1',
          gender: AdtoGender.female,
        );
        await FlutterAdto().identify(
          customerId: 'cust-1',
          gender: AdtoGender.female,
        );
        await FlutterAdto().identify(
          customerId: 'cust-1',
          gender: AdtoGender.male,
        );
        await FlutterAdto().identify(customerId: 'cust-1');
        await FlutterAdto().identify(customerId: 'cust-1');
        await FlutterAdto().flush();
        await h.settle();
        final events = identifyEvents();
        expect(events, hasLength(3));
        expect(events[0]['gender'], 'f');
        expect(events[1]['gender'], 'm');
        expect(events[2].containsKey('gender'), isFalse);
      },
    );

    test(
      'the last identify keeps its gender over a relaunch; logout forgets it',
      () async {
        await FlutterAdto().initialize(config);
        await FlutterAdto().identify(
          customerId: 'cust-1',
          gender: AdtoGender.female,
        );
        await FlutterAdto().flush();
        await h.settle();
        expect(identifyEvents(), hasLength(1));

        await h.relaunch();
        await FlutterAdto().initialize(config);
        await h.settle();
        // The same customer and fields as before the restart: skipped.
        await FlutterAdto().identify(
          customerId: 'cust-1',
          gender: AdtoGender.female,
        );
        await FlutterAdto().flush();
        await h.settle();
        expect(identifyEvents(), isEmpty);

        // Logout forgets the last identify, so the same call goes again.
        await FlutterAdto().logout();
        await FlutterAdto().identify(
          customerId: 'cust-1',
          gender: AdtoGender.female,
        );
        await FlutterAdto().flush();
        await h.settle();
        expect(identifyEvents().single['gender'], 'f');
      },
    );

    test(
      'while collection is off, a repeat identify with the same gender waits once',
      () async {
        const waiting = AdtoConfig(
          apiKey: 'adto_0123456789abcdef0123456789abcdef',
          baseUrl: 'https://api.adto.app',
          linkRootDomain: 'adto.app',
          enabled: false,
        );
        await FlutterAdto().initialize(waiting);
        await FlutterAdto().identify(
          customerId: 'cust-1',
          gender: AdtoGender.female,
        );
        await FlutterAdto().identify(
          customerId: 'cust-1',
          gender: AdtoGender.female,
        );
        await FlutterAdto().identify(
          customerId: 'cust-1',
          gender: AdtoGender.male,
        );
        expect(EventQueueService().pendingCount, 2);
        await FlutterAdto().setEnabled(true);
        await h.settle();
        expect(identifyEvents().map((e) => e['gender']), ['f', 'm']);
      },
    );

    test(
      'an identify an earlier version stored is still the last one',
      () async {
        // What the state file holds after identify(cust-1, name: 'Ada') on a
        // version without the gender: its key is the same four fields.
        File('${h.dir.path}/.adto_sdk_state.json').writeAsStringSync(
          jsonEncode({
            'customer_id': 'cust-1',
            'last_identify': jsonEncode(['cust-1', 'Ada', null, null]),
          }),
        );
        await SdkStateStore().resetForTest(
          directoryProvider: () async => h.dir,
          simulateRestart: true,
        );
        await FlutterAdto().initialize(config);
        await FlutterAdto().identify(customerId: 'cust-1', name: 'Ada');
        await FlutterAdto().flush();
        await h.settle();
        expect(identifyEvents(), isEmpty);
      },
    );

    const waitingConfig = AdtoConfig(
      apiKey: 'adto_0123456789abcdef0123456789abcdef',
      baseUrl: 'https://api.adto.app',
      linkRootDomain: 'adto.app',
      enabled: false,
    );

    String? storedLastIdentify() =>
        (jsonDecode(
              File('${h.dir.path}/.adto_sdk_state.json').readAsStringSync(),
            )
            as Map)['last_identify'];

    test('the event carries every sign-in method by its wire value', () async {
      const wire = {
        AdtoSignInMethod.email: 'email',
        AdtoSignInMethod.google: 'google',
        AdtoSignInMethod.apple: 'apple',
        AdtoSignInMethod.facebook: 'facebook',
        AdtoSignInMethod.github: 'github',
        AdtoSignInMethod.phone: 'phone',
        AdtoSignInMethod.guest: 'guest',
        AdtoSignInMethod.other: 'other',
      };
      expect({
        ...wire.keys,
        AdtoSignInMethod.unknown,
      }, AdtoSignInMethod.values.toSet());
      await FlutterAdto().initialize(config);
      for (final method in wire.keys) {
        await FlutterAdto().identify(
          customerId: 'cust-1',
          signInMethod: method,
        );
      }
      await FlutterAdto().flush();
      await h.settle();
      expect(identifyEvents().map((e) => e['sign_in_method']), wire.values);
    });

    test(
      'an unknown sign-in method leaves the event and the stored key as they were',
      () async {
        await FlutterAdto().initialize(config);
        await FlutterAdto().identify(customerId: 'cust-1', name: 'Ada');
        expect(storedLastIdentify(), '["cust-1","Ada",null,null]');
        // Naming the default is the same call: skipped.
        await FlutterAdto().identify(
          customerId: 'cust-1',
          name: 'Ada',
          signInMethod: AdtoSignInMethod.unknown,
        );
        await FlutterAdto().identify(
          customerId: 'cust-1',
          name: 'Ada',
          gender: AdtoGender.female,
        );
        expect(storedLastIdentify(), '["cust-1","Ada",null,null,"f"]');
        await FlutterAdto().flush();
        await h.settle();
        final events = identifyEvents();
        expect(events, hasLength(2));
        for (final e in events) {
          expect(e.containsKey('sign_in_method'), isFalse);
        }
      },
    );

    test(
      'a changed sign-in method is sent, a repeated one is skipped',
      () async {
        await FlutterAdto().initialize(config);
        Future<void> signIn(AdtoSignInMethod method, {AdtoGender? gender}) =>
            FlutterAdto().identify(
              customerId: 'cust-1',
              gender: gender,
              signInMethod: method,
            );
        await signIn(AdtoSignInMethod.google);
        await signIn(AdtoSignInMethod.google);
        await signIn(AdtoSignInMethod.apple);
        await signIn(AdtoSignInMethod.google);
        await signIn(AdtoSignInMethod.google, gender: AdtoGender.male);
        await signIn(AdtoSignInMethod.google, gender: AdtoGender.male);
        await FlutterAdto().flush();
        await h.settle();
        expect(
          identifyEvents().map((e) => [e['sign_in_method'], e['gender']]),
          [
            ['google', null],
            ['apple', null],
            ['google', null],
            ['google', 'm'],
          ],
        );
      },
    );

    test(
      'an identify stored before sign-in methods is not sent again, one with a method is',
      () async {
        File('${h.dir.path}/.adto_sdk_state.json').writeAsStringSync(
          jsonEncode({
            'customer_id': 'cust-1',
            'last_identify': '["cust-1","Ada",null,null,"f"]',
          }),
        );
        await h.relaunch();
        await FlutterAdto().initialize(config);
        Future<void> identify([
          AdtoSignInMethod method = AdtoSignInMethod.unknown,
        ]) => FlutterAdto().identify(
          customerId: 'cust-1',
          name: 'Ada',
          gender: AdtoGender.female,
          signInMethod: method,
        );
        await identify();
        await FlutterAdto().flush();
        await h.settle();
        expect(identifyEvents(), isEmpty);
        await identify(AdtoSignInMethod.apple);
        await FlutterAdto().flush();
        await h.settle();
        expect(identifyEvents().single['sign_in_method'], 'apple');
      },
    );

    test(
      'an identify that failed to send keeps its sign-in method over a restart',
      () async {
        await FlutterAdto().initialize(config);
        await h.settle();
        h.answer =
            (request) async =>
                request.url.path == '/api/v1/events'
                    ? http.Response('{}', 503)
                    : null;
        await FlutterAdto().identify(
          customerId: 'cust-1',
          signInMethod: AdtoSignInMethod.phone,
        );
        await FlutterAdto().flush();
        await h.settle();
        final refused = identifyEvents().single;
        expect(EventQueueService().pendingCount, 1);

        await h.relaunch();
        h.answer = null;
        await FlutterAdto().initialize(config);
        // The same sign-in as before the restart: skipped.
        await FlutterAdto().identify(
          customerId: 'cust-1',
          signInMethod: AdtoSignInMethod.phone,
        );
        await FlutterAdto().flush();
        await h.settle();
        final sent = identifyEvents().single;
        expect(sent['sign_in_method'], 'phone');
        expect(sent['client_event_id'], refused['client_event_id']);
      },
    );

    test('logout sends the sign-in method and then forgets it', () async {
      await FlutterAdto().initialize(config);
      await h.settle();
      Future<void> signIn() => FlutterAdto().identify(
        customerId: 'cust-1',
        signInMethod: AdtoSignInMethod.email,
      );
      await signIn();
      await FlutterAdto().logout();
      await h.settle();
      expect(identifyEvents().single['sign_in_method'], 'email');
      await signIn();
      await FlutterAdto().flush();
      await h.settle();
      expect(identifyEvents().map((e) => e['sign_in_method']), [
        'email',
        'email',
      ]);
    });

    test(
      'while collection is off, sign-in methods wait in order over a restart',
      () async {
        await FlutterAdto().initialize(waitingConfig);
        for (final method in [
          AdtoSignInMethod.google,
          AdtoSignInMethod.google,
          AdtoSignInMethod.apple,
          AdtoSignInMethod.google,
        ]) {
          await FlutterAdto().identify(
            customerId: 'cust-1',
            signInMethod: method,
          );
        }
        await h.settle();
        expect(identifyEvents(), isEmpty);

        await h.relaunch();
        await FlutterAdto().initialize(waitingConfig);
        await FlutterAdto().setEnabled(true);
        await h.settle();
        expect(identifyEvents().map((e) => e['sign_in_method']), [
          'google',
          'apple',
          'google',
        ]);
      },
    );
  });

  test('a batch taken as an opt-out begins is not sent after a yes given while '
      'the install is under way', () async {
    final install = Completer<void>();
    h.answer = (request) async {
      if (request.url.path == '/api/v1/app-installs') await install.future;
      return null;
    };
    final init = FlutterAdto().initialize(config);
    await h.settle();
    await FlutterAdto().identify(customerId: 'old', email: 'old@example.com');
    await FlutterAdto().trackEvent('before');
    // Nothing is awaited: the no begins while the flush is under way.
    final flush = FlutterAdto().flush();
    final no = FlutterAdto().setEnabled(false);
    final yes = FlutterAdto().setEnabled(true);
    await Future.wait([no, yes]);
    install.complete();
    await h.settle();
    await FlutterAdto().trackEvent('fresh');
    await FlutterAdto().flush();
    await h.settle();
    await Future.wait([init, flush]);
    expect(
      [
        for (final r in h.requests)
          if (r.url.path == '/api/v1/events')
            for (final e in (jsonDecode(r.body) as Map)['events'] as List)
              ((e as Map)['event_name'] ?? e['type'], e['customer_id']),
      ],
      [('fresh', null)],
    );
  });

  test(
    'a batch waiting for the install is not sent once collection is turned off',
    () async {
      final install = Completer<void>();
      h.answer = (request) async {
        if (request.url.path == '/api/v1/app-installs') await install.future;
        return null;
      };
      final init = FlutterAdto().initialize(config);
      await h.until(() => h.paths.contains('POST /api/v1/app-installs'));
      expect(h.paths, contains('POST /api/v1/app-installs'));
      await FlutterAdto().trackEvent('before_opt_out');
      final flushing = FlutterAdto().flush();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await FlutterAdto().setEnabled(false);
      install.complete();
      await init;
      await flushing;
      await h.settle();
      expect(h.paths, isNot(contains('POST /api/v1/events')));
    },
  );

  test(
    'overlapping consent changes leave the queue in the last requested state',
    () async {
      await FlutterAdto().initialize(config);
      await Future.wait([
        FlutterAdto().setEnabled(false),
        FlutterAdto().setEnabled(true),
      ]);
      await FlutterAdto().trackEvent('after_consent');
      await FlutterAdto().flush();
      expect(await FlutterAdto().isEnabled(), isTrue);
      expect(h.paths, contains('POST /api/v1/events'));
    },
  );

  test(
    'renewed consent flushes events even while an old batch waits for install',
    () async {
      final install = Completer<void>();
      final started = Completer<void>();
      h.answer = (request) async {
        if (request.url.path == '/api/v1/app-installs') {
          started.complete();
          await install.future;
        }
        return null;
      };
      final init = FlutterAdto().initialize(config);
      await started.future;
      await FlutterAdto().trackEvent('before');
      final flushing = FlutterAdto().flush();
      await pumpEventQueue();
      await FlutterAdto().setEnabled(false);
      await FlutterAdto().trackEvent('held');
      await FlutterAdto().setEnabled(true);
      await FlutterAdto().trackEvent('fresh');
      install.complete();
      await init;
      await flushing;
      await h.settle();
      final batch = h.requests.singleWhere(
        (r) => r.url.path == '/api/v1/events',
      );
      expect(
        (jsonDecode(batch.body)['events'] as List).map((e) => e['event_name']),
        ['fresh'],
      );
    },
  );

  test('a stuck device id read cannot block event delivery', () async {
    await FlutterAdto().initialize(config);
    await FlutterAdto().trackEvent('waiting');
    h.deviceIdHold = Completer<String?>();
    try {
      await FlutterAdto().flush().timeout(const Duration(seconds: 3));
      expect(h.paths, contains('POST /api/v1/events'));
    } finally {
      h.deviceIdHold!.complete(null);
    }
  });

  group('values JSON cannot carry', () {
    test(
      'a revenue that is NaN or infinite tracks nothing and throws nothing',
      () async {
        await FlutterAdto().initialize(config);
        await FlutterAdto().trackConversion(revenue: double.nan);
        await FlutterAdto().trackConversion(revenue: double.infinity);
        expect(EventQueueService().pendingCount, 0);
      },
    );

    test('a DateTime in the data is sent as its UTC time', () async {
      await FlutterAdto().initialize(config);
      await FlutterAdto().trackEvent(
        'booked',
        data: {'at': DateTime.utc(2026, 12, 15, 9), 'bad': double.nan},
      );
      await FlutterAdto().trackConversion(
        revenue: 9.99,
        metadata: {'at': DateTime.utc(2026, 12, 15, 9)},
      );
      await FlutterAdto().flush();
      final sent = [
        for (final r in h.requests.where((r) => r.url.path == '/api/v1/events'))
          for (final e in (jsonDecode(r.body)['events'] as List)) e as Map,
      ];
      expect(sent.map((e) => e['metadata']), [
        {'at': '2026-12-15T09:00:00.000Z'},
        {'at': '2026-12-15T09:00:00.000Z'},
      ]);
    });
  });

  test('a StoreKit 2 transaction rides as app_store_jws', () async {
    await FlutterAdto().initialize(config);
    await FlutterAdto().trackConversion(
      revenue: 9.99,
      store: AdtoStore.appStore,
      appStoreJws: 'header.payload.signature',
    );
    await FlutterAdto().flush();
    await h.settle();
    final batch = h.requests.lastWhere((r) => r.url.path == '/api/v1/events');
    final event =
        ((jsonDecode(batch.body) as Map)['events'] as List).single as Map;
    expect(event['app_store_jws'], 'header.payload.signature');
    expect(event['store'], 'app_store');
  });

  test(
    'an install the server lost is registered again with recovered_from',
    () async {
      await FlutterAdto().initialize(config);
      await h.settle();
      final first = h.requests.firstWhere(
        (r) => r.url.path == '/api/v1/app-installs',
      );
      final lostId = FlutterAdto().currentAppInstall!.installId;

      h.responses['/api/v1/events'] = jsonEncode({
        'accepted': 1,
        'duplicates': 0,
        'rejected': [],
        'code': 'install_not_found',
        'action': 'reregister',
      });
      await FlutterAdto().trackEvent('after_restore');
      await FlutterAdto().flush();
      await h.settle();

      final installs =
          h.requests
              .where((r) => r.url.path == '/api/v1/app-installs')
              .toList();
      expect(installs, hasLength(2));
      final again = jsonDecode(installs.last.body) as Map;
      expect(again['recovered_from'], lostId);
      expect(again['install_state'], 'reinstall');
      expect(
        again['install_attempt_id'],
        isNot((jsonDecode(first.body) as Map)['install_attempt_id']),
      );
    },
  );

  test(
    'a recovery registration never reads the pasteboard; the first launch does',
    () async {
      FlutterAdtoImpl.debugIsIOS = true;
      addTearDown(() => FlutterAdtoImpl.debugIsIOS = null);
      h.pasteboardUrl = 'https://demo.adto.app/spring?adto_click=abcdefgh1234';
      await FlutterAdto().initialize(config);
      await h.settle();
      expect(h.pasteboardReads, 1);
      final first = h.requests.firstWhere(
        (r) => r.url.path == '/api/v1/app-installs',
      );
      expect((jsonDecode(first.body) as Map)['clipboard_url'], h.pasteboardUrl);

      h.responses['/api/v1/events'] = jsonEncode({
        'accepted': 1,
        'duplicates': 0,
        'rejected': [],
        'code': 'install_not_found',
        'action': 'reregister',
      });
      await FlutterAdto().trackEvent('after_restore');
      await FlutterAdto().flush();
      await h.settle();
      final installs =
          h.requests
              .where((r) => r.url.path == '/api/v1/app-installs')
              .toList();
      expect(installs, hasLength(2));
      final again = jsonDecode(installs.last.body) as Map;
      expect(again['recovered_from'], isNotNull);
      expect(again.containsKey('clipboard_url'), isFalse);
      expect(h.pasteboardReads, 1);
    },
  );

  test(
    'events after a link opened the app name that link and the session',
    () async {
      h.initialLink = 'https://demo.adto.app/spring';
      await FlutterAdto().initialize(config);
      await h.settle();
      await FlutterAdto().trackEvent('cart_viewed');
      await FlutterAdto().trackEvent('checkout');
      await FlutterAdto().flush();
      await h.settle();
      final events =
          (jsonDecode(
                    h.requests
                        .lastWhere((r) => r.url.path == '/api/v1/events')
                        .body,
                  )
                  as Map)['events']
              as List;
      expect(events, hasLength(2));
      for (final e in events.cast<Map>()) {
        expect(e['open_slug'], 'spring');
        expect(DateTime.parse(e['open_at'] as String).isUtc, isTrue);
      }
      expect(events[0]['session_id'], events[1]['session_id']);
      expect(SdkStateStore().lastOpen?.slug, 'spring');
    },
  );

  test(
    'a link with a malformed adto_click opens the app without it, and later events still go',
    () async {
      h.initialLink = 'https://demo.adto.app/spring?adto_click=bad';
      await FlutterAdto().initialize(config);
      await h.settle();
      await FlutterAdto().trackEvent('checkout');
      await FlutterAdto().flush();
      await h.settle();
      final open = h.requests.lastWhere(
        (r) => r.url.path == '/api/v1/app-opens',
      );
      expect((jsonDecode(open.body) as Map).containsKey('click_id'), isFalse);
      final events =
          (jsonDecode(
                    h.requests
                        .lastWhere((r) => r.url.path == '/api/v1/events')
                        .body,
                  )
                  as Map)['events']
              as List;
      expect(events.single['open_slug'], 'spring');
      expect((events.single as Map).containsKey('open_click_id'), isFalse);
      expect(SdkStateStore().lastOpen?.clickId, isNull);
      // A state file written before this check drops the bad id when read.
      expect(
        LastOpen.fromJson({
          'slug': 'spring',
          'click_id': 'bad',
          'opened_at': '2026-10-16T10:00:00.000Z',
        })?.clickId,
        isNull,
      );
    },
  );

  test(
    'an open the server refused leaves the earlier open on later events',
    () async {
      h.initialLink = 'https://demo.adto.app/spring';
      h.answer = (r) async {
        if (r.url.path != '/api/v1/app-opens') return null;
        if ((jsonDecode(r.body) as Map)['slug'] != 'paused') return null;
        return http.Response(
          jsonEncode({
            'error': {
              'code': 'link_paused',
              'message': 'This link is paused',
              'request_id': 'req-f2',
            },
          }),
          410,
          headers: {'content-type': 'application/json'},
        );
      };
      await FlutterAdto().initialize(config);
      await h.settle();
      await FlutterAdto().handleUrl('https://demo.adto.app/paused');
      await h.settle();
      expect(SdkStateStore().lastOpen?.slug, 'spring');
      await FlutterAdto().trackEvent('checkout');
      await FlutterAdto().flush();
      await h.settle();
      final events =
          (jsonDecode(
                    h.requests
                        .lastWhere((r) => r.url.path == '/api/v1/events')
                        .body,
                  )
                  as Map)['events']
              as List;
      expect(events.single['open_slug'], 'spring');
    },
  );

  group('the URL without the app per platform', () {
    Future<Map<String, dynamic>> sent(String method) async {
      await h.settle();
      final r = h.requests.lastWhere(
        (r) => r.method == method && r.url.path.startsWith('/api/v1/links'),
      );
      return jsonDecode(r.body) as Map<String, dynamic>;
    }

    setUp(() {
      // The server's answer, with a URL set on each platform.
      final link =
          jsonDecode(File('test/fixtures/wire/link.json').readAsStringSync())
              as Map<String, dynamic>;
      link['ios_redirect_url'] = 'https://example.com/ios';
      link['android_redirect_url'] = 'https://example.com/android';
      h.answer = (r) async {
        if (!r.url.path.startsWith('/api/v1/links')) return null;
        return http.Response(
          jsonEncode(link),
          r.method == 'POST' ? 201 : 200,
          headers: {'content-type': 'application/json'},
        );
      };
    });

    test('createLink and updateLink send each one the app sets', () async {
      await FlutterAdto().initialize(config);
      final created = await FlutterAdto().createLink(
        slug: 'spring',
        iosRedirectUrl: 'https://example.com/ios',
        androidRedirectUrl: 'https://example.com/android',
      );
      expect(created.iosRedirectUrl, 'https://example.com/ios');
      expect(created.androidRedirectUrl, 'https://example.com/android');
      expect(await sent('POST'), {
        'slug': 'spring',
        'ios_redirect_url': 'https://example.com/ios',
        'android_redirect_url': 'https://example.com/android',
      });
      await FlutterAdto().updateLink('spring', androidRedirectUrl: '');
      expect(await sent('PUT'), {'android_redirect_url': ''});
    });

    test('neither is sent when the app sets none', () async {
      await FlutterAdto().initialize(config);
      await FlutterAdto().createLink(slug: 'spring', target: 'https://x.io');
      final create = await sent('POST');
      await FlutterAdto().updateLink('spring', campaign: 'c2');
      final update = await sent('PUT');
      for (final body in [create, update]) {
        expect(body.containsKey('ios_redirect_url'), isFalse);
        expect(body.containsKey('android_redirect_url'), isFalse);
        expect(body.containsKey('redirect_url'), isFalse);
      }
    });

    test('the deprecated redirectUrl still sends redirect_url', () async {
      await FlutterAdto().initialize(config);
      await FlutterAdto().createLink(
        slug: 'spring',
        redirectUrl: 'https://example.com/m',
      );
      expect(await sent('POST'), {
        'slug': 'spring',
        'redirect_url': 'https://example.com/m',
      });
      await FlutterAdto().updateLink(
        'spring',
        redirectUrl: 'https://example.com/m',
        iosRedirectUrl: 'https://example.com/ios',
      );
      expect(await sent('PUT'), {
        'ios_redirect_url': 'https://example.com/ios',
        'redirect_url': 'https://example.com/m',
      });
    });

    test(
      'redirectUrl beside a platform URL, or empty, goes out as sent',
      () async {
        await FlutterAdto().initialize(config);
        await FlutterAdto().createLink(
          slug: 'spring',
          redirectUrl: 'https://example.com/m',
          androidRedirectUrl: 'https://example.com/android',
        );
        expect(await sent('POST'), {
          'slug': 'spring',
          'android_redirect_url': 'https://example.com/android',
          'redirect_url': 'https://example.com/m',
        });
        // The server clears each platform the call leaves out.
        await FlutterAdto().updateLink('spring', redirectUrl: '');
        expect(await sent('PUT'), {'redirect_url': ''});
      },
    );
  });

  group('a link made in the app belongs to that app', () {
    setUp(() {
      final link = File('test/fixtures/wire/link.json').readAsStringSync();
      h.answer = (r) async {
        final path = r.url.path;
        if (path != '/api/v1/links' && path != '/api/v1/referral-links') {
          return null;
        }
        return http.Response(
          link,
          201,
          headers: {'content-type': 'application/json'},
        );
      };
      addTearDown(() {
        FlutterAdtoImpl.debugIsAndroid = null;
        FlutterAdtoImpl.debugIsIOS = null;
      });
    });

    Map<String, dynamic> sent(String path) =>
        jsonDecode(h.requests.lastWhere((r) => r.url.path == path).body)
            as Map<String, dynamic>;

    for (final platform in ['android', 'ios']) {
      test(
        'createLink and createReferralLink name the app on $platform',
        () async {
          FlutterAdtoImpl.debugIsAndroid = platform == 'android';
          FlutterAdtoImpl.debugIsIOS = platform == 'ios';
          await FlutterAdto().initialize(config);
          await FlutterAdto().createLink(slug: 'spring');
          expect(sent('/api/v1/links'), {
            'slug': 'spring',
            'package_name': 'app.adto.harness',
            'platform': platform,
          });
          await FlutterAdto().createReferralLink(
            customerId: 'alice',
            campaign: 'friends',
          );
          expect(sent('/api/v1/referral-links'), {
            'customer_id': 'alice',
            'campaign': 'friends',
            'package_name': 'app.adto.harness',
            'platform': platform,
          });
          // An app id of the caller's own goes beside them; the server
          // takes it first.
          await FlutterAdto().createLink(slug: 'summer', appId: 'app_2');
          expect(sent('/api/v1/links'), {
            'slug': 'summer',
            'app_id': 'app_2',
            'package_name': 'app.adto.harness',
            'platform': platform,
          });
        },
      );
    }

    test('the metadata goes as it was at the call', () async {
      FlutterAdtoImpl.debugIsAndroid = true;
      await FlutterAdto().initialize(config);
      final nested = <String, dynamic>{'colour': 'red'};
      final list = <dynamic>[nested];
      final metadata = <String, dynamic>{'campaign': 'spring', 'items': list};
      final created = FlutterAdto().createLink(
        slug: 'spring',
        metadata: metadata,
      );
      metadata['campaign'] = 'summer';
      nested['colour'] = 'blue';
      list.add('more');
      await created;
      expect(sent('/api/v1/links')['metadata'], {
        'campaign': 'spring',
        'items': [
          {'colour': 'red'},
        ],
      });
    });

    test(
      'metadata that JSON cannot carry fails the call as it was made',
      () async {
        FlutterAdtoImpl.debugIsAndroid = true;
        await FlutterAdto().initialize(config);
        final metadata = <String, dynamic>{'since': DateTime.utc(2000)};
        final created = FlutterAdto().createLink(
          slug: 'spring',
          metadata: metadata,
        );
        // Too late: the call has read the map.
        metadata.clear();
        await expectLater(created, throwsA(isA<JsonUnsupportedObjectError>()));
        expect(h.paths, isNot(contains('POST /api/v1/links')));
      },
    );

    test(
      'an app name the server would refuse the link for is left out',
      () async {
        FlutterAdtoImpl.debugIsAndroid = true;
        PackageInfo.setMockInitialValues(
          appName: 'Harness',
          packageName: 'a' * 256,
          version: '1.0.0',
          buildNumber: '1',
          buildSignature: '',
        );
        await FlutterAdto().initialize(config);
        await FlutterAdto().createLink(slug: 'spring');
        expect(sent('/api/v1/links'), {'slug': 'spring'});
      },
    );
  });

  group('diagnostics on Android says where an unverified link host opens', () {
    Future<List<String>> warnings(Map<String, String> states) async {
      FlutterAdtoImpl.debugIsAndroid = true;
      addTearDown(() => FlutterAdtoImpl.debugIsAndroid = null);
      h.responses['/api/v1/sdk-config'] =
          File('test/fixtures/wire/sdk-config.json').readAsStringSync();
      h.domainVerification = states;
      await FlutterAdto().initialize(config);
      final report = await FlutterAdto().diagnostics();
      return [
        for (final w in report.warnings)
          if (w.startsWith('Android App Links')) w,
      ];
    }

    test('a host the user chose by hand opens the app on this phone', () async {
      expect(
        await warnings({
          'go.acme.app': 'selected',
          'acme.adto.app': 'verified',
        }),
        [
          'Android App Links: go.acme.app is not verified. Its links open this '
              'app on this phone only because the user chose that in the '
              "phone's settings, unless opening supported links is turned off "
              'for the app.',
        ],
      );
    });

    test(
      'a host nobody chose opens the browser, and an undeclared one is named',
      () async {
        expect(await warnings({'go.acme.app': 'none'}), [
          'Android App Links: go.acme.app is not verified, so its links open '
              'the browser.',
          'Android App Links: acme.adto.app is not declared in the manifest '
              'intent filter.',
        ]);
      },
    );
  });

  test('createReferralLink accepts the existing link (200)', () async {
    h.responses['/api/v1/referral-links'] =
        File('test/fixtures/wire/link.json').readAsStringSync();
    await FlutterAdto().initialize(config);
    final link = await FlutterAdto().createReferralLink(customerId: 'alice');
    final sent = h.requests.lastWhere(
      (r) => r.url.path == '/api/v1/referral-links',
    );
    expect(jsonDecode(sent.body), {'customer_id': 'alice'});
    expect(link.slug, isNotEmpty);
  });

  test(
    'the first launch reads the app settings before registering; later launches use the cache',
    () async {
      h.responses['/api/v1/sdk-config'] =
          File('test/fixtures/wire/sdk-config.json').readAsStringSync();
      await FlutterAdto().initialize(config);
      await h.settle();
      final paths = h.paths.toList();
      final cfg = paths.indexOf('GET /api/v1/sdk-config');
      expect(cfg, greaterThanOrEqualTo(0));
      expect(cfg, lessThan(paths.indexOf('POST /api/v1/app-installs')));
      expect(
        h.requests[cfg].url.queryParameters['package'],
        'app.adto.harness',
      );
      expect(SdkConfigStore().config?.fbAppId, '1234567890');

      final report = await FlutterAdto().diagnostics();
      expect(report.serverConfig?.linkHosts, ['go.acme.app', 'acme.adto.app']);
      expect(report.serverConfig?.username, 'acme');
      expect(
        report.ok,
        isTrue,
        reason: 'the test host is neither iOS nor Android',
      );
    },
  );

  test(
    'a slow first-launch settings read does not hold start-up; its answer is still cached',
    () async {
      final gate = Completer<void>();
      final fixture =
          File('test/fixtures/wire/sdk-config.json').readAsStringSync();
      h.answer = (r) async {
        if (r.url.path != '/api/v1/sdk-config') return null;
        await gate.future;
        return http.Response(
          fixture,
          200,
          headers: {'content-type': 'application/json'},
        );
      };
      final started = DateTime.now();
      await FlutterAdto().initialize(config);
      expect(
        DateTime.now().difference(started),
        lessThan(const Duration(seconds: 5)),
      );
      expect(SdkConfigStore().config, isNull);

      gate.complete();
      await h.settle();
      expect(SdkConfigStore().config?.fbAppId, '1234567890');
      expect(
        h.paths.where((p) => p == 'GET /api/v1/sdk-config').length,
        1,
        reason: 'one request: the late answer is kept, not fetched again',
      );
    },
  );

  test(
    'the first launch waits for a settings answer as slow as a cold connection',
    () async {
      final fixture =
          File('test/fixtures/wire/sdk-config.json').readAsStringSync();
      h.answer = (r) async {
        if (r.url.path != '/api/v1/sdk-config') return null;
        // One request on a cold connection measured about 2 s.
        await Future<void>.delayed(const Duration(seconds: 2));
        return http.Response(
          fixture,
          200,
          headers: {'content-type': 'application/json'},
        );
      };
      await FlutterAdto().initialize(config);
      expect(
        SdkConfigStore().config?.fbAppId,
        '1234567890',
        reason: 'the install registration ran with the settings',
      );
    },
  );

  test(
    'diagnostics warns when the key belongs to the other environment',
    () async {
      h.responses['/api/v1/sdk-config'] =
          File('test/fixtures/wire/sdk-config.json').readAsStringSync();
      await FlutterAdto().initialize(
        const AdtoConfig(
          apiKey: 'adto_0123456789abcdef0123456789abcdef',
          baseUrl: 'https://api.adto.app',
          linkRootDomain: 'adto.app',
          environment: AdtoEnvironment.test,
        ),
      );
      final report = await FlutterAdto().diagnostics();
      expect(report.serverConfig?.environment, AdtoEnvironment.live);
      expect(
        report.warnings,
        contains(
          'This build expects a test key, but its key belongs to the live environment (acme).',
        ),
      );
    },
  );

  Map<String, dynamic> installBody() =>
      jsonDecode(
            h.requests
                .singleWhere((r) => r.url.path == '/api/v1/app-installs')
                .body,
          )
          as Map<String, dynamic>;

  test('the advertising id from the provider goes on the install', () async {
    await FlutterAdto().initialize(
      AdtoConfig(
        apiKey: config.apiKey,
        baseUrl: config.baseUrl,
        linkRootDomain: config.linkRootDomain,
        advertisingIdProvider:
            () async => const AdtoAdvertisingId(id: 'IDFA-1'),
      ),
    );
    await h.settle();
    final body = installBody();
    expect(body['ad_id'], 'IDFA-1');
    expect(body['ad_tracking_limited'], isFalse);
  });

  test('a limited id sends the flag and no id', () async {
    await FlutterAdto().initialize(
      AdtoConfig(
        apiKey: config.apiKey,
        baseUrl: config.baseUrl,
        linkRootDomain: config.linkRootDomain,
        advertisingIdProvider:
            () async => const AdtoAdvertisingId(id: 'IDFA-1', limited: true),
      ),
    );
    await h.settle();
    final body = installBody();
    expect(body.containsKey('ad_id'), isFalse);
    expect(body['ad_tracking_limited'], isTrue);
  });

  for (final (name, id, sent, limited) in [
    ('of zeros', '00000000-0000-0000-0000-000000000000', null, true),
    ('of zeros without dashes', '0' * 32, null, true),
    (
      'of zeros in blanks',
      ' 00000000-0000-0000-0000-000000000000\n',
      null,
      true,
    ),
    ('that is empty', '', null, true),
    ('of blanks', '  ', null, true),
    ('in blanks', ' IDFA-1\n', 'IDFA-1', false),
    ('that is missing', null, null, false),
  ]) {
    test("an app's own provider gives an id $name", () async {
      await FlutterAdto().initialize(
        AdtoConfig(
          apiKey: config.apiKey,
          baseUrl: config.baseUrl,
          linkRootDomain: config.linkRootDomain,
          advertisingIdProvider: () async => AdtoAdvertisingId(id: id),
        ),
      );
      await h.settle();
      final body = installBody();
      expect(body['ad_id'], sent);
      expect(body.containsKey('ad_id'), sent != null);
      expect(body['ad_tracking_limited'], limited);
    });
  }

  test(
    'an empty collect set reads no ad id and sends no device ping',
    () async {
      h.deviceId = 'device-1';
      var asked = 0;
      await FlutterAdto().initialize(
        AdtoConfig(
          apiKey: config.apiKey,
          baseUrl: config.baseUrl,
          linkRootDomain: config.linkRootDomain,
          collect: const {},
          advertisingIdProvider: () async {
            asked++;
            return const AdtoAdvertisingId(id: 'IDFA-1');
          },
        ),
      );
      await h.settle();
      expect(asked, 0);
      final body = installBody();
      expect(body.containsKey('ad_id'), isFalse);
      expect(body.containsKey('device_id'), isFalse);
      expect(h.paths, isNot(contains('POST /api/v1/device-ping')));
    },
  );

  test('the defaults send the device tier and ping', () async {
    h.deviceId = 'device-1';
    await FlutterAdto().initialize(config);
    await h.settle();
    expect(installBody()['device_id'], 'device-1');
    expect(h.paths, contains('POST /api/v1/device-ping'));
    expect(SdkStateStore().pingDay, utcDay(DateTime.now()));
  });

  test('a device already pinged today is not pinged again', () async {
    h.deviceId = 'device-1';
    await SdkStateStore().setPingDay(utcDay(DateTime.now()));
    await FlutterAdto().initialize(config);
    await h.settle();
    expect(h.paths, isNot(contains('POST /api/v1/device-ping')));
  });

  test('a new day pings again', () async {
    h.deviceId = 'device-1';
    await SdkStateStore().setPingDay(
      utcDay(DateTime.now().subtract(const Duration(days: 1))),
    );
    await FlutterAdto().initialize(config);
    await h.settle();
    expect(h.paths, contains('POST /api/v1/device-ping'));
    expect(SdkStateStore().pingDay, utcDay(DateTime.now()));
  });

  group('display and accessibility settings', () {
    setUp(() {
      h.platformDispatcher
        ..textScaleFactorTestValue = 19 / 17
        ..platformBrightnessTestValue = Brightness.dark
        ..accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
          highContrast: true,
          disableAnimations: true,
        );
    });

    test('the device tier sends them with the UTC offset', () async {
      FlutterAdtoImpl.debugIsIOS = true;
      addTearDown(() => FlutterAdtoImpl.debugIsIOS = null);
      await FlutterAdto().initialize(config);
      await h.settle();
      final body = installBody();
      expect(body['text_size'], 19);
      expect(body['dark_mode'], isTrue);
      expect(body['high_contrast'], isTrue);
      expect(body['reduce_motion'], isTrue);
      expect(body['utc_offset_min'], DateTime.now().timeZoneOffset.inMinutes);
    });

    test(
      'without the device tier none are sent, but the UTC offset is',
      () async {
        FlutterAdtoImpl.debugIsIOS = true;
        addTearDown(() => FlutterAdtoImpl.debugIsIOS = null);
        await FlutterAdto().initialize(
          AdtoConfig(
            apiKey: config.apiKey,
            baseUrl: config.baseUrl,
            linkRootDomain: config.linkRootDomain,
            collect: const {},
          ),
        );
        await h.settle();
        final body = installBody();
        for (final key in [
          'text_size',
          'dark_mode',
          'high_contrast',
          'reduce_motion',
        ]) {
          expect(body.containsKey(key), isFalse, reason: key);
        }
        expect(body['utc_offset_min'], isA<int>());
        expect(body['timezone'], isNotNull);
      },
    );

    test('the text size and high contrast are sent on iOS only', () async {
      FlutterAdtoImpl.debugIsIOS = false;
      addTearDown(() => FlutterAdtoImpl.debugIsIOS = null);
      await FlutterAdto().initialize(config);
      await h.settle();
      final body = installBody();
      expect(body.containsKey('text_size'), isFalse);
      expect(body.containsKey('high_contrast'), isFalse);
      expect(body['dark_mode'], isTrue);
      expect(body['reduce_motion'], isTrue);
    });
  });

  for (final replayed in [true, false]) {
    test(
      replayed
          ? 'a copied link on a registration the server replayed is claimed, '
              'and cleared once credited'
          : 'a copied link the server read with the registration is not '
              'claimed again',
      () async {
        const link = 'https://demo.adto.app/invite?adto_click=c1';
        FlutterAdtoImpl.debugIsIOS = true;
        addTearDown(() => FlutterAdtoImpl.debugIsIOS = null);
        h.pasteboardChangeCount = 7;
        h.pasteboardUrl = link;
        // Else it keeps hearing the paste control after the test.
        addTearDown(() => FlutterAdto().dispose());
        h.answer = (r) async {
          final claim = r.url.path.endsWith('/claim');
          if (!claim && r.url.path != '/api/v1/app-installs') return null;
          final verdict =
              jsonDecode(
                    File(
                      'test/fixtures/wire/install-verdict-'
                      '${claim ? 'matched' : 'organic'}.json',
                    ).readAsStringSync(),
                  )
                  as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              ...verdict,
              if (claim) ...{
                'claim': 'upgraded',
                'match_source': 'clipboard',
              } else
                'replayed': replayed,
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        };
        await FlutterAdto().initialize(config);
        await h.settle();
        final claims = [
          for (final r in h.requests)
            if (r.url.path.endsWith('/claim'))
              jsonDecode(r.body) as Map<String, dynamic>,
        ];
        expect(claims, [
          if (replayed) {'claim_source': 'clipboard', 'clipboard_url': link},
        ]);
        expect(h.pasteboardClears, replayed ? 1 : 0);
      },
    );
  }

  test(
    'a replayed verdict already credited to the copied link makes no claim',
    () async {
      FlutterAdtoImpl.debugIsIOS = true;
      addTearDown(() => FlutterAdtoImpl.debugIsIOS = null);
      h.pasteboardChangeCount = 7;
      h.pasteboardUrl = 'https://demo.adto.app/invite?adto_click=c1';
      addTearDown(() => FlutterAdto().dispose());
      h.answer = (r) async {
        if (r.url.path != '/api/v1/app-installs') return null;
        final verdict =
            jsonDecode(
                  File(
                    'test/fixtures/wire/install-verdict-matched.json',
                  ).readAsStringSync(),
                )
                as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            ...verdict,
            'match_source': 'clipboard',
            'replayed': true,
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      };
      await FlutterAdto().initialize(config);
      await h.settle();
      expect(h.paths.where((p) => p.endsWith('/claim')), isEmpty);
      expect(h.pasteboardClears, 1);
    },
  );

  group('each pasteboard read keeps its own mark', () {
    const link = 'https://demo.adto.app/invite?adto_click=c1';
    final matched =
        jsonDecode(
              File(
                'test/fixtures/wire/install-verdict-matched.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    http.Response verdict(String claim) => http.Response(
      jsonEncode({...matched, 'claim': claim}),
      200,
      headers: {'content-type': 'application/json'},
    );
    Future<void> wait(int ms) =>
        Future<void>.delayed(Duration(milliseconds: ms));

    setUp(() => h.pasteboardChangeCount = 7);
    tearDown(() => FlutterAdto().dispose());

    test('a credited paste-control link is cleared', () async {
      h.answer =
          (r) async =>
              r.url.path.endsWith('/claim') ? verdict('upgraded') : null;
      await FlutterAdto().initialize(config);
      await h.settle();
      await h.paste(link);
      await h.settle();
      expect(h.pasteboardClears, 1);
    });

    test('an answer without an install id clears nothing', () async {
      h.answer =
          (r) async =>
              r.url.path.endsWith('/claim')
                  ? http.Response('{"claim":"upgraded"}', 200)
                  : null;
      await FlutterAdto().initialize(config);
      final heard = <String?>[];
      FlutterAdto().onAppInstalled.listen((i) => heard.add(i.claim));
      await h.settle();
      await h.paste(link);
      await h.settle();
      expect(h.paths.where((p) => p.endsWith('/claim')), hasLength(1));
      expect(h.pasteboardClears, 0);
      expect(heard, isNot(contains('upgraded')));
    });

    test(
      'a second read answered first, not credited, leaves the first its clear',
      () async {
        var claims = 0;
        h.answer = (r) async {
          if (!r.url.path.endsWith('/claim')) return null;
          if (++claims == 1) {
            await wait(200);
            return verdict('upgraded');
          }
          return verdict('unchanged');
        };
        await FlutterAdto().initialize(config);
        await h.settle();
        await h.paste(link);
        await wait(20);
        await h.paste(link); // a second tap on the same link
        await wait(600);
        expect(claims, 2);
        expect(h.pasteboardClears, 1);
      },
    );

    test(
      'a link copied after a read is not cleared by that read\'s credit',
      () async {
        h.answer = (r) async {
          if (!r.url.path.endsWith('/claim')) return null;
          final first = (jsonDecode(r.body) as Map)['clipboard_url'] == link;
          await wait(first ? 100 : 300);
          return verdict(first ? 'upgraded' : 'rejected');
        };
        await FlutterAdto().initialize(config);
        await h.settle();
        await h.paste(link); // read at 7
        await wait(20);
        h.pasteboardChangeCount = 8; // the user copies another link
        await h.paste('https://demo.adto.app/other?adto_click=c2');
        await wait(600);
        expect(h.pasteboardClears, 0);
      },
    );
  });

  // The install goes out at the app's first launch; a launch without a
  // connection used to leave it for the next launch while identify, which
  // rides the event queue, went through: a customer with no install. Now
  // the SDK tries again in the same session.
  group('install retries in the same session', () {
    List<http.Request> installs() =>
        h.requests.where((r) => r.url.path == '/api/v1/app-installs').toList();
    Map<String, dynamic> body(http.Request r) =>
        jsonDecode(r.body) as Map<String, dynamic>;

    test(
      'an install that failed at launch is retried a little later, and says why the first try failed',
      () async {
        FlutterAdtoImpl.installRetryWaits = const [Duration(milliseconds: 50)];
        var offline = true;
        h.answer = (r) async {
          if (offline && r.url.path == '/api/v1/app-installs') {
            throw const SocketException("Failed host lookup: 'api.adto.app'");
          }
          return null;
        };
        await FlutterAdto().initialize(config);
        expect(installs(), hasLength(2), reason: 'two tries at launch');
        expect(FlutterAdto().currentAppInstall, isNull);

        offline = false;
        await h.settle();
        expect(installs(), hasLength(3));
        expect(body(installs().first).containsKey('previous_error'), isFalse);
        expect(body(installs().last)['attempt'], 2);
        expect(body(installs().last)['previous_error'], 'dns');
        expect(
          body(installs().last)['install_attempt_id'],
          body(installs().first)['install_attempt_id'],
        );
        expect(FlutterAdto().currentAppInstall, isNotNull);
      },
    );

    test(
      'a refusal the same request would meet again waits for the next launch',
      () async {
        FlutterAdtoImpl.installRetryWaits = const [Duration(milliseconds: 20)];
        FlutterAdtoImpl.installRetrySpacing = Duration.zero;
        h.answer = (r) async {
          if (r.url.path != '/api/v1/app-installs') return null;
          return http.Response(
            '{"error":{"code":"invalid_request","message":"no"}}',
            400,
            headers: {'content-type': 'application/json'},
          );
        };
        await FlutterAdto().initialize(config);
        await FlutterAdto().identify(customerId: 'refused-1');
        await FlutterAdto().flush();
        await h.settle();
        expect(installs(), hasLength(1));
        expect(h.paths, contains('POST /api/v1/events'));
      },
    );

    test(
      'an event batch with no install id waits for the install try in flight, and carries its id',
      () async {
        final answered = Completer<void>();
        h.answer = (r) async {
          if (r.url.path == '/api/v1/app-installs') await answered.future;
          return null;
        };
        final initialized = FlutterAdto().initialize(config);
        await h.until(() => installs().isNotEmpty);
        expect(installs(), hasLength(1), reason: 'the try is in flight');
        await FlutterAdto().identify(customerId: 'waits-1');
        final flushed = FlutterAdto().flush();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(h.paths, isNot(contains('POST /api/v1/events')));

        answered.complete();
        await initialized;
        await flushed;
        final events = h.requests.firstWhere(
          (r) => r.url.path == '/api/v1/events',
        );
        expect(
          body(events)['install_id'],
          FlutterAdto().currentAppInstall!.installId,
        );
      },
    );

    test(
      'an event batch that goes through starts an install that had no connection again at once',
      () async {
        FlutterAdtoImpl.installRetryWaits = const [Duration(hours: 1)];
        FlutterAdtoImpl.installRetrySpacing = Duration.zero;
        var offline = true;
        h.answer = (r) async {
          if (offline && r.url.path == '/api/v1/app-installs') {
            throw const SocketException("Failed host lookup: 'api.adto.app'");
          }
          return null;
        };
        await FlutterAdto().initialize(config);
        expect(installs(), hasLength(2));

        offline = false;
        await FlutterAdto().identify(customerId: 'back-1');
        await FlutterAdto().flush();
        await h.settle();
        expect(installs(), hasLength(3));
        expect(body(installs().last)['previous_error'], 'dns');
        expect(FlutterAdto().currentAppInstall, isNotNull);
      },
    );

    // A delivered batch or the app's return shows the connection works, not
    // that the install endpoint recovered: every waiting phone would retry
    // a failing server every 30 seconds.
    test(
      'an install the server refused keeps its back-off when a batch goes through or the app comes back',
      () async {
        FlutterAdtoImpl.installRetryWaits = const [Duration(hours: 1)];
        FlutterAdtoImpl.installRetrySpacing = Duration.zero;
        h.answer = (r) async {
          if (r.url.path != '/api/v1/app-installs') return null;
          return http.Response('<html>busy</html>', 503);
        };
        await FlutterAdto().initialize(config);
        expect(installs(), hasLength(2));

        await FlutterAdto().identify(customerId: 'busy-1');
        await FlutterAdto().flush();
        final binding = TestWidgetsFlutterBinding.instance;
        binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await h.settle();
        expect(h.paths, contains('POST /api/v1/events'));
        expect(installs(), hasLength(2));
      },
    );

    test('a Retry-After longer than the next wait is honoured', () async {
      FlutterAdtoImpl.installRetryWaits = const [Duration(milliseconds: 10)];
      var limited = true;
      h.answer = (r) async {
        if (limited && r.url.path == '/api/v1/app-installs') {
          return http.Response(
            '{"error":{"code":"rate_limited","message":"slow down"}}',
            429,
            headers: {'content-type': 'application/json', 'retry-after': '1'},
          );
        }
        return null;
      };
      await FlutterAdto().initialize(config);
      expect(installs(), hasLength(2));
      limited = false;
      await h.settle();
      expect(installs(), hasLength(2), reason: 'the server asked for a second');
      await Future<void>.delayed(const Duration(milliseconds: 1000));
      expect(installs(), hasLength(3));
      expect(body(installs().last)['previous_error'], 'http_429:rate_limited');
    });

    test(
      'a try that ends after the SDK was replaced schedules no retry',
      () async {
        final answered = Completer<void>();
        h.answer = (r) async {
          if (r.url.path != '/api/v1/app-installs') return null;
          await answered.future;
          throw const SocketException("Failed host lookup: 'api.adto.app'");
        };
        unawaited(FlutterAdto().initialize(config));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(installs(), hasLength(1));

        FlutterAdtoImpl.resetForTest(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        );
        FlutterAdtoImpl.installRetryWaits = const [Duration(milliseconds: 20)];
        answered.complete();
        // The old SDK's two tries at launch end; nothing follows them.
        await Future<void>.delayed(const Duration(milliseconds: 1600));
        expect(installs(), hasLength(2));
      },
    );

    test(
      'coming back to the app starts an install that had no connection again',
      () async {
        FlutterAdtoImpl.installRetryWaits = const [Duration(hours: 1)];
        FlutterAdtoImpl.installRetrySpacing = Duration.zero;
        var down = true;
        h.answer = (r) async {
          if (down && r.url.path == '/api/v1/app-installs') {
            throw const SocketException('Connection reset by peer');
          }
          return null;
        };
        await FlutterAdto().initialize(config);
        expect(installs(), hasLength(2));

        down = false;
        final binding = TestWidgetsFlutterBinding.instance;
        binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await h.settle();
        expect(installs(), hasLength(3));
        expect(FlutterAdto().currentAppInstall, isNotNull);
      },
    );

    /// A sentinel as an earlier launch left it.
    void writeSentinel(Map<String, Object?> fields) {
      File('${h.dir.path}/${InstallStateStore.fileName}').writeAsStringSync(
        jsonEncode({
          'v': 2,
          'install_attempt_id': '8b1e2b0a-7c1d-4f3e-9a2b-1c2d3e4f5a6b',
          'referrer_claimed': false,
          'referrer_launches': 0,
          'asa_claimed': false,
          'plugin_version': packageVersion,
          ...fields,
        }),
      );
    }

    test(
      'a try the app was closed during is reported as interrupted at the next launch',
      () async {
        final began = DateTime.now().subtract(const Duration(minutes: 2));
        writeSentinel({
          'status': 'pending',
          'attempt': 1,
          'created_at': began.toIso8601String(),
          'attempted_at': began.toIso8601String(),
        });
        await FlutterAdto().initialize(config);
        final sent = body(installs().single);
        expect(sent['attempt'], 2);
        expect(sent['previous_error'], 'interrupted');
        expect(
          sent['install_attempt_id'],
          '8b1e2b0a-7c1d-4f3e-9a2b-1c2d3e4f5a6b',
        );
      },
    );

    test(
      'an install the previous SDK gave up on is registered again while it is younger than 14 days',
      () async {
        final began = DateTime.now().subtract(const Duration(days: 2));
        writeSentinel({
          'status': 'abandoned',
          'attempt': 10,
          'created_at': began.toIso8601String(),
          'last_error':
              "AdtoError: Network error: ClientException with SocketException: Failed host lookup: 'api.adto.app'",
        });
        await FlutterAdto().initialize(config);
        final sent = body(installs().single);
        expect(sent['attempt'], 11);
        expect(sent['previous_error'], 'dns');
        expect(FlutterAdto().currentAppInstall, isNotNull);
      },
    );
  });

  group("the store that installed the app has not answered", () {
    const ad = 'utm_source=apps.facebook.com&utm_content=x';
    const click = 'adto_click=samsung-click-1&adto_l=demo/welcome';
    const play = {'status': 'ok', 'referrer': ad};
    const samsungFailed = {'status': 'error', 'installer': true};
    const samsungClick = {'status': 'ok', 'referrer': click, 'installer': true};

    setUp(() {
      FlutterAdtoImpl.debugIsAndroid = true;
      addTearDown(() => FlutterAdtoImpl.debugIsAndroid = null);
      h.answer = (r) async {
        if (!r.url.path.endsWith('/claim')) return null;
        final sent = jsonDecode(r.body) as Map<String, dynamic>;
        final verdict =
            jsonDecode(
                  File(
                    'test/fixtures/wire/install-verdict-matched.json',
                  ).readAsStringSync(),
                )
                as Map<String, dynamic>;
        final named = '${sent['install_referrer']}'.contains('adto_click');
        return http.Response(
          jsonEncode({...verdict, 'claim': named ? 'upgraded' : 'rejected'}),
          200,
          headers: {'content-type': 'application/json'},
        );
      };
    });

    List<Map<String, dynamic>> sent(bool Function(String path) at) => [
      for (final r in h.requests)
        if (at(r.url.path)) jsonDecode(r.body) as Map<String, dynamic>,
    ];
    List<Map<String, dynamic>> installs() =>
        sent((p) => p == '/api/v1/app-installs');
    List<Map<String, dynamic>> claims() => sent((p) => p.endsWith('/claim'));

    Future<void> launch([AdtoConfig with_ = config]) async {
      await FlutterAdto().initialize(with_);
      await h.settle();
    }

    const playFailed = {'status': 'error'};

    /// Relaunch [times] times and return every claim those launches sent.
    /// Each launch gets the time to make its read, up to [reads] in all: it
    /// is counted on disk first, and a slow disk outlasts the pause.
    Future<List<Map<String, dynamic>>> claimsOver(
      int times, {
      int reads = 0,
    }) async {
      final all = <Map<String, dynamic>>[];
      for (var i = 0; i < times; i++) {
        final before = h.installReferrerReads;
        await h.relaunch();
        await launch();
        if (h.installReferrerReads == before && before < reads) {
          await h.until(() => h.installReferrerReads > before);
          // The claim, if there is one, follows the read.
          await h.settle();
        }
        all.addAll(claims());
      }
      return all;
    }

    test(
      "the registration carries another store's referrer, and the installer's "
      'click still upgrades it, once',
      () async {
        h.installReferrers = {'google_play': play, 'samsung': samsungFailed};
        await launch();
        expect(installs().single['install_referrer'], ad);
        expect(installs().single['referrer_store'], 'google_play');
        expect(installs().single['referrer_status'], 'error');

        await h.relaunch();
        await launch();
        expect(claims(), isEmpty);

        h.installReferrers = {'google_play': play, 'samsung': samsungClick};
        await h.relaunch();
        await launch();
        expect(claims().single['install_referrer'], click);
        expect(claims().single['referrer_store'], 'samsung');
        expect(claims().single['referrer_status'], 'ok');

        await h.relaunch();
        await launch();
        expect(claims(), isEmpty);
        expect(h.installReferrerReads, 3);
      },
    );

    test('a store that never answers is read on five later launches', () async {
      h.installReferrers = {'google_play': play, 'samsung': samsungFailed};
      await launch();
      expect(installs().single['install_referrer'], ad);
      expect(await claimsOver(7, reads: 6), isEmpty);
      expect(h.installReferrerReads, 6);
    });

    test(
      'a referrer read after the registration left is sent, and the store is '
      'still asked again',
      () async {
        h.installReferrers = {'google_play': play, 'samsung': samsungFailed};
        h.installReferrersHold = Completer<void>();
        await launch(
          const AdtoConfig(
            apiKey: 'adto_0123456789abcdef0123456789abcdef',
            baseUrl: 'https://api.adto.app',
            linkRootDomain: 'adto.app',
            installReferrerTimeout: Duration(milliseconds: 1),
          ),
        );
        await Future<void>.delayed(const Duration(seconds: 1));
        expect(installs().single, isNot(contains('install_referrer')));

        h.installReferrersHold!.complete();
        h.installReferrersHold = null;
        await h.settle();
        expect(claims().single['install_referrer'], ad);
        expect(claims().single['referrer_status'], 'error');

        h.installReferrers = {'google_play': play, 'samsung': samsungClick};
        await h.relaunch();
        await launch();
        expect(claims().single['install_referrer'], click);
      },
    );

    test('a referrer Play answers with only on later launches is claimed once, '
        'while the store keeps failing', () async {
      h.installReferrers = {
        'google_play': playFailed,
        'samsung': samsungFailed,
      };
      await launch();
      expect(installs().single, isNot(contains('install_referrer')));

      h.installReferrers = {'google_play': play, 'samsung': samsungFailed};
      final late = await claimsOver(6, reads: 6);
      expect(late.single['install_referrer'], ad);
      expect(late.single['referrer_store'], 'google_play');
      expect(late.single['referrer_status'], 'error');
      expect(h.installReferrerReads, 6);
    });

    test(
      "after a claim under the store's status, its click is still claimed",
      () async {
        h.installReferrers = {
          'google_play': playFailed,
          'samsung': samsungFailed,
        };
        await launch();
        h.installReferrers = {'google_play': play, 'samsung': samsungFailed};
        expect((await claimsOver(2)).single['install_referrer'], ad);

        h.installReferrers = {'google_play': play, 'samsung': samsungClick};
        final upgrade = (await claimsOver(2)).single;
        expect(upgrade['install_referrer'], click);
        expect(upgrade['referrer_status'], 'ok');
      },
    );

    test(
      'a late claim that fails on the network is sent by the next launch, once',
      () async {
        final server = h.answer!;
        var offline = true;
        h.answer = (r) async {
          if (offline && r.url.path.endsWith('/claim')) {
            throw http.ClientException('offline', r.url);
          }
          return server(r);
        };
        h.installReferrers = {'google_play': play, 'samsung': samsungFailed};
        h.installReferrersHold = Completer<void>();
        await launch(
          const AdtoConfig(
            apiKey: 'adto_0123456789abcdef0123456789abcdef',
            baseUrl: 'https://api.adto.app',
            linkRootDomain: 'adto.app',
            installReferrerTimeout: Duration(milliseconds: 1),
          ),
        );
        await Future<void>.delayed(const Duration(seconds: 1));
        h.installReferrersHold!.complete();
        h.installReferrersHold = null;
        await h.settle();
        expect(claims().single['install_referrer'], ad);

        offline = false;
        expect((await claimsOver(3)).single['install_referrer'], ad);
      },
    );

    test(
      'a late claim answered without an install id is sent again by the next '
      'launch',
      () async {
        h.installReferrers = {
          'google_play': playFailed,
          'samsung': samsungFailed,
        };
        await launch();
        final server = h.answer!;
        h.answer =
            (r) async =>
                r.url.path.endsWith('/claim')
                    ? http.Response('{"ok":true}', 200)
                    : server(r);
        // One that leaves the question open, and one that settles it.
        h.installReferrers = {'google_play': play, 'samsung': samsungFailed};
        expect((await claimsOver(1)).single['install_referrer'], ad);
        expect((await claimsOver(1)).single['install_referrer'], ad);
        h.installReferrers = {'google_play': play, 'samsung': samsungClick};
        expect((await claimsOver(1)).single['install_referrer'], click);

        h.answer = server;
        expect((await claimsOver(3)).single['install_referrer'], click);
      },
    );

    test('a late claim that never gets an answer with an install id is sent on '
        'five launches', () async {
      h.installReferrers = {
        'google_play': playFailed,
        'samsung': samsungFailed,
      };
      await launch();
      final server = h.answer!;
      h.answer =
          (r) async =>
              r.url.path.endsWith('/claim')
                  ? http.Response('{"ok":true}', 200)
                  : server(r);
      h.installReferrers = {'google_play': play, 'samsung': samsungClick};
      expect(await claimsOver(7, reads: 6), hasLength(5));
    });

    test(
      'a referrer on a registration the server replayed is claimed once: the '
      'server kept the first try, which may have had none',
      () async {
        final server = h.answer!;
        h.answer = (r) async {
          if (r.url.path != '/api/v1/app-installs') return server(r);
          final verdict =
              jsonDecode(
                    File(
                      'test/fixtures/wire/install-verdict-organic.json',
                    ).readAsStringSync(),
                  )
                  as Map<String, dynamic>;
          return http.Response(
            jsonEncode({...verdict, 'replayed': true}),
            200,
            headers: {'content-type': 'application/json'},
          );
        };
        h.installReferrers = {'google_play': play, 'samsung': samsungFailed};
        await launch();
        expect(installs().single['install_referrer'], ad);
        expect((await claimsOver(3)).single['install_referrer'], ad);
      },
    );

    /// The server has the install from a try whose answer was lost: it
    /// answers that verdict again, without reading this request.
    void replayInstalls({
      Future<http.Response?> Function(http.Request)? first,
    }) {
      final server = h.answer!;
      h.answer = (r) async {
        if (r.url.path != '/api/v1/app-installs') {
          return await first?.call(r) ?? await server(r);
        }
        final verdict =
            jsonDecode(
                  File(
                    'test/fixtures/wire/install-verdict-organic.json',
                  ).readAsStringSync(),
                )
                as Map<String, dynamic>;
        return http.Response(
          jsonEncode({...verdict, 'replayed': true}),
          200,
          headers: {'content-type': 'application/json'},
        );
      };
    }

    test(
      'a click read only after the first answer was lost is claimed at once, '
      'once',
      () async {
        final server = h.answer!;
        h.answer = (r) async {
          if (r.url.path == '/api/v1/app-installs') {
            throw const SocketException('the answer never came');
          }
          return server(r);
        };
        h.installReferrers = {'google_play': playFailed};
        await launch();
        expect(installs().first, isNot(contains('install_referrer')));

        h.answer = server;
        replayInstalls();
        h.installReferrers = {
          'google_play': {'status': 'ok', 'referrer': click},
        };
        await h.relaunch();
        await launch();
        expect(installs().single['install_referrer'], click);
        expect(claims().single['install_referrer'], click);
        expect(claims().single['referrer_status'], 'ok');
        expect(FlutterAdto().currentAppInstall?.matched, isTrue);

        expect(await claimsOver(2), isEmpty);
      },
    );

    test(
      'a claim for a replayed registration that fails on the network is sent '
      'by the next launch',
      () async {
        var offline = true;
        replayInstalls(
          first: (r) async {
            if (offline && r.url.path.endsWith('/claim')) {
              throw http.ClientException('offline', r.url);
            }
            return null;
          },
        );
        h.installReferrers = {
          'google_play': {'status': 'ok', 'referrer': click},
        };
        await launch();
        expect(claims().single['install_referrer'], click);

        offline = false;
        expect((await claimsOver(3)).single['install_referrer'], click);
      },
    );

    /// Launch with the referrer read still under way, say no, then let the
    /// stores answer.
    Future<void> optOutBeforeTheStoresAnswer(
      Map<String, Object?> stores,
    ) async {
      h.installReferrers = stores;
      h.installReferrersHold = Completer<void>();
      await launch(
        const AdtoConfig(
          apiKey: 'adto_0123456789abcdef0123456789abcdef',
          baseUrl: 'https://api.adto.app',
          linkRootDomain: 'adto.app',
          installReferrerTimeout: Duration(milliseconds: 1),
        ),
      );
      await Future<void>.delayed(const Duration(seconds: 1));
      await FlutterAdto().setEnabled(false);
      h.installReferrersHold!.complete();
      h.installReferrersHold = null;
      await h.settle();
    }

    for (final (answer, stores) in [
      ('a final answer', {'google_play': play}),
      (
        'an answer that is not final',
        {'google_play': play, 'samsung': samsungFailed},
      ),
    ]) {
      for (final later in [false, true]) {
        test(
          '$answer that arrives after a no on ${later ? 'a later' : 'the first'} '
          'launch is not sent, and is claimed once after a yes',
          () async {
            if (later) {
              h.installReferrers = {'google_play': playFailed};
              await launch();
              await h.relaunch();
            }
            await optOutBeforeTheStoresAnswer(stores);
            expect(
              installs().map((body) => body['install_referrer']),
              later ? isEmpty : [null],
            );
            expect(claims(), isEmpty);
            await FlutterAdto().setEnabled(true);
            await h.settle();
            expect(claims(), isEmpty);

            final after = await claimsOver(3);
            expect(after.single['install_referrer'], ad);
          },
        );
      }
    }

    test(
      'a sentinel written without referrer_sent counts as nothing sent',
      () async {
        File('${h.dir.path}/${InstallStateStore.fileName}').writeAsStringSync(
          jsonEncode({
            'v': 2,
            'status': 'tracked',
            'install_attempt_id': '8b1e2b0a-7c1d-4f3e-9a2b-1c2d3e4f5a6b',
            'install_id': 'ins_1',
            'attempt': 1,
            'created_at': DateTime.now().toIso8601String(),
            'referrer_claimed': false,
            'referrer_status': 'error',
            'referrer_launches': 1,
            'asa_claimed': false,
            'plugin_version': packageVersion,
          }),
        );
        h.installReferrers = {'google_play': play, 'samsung': samsungFailed};
        await launch();
        expect(installs(), isEmpty);
        expect(claims().single['install_referrer'], ad);
        expect(await claimsOver(2), isEmpty);
      },
    );
  });

  group('what only a replayed registration carried', () {
    const click = 'adto_click=referrer-click-1&adto_l=demo/welcome';
    const copied = 'https://demo.adto.app/spring?adto_click=abcdefgh1234';
    const facebook = 'utm_source=apps.facebook.com&utm_content=x';
    const play = {'status': 'ok', 'referrer': click};
    const byMeta = {
      'meta_referrer': facebook,
      'meta_referrer_ts': 1700000000000,
      'meta_referrer_is_ct': true,
    };
    const all = AdtoConfig(
      apiKey: 'adto_0123456789abcdef0123456789abcdef',
      baseUrl: 'https://api.adto.app',
      linkRootDomain: 'adto.app',
      fbAppId: '1234',
      collect: {AdtoCollection.pasteboard},
    );

    setUp(() {
      FlutterAdtoImpl.debugIsAndroid = true;
      addTearDown(() => FlutterAdtoImpl.debugIsAndroid = null);
      addTearDown(() => FlutterAdto().dispose());
      h.installReferrers = {'google_play': play};
      h.pasteboardUrl = copied;
      h.pasteboardChangeCount = 7;
      h.metaReferrer = {
        'referrer': facebook,
        'ts': 1700000000000,
        'isCt': true,
      };
    });

    Map<String, Object?> wire(String name) =>
        jsonDecode(File('test/fixtures/wire/$name.json').readAsStringSync())
            as Map<String, dynamic>;

    /// Answer the registration with [verdict] over the organic one, once
    /// [held] completes, and each claim as upgraded by [by] after [claim].
    void serve(
      Map<String, Object?> verdict, {
      Completer<void>? held,
      String by = 'referrer',
      String outcome = 'upgraded',
      Future<void> Function()? claim,
    }) {
      http.Response ok(Map<String, Object?> body) => http.Response(
        jsonEncode(body),
        200,
        headers: {'content-type': 'application/json'},
      );
      h.answer = (r) async {
        if (r.url.path == '/api/v1/app-installs') {
          await held?.future;
          return ok({...wire('install-verdict-organic'), ...verdict});
        }
        if (!r.url.path.endsWith('/claim')) return null;
        await claim?.call();
        return ok({
          ...wire('install-verdict-matched'),
          'claim': outcome,
          'match_source': by,
        });
      };
    }

    List<Map<String, dynamic>> claims() => [
      for (final r in h.requests)
        if (r.url.path.endsWith('/claim'))
          jsonDecode(r.body) as Map<String, dynamic>,
    ];

    Future<void> launch() async {
      await FlutterAdto().initialize(all);
      await h.settle();
    }

    test(
      'goes in one claim, so the server picks as it does for a registration',
      () async {
        serve({'replayed': true});
        await launch();
        expect(claims().single, {
          'claim_source': 'late_referrer',
          'install_referrer': click,
          'referrer_store': 'google_play',
          'referrer_status': 'ok',
          'referrer_attempts': anything,
          'referrer_wait_ms': anything,
          'attempt': 1,
          'clipboard_url': copied,
          ...byMeta,
        });
      },
    );

    for (final (by, clears) in [('clipboard', 1), ('referrer', 0)]) {
      test('the pasteboard is cleared $clears times when the $by upgrades the '
          'install', () async {
        serve({'replayed': true}, by: by);
        await launch();
        expect(h.pasteboardClears, clears);
      });
    }

    test('the copied link stays on the pasteboard when a claim changes '
        'nothing, whatever the install was matched by', () async {
      serve({'replayed': true}, outcome: 'unchanged', by: 'clipboard');
      await launch();
      expect(claims(), hasLength(1));
      expect(h.pasteboardClears, 0);
    });

    test(
      'a claim that fails leaves the install to the referrer the next launch '
      'reads',
      () async {
        var offline = true;
        serve(
          {'replayed': true},
          claim: () async {
            if (offline) throw http.ClientException('offline');
          },
        );
        await launch();
        expect(claims().single['install_referrer'], click);

        offline = false;
        await h.relaunch();
        await launch();
        final next = claims().single;
        expect(next['install_referrer'], click);
        expect(next, isNot(contains('clipboard_url')));
        expect(next, isNot(contains('meta_referrer')));

        await h.relaunch();
        await launch();
        expect(claims(), isEmpty);
      },
    );

    test('a referrer that is not final goes beside the other signals, and the '
        'stores are asked again', () async {
      const ad = {'status': 'ok', 'referrer': facebook};
      h.installReferrers = {
        'google_play': ad,
        'samsung': {'status': 'error', 'installer': true},
      };
      serve({'replayed': true});
      await launch();
      expect(claims().single['install_referrer'], facebook);
      expect(claims().single['referrer_status'], 'error');
      expect(claims().single['clipboard_url'], copied);

      h.installReferrers = {
        'google_play': ad,
        'samsung': {'status': 'ok', 'referrer': click, 'installer': true},
      };
      await h.relaunch();
      await launch();
      expect(claims().single['install_referrer'], click);
      expect(claims().single['referrer_status'], 'ok');
    });

    /// A launch whose registration is not answered until the returned call.
    Future<Future<void> Function()> launchUnanswered(
      Map<String, Object?> verdict,
    ) async {
      final held = Completer<void>();
      serve(verdict, held: held);
      final initialized = FlutterAdto().initialize(all);
      await h.settle();
      expect(h.paths, contains('POST /api/v1/app-installs'));
      return () async {
        held.complete();
        await initialized;
        await h.settle();
      };
    }

    test(
      'nothing is claimed for a consent withdrawn while the registration was '
      'out, even once given again',
      () async {
        final answer = await launchUnanswered({'replayed': true});
        await FlutterAdto().setEnabled(false);
        await FlutterAdto().setEnabled(true);
        await answer();
        expect(claims(), isEmpty);
      },
    );

    test('a referrer the stores answer with late is not claimed once consent '
        'was withdrawn, even given again', () async {
      h.pasteboardUrl = null;
      h.metaReferrer = null;
      h.installReferrersHold = Completer<void>();
      serve({});
      await FlutterAdto().initialize(
        const AdtoConfig(
          apiKey: 'adto_0123456789abcdef0123456789abcdef',
          baseUrl: 'https://api.adto.app',
          linkRootDomain: 'adto.app',
          installReferrerTimeout: Duration(milliseconds: 1),
        ),
      );
      await Future<void>.delayed(const Duration(seconds: 1));
      // The registration left without the referrer.
      final sent = h.requests.singleWhere(
        (r) => r.url.path == '/api/v1/app-installs',
      );
      expect(jsonDecode(sent.body), isNot(contains('install_referrer')));
      await FlutterAdto().setEnabled(false);
      await FlutterAdto().setEnabled(true);
      h.installReferrersHold!.complete();
      h.installReferrersHold = null;
      await h.settle();
      expect(claims(), isEmpty);
    });

    test('a link pasted after consent was given again is claimed, though the '
        'registration was sent before', () async {
      h.pasteboardUrl = null;
      final answer = await launchUnanswered({});
      await FlutterAdto().setEnabled(false);
      await FlutterAdto().setEnabled(true);
      await h.paste(copied);
      await h.settle();
      await answer();
      expect(claims(), [
        {'claim_source': 'paste_control', 'clipboard_url': copied},
      ]);
    });

    test("Meta's referrer is left out once the install is credited with "
        'it', () async {
      h.installReferrers = {
        'google_play': {'status': 'ok'},
      };
      h.pasteboardUrl = null;
      serve({
        'replayed': true,
        'matched': true,
        'match_source': 'referrer',
        'referrer_source': 'meta',
      });
      await launch();
      expect(claims(), isEmpty);
    });

    test('nothing is claimed when the server read the registration', () async {
      serve({'replayed': false});
      await launch();
      expect(claims(), isEmpty);
    });
  });

  for (final status in [200, 403, 422]) {
    test("an answer $status that is not AdTo's, such as a sign-in page, takes "
        'no event and drops none', () async {
      var signIn = true;
      h.answer =
          (r) async =>
              signIn && r.url.path == '/api/v1/events'
                  ? http.Response('<html>Sign in</html>', status)
                  : null;
      await FlutterAdto().initialize(config);
      await h.settle();
      List<Object?> sent() => [
        for (final r in h.requests)
          if (r.url.path == '/api/v1/events')
            for (final e in (jsonDecode(r.body) as Map)['events'] as List)
              (e as Map)['event_name'],
      ];
      await FlutterAdto().trackEvent('opened_cart');
      await FlutterAdto().flush();
      expect(sent(), ['opened_cart']);

      signIn = false;
      await FlutterAdto().flush();
      expect(sent(), ['opened_cart', 'opened_cart']);
      // AdTo has it now.
      await FlutterAdto().flush();
      expect(sent(), ['opened_cart', 'opened_cart']);
    });
  }

  test('a batch AdTo refuses for good is not sent again', () async {
    h.answer =
        (r) async =>
            r.url.path == '/api/v1/events'
                ? http.Response('{}', 422, headers: {'x-request-id': 'r-422'})
                : null;
    await FlutterAdto().initialize(config);
    await h.settle();
    await FlutterAdto().trackEvent('opened_cart');
    await FlutterAdto().flush();
    await FlutterAdto().flush();
    expect(
      h.requests.where((r) => r.url.path == '/api/v1/events'),
      hasLength(1),
    );
  });

  test('a failed send of events is not followed by a request for every new '
      'event', () async {
    var status = 503;
    h.answer =
        (r) async =>
            r.url.path == '/api/v1/events'
                ? http.Response('{"accepted":1}', status)
                : null;
    await FlutterAdto().initialize(config);
    await h.settle();
    int requests() =>
        h.requests.where((r) => r.url.path == '/api/v1/events').length;
    final before = requests();
    for (var i = 0; i < 60; i++) {
      await FlutterAdto().trackEvent('opened_cart');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await h.settle();
    expect(requests() - before, 1);

    status = 200;
    await FlutterAdto().flush();
    expect(requests() - before, 2);
  });

  group('a request without a connection', () {
    test(
      'getAttributionData fails with a network error whose text leaves out the request URL and the device id in it',
      () async {
        h.deviceId = 'a1b2c3d4e5f60718';
        await FlutterAdto().initialize(config);
        await h.settle();

        // A later launch holds no verdict, so the read asks the server.
        await h.relaunch();
        await FlutterAdto().initialize(config);
        await h.settle();
        Object? offline;
        h.answer = (r) async {
          if (r.url.path != '/api/v1/attribution') return null;
          throw offline = _SocketClientException(
            const SocketException(
              "Failed host lookup: 'api.adto.app'",
              osError: OSError('No address associated with hostname', 7),
            ),
            r.url,
          );
        };

        final error = await FlutterAdto().getAttributionData().then<Object?>(
          (_) => null,
          onError: (Object e) => e,
        );

        final read = h.requests.singleWhere(
          (r) => r.url.path == '/api/v1/attribution',
        );
        expect(read.url.queryParameters['device_id'], 'a1b2c3d4e5f60718');
        expect(error, isA<AdtoError>());
        final adtoError = error as AdtoError;
        expect(adtoError.type, AdtoErrorType.network);
        for (final text in [adtoError.message, adtoError.toString()]) {
          expect(text, isNot(contains('a1b2c3d4e5f60718')));
          expect(text, isNot(contains('device_id')));
          expect(text, contains("Failed host lookup: 'api.adto.app'"));
        }
        // The install retry still reads the reason from the text.
        expect(installFailureReason(adtoError), 'dns');
        // The app can still tell "no connection" by the exception itself.
        expect(adtoError.cause, same(offline));
        expect(adtoError.cause, isA<SocketException>());
      },
    );
  });

  group('a phone clock that is wrong', () {
    // The tests cannot move the phone's clock, so the server's moves: a
    // server 3 hours ahead is a phone 3 hours behind.
    const gap = Duration(hours: 3);
    const windowS = 30 * 60;
    DateTime serverNow() => DateTime.now().add(gap);
    int skewS(http.Request r) =>
        int.parse(r.headers['x-adto-timestamp']!) -
        serverNow().millisecondsSinceEpoch ~/ 1000;
    double minutesOff(Object? iso, DateTime from) =>
        DateTime.parse(iso as String).difference(from).inSeconds.abs() / 60;
    List<Map> events() => [
      for (final r in h.requests.where((r) => r.url.path == '/api/v1/events'))
        ...((jsonDecode(r.body) as Map)['events'] as List).cast<Map>(),
    ];
    http.Response refused(String code) => http.Response(
      jsonEncode({
        'error': {'code': code, 'message': 'refused', 'request_id': 'r'},
      }),
      401,
      headers: {
        'content-type': 'application/json',
        'date': HttpDate.format(serverNow()),
        'x-request-id': 'r-401',
      },
    );

    /// Answers like the server: a call outside the window that it does not
    /// serve from a wrong clock is refused with stale_timestamp. Only the
    /// refusals carry the time, so the SDK first learns it from one.
    Future<http.Response?> Function(http.Request) refuseOutsideWindow(
      List<String> paths,
    ) =>
        (r) async =>
            paths.contains(r.url.path) && skewS(r).abs() > windowS
                ? refused('stale_timestamp')
                : null;

    test(
      'signs on the server clock and sends event times on it, once an answer said the time',
      () async {
        h.serverClock = serverNow;
        h.initialLink = 'https://demo.adto.app/spring';
        await FlutterAdto().initialize(config);
        await h.settle();
        await FlutterAdto().trackEvent('cart_viewed');
        await FlutterAdto().flush();
        await h.settle();

        // The first call went out on the phone clock; every call after the
        // first answer is in the window.
        final later =
            h.requests
                .skip(1)
                .where((r) => r.headers['x-adto-timestamp'] != null)
                .toList();
        expect(later, isNotEmpty);
        for (final r in later) {
          expect(skewS(r).abs(), lessThan(windowS), reason: r.url.path);
        }
        final event = events().single;
        expect(minutesOff(event['client_timestamp'], serverNow()), lessThan(2));
        expect(minutesOff(event['open_at'], serverNow()), lessThan(2));
      },
    );

    test('a batch sent again is moved once, not once per send', () async {
      h.serverClock = serverNow;
      await FlutterAdto().initialize(config);
      await h.settle();
      var eventCalls = 0;
      h.answer = (r) async {
        if (r.url.path != '/api/v1/events' || eventCalls++ > 0) return null;
        return http.Response(
          '{"error":{"code":"unavailable","message":"down","request_id":"r"}}',
          503,
          headers: {
            'content-type': 'application/json',
            'date': HttpDate.format(serverNow()),
            'x-request-id': 'r-503',
          },
        );
      };
      await FlutterAdto().trackEvent('a');
      await FlutterAdto().flush();
      await FlutterAdto().flush();
      await h.settle();
      final sent = events();
      expect(sent, hasLength(2));
      for (final e in sent) {
        expect(minutesOff(e['client_timestamp'], serverNow()), lessThan(2));
      }
    });

    test(
      'with no time from the server, calls and event times stay on the phone clock',
      () async {
        await FlutterAdto().initialize(config);
        await h.settle();
        await FlutterAdto().trackEvent('a');
        await FlutterAdto().flush();
        await h.settle();
        for (final r in h.requests.where(
          (r) => r.headers['x-adto-timestamp'] != null,
        )) {
          expect((skewS(r) + gap.inSeconds).abs(), lessThan(60));
        }
        expect(
          minutesOff(events().single['client_timestamp'], DateTime.now()),
          lessThan(2),
        );
      },
    );

    test('a phone under a minute off keeps its own clock', () async {
      h.serverClock = () => DateTime.now().add(const Duration(seconds: 30));
      await FlutterAdto().initialize(config);
      await h.settle();
      for (final r in h.requests.where(
        (r) => r.headers['x-adto-timestamp'] != null,
      )) {
        final phoneSkew =
            int.parse(r.headers['x-adto-timestamp']!) -
            DateTime.now().millisecondsSinceEpoch ~/ 1000;
        expect(phoneSkew.abs(), lessThan(5));
      }
    });

    test(
      'a link open or click the server refused for the clock is sent once more, on its clock',
      () async {
        h.answer = refuseOutsideWindow(['/api/v1/app-opens', '/api/v1/clicks']);
        h.initialLink = 'https://demo.adto.app/spring';
        await FlutterAdto().initialize(config);
        await h.settle();
        var resent = 0;
        for (final path in ['/api/v1/app-opens', '/api/v1/clicks']) {
          final sent = h.requests.where((r) => r.url.path == path).toList();
          // Refused once at most; a call after the refusal is signed on the
          // server's time.
          expect(sent.length, inInclusiveRange(1, 2), reason: path);
          expect(skewS(sent.last).abs(), lessThan(windowS), reason: path);
          if (sent.length == 2) {
            resent++;
            expect(skewS(sent.first).abs(), greaterThan(windowS));
            expect(sent.last.body, sent.first.body);
          }
        }
        expect(resent, greaterThanOrEqualTo(1));
      },
    );

    test('another 401 is not sent again', () async {
      h.answer =
          (r) async =>
              r.url.path == '/api/v1/app-opens'
                  ? refused('invalid_signature')
                  : null;
      h.initialLink = 'https://demo.adto.app/spring';
      await FlutterAdto().initialize(config);
      await h.settle();
      expect(
        h.requests.where((r) => r.url.path == '/api/v1/app-opens'),
        hasLength(1),
      );
    });

    for (final code in [503, 401]) {
      test(
        'an install refused with $code cannot retry after opt-out',
        () async {
          final started = Completer<void>();
          final release = Completer<void>();
          h.answer = (r) async {
            if (r.url.path != '/api/v1/app-installs' || started.isCompleted) {
              return null;
            }
            started.complete();
            await release.future;
            return code == 503
                ? http.Response('busy', 503, headers: {'retry-after': '0'})
                : refused('stale_timestamp');
          };
          final init = FlutterAdto().initialize(config);
          await started.future;
          await FlutterAdto().setEnabled(false);
          release.complete();
          await init;
          expect(
            h.requests.where((r) => r.url.path == '/api/v1/app-installs'),
            hasLength(1),
          );
        },
      );
    }

    test(
      'a link open refused for the clock is not sent again once collection is off',
      () async {
        final refusal = Completer<void>();
        final turnedOff = Completer<void>();
        h.answer = (r) async {
          if (r.url.path != '/api/v1/app-opens') return null;
          refusal.complete();
          await turnedOff.future;
          return refused('stale_timestamp');
        };
        h.initialLink = 'https://demo.adto.app/spring';
        await FlutterAdto().initialize(config);
        await refusal.future;
        await FlutterAdto().setEnabled(false);
        turnedOff.complete();
        await h.settle();
        expect(
          h.requests.where((r) => r.url.path == '/api/v1/app-opens'),
          hasLength(1),
        );
      },
    );

    test(
      'resolving a link, which is unsigned, is not sent again for the clock',
      () async {
        final refusal = Completer<void>();
        final turnedOff = Completer<void>();
        h.answer = (r) async {
          if (!r.url.path.startsWith('/api/v1/resolve/')) return null;
          if (!refusal.isCompleted) refusal.complete();
          await turnedOff.future;
          return refused('stale_timestamp');
        };
        Iterable<http.Request> resolves() =>
            h.requests.where((r) => r.url.path.startsWith('/api/v1/resolve/'));
        h.initialLink = 'https://demo.adto.app/spring';
        final init = FlutterAdto().initialize(config);
        await refusal.future;
        await FlutterAdto().setEnabled(false);
        turnedOff.complete();
        await init;
        await h.settle();
        expect(resolves(), hasLength(1));

        // The app's own call, too: the server signs nothing to refuse here.
        h.requests.clear();
        await expectLater(
          FlutterAdto().resolveLink('demo', 'summer'),
          throwsA(isA<AdtoError>()),
        );
        expect(resolves(), hasLength(1));
      },
    );

    test(
      'an event keeps the clock it was recorded on when the phone clock changes before it is sent',
      () async {
        var serverAhead = Duration.zero;
        h.serverClock = () => DateTime.now().add(serverAhead);
        await FlutterAdto().initialize(config);
        await h.settle();
        await FlutterAdto().trackEvent('before_the_change');
        // The phone's clock is set three hours back; an answer tells it.
        serverAhead = gap;
        await FlutterAdto().resolveLink('demo', 'spring');
        await FlutterAdto().flush();
        await h.settle();
        expect(
          minutesOff(events().single['client_timestamp'], DateTime.now()),
          lessThan(2),
        );
        expect(
          events().single.keys.where((k) => '$k'.startsWith('_')),
          isEmpty,
        );
      },
    );

    test('the ping day saved is the server day its answer told', () async {
      const dayAhead = Duration(hours: 24);
      h.deviceId = 'android-id-1';
      h.answer =
          (r) async =>
              r.url.path == '/api/v1/device-ping'
                  ? http.Response(
                    '{"ok":true}',
                    200,
                    headers: {
                      'content-type': 'application/json',
                      'date': HttpDate.format(DateTime.now().add(dayAhead)),
                      'x-request-id': 'r-ping',
                    },
                  )
                  : null;
      await FlutterAdto().initialize(config);
      await h.settle();
      expect(h.paths, contains('POST /api/v1/device-ping'));
      expect(SdkStateStore().pingDay, utcDay(DateTime.now().add(dayAhead)));
    });

    test(
      'an event batch refused for the clock waits for the next send',
      () async {
        await FlutterAdto().initialize(config);
        await h.settle();
        h.answer = refuseOutsideWindow(['/api/v1/events']);
        await FlutterAdto().trackEvent('a');
        await FlutterAdto().flush();
        await h.settle();
        expect(
          h.requests.where((r) => r.url.path == '/api/v1/events'),
          hasLength(1),
        );
        // The refusal said the time: the next send is on it, times and all.
        await FlutterAdto().flush();
        await h.settle();
        final sent =
            h.requests.where((r) => r.url.path == '/api/v1/events').toList();
        expect(sent, hasLength(2));
        expect(skewS(sent.last).abs(), lessThan(windowS));
        expect(
          minutesOff(events().last['client_timestamp'], serverNow()),
          lessThan(2),
        );
      },
    );
  });
}

/// What package:http's IOClient throws when the phone has no connection: a
/// ClientException that is also the SocketException, whose text ends with
/// the request URL.
class _SocketClientException extends http.ClientException
    implements SocketException {
  _SocketClientException(this.socketError, Uri url)
    : super(socketError.message, url);

  final SocketException socketError;

  @override
  InternetAddress? get address => socketError.address;

  @override
  OSError? get osError => socketError.osError;

  @override
  int? get port => socketError.port;

  @override
  String toString() => 'ClientException with $socketError, uri=$uri';
}
