import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:app_links/app_links.dart';
import 'package:flutter/foundation.dart' show kReleaseMode, visibleForTesting;
import 'package:flutter/widgets.dart'
    show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:rxdart/rxdart.dart';

import '../flutter_adto.dart';
import 'services/ad_report_endpoint.dart';
import 'services/device_hardware_service.dart';
import 'services/device_identity_service.dart';
import 'services/device_service.dart';
import 'services/device_settings_service.dart';
import 'services/event_metadata.dart';
import 'services/event_queue_service.dart';
import 'services/identifier_channel.dart';
import 'services/install_classifier.dart';
import 'services/install_device_reads.dart';
import 'services/install_failure.dart';
import 'services/install_referrer_service.dart';
import 'services/install_state_store.dart';
import 'services/link_deduper.dart';
import 'services/link_filter.dart';
import 'services/network_service.dart';
import 'services/pasteboard_gate.dart';
import 'services/platform_version.dart';
import 'services/retry_policy.dart';
import 'services/screen_params.dart';
import 'services/sdk_signature.dart';
import 'services/sdk_config_store.dart';
import 'services/sdk_state_store.dart';
import 'services/server_clock.dart';
import 'services/transport_error.dart';
import 'version.dart';

/// Implementation of Flutter AdTo plugin
///
/// This class provides functionality similar to Firebase Dynamic Links
/// but uses your own AdTo backend. Dart throughout, with one native
/// touchpoint (the identifier channel): the install-referrer readers, the
/// backup-excluded storage location, package provenance, the pasteboard
/// and the launch intent — everything the install registration needs for
/// deterministic attribution.
final class FlutterAdtoImpl implements FlutterAdto {
  static FlutterAdtoImpl _instance = FlutterAdtoImpl._internal();

  /// Singleton instance
  static FlutterAdtoImpl get instance => _instance;

  /// Private constructor
  FlutterAdtoImpl._internal({http.Client? httpClient})
    : _httpClient = ServerClockClient(httpClient ?? http.Client());

  /// Tests: replace the singleton with a fresh SDK object (dispose() closes
  /// its streams for good) that sends every request through [httpClient].
  /// `FlutterAdto()` returns the new instance from then on.
  @visibleForTesting
  static FlutterAdtoImpl resetForTest({http.Client? httpClient}) {
    // The replaced SDK must not retry an install into the next test, nor
    // keep listening for links.
    _instance._stopInstallRetries();
    unawaited(_instance._linkSubscription?.cancel());
    _instance._stopWatchingResume();
    installRetryWaits = _defaultInstallRetryWaits;
    installRetrySpacing = _defaultInstallRetrySpacing;
    return _instance = FlutterAdtoImpl._internal(httpClient: httpClient);
  }

  /// In-session install retries. After a try that failed for a reason that
  /// may pass (no connection, a timeout, a 5xx), the next try waits this
  /// long; the last wait repeats while the app runs.
  static const _defaultInstallRetryWaits = [
    Duration(seconds: 30),
    Duration(minutes: 2),
    Duration(minutes: 5),
    Duration(minutes: 10),
  ];
  @visibleForTesting
  static List<Duration> installRetryWaits = _defaultInstallRetryWaits;

  /// The least time between a try's end and a retry that the app coming
  /// back, or an event batch that went through, starts early.
  static const _defaultInstallRetrySpacing = Duration(seconds: 30);
  @visibleForTesting
  static Duration installRetrySpacing = _defaultInstallRetrySpacing;

  /// How long an event batch with no install id waits for an install try,
  /// so it can carry the id. The longest try ends within a minute; the
  /// batch goes anyway after this.
  static const Duration _eventsWaitForInstall = Duration(seconds: 45);

  /// Tests run on the host: true stands in for iOS in the first-launch
  /// pasteboard read, the text size, the install dates and the Apple Ads
  /// token, so the harness can drive them.
  @visibleForTesting
  static bool? debugIsIOS;
  static bool get _isIOS => debugIsIOS ?? Platform.isIOS;

  /// Stands in for the iOS version in a test ("Version 16.5 (Build …)").
  @visibleForTesting
  static String? debugOsVersion;

  /// Tests run on the host: true stands in for Android wherever the SDK
  /// asks [_isAndroid].
  @visibleForTesting
  static bool? debugIsAndroid;
  static bool get _isAndroid => debugIsAndroid ?? Platform.isAndroid;

  /// App links instance for handling deep links
  final _appLinks = AppLinks();

  /// Configuration
  AdtoConfig? _config;

  late final _linkClickController = StreamController<AdtoLinkClick>.broadcast(
    // Delivered in a microtask, so a listener that cancels at once does not
    // take the click with it.
    onListen: () => scheduleMicrotask(_deliverHeldClick),
  );

  /// Every incoming link is numbered as it arrives, before anything waits:
  /// the most recent link is the highest number, however long each one
  /// takes to resolve.
  int _linkArrivals = 0;

  /// The number of the launch link, taken before the SDK listens for links.
  int _launchArrival = 0;

  /// The highest number delivered to a listener, held, or handed to the
  /// app. Nothing older is held after it.
  int _newestArrival = 0;

  /// The latest click nobody was listening for: the click, its arrival
  /// number and when it was held.
  (AdtoLinkClick, int, DateTime)? _heldClick;
  static const _holdDuration = Duration(seconds: 60);

  @visibleForTesting
  AdtoLinkClick? get debugHeldClick => _heldClick?.$1;

  // getInitialLink can return before ordered delivery reaches this click.
  // Mark the object without retaining it or suppressing a later tap on the URL.
  final _readByApp = Expando<bool>();

  /// Set as soon as dispose() starts: a link still resolving is then neither
  /// held nor delivered.
  bool _disposed = false;

  // Use the device clock like the deduper. A server clock correction
  // during initialization must not change how long a click is held.
  @visibleForTesting
  DateTime Function() linkNow = DateTime.now;

  /// BehaviorSubject for app install events - automatically handles late subscribers
  final _appInstallSubject = BehaviorSubject<AdtoAppInstallResponse>();

  /// The HTTP client every request goes through: it learns the server's time from the
  /// answers and sends a call refused for the phone's clock once more.
  final ServerClockClient _httpClient;

  /// The server's time as the API's answers tell it: what calls are signed on.
  ServerClock get _serverClock => _httpClient.clock;

  /// Device service for collecting device information
  final _deviceService = DeviceService();

  /// Device data tier, entirely behind AdtoCollection.deviceTier
  /// (AdtoConfig.collect): first-party identifier, hardware,
  /// network/carrier, display and accessibility settings. All best-effort;
  /// nothing here blocks attribution.
  final _deviceIdentityService = DeviceIdentityService();
  final _deviceHardwareService = DeviceHardwareService();
  final _deviceSettingsService = DeviceSettingsService();
  final _networkService = NetworkService();
  final _identifierChannel = IdentifierChannel();
  final _sdkConfig = SdkConfigStore();

  /// The OEM store referrers: AdtoConfig.collect, else the
  /// dashboard, else on.
  bool _oemStoreReferrers(AdtoConfig config) =>
      config.oemReferrersSetting ??
      _sdkConfig.config?.oemStoreReferrers ??
      true;

  /// The first-launch pasteboard read: AdtoConfig.collect, else the
  /// dashboard, else the platform default.
  bool _readClipboard(AdtoConfig config) => AdtoConfig.resolveReadClipboard(
    config.pasteboardSetting ?? _sdkConfig.config?.readClipboardOnInstall,
    isIOS: _isIOS,
  );

  /// The Apple Ads token: AdtoConfig.collect, else the dashboard, else on.
  /// Only iOS has one.
  bool _wantsAppleAdsToken(AdtoConfig config) =>
      _isIOS &&
      (config.appleSearchAdsTokenSetting ??
          _sdkConfig.config?.appleAdsToken ??
          true);

  /// The Apple Ads token when it is ready in time, else null. Only for a try
  /// or a launch that wants it ([_wantsAppleAdsToken]).
  ///
  /// An app that names the token in AdtoConfig.collect gets it for every
  /// install. By default it is only for [state]s with [InstallState.asaOwed]:
  /// a phone that had the app before sends nothing. And on the iOS versions
  /// where a read resets the conversion values that the app or another SDK has
  /// set by then, only the first try of such an install reads it.
  Future<String?> _readAppleAdsToken(AdtoConfig config, InstallState state) {
    if (config.appleSearchAdsTokenSetting == null) {
      final isFirstTry =
          state.status == InstallStatus.pending && state.attempt == 1;
      if (!state.asaOwed ||
          (!isFirstTry &&
              attributionTokenResetsConversionValues(
                debugOsVersion ?? Platform.operatingSystemVersion,
              ))) {
        return Future.value();
      }
    }
    return _guard(
      () => _identifierChannel.getAttributionToken(),
      timeout: _asaTimeout,
    );
  }

  /// The advertising id from the host's provider, or null. A limited
  /// id is never sent; only the limited flag is. A blank id or one of zeros is
  /// what a platform gives when the user allows none, so it counts as limited.
  Future<AdtoAdvertisingId?> _readAdvertisingId(AdtoConfig config) async {
    final provider = config.advertisingIdProvider;
    if (provider == null || !config.collectsAdId) return null;
    final read = await _guard(provider);
    final id = read?.id?.trim();
    if (read == null || id == null) return read;
    return RegExp(r'^[0-]*$').hasMatch(id)
        ? const AdtoAdvertisingId(limited: true)
        : AdtoAdvertisingId(id: id, limited: read.limited);
  }

  /// One random id per process, stamped on every event.
  final String _sessionId = uuidV4();
  late final _pasteboard = PasteboardGate(
    changeCount: _identifierChannel.pasteboardChangeCount,
    clear: _identifierChannel.clearPasteboard,
  );

  /// install sentinel v2, the multi-store referrer reader and the
  /// link-open deduper.
  final _installState = InstallStateStore();
  final _installReferrerService = InstallReferrerService();
  final _linkDeduper = LinkDeduper();

  /// Hardware info from the install flow, reused by later click logging.
  DeviceHardwareInfo? _cachedHardware;

  bool _initialized = false;
  StreamSubscription<Uri>? _linkSubscription;

  /// Links the stream delivered before the cold-start link was handled,
  /// handled in order right after it; null once links are handled as
  /// they arrive.
  List<(Uri, DateTime, int)>? _earlyLinks;
  Completer<void>? _linksReady;
  Future<void> _linkDelivery = Future.value();
  StreamSubscription<String>? _pasteControlSubscription;

  /// In-flight or completed initialize() call. Assigned before the first
  /// await so concurrent initialize() calls share one initialization.
  Future<void>? _initFuture;

  /// The install try in flight, or the finished one once the install is
  /// settled (registered, or given up). Assigned before the first await so
  /// two tries never run at once; cleared after a try that may be retried.
  Future<void>? _installTrackingFuture;

  /// Whether a later try in this session may help: the last one failed for
  /// a reason that may pass, or met another try's claim.
  bool _installRetryable = false;

  /// The next timed retry, and when it is due.
  Timer? _installRetryTimer;
  DateTime? _installRetryAt;

  /// Timed retries scheduled in this session: picks the wait.
  int _installRetries = 0;

  /// When the last install try in this session ended, and why it failed
  /// (null when it did not fail).
  DateTime? _installTryEndedAt;
  String? _installLastFailure;

  /// The first-launch pasteboard read, once per process: a retry in the
  /// same session reuses it instead of reading (and on iOS asking) again.
  Future<({_PastedLink? read, Future<_PastedLink?>? late})>? _clipboardRead;

  /// Tries a failed install again, and reads an unreadable state again,
  /// when the app comes back.
  late final _resumeObserver = _ResumeObserver(_onResume);

  /// Post-install telemetry: durable event queue + persisted SDK
  /// state (customer id / opt-out). Events batch to POST /api/v1/events.
  final _eventQueue = EventQueueService();
  final _sdkState = SdkStateStore();

  /// Anchors stamped onto event batches: the install verdict's id and the
  /// device id (with the device tier). Cached from the install flow.
  String? _lastInstallId;
  String? _lastDeviceId;

  /// The install was registered by THIS process (so in-process late signals
  /// — a referrer or pasteboard value that arrived after the POST — are
  /// delivered by their own futures, not by the launch-time re-read).
  bool _registeredThisProcess = false;

  /// A paste-control link (with its read's mark) that arrived before the
  /// install id existed.
  ({_PastedLink link, int generation})? _pendingPaste;

  /// Android: the launch came from recents (stale intent data) and the
  /// intent's referrer package.
  bool _launchedFromHistory = false;

  /// Product User-Agent for SDK API calls: "`AdtoSDK/<version> (android)`".
  /// A bare platform name was sent before; the product token makes SDK
  /// traffic identifiable server-side without fingerprinting headers.
  String get _sdkUserAgent =>
      'AdtoSDK/$packageVersion (${Platform.operatingSystem})';

  /// Ceiling for SDK telemetry calls: attribution must never hang
  /// the host app on a dead connection.
  static const Duration _httpTimeout = Duration(seconds: 30);

  /// Budgets. Auxiliary reads (network, WebView UA, Meta IPC, launch info,
  /// install dates; the device id and hardware too, which on Android get
  /// the install referrer's longer wait) each get 1.5 s and run
  /// concurrently (Branch waits 0.5 s for third-party signals, Adjust caps
  /// the OEM readers at 2–3 s); the AdServices token 0.5 s (Branch's
  /// dispatch_group_wait); the pasteboard read longer because on iOS 16+ it
  /// waits for the user to answer the system alert (natively off the main
  /// thread, so nothing else waits with it).
  static const Duration _auxTimeout = Duration(milliseconds: 1500);

  /// The Info.plist is in memory already, so its read never needs longer.
  static const Duration _infoPlistTimeout = Duration(milliseconds: 500);
  static const Duration _asaTimeout = Duration(milliseconds: 500);
  static const Duration _pasteboardTimeout = Duration(seconds: 6);

  /// How long a launch with no cached app settings waits for them before
  /// registering the install. That launch is usually the first, on a cold
  /// connection: one request with DNS, connect and TLS measured about 2 s.
  static const Duration _settingsWait = Duration(milliseconds: 2500);

  /// How long an incoming link waits for its resolution before it reaches
  /// `onLinkClick` without one. The person who tapped it is looking at the
  /// app's launch screen meanwhile. One small public GET on a cold
  /// connection measured about 2 s (see [_settingsWait]); 4 s leaves room
  /// for a slow network that answers, while a connection that never
  /// answers (a captive portal, a dead proxy) costs 4 s, not the 30 s of
  /// [_httpTimeout]. The app can still call `resolveLink` itself.
  static const Duration _linkResolveTimeout = Duration(seconds: 4);

  /// Install POST: two in-process attempts, 15 s each (Branch 5.5 s × 3,
  /// Adjust 60 s with a persisted queue); a Retry-After longer than this
  /// defers to the next launch instead of blocking initialize().
  static const Duration _installPostTimeout = Duration(seconds: 15);
  static const int _installPostAttempts = 2;
  static const Duration _maxInProcessRetryAfter = Duration(seconds: 10);

  /// Auth + signature headers for any authenticated /api/v1 call.
  /// GETs sign the empty body; POST/PUT bodies must be the exact string
  /// signed here — build the body first, then the headers.
  Map<String, String> _authHeaders(String rawBody, {bool jsonBody = true}) => {
    if (jsonBody) 'Content-Type': 'application/json',
    'Authorization': 'Bearer ${_config!.apiKey}',
    // The SDK build, stored on installs, events and clicks so the operator
    // sees which versions are still in the wild.
    'x-adto-sdk': sdkIdentity,
    ...sdkSignatureHeaders(_config!.apiKey, rawBody, now: _serverClock.now()),
  };

  /// A signed call, sent once more on the server's time after a clock
  /// refusal (sendSigned).
  Future<http.Response> _signedCall(
    Future<http.Response> Function() send, {
    required Duration timeout,
    bool Function()? stillWanted,
  }) => sendSigned(
    _serverClock,
    send,
    timeout: timeout,
    stillWanted: stillWanted,
  );

  void _log(String message) {
    if (_config?.enableDebugLogging == true) {
      // ignore: avoid_print
      print(message);
    }
  }

  /// One best-effort read with a deadline: null on timeout or any error.
  Future<T?> _guard<T>(
    Future<T?> Function() read, {
    Duration timeout = _auxTimeout,
  }) async {
    try {
      return await read().timeout(timeout);
    } catch (_) {
      return null;
    }
  }

  @override
  /// Initialize the plugin with configuration
  Future<void> initialize(AdtoConfig config) async {
    if (_initialized) {
      throw AdtoError.configError('FlutterAdto is already initialized');
    }

    // A failed initialization (including fast synchronous config errors —
    // the reset inside _doInitialize's catch loses the race with the ??=
    // assignment) must leave _initFuture null so a corrected config can
    // retry without an app restart.
    if (_initFuture == null) {
      _initFuture = _doInitialize(config).then(
        (value) {},
        onError: (Object error) {
          _initFuture = null;
          throw error;
        },
      );
    }
    return _initFuture;
  }

  Future<void> _doInitialize(AdtoConfig config) async {
    _config = config;
    // Listen before the first await: a link that arrives while the
    // settings load must not be lost (a broadcast stream drops events
    // nobody listens to). It waits until the cold-start link is handled.
    _listenForLinks();

    try {
      // Persisted customer id / opt-out / install id must be in memory
      // before anything reads them (app-open reports, events, telemetry).
      await _sdkState.load();
      // Until the app chooses with setEnabled, the config decides.
      _sdkState.defaultEnabled = config.enabled;
      if (_sdkState.unreadable) {
        // It may be a denial: send nothing, and keep what is on disk for a
        // read that succeeds. Printed with debug logging off too: an app that
        // collects nothing needs to know why.
        // ignore: avoid_print
        print(
          _sdkState.corrupt
              ? 'Warning: the saved AdTo collection choice is corrupt. '
                  'Collection is off until setEnabled is called.'
              : 'Warning: the saved AdTo collection choice could not be read. '
                  'Collection is off until it can be read or setEnabled is '
                  'called.',
        );
      } else if (_sdkState.denied) {
        // The denial is already durable. Discard interrupted or legacy
        // queues unread, before telemetry or any app calls can start.
        await _eventQueue.clear();
        await _sdkState.clearLegacyContext();
      }

      // Initialized before the app links are set up: the cold-start link is
      // handled inside _setupAppLinks and must not be rejected as "not
      // initialized" (and must be able to log its click).
      _initialized = true;
      _watchResume();

      // The app's settings from the dashboard (Facebook App ID, OEM
      // referrers, the pasteboard read) before the install registration
      // reads them. A fresh cache costs nothing; without one the first
      // launch waits at most 2.5 s while the request runs on and is cached
      // when it lands; a stale one is refreshed in the background.
      await _loadSdkConfig();

      // Post-install telemetry: resume the event queue (unless opted out)
      // and fire the DAU/retention device ping.
      await _startTelemetry();

      // URLs the native UIPasteControl hands us (iOS 16+).
      _pasteControlSubscription ??= _identifierChannel.onPasteControlUrl.listen(
        _onPasteControlUrl,
      );

      // The cold-start link and the install registration run CONCURRENTLY:
      // the install POST used to wait behind getInitialLink + a 30 s
      // resolve. Branch puts the install request at the head of
      // its queue; nothing may delay it.
      await Future.wait([_setupAppLinks(), _trackAppInstallIfNeeded()]);

      // Later launches: re-read a referrer that was not definitive, fetch
      // the AdServices token that was not ready — background, never awaited.
      unawaited(_maybeLateClaim());

      _log('FlutterAdto v$packageVersion initialized successfully');
    } catch (e) {
      // Allow the caller to retry a failed initialize()
      _initialized = false;
      _initFuture = null;
      unawaited(_linkSubscription?.cancel());
      _linkSubscription = null;
      _earlyLinks = null;
      _linksReady?.complete();
      _linksReady = null;
      throw AdtoError.configError('Failed to initialize: $e');
    }
  }

  // ============================================================
  // Deep links
  // ============================================================

  /// A link reached the app: nothing that arrived before it is held on.
  void _passArrival(int arrival) {
    if (arrival <= _newestArrival) return;
    _newestArrival = arrival;
    final held = _heldClick;
    if (held != null && held.$2 < arrival) _heldClick = null;
  }

  /// Give [click] to the listeners. With none, keep it for the first one,
  /// unless [hold] is false, it is an error, a newer link came first or the
  /// app already read it.
  void _emitLinkClick(AdtoLinkClick click, {int? arrival, bool hold = true}) {
    if (_disposed || _linkClickController.isClosed) return;
    final number = click.error == null ? arrival : null;
    if (_linkClickController.hasListener) {
      if (number != null) _passArrival(number);
      _linkClickController.add(click);
      return;
    }
    if (!hold || number == null || number < _newestArrival) return;
    _passArrival(number);
    _heldClick = _readByApp[click] == true ? null : (click, number, linkNow());
  }

  void _deliverHeldClick() {
    final held = _heldClick;
    // Without a listener it stays held for the next first one.
    if (held == null || !_linkClickController.hasListener) return;
    _heldClick = null;
    final (click, _, heldAt) = held;
    if (linkNow().difference(heldAt) < _holdDuration) {
      _linkClickController.add(click);
    }
  }

  /// Subscribe to the links that open the running app. Until
  /// [_setupAppLinks] has handled the cold-start link they are kept in
  /// [_earlyLinks]; app_links also replays the launch link here, which the
  /// deduper folds into the cold-start one.
  void _listenForLinks() {
    unawaited(_linkSubscription?.cancel());
    _launchArrival = ++_linkArrivals;
    _earlyLinks = [];
    _linksReady = Completer<void>();
    _linkSubscription = _appLinks.uriLinkStream.listen(
      (uri) {
        final arrival = ++_linkArrivals;
        final early = _earlyLinks;
        if (early != null) {
          early.add((uri, DateTime.now(), arrival));
          return;
        }
        _deliverLink(uri, initial: false, arrival: arrival);
      },
      onError: (error) {
        final linkClick = AdtoLinkClick(
          originalUrl: 'unknown',
          slug: 'unknown',
          username: 'unknown',
          error: AdtoError.linkError('Failed to process link: $error'),
          receivedAt: DateTime.now(),
        );
        _emitLinkClick(linkClick);
      },
    );
  }

  /// Start resolution immediately. Only emission waits for earlier links,
  /// so a slow launch link cannot route the app back after a later tap.
  /// Returns the click under way and its arrival number: a repeat keeps the
  /// first one's.
  (Future<AdtoLinkClick>, int)? _deliverLink(
    Uri uri, {
    required bool initial,
    required int arrival,
    DateTime? receivedAt,
  }) {
    if (!_initialized) return null;
    try {
      if (isSensitiveUrl(uri)) return null;
    } on FormatException {
      // Invalid UTF-8 in the query cannot be checked for auth tokens.
      return null;
    }
    final (processing, number, duplicate) = _processOnce(
      uri,
      initial: initial,
      arrival: arrival,
      receivedAt: receivedAt,
    );
    if (duplicate) return (processing, number);
    final previous = _linkDelivery;
    _linkDelivery = processing.then(
      (click) async {
        await previous;
        _emitLinkClick(click, arrival: number);
      },
      onError: (Object error) async {
        await previous;
        _log('Link not delivered: $error');
        _emitLinkClick(
          AdtoLinkClick(
            originalUrl: uri.toString(),
            slug: 'unknown',
            username: 'unknown',
            error: AdtoError.linkError('Failed to process link: $error'),
            receivedAt: receivedAt ?? DateTime.now(),
          ),
        );
      },
    );
    return (processing, number);
  }

  /// Handle the cold-start link, then the links that arrived meanwhile.
  /// Returns once each has started (its click and open are under way); it
  /// does not wait for any link to be resolved, so initialize() doesn't
  /// either.
  Future<void> _setupAppLinks() async {
    try {
      if (_isAndroid) {
        // Branch's FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY guard: a task
        // re-launched from recents replays the original intent (and its
        // link) — not a new open, so neither logged nor emitted.
        final launch = await _guard(() => _identifierChannel.getLaunchInfo());
        _launchedFromHistory = launch?.fromHistory ?? false;
      }
      // A stalled platform call must not hold every stream link forever.
      // Still handle a late response if the stream did not replay it.
      await _appLinks
          .getInitialLink()
          .then(_onInitialLink)
          .timeout(_auxTimeout);
    } catch (e) {
      _log('No initial link found: $e');
    } finally {
      final early = _earlyLinks ?? const [];
      _earlyLinks = null;
      for (final (uri, at, arrival) in early) {
        _deliverLink(uri, initial: false, arrival: arrival, receivedAt: at);
      }
      _linksReady?.complete();
      _linksReady = null;
    }
  }

  void _onInitialLink(Uri? uri) {
    if (uri == null || !_initialized) return;
    if (_launchedFromHistory) {
      _linkDeduper.shouldProcess(uri.toString(), initial: true);
      _log('Initial link ignored: launched from history');
      return;
    }
    final replay = _earlyLinks?.where((entry) => entry.$1 == uri).firstOrNull;
    _deliverLink(
      uri,
      initial: true,
      arrival: _launchArrival,
      receivedAt: replay?.$2,
    );
  }

  @override
  Future<AdtoLinkClick?> handleUrl(String url) async {
    _ensureInitialized();
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !uri.hasScheme) return null;
    if (isSensitiveUrl(uri)) {
      _log('handleUrl: ignoring a sensitive URL (auth callback)');
      return null;
    }
    if (_parseAdtoUrl(uri) == null) return null;
    final arrival = ++_linkArrivals;
    final (processing, _, duplicate) = _processOnce(
      uri,
      initial: false,
      arrival: arrival,
      inApp: true,
    );
    // Reserve a place before resolution, while the caller can still get
    // its result independently of earlier links.
    if (!duplicate) {
      final previous = _linkDelivery;
      _linkDelivery = processing.then((click) async {
        final listening = _linkClickController.hasListener;
        await previous;
        if (listening) _emitLinkClick(click, arrival: arrival, hold: false);
      }, onError: (Object error) => previous);
    }
    final click = await processing;
    if (click.error == null) _passArrival(arrival);
    return click;
  }

  /// Results of the links processed in this process, so a repeat delivery
  /// (the cold-start URL on both entry points, a host app calling
  /// [getInitialLink] later) resolves to the same click object.
  final Map<String, (Future<AdtoLinkClick>, int)> _linkResults = {};
  static const int _maxLinkResults = 50;

  /// The processing of [uri], its arrival number, and whether it was
  /// already underway. Cold
  /// starts deliver the same link on both getInitialLink and uriLinkStream
  /// (and again whenever the host app calls [getInitialLink]): the deduper
  /// consumes the cold-start URL once per process and folds echoes inside
  /// a short window (LinkDeduper), so the click and the open are
  /// logged once and [onLinkClick] emits once.
  (Future<AdtoLinkClick>, int, bool) _processOnce(
    Uri uri, {
    required bool initial,
    required int arrival,
    DateTime? receivedAt,
    bool inApp = false,
  }) {
    final key = uri.toString();
    if (!_linkDeduper.shouldProcess(
      key,
      initial: initial,
      inApp: inApp,
      now: linkNow(),
    )) {
      final seen = _linkResults[key];
      if (seen != null) return (seen.$1, seen.$2, true);
      // Consumed earlier but evicted from the result cache — still a repeat.
      final parsed = _parseAdtoUrl(uri);
      return (
        Future.value(
          AdtoLinkClick(
            originalUrl: key,
            slug: parsed?['slug'] ?? 'unknown',
            username: parsed?['username'] ?? 'unknown',
            receivedAt: DateTime.now(),
            inApp: inApp,
          ),
        ),
        arrival,
        true,
      );
    }
    final processing = _processAdtoLink(
      uri,
      arrival: arrival,
      inApp: inApp,
      receivedAt: receivedAt ?? DateTime.now(),
    );
    _linkResults[key] = (processing, arrival);
    while (_linkResults.length > _maxLinkResults) {
      _linkResults.remove(_linkResults.keys.first);
    }
    return (processing, arrival, false);
  }

  /// Process an AdTo link using pure Dart URL parsing
  Future<AdtoLinkClick> _processAdtoLink(
    Uri uri, {
    required int arrival,
    required bool inApp,
    required DateTime receivedAt,
  }) async {
    final originalUrl = uri.toString();

    // Parse username and slug using pure Dart
    final parseResult = _parseAdtoUrl(uri);
    if (parseResult == null) {
      return AdtoLinkClick(
        originalUrl: originalUrl,
        slug: 'unknown',
        username: 'unknown',
        error: AdtoError.linkError('Invalid AdTo URL format'),
        receivedAt: receivedAt,
      );
    }

    var username = parseResult['username']!;
    final slug = parseResult['slug']!;
    final bouncedClickId = validClickId(uri.queryParameters['adto_click']);

    // A launch or stream link can wait in startup buffers across an
    // opt-out. Keep routing it, but never revive its report.
    if (!_sdkState.enabled || arrival <= _discardReportsThrough) {
      if (!_sdkState.denied && arrival > _discardReportsThrough) {
        _parkLink(
          _ParkedLink(
            uri: uri,
            username: username,
            slug: slug,
            clickId: bouncedClickId,
            receivedAt: receivedAt,
            inApp: inApp,
            generation: _consentGeneration,
          ),
        );
      }
      return AdtoLinkClick(
        originalUrl: originalUrl,
        slug: slug,
        username: username,
        inApp: inApp,
        receivedAt: receivedAt,
      );
    }

    // A custom-domain link before the server named the account. The
    // click and the open still count (the server scopes them by key and
    // slug); only resolving needs the username.
    final generation = _consentGeneration;
    final watch = Stopwatch()..start();
    if (username.isEmpty) {
      username = await _guard(_accountUsername) ?? '';
      if (!_canSend(generation)) {
        return AdtoLinkClick(
          originalUrl: originalUrl,
          slug: slug,
          username: username,
          inApp: inApp,
          receivedAt: receivedAt,
        );
      }
    }

    _log('Processing AdTo link: username=$username, slug=$slug');

    // Log the click and the warm open in the background (fire-and-forget),
    // independent of resolving: the backend checks the slug itself.
    // adto_click carries the web click id from an intent:// bounce so the
    // backend converts the existing web row instead of inserting a second.
    _reportLink(username, slug, uri, bouncedClickId, receivedAt, inApp: inApp);

    // Try to resolve link details from backend
    AdtoLinkResolution? linkResolution;
    try {
      if (username.isEmpty) {
        throw StateError(
          'the account of a custom-domain link is not known yet',
        );
      }
      linkResolution = await _resolveLink(
        username,
        slug,
        timeout: _linkResolveTimeout - watch.elapsed,
      );
      _log(
        'Link resolved: ${linkResolution.type} link targeting ${linkResolution.target}',
      );
    } catch (e) {
      _log('Failed to resolve link details: $e');
      // Continue without link details - not a fatal error
    }

    return AdtoLinkClick(
      originalUrl: originalUrl,
      slug: slug,
      username: username,
      linkResolution: linkResolution,
      inApp: inApp,
      receivedAt: receivedAt,
    );
  }

  /// The click (unless tapped inside the app) and the open of a link.
  void _reportLink(
    String username,
    String slug,
    Uri uri,
    String? clickId,
    DateTime receivedAt, {
    required bool inApp,
  }) {
    // A link tapped inside the app counts as an open, not a click.
    if (!inApp) {
      _logMobileClick(
        username,
        slug,
        uri,
        clickId: clickId,
        receivedAt: receivedAt,
      ).catchError((error) {
        _log('Failed to log mobile click: $error');
      });
    }
    unawaited(
      _reportAppOpen(username, slug, clickId: clickId, openedAt: receivedAt),
    );
  }

  /// Link reports held before the first choice, replayed by
  /// setEnabled(true); a setEnabled(false) in between drops them.
  final List<_ParkedLink> _parkedLinks = [];
  int _consentGeneration = 0;
  int _discardReportsThrough = 0;
  static const int _maxParkedLinks = 10;

  bool _canSend(int generation) =>
      _sdkState.enabled && generation == _consentGeneration;

  void _parkLink(_ParkedLink link) {
    _parkedLinks.add(link);
    while (_parkedLinks.length > _maxParkedLinks) {
      _parkedLinks.removeAt(0);
    }
  }

  Future<void> _replayParkedLinks() async {
    final parked = List.of(_parkedLinks);
    _parkedLinks.clear();
    for (final p in parked) {
      if (!_canSend(p.generation)) return;
      final username =
          p.username.isEmpty ? await _accountUsername() ?? '' : p.username;
      if (!_canSend(p.generation)) return;
      _reportLink(
        username,
        p.slug,
        p.uri,
        p.clickId,
        p.receivedAt,
        inApp: p.inApp,
      );
    }
  }

  /// Parse AdTo URL using pure Dart
  Map<String, String>? _parseAdtoUrl(Uri uri) => parseAdtoUrl(
    uri,
    _config!.effectiveBaseUrl,
    linkRootDomain: _config!.effectiveLinkRootDomain,
    // The custom domains the app lists, and the one the server names.
    linkDomains: [..._config!.linkDomains, ...?_sdkConfig.config?.linkHosts],
    username: _sdkConfig.config?.username,
  );

  /// The account a custom-domain link belongs to (this key's own):
  /// from the cached server settings, else fetched now, bounded.
  Future<String?> _accountUsername() async {
    final cached = _sdkConfig.config?.username;
    if (cached != null && cached.isNotEmpty) return cached;
    final fetched = await _fetchSdkConfig(
      timeout: const Duration(milliseconds: 1500),
    );
    return fetched?.username;
  }

  // ============================================================
  // HTTP
  // ============================================================

  /// One v1 API call: JSON in and out, the SDK User-Agent, a timeout, and
  /// errors decoded even when the body isn't JSON (e.g. a Cloudflare 5xx
  /// page). [auth] signs the request with the API key; resolve is public.
  /// A `Retry-After` header on an error rides the AdtoError details as
  /// `retry_after_ms` so the install transport can honour it.
  Future<dynamic> _api(
    String method,
    String path, {
    Object? body,
    int expect = 200,
    int? orStatus,
    bool auth = true,
    bool Function()? stillWanted,
    Duration timeout = _httpTimeout,
    required String failure,
  }) async {
    _ensureInitialized();
    final uri = Uri.parse('${_config!.effectiveBaseUrl}$path');
    // Signed on each send, so a send again after a clock refusal is too. A
    // [body] that is a function is made anew for it.
    Future<http.Response> send() {
      final json = body is Map<String, dynamic> Function() ? body() : body;
      final raw = json == null ? '' : jsonEncode(json);
      final headers = <String, String>{
        if (auth) ..._authHeaders(raw, jsonBody: body != null),
        if (!auth && body != null) 'Content-Type': 'application/json',
        'User-Agent': _sdkUserAgent,
      };
      return switch (method) {
        'GET' => _httpClient.get(uri, headers: headers),
        'POST' => _httpClient.post(uri, headers: headers, body: raw),
        'PUT' => _httpClient.put(uri, headers: headers, body: raw),
        'DELETE' => _httpClient.delete(uri, headers: headers),
        _ => throw ArgumentError(method),
      };
    }

    final http.Response response;
    try {
      // An unsigned call carries no time of the phone's: no clock retry.
      response =
          auth
              ? await _signedCall(
                send,
                timeout: timeout,
                stillWanted: stillWanted,
              )
              : await send().timeout(timeout);
    } on TimeoutException catch (e) {
      throw AdtoError.networkError('$failure: request timed out', cause: e);
    } catch (e) {
      throw AdtoError.networkError(
        'Network error: ${transportErrorText(e, uri)}',
        cause: e,
      );
    }
    if (response.statusCode == expect || response.statusCode == orStatus) {
      return response.body.isEmpty ? null : jsonDecode(response.body);
    }
    final retryAfter = parseRetryAfter(response.headers['retry-after']);
    throw AdtoError.fromResponse(
      statusCode: response.statusCode,
      body: response.body,
      fallbackMessage: '$failure (HTTP ${response.statusCode})',
      headerRequestId: response.headers['x-request-id'],
      extraDetails: {
        if (retryAfter != null) 'retry_after_ms': retryAfter.inMilliseconds,
      },
    );
  }

  /// Link fields for create/update bodies; null values are left out (on
  /// update: keep the stored value; pass '' to clear a field).
  Map<String, dynamic> _linkFields({
    String? target,
    Map<String, dynamic>? metadata,
    String? appId,
    String? iosDeepLinkPath,
    String? androidDeepLinkPath,
    String? iosRedirectUrl,
    String? androidRedirectUrl,
    String? redirectUrl,
    String? fallbackUrl,
    String? ogTitle,
    String? ogDescription,
    String? ogImageUrl,
    String? label,
    String? campaign,
    String? adgroup,
    String? creative,
  }) => {
    if (target != null) 'target': target,
    if (metadata != null) 'metadata': metadata,
    if (appId != null) 'app_id': appId,
    if (iosDeepLinkPath != null) 'ios_deep_link_path': iosDeepLinkPath,
    if (androidDeepLinkPath != null)
      'android_deep_link_path': androidDeepLinkPath,
    if (iosRedirectUrl != null) 'ios_redirect_url': iosRedirectUrl,
    if (androidRedirectUrl != null) 'android_redirect_url': androidRedirectUrl,
    // Deprecated: the server reads it as both platforms' URL, except a
    // platform set on its own in the same body.
    if (redirectUrl != null) 'redirect_url': redirectUrl,
    if (fallbackUrl != null) 'fallback_url': fallbackUrl,
    if (ogTitle != null) 'og_title': ogTitle,
    if (ogDescription != null) 'og_description': ogDescription,
    if (ogImageUrl != null) 'og_image_url': ogImageUrl,
    if (label != null) 'label': label,
    if (campaign != null) 'campaign': campaign,
    if (adgroup != null) 'adgroup': adgroup,
    if (creative != null) 'creative': creative,
  };

  /// The app that makes a link: with it the server gives a new link to this
  /// app. Without it, an account with several apps gets the link for its
  /// oldest one. An `app_id` in the request wins. Empty when the app's name
  /// can't be read in time.
  Future<Map<String, String>> _callerApp() async {
    final platform =
        _isAndroid
            ? 'android'
            : _isIOS
            ? 'ios'
            : null;
    if (platform == null) return const {};
    final package = (await _guard(_getAppInfo))?.packageName;
    // The server refuses the whole link for a longer one.
    if (package == null || package.isEmpty || package.length > 255) {
      return const {};
    }
    return {'package_name': package, 'platform': platform};
  }

  @override
  Future<AdtoLink> createLink({
    required String slug,
    String? target,
    Map<String, dynamic>? metadata,
    String? appId,
    String? iosDeepLinkPath,
    String? androidDeepLinkPath,
    String? iosRedirectUrl,
    String? androidRedirectUrl,
    @Deprecated(
      'Use iosRedirectUrl and androidRedirectUrl. Still sets both on the server.',
    )
    String? redirectUrl,
    String? fallbackUrl,
    String? ogTitle,
    String? ogDescription,
    String? ogImageUrl,
    String? label,
    String? campaign,
    String? adgroup,
    String? creative,
  }) async {
    _ensureInitialized();
    // Copied as it is now, before the wait for the app's name: the app may
    // change its map right after the call.
    final metadataCopy =
        metadata == null
            ? null
            : jsonDecode(jsonEncode(metadata)) as Map<String, dynamic>;
    final json = await _api(
      'POST',
      '/api/v1/links',
      body: {
        'slug': slug,
        ..._linkFields(
          target: target,
          metadata: metadataCopy,
          appId: appId,
          iosDeepLinkPath: iosDeepLinkPath,
          androidDeepLinkPath: androidDeepLinkPath,
          iosRedirectUrl: iosRedirectUrl,
          androidRedirectUrl: androidRedirectUrl,
          redirectUrl: redirectUrl,
          fallbackUrl: fallbackUrl,
          ogTitle: ogTitle,
          ogDescription: ogDescription,
          ogImageUrl: ogImageUrl,
          label: label,
          campaign: campaign,
          adgroup: adgroup,
          creative: creative,
        ),
        ...await _callerApp(),
      },
      expect: 201,
      failure: 'Failed to create link',
    );
    return AdtoLink.fromJson(json as Map<String, dynamic>);
  }

  /// Read the cached server settings; fetch when there are none or
  /// refresh in the background when they are stale. Without a cache the
  /// first launch waits for the answer at most [_settingsWait], but the
  /// request itself keeps its full budget: a cold connection that needs a
  /// few seconds still fills the cache for this and every later launch,
  /// instead of being cut off and retried from scratch each time.
  ///
  /// An install try that starts meanwhile waits too ([_runInstallTry]).
  Future<void> _loadSdkConfig() {
    late final Future<void> load;
    load = _readSdkConfig().whenComplete(() {
      if (identical(_settingsLoad, load)) _settingsLoad = null;
    });
    return _settingsLoad = load;
  }

  /// The newest [_loadSdkConfig] under way.
  Future<void>? _settingsLoad;

  Future<void> _readSdkConfig() async {
    final cached = await _sdkConfig.load();
    // Collection off: the cached settings only, no request.
    final isFresh = _sdkConfig.isFresh();
    if (isFresh) unawaited(_hintAdReports(cached));
    if (!_sdkState.enabled || isFresh) return;
    final fetch = _fetchSdkConfig();
    if (cached == null) {
      await fetch.timeout(_settingsWait, onTimeout: () => null);
    } else {
      unawaited(fetch);
    }
  }

  Future<AdtoSdkConfig?> _fetchSdkConfig({Duration? timeout}) async {
    final generation = _consentGeneration;
    if (!_sdkState.enabled) return null;
    try {
      String? package;
      try {
        package = (await _getAppInfo()).packageName;
      } catch (_) {}
      if (!_canSend(generation)) return null;
      final json = await _api(
        'GET',
        '/api/v1/sdk-config${package == null ? '' : '?package=${Uri.encodeQueryComponent(package)}'}',
        failure: 'Failed to read the app settings',
        stillWanted: () => _canSend(generation),
        timeout: timeout ?? _httpTimeout,
      );
      final config = AdtoSdkConfig.fromJson(json as Map<String, dynamic>);
      // Collection may have gone off while the answer was on its way.
      if (_canSend(generation)) {
        unawaited(_hintAdReports(config));
        await _sdkConfig.save(config);
      }
      return config;
    } catch (e) {
      _log('App settings not refreshed: $e');
      return null;
    }
  }

  /// What the Info.plist has for Apple's copies of its ad reports, see
  /// [AdReportEndpoint]. Null on Android, and when it could not be read.
  Future<Map<String, String>?> _readAdReportEndpoints() async {
    if (!_isIOS) return null;
    return _guard(
      _identifierChannel.getAdReportEndpoints,
      timeout: _infoPlistTimeout,
    );
  }

  /// What is missing for Apple's ad reports, for an account that has begun
  /// their setup. Null when nothing is, or nobody knows.
  Future<String?> _adReportsHint(AdtoSdkConfig? server) async {
    if (server == null || !server.appleAdReports) return null;
    if (server.appleAdReportsEndpoint?.trim().isEmpty ?? true) return null;
    final keys = await _readAdReportEndpoints();
    return keys == null ? null : AdReportEndpoint.hint(keys);
  }

  /// Logs [_adReportsHint], for settings that are new in this launch. Nobody
  /// waits for it.
  Future<void> _hintAdReports(AdtoSdkConfig? server) async {
    if (_config?.enableDebugLogging != true || _adReportsHinted) return;
    final hint = await _adReportsHint(server);
    if (hint != null) _logAdReportsHint(hint);
  }

  /// Once in a launch, whoever asks.
  void _logAdReportsHint(String hint) {
    if (_adReportsHinted) return;
    _adReportsHinted = true;
    _log(hint);
  }

  bool _adReportsHinted = false;

  @override
  Future<AdtoDiagnostics> diagnostics() async {
    _ensureInitialized();
    final warnings = <String>[];
    final server = await _fetchSdkConfig() ?? _sdkConfig.config;
    if (server == null) {
      warnings.add('The app settings could not be read from the server.');
      return AdtoDiagnostics(warnings: warnings);
    }
    // A test key where a live one belongs, or the other way round.
    final expected = _config!.environment;
    if (expected != null && expected != server.environment) {
      warnings.add(
        'This build expects a ${expected.name} key, but its key belongs to the ${server.environment.name} environment (${server.username ?? 'unknown'}).',
      );
    } else if (expected == null &&
        kReleaseMode &&
        server.environment == AdtoEnvironment.test) {
      warnings.add(
        'A release build with a test environment key (${server.username ?? 'unknown'}): its installs and events stay out of your live numbers.',
      );
    }
    String? package;
    try {
      package = (await _getAppInfo()).packageName;
    } catch (_) {}
    if (_isIOS) {
      if (package != null &&
          server.iosBundleId != null &&
          server.iosBundleId != package) {
        warnings.add(
          'The dashboard has bundle ID ${server.iosBundleId}, this build is $package.',
        );
      }
      final scheme = server.iosAppScheme;
      if (scheme != null) {
        final schemes =
            await _guard(() => _identifierChannel.getUrlSchemes()) ??
            const <String>[];
        if (!schemes
            .map((s) => s.toLowerCase())
            .contains(scheme.toLowerCase())) {
          warnings.add(
            'The URL scheme "$scheme" from the dashboard is not in Info.plist CFBundleURLTypes.',
          );
        }
      }
    } else if (_isAndroid) {
      if (package != null &&
          server.androidPackage != null &&
          server.androidPackage != package) {
        warnings.add(
          'The dashboard has package ${server.androidPackage}, this build is $package.',
        );
      }
      final states = await _guard(
        () => _identifierChannel.getDomainVerification(),
      );
      if (states != null) {
        for (final host in server.linkHosts) {
          final state = states[host];
          final problem = switch (state) {
            'verified' => null,
            null => '$host is not declared in the manifest intent filter.',
            'selected' =>
              "$host is not verified. Its links open this app on this phone only because the user chose that in the phone's settings, unless opening supported links is turned off for the app.",
            _ => '$host is not verified, so its links open the browser.',
          };
          if (problem != null) warnings.add('Android App Links: $problem');
        }
      }
    }
    for (final w in warnings) {
      _log('Diagnostics: $w');
    }
    final adReports = await _adReportsHint(server);
    if (adReports != null) {
      warnings.add(adReports);
      _logAdReportsHint(adReports);
    }
    return AdtoDiagnostics(serverConfig: server, warnings: warnings);
  }

  @override
  Future<AdtoLink> createReferralLink({
    required String customerId,
    String? campaign,
  }) async {
    final json = await _api(
      'POST',
      '/api/v1/referral-links',
      body: {
        'customer_id': customerId,
        if (campaign != null) 'campaign': campaign,
        ...await _callerApp(),
      },
      expect: 201,
      orStatus: 200,
      failure: 'Failed to create the referral link',
    );
    return AdtoLink.fromJson(json as Map<String, dynamic>);
  }

  @override
  Future<AdtoLink> updateLink(
    String slug, {
    String? target,
    Map<String, dynamic>? metadata,
    String? iosDeepLinkPath,
    String? androidDeepLinkPath,
    String? iosRedirectUrl,
    String? androidRedirectUrl,
    @Deprecated(
      'Use iosRedirectUrl and androidRedirectUrl. Still sets both on the server.',
    )
    String? redirectUrl,
    String? fallbackUrl,
    String? ogTitle,
    String? ogDescription,
    String? ogImageUrl,
    String? label,
    String? campaign,
    String? adgroup,
    String? creative,
  }) async {
    final json = await _api(
      'PUT',
      '/api/v1/links/${Uri.encodeComponent(slug)}',
      body: _linkFields(
        target: target,
        metadata: metadata,
        iosDeepLinkPath: iosDeepLinkPath,
        androidDeepLinkPath: androidDeepLinkPath,
        iosRedirectUrl: iosRedirectUrl,
        androidRedirectUrl: androidRedirectUrl,
        redirectUrl: redirectUrl,
        fallbackUrl: fallbackUrl,
        ogTitle: ogTitle,
        ogDescription: ogDescription,
        ogImageUrl: ogImageUrl,
        label: label,
        campaign: campaign,
        adgroup: adgroup,
        creative: creative,
      ),
      failure: 'Failed to update link',
    );
    return AdtoLink.fromJson(json as Map<String, dynamic>);
  }

  @override
  Future<AdtoLinkPage> getLinks({int? limit, String? cursor}) async {
    final query = {
      if (limit != null) 'limit': '$limit',
      if (cursor != null) 'cursor': cursor,
    };
    final json = await _api(
      'GET',
      query.isEmpty
          ? '/api/v1/links'
          : '/api/v1/links?${Uri(queryParameters: query).query}',
      failure: 'Failed to fetch links',
    );
    return AdtoLinkPage.fromJson(json as Map<String, dynamic>);
  }

  @override
  Future<AdtoLink> getLink(String slug) async {
    final json = await _api(
      'GET',
      '/api/v1/links/${Uri.encodeComponent(slug)}',
      failure: 'Failed to fetch link',
    );
    return AdtoLink.fromJson(json as Map<String, dynamic>);
  }

  @override
  Future<void> deleteLink(String slug, {bool permanently = false}) async {
    await _api(
      'DELETE',
      '/api/v1/links/${Uri.encodeComponent(slug)}${permanently ? '?permanent=true' : ''}',
      failure: 'Failed to delete link',
    );
  }

  @override
  Future<AdtoTempLink> createTempLink({
    String? target,
    String? slug,
    int ttlSeconds = 900,
    String? ogTitle,
    String? ogDescription,
    String? ogImageUrl,
  }) async {
    final json = await _api(
      'POST',
      '/api/v1/temp-links',
      body: {
        if (slug != null) 'slug': slug,
        'ttlSeconds': ttlSeconds,
        ..._linkFields(
          target: target,
          ogTitle: ogTitle,
          ogDescription: ogDescription,
          ogImageUrl: ogImageUrl,
        ),
      },
      expect: 201,
      failure: 'Failed to create temporary link',
    );
    return AdtoTempLink.fromJson(json as Map<String, dynamic>);
  }

  @override
  Future<AdtoTempLink> updateTempLink(
    String slug, {
    String? target,
    String? ogTitle,
    String? ogDescription,
    String? ogImageUrl,
  }) async {
    final json = await _api(
      'PUT',
      '/api/v1/temp-links/${Uri.encodeComponent(slug)}',
      body: _linkFields(
        target: target,
        ogTitle: ogTitle,
        ogDescription: ogDescription,
        ogImageUrl: ogImageUrl,
      ),
      failure: 'Failed to update temporary link',
    );
    return AdtoTempLink.fromJson(json as Map<String, dynamic>);
  }

  @override
  Future<AdtoTempLink> getTempLink(String slug) async {
    final json = await _api(
      'GET',
      '/api/v1/temp-links/${Uri.encodeComponent(slug)}',
      failure: 'Failed to fetch temporary link',
    );
    return AdtoTempLink.fromJson(json as Map<String, dynamic>);
  }

  @override
  Future<void> deleteTempLink(String slug, {bool permanently = false}) async {
    await _api(
      'DELETE',
      '/api/v1/temp-links/${Uri.encodeComponent(slug)}${permanently ? '?permanent=true' : ''}',
      failure: 'Failed to delete temporary link',
    );
  }

  @override
  Future<AdtoLinkResolution> resolveLink(String username, String slug) =>
      _resolveLink(username, slug);

  Future<AdtoLinkResolution> _resolveLink(
    String username,
    String slug, {
    Duration timeout = _httpTimeout,
  }) async {
    final json = await _api(
      'GET',
      '/api/v1/resolve/${Uri.encodeComponent(username)}/${Uri.encodeComponent(slug)}',
      auth: false,
      timeout: timeout,
      failure: 'Failed to resolve link',
    );
    return AdtoLinkResolution.fromJson(json as Map<String, dynamic>);
  }

  @override
  /// Stream of incoming link clicks
  Stream<AdtoLinkClick> get onLinkClick => _linkClickController.stream;

  @override
  /// Stream of app install events
  Stream<AdtoAppInstallResponse> get onAppInstalled =>
      _appInstallSubject.stream;

  @override
  /// Get the current app install response (if available)
  AdtoAppInstallResponse? get currentAppInstall =>
      _appInstallSubject.valueOrNull;

  @override
  /// Get the initial link if app was opened via a link
  Future<AdtoLinkClick?> getInitialLink() async {
    _ensureInitialized();

    // Let setup queue the launch link for delivery first.
    if (_linksReady != null) await _linksReady!.future;
    if (_launchedFromHistory) return null;
    try {
      final initialUri = await _appLinks.getInitialLink().timeout(_auxTimeout);
      if (initialUri != null) {
        // A host read may win the race with the first stream delivery.
        final delivery = _deliverLink(
          initialUri,
          initial: true,
          arrival: _launchArrival,
        );
        if (delivery == null) return null;
        final (processing, arrival) = delivery;
        final click = await processing;
        if (click.error == null) {
          // The app has this click: do not hold it. A newer tap stays held.
          _readByApp[click] = true;
          if (arrival > _newestArrival) _newestArrival = arrival;
          if (_heldClick?.$2 == arrival) _heldClick = null;
        }
        return click;
      }
      return null;
    } catch (e) {
      return AdtoLinkClick(
        originalUrl: 'unknown',
        slug: 'unknown',
        username: 'unknown',
        error: AdtoError.linkError('Failed to get initial link: $e'),
        receivedAt: DateTime.now(),
      );
    }
  }

  /// Ensure the plugin is initialized
  void _ensureInitialized() {
    if (!_initialized || _config == null) {
      throw AdtoError.configError(
        'FlutterAdto not initialized. Call initialize() first.',
      );
    }
  }

  /// Log mobile app click to backend (fire-and-forget)
  Future<void> _logMobileClick(
    String username,
    String slug,
    Uri originalUri, {
    String? clickId,
    DateTime? receivedAt,
  }) async {
    if (_config == null || !_sdkState.enabled) return;

    try {
      final generation = _consentGeneration;
      // Extract UTM parameters from original URI
      final utmParams = <String, String>{};
      originalUri.queryParameters.forEach((key, value) {
        if (key.startsWith('utm_')) {
          utmParams[key] = value;
        }
      });

      // Device identifiers for the click record, sent only when the
      // device tier is collected; the OS version goes out without it too.
      String? deviceId;
      String? deviceModel;
      String? osVersion;
      if (_config?.collectsDeviceTier == true) {
        deviceId = await _deviceIdentityService.getDeviceId(
          persist: _config?.persistDeviceId == true,
        );
        final hardware =
            _cachedHardware ?? await _deviceHardwareService.collect();
        _cachedHardware = hardware;
        deviceModel = hardware.deviceModel;
        osVersion = hardware.osVersion;
      } else {
        osVersion = await _guard(
          () => _deviceHardwareService.osVersion(
            isAndroid: _isAndroid,
            isIOS: _isIOS,
          ),
        );
      }
      osVersion = installOsVersion(
        isAndroid: _isAndroid,
        hardwareVersion: osVersion,
        platformVersion: Platform.operatingSystemVersion,
      );

      // the launching intent's referrer package (Branch
      // initial_referrer) — Android only, best effort.
      String? launchReferrer;
      if (Platform.isAndroid) {
        launchReferrer =
            (await _guard(() => _identifierChannel.getLaunchInfo()))?.referrer;
      }

      // Collect device information
      final clickData = <String, dynamic>{
        'slug': slug,
        if (clickId != null) 'click_id': clickId,
        'device_type': 'mobile',
        'platform': _deviceService.getPlatform(),
        'is_mobile_app': true,
        'session_id': _generateSessionId(),
        'language': _deviceService.getLanguage(),
        if (osVersion != null) 'os_version': osVersion,
        if (deviceId != null) 'device_id': deviceId,
        if (deviceModel != null) 'device_model': deviceModel,
        // when the link ARRIVED on the device (Adjust click_time) —
        // the server-side insert time lags by the whole launch.
        'client_click_time':
            (receivedAt ?? DateTime.now()).toUtc().toIso8601String(),
        if (launchReferrer != null) 'launch_referrer': launchReferrer,
        // The rest of the opened URL stays on the device; the
        // server keeps only the adto_* and utm_* values below.
        'metadata': {
          'flutter_plugin_version': packageVersion,
          'dart_version': _getDartVersion(),
          'timestamp': DateTime.now().toUtc().toIso8601String(),
        },
      };

      // Add UTM parameters if present
      utmParams.forEach((key, value) {
        clickData[key] = value;
      });

      // adto_* link overrides: the server validates and stores them
      // on the click, like the redirect does for browser taps.
      final linkParams = <String, String>{
        for (final e in originalUri.queryParameters.entries)
          if (e.key.startsWith('adto_')) e.key: e.value,
      };
      if (linkParams.isNotEmpty) clickData['link_params'] = linkParams;

      if (!_canSend(generation)) return;
      final body = jsonEncode(clickData);
      final response = await _signedCall(
        () => _httpClient.post(
          Uri.parse('${_config!.effectiveBaseUrl}/api/v1/clicks'),
          headers: {..._authHeaders(body), 'User-Agent': _sdkUserAgent},
          body: body,
        ),
        timeout: _httpTimeout,
        stillWanted: () => _canSend(generation),
      );

      if (response.statusCode == 200) {
        _log(
          'Mobile click logged successfully: $username/$slug (plugin v$packageVersion)',
        );
      } else {
        _log(
          'Failed to log mobile click: ${response.statusCode} ${response.body}',
        );
      }
    } catch (e) {
      _log('Error logging mobile click: $e');
      // Fail silently - don't break user experience for analytics
    }
  }

  /// POST /api/v1/app-opens: an AdTo link opened the
  /// already-installed app (cold start or warm resume). Fire-and-forget,
  /// signed like every /api/v1 call; carries the intent-bounce adto_click
  /// when present so the backend ties the open to the web click row.
  Future<void> _reportAppOpen(
    String username,
    String slug, {
    String? clickId,
    DateTime? openedAt,
  }) async {
    if (_config == null || !_sdkState.enabled) return;
    // Later events name this open, so a re-engagement is credited.
    final previous = _sdkState.lastOpen;
    final open = LastOpen(
      slug: slug,
      clickId: clickId,
      openedAt: openedAt ?? DateTime.now(),
      clockGapMs: _serverClock.gapToRecordMs(),
    );
    final generation = _consentGeneration;
    final saved = _sdkState.setLastOpen(open);
    unawaited(saved);
    try {
      String? appVersion;
      try {
        appVersion = (await _getAppInfo()).version;
      } catch (_) {}
      // Read rather than cached: after the first launch the install step
      // stops early and never caches the id, and most opens come later.
      // Bounded, so a read that hangs costs the id and not the open.
      final deviceId = await _guard(_deviceIdForTelemetry);
      if (!_canSend(generation)) return;
      final body = jsonEncode({
        if (clickId != null) 'click_id': clickId,
        'username': username,
        'slug': slug,
        'app_version': appVersion,
        'os': Platform.operatingSystem,
        // device anchors are best-effort; opens are valid without them
        if (deviceId != null) 'device_id': deviceId,
        if (_lastInstallId != null) 'install_id': _lastInstallId,
      });
      final response = await _signedCall(
        () => _httpClient.post(
          Uri.parse('${_config!.effectiveBaseUrl}/api/v1/app-opens'),
          headers: {
            ..._authHeaders(body),
            HttpHeaders.userAgentHeader: _sdkUserAgent,
          },
          body: body,
        ),
        timeout: _httpTimeout,
        stillWanted: () => _canSend(generation),
      );
      if (response.statusCode == 404 || response.statusCode == 410) {
        // Not an open the server counts; the earlier one stands.
        await saved;
        await _sdkState.undoLastOpen(open, previous);
        _log('App open refused (${response.statusCode}): $slug is not live');
      } else if (response.statusCode != 200) {
        _log('Failed to report app open: ${response.statusCode}');
      }
    } catch (_) {}
  }

  /// Get Dart version information
  String _getDartVersion() {
    try {
      // This will return something like "3.2.0 (stable)"
      return Platform.version.split(' ').first;
    } catch (e) {
      return 'unknown';
    }
  }

  /// Generate a session ID for tracking user sessions
  String _generateSessionId() {
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final random = DateTime.now().microsecondsSinceEpoch % 10000;
    return '${timestamp}_$random';
  }

  // ============================================================
  // Install registration
  // ============================================================

  /// Track app install if it hasn't been tracked yet
  Future<void> _trackAppInstallIfNeeded() {
    // Disabled: not memoized, so setEnabled(true) can still register it.
    if (!_sdkState.enabled) {
      _log(
        'Collection disabled - install registration waits for setEnabled(true)',
      );
      return Future.value();
    }
    return _installTrackingFuture ??= _runInstallTry();
  }

  /// One install try, then what follows it in this session: nothing once
  /// the install is settled; a timed retry after a failure that may pass,
  /// or when another try's claim runs out.
  Future<void> _runInstallTry() async {
    final generation = _consentGeneration;
    // The dashboard's settings decide what the try reads, so it waits for them
    // wherever it was started from. After a no it does not begin: a try that
    // read nothing must not count as the install's first.
    await _settingsLoad;
    if (_config == null || !identical(_instance, this)) return;
    final run =
        _canSend(generation)
            ? await _trackAppInstallOnce(generation)
            : const _InstallRun.failed('interrupted');
    // Disposed or replaced while the try ran: nothing follows it.
    if (_config == null || !identical(_instance, this)) return;
    if (!_canSend(generation) && run.kind != _InstallRunKind.settled) {
      // Enabling again may have joined this try while it was unwinding.
      // Start afresh only once the old install claim has been released.
      _installTrackingFuture = null;
      _installRetryable = false;
      if (_sdkState.enabled) await _trackAppInstallIfNeeded();
      return;
    }
    _installTryEndedAt = DateTime.now();
    _installLastFailure = run.reason;
    _stopInstallRetries();
    switch (run.kind) {
      case _InstallRunKind.settled:
        _installRetryable = false;
      case _InstallRunKind.inFlight:
        _installTrackingFuture = null;
        _installRetryable = true;
        _scheduleInstallRetry(run.recheckIn!);
      case _InstallRunKind.failed:
        _installTrackingFuture = null;
        _installRetryable = isTransientInstallFailure(run.reason!);
        if (_installRetryable) {
          final waits = installRetryWaits;
          final wait =
              waits[_installRetries < waits.length
                  ? _installRetries
                  : waits.length - 1];
          final asked = run.retryAfter;
          // A server's Retry-After longer than the wait is honoured.
          _scheduleInstallRetry(asked != null && asked > wait ? asked : wait);
          _installRetries++;
        }
    }
  }

  void _scheduleInstallRetry(Duration wait) {
    _installRetryAt = DateTime.now().add(wait);
    _installRetryTimer = Timer(wait, () {
      // Due now, whatever the wall clock says: the timer's clock is the
      // monotonic one, and a retry skipped here would not come back.
      _installRetryTimer = null;
      _installRetryAt = null;
      unawaited(_retryInstall(force: false));
    });
  }

  /// No timed retry pending (a try started, collection off, dispose).
  void _stopInstallRetries() {
    _installRetryTimer?.cancel();
    _installRetryTimer = null;
    _installRetryAt = null;
  }

  /// Starts the install again unless a try is running, the install is
  /// settled, or the last try failed for a reason the same request would
  /// meet again (that waits for the next launch). A timed retry waits until
  /// it is due; a [force]d one (the app came back, an event batch went
  /// through: the connection may be back) only [installRetrySpacing].
  Future<void> _retryInstall({required bool force}) {
    final running = _installTrackingFuture;
    if (running != null) return running;
    if (!_installRetryable || _config == null || !_sdkState.enabled) {
      return Future.value();
    }
    final now = DateTime.now();
    if (force) {
      // A working connection says nothing of a server that refused.
      final failure = _installLastFailure;
      if (failure != null && !isTransportFailure(failure)) {
        return Future.value();
      }
      final ended = _installTryEndedAt;
      if (ended != null && now.difference(ended) < installRetrySpacing) {
        return Future.value();
      }
    } else {
      final at = _installRetryAt;
      if (at != null && now.isBefore(at)) return Future.value();
    }
    _stopInstallRetries();
    return _trackAppInstallIfNeeded();
  }

  /// Whether a timed install retry is due now.
  bool get _installRetryDue {
    if (!_installRetryable || _installTrackingFuture != null) return false;
    final at = _installRetryAt;
    return at == null || !DateTime.now().isBefore(at);
  }

  /// Before an event batch with no install id: the install try in flight,
  /// or a retry that is due, runs first, for at most
  /// [_eventsWaitForInstall], so the batch can carry the id.
  Future<void> _installBeforeEvents() async {
    if (_lastInstallId != null) return;
    final attempt =
        _installTrackingFuture ??
        (_installRetryDue ? _retryInstall(force: false) : null);
    if (attempt == null) return;
    try {
      await attempt.timeout(_eventsWaitForInstall);
    } catch (_) {}
  }

  void _watchResume() {
    try {
      WidgetsBinding.instance
        ..removeObserver(_resumeObserver)
        ..addObserver(_resumeObserver);
    } catch (_) {
      // No Flutter binding (a pure Dart isolate): no resume retries.
    }
  }

  void _stopWatchingResume() {
    try {
      WidgetsBinding.instance.removeObserver(_resumeObserver);
    } catch (_) {}
  }

  /// One install registration try: how it ended, and why it failed.
  Future<_InstallRun> _trackAppInstallOnce(int generation) async {
    try {
      // Package provenance first: its first-install time validates the
      // sentinel against a restored backup (InstallStateStore).
      final pkg =
          Platform.isAndroid
              ? await _guard(() => _identifierChannel.getPackageInstallInfo())
              : null;
      final dates =
          _isIOS
              ? await _guard(() => _identifierChannel.getInstallDates())
              : null;
      final packageFirstInstallTs =
          pkg?.firstInstallTime ?? dates?.documentsCtime;

      final decision = await _installState.begin(
        packageFirstInstallTs: packageFirstInstallTs,
        isNewIosInstall:
            _isIOS &&
            isNewIosInstall(
              documentsCtimeTs: dates?.documentsCtime,
              executableCtimeTs: dates?.executableCtime,
              libraryCtimeTs: dates?.libraryCtime,
            ),
      );
      switch (decision.kind) {
        case InstallDecisionKind.alreadyTracked:
          _lastInstallId ??= decision.state?.installId ?? _sdkState.installId;
          _log('App install already tracked - skipping');
          return const _InstallRun.settled();
        case InstallDecisionKind.inFlight:
          // Another try holds the claim; look again when it runs out.
          final attemptedAt = decision.state?.attemptedAt;
          final left =
              attemptedAt == null
                  ? InstallStateStore.pendingClaimTtl
                  : InstallStateStore.pendingClaimTtl -
                      DateTime.now().difference(attemptedAt);
          _log('App install registration already in flight - checking again');
          return _InstallRun.inFlight(
            (left.isNegative ? Duration.zero : left) +
                const Duration(seconds: 1),
          );
        case InstallDecisionKind.abandoned:
          _log(
            'App install registration abandoned: not registered within ${InstallStateStore.maxAge.inDays} days',
          );
          return const _InstallRun.settled();
        case InstallDecisionKind.start:
          break;
      }
      final state = decision.state!;
      _log(
        state.attempt == 1
            ? 'First app launch detected - tracking app install'
            : 'Retrying app install registration (attempt ${state.attempt})',
      );

      try {
        if (!_canSend(generation)) {
          await _installState.markFailed('interrupted');
          return const _InstallRun.failed('interrupted');
        }
        final outcome = await _registerInstall(
          state,
          generation,
          pkg: pkg,
          dates: dates,
        );
        final response = outcome.response;

        // Emit the app install event to the stream
        _appInstallSubject.add(response);
        _lastInstallId = response.installId;
        final sent = outcome.clipboard;
        if (_canSend(generation) &&
            sent != null &&
            response.matchSource == 'clipboard') {
          unawaited(_pasteboard.clearIfUnchanged(sent.mark));
        }
        // Persist the anchor so later launches can stamp event batches and
        // app-opens without a server round-trip.
        unawaited(_sdkState.setInstallId(response.installId));
        _registeredThisProcess = true;

        // A replayed verdict is the first try's: the server did not read
        // this one's referrer, which may be the first to name the tap.
        final referrerUnseen =
            response.replayed && outcome.referrer.hasReferrer;

        // The sentinel records whether the referrer question is settled; a
        // non-definitive read is re-asked on later launches (Adjust).
        await _installState.markTracked(
          installId: response.installId,
          referrerClaimed: outcome.referrer.isDefinitive && !referrerUnseen,
          referrerStatus: outcome.referrer.status,
          referrerSent: outcome.referrer.hasReferrer && !response.replayed,
          // A replayed verdict is about an earlier request, which may have
          // had no token.
          asaClaimed: outcome.asa.sent && !response.replayed,
          asaOpen:
              outcome.asa.wanted && (response.replayed || !outcome.asa.sent),
        );

        _log(
          response.matched
              ? 'App install matched to deferred click: ${response.username}/${response.slug} (${response.matchConfidence})'
              : 'App install tracked as organic${response.routing != null ? ' (routing candidate: ${response.routing!.slug})' : ''}',
        );

        if (!_canSend(generation)) {
          _claimPendingPaste();
          return const _InstallRun.settled();
        }
        // What a replayed registration carried and the server has not read is
        // claimed now, all in one claim: the server tries the signals in the
        // order it tries a registration's, and a claim that fails cannot leave
        // a later signal to take the install from the store referrer. A
        // referrer that is not final names no tap, so no signal can take the
        // install from it: it goes beside another one only so that the server
        // has it, and alone it waits for the next launch, which asks the
        // stores again.
        if (response.replayed) {
          final copied = response.matchSource == 'clipboard' ? null : sent;
          final meta = response.referrerSource == 'meta' ? null : outcome.meta;
          final carried =
              referrerUnseen &&
              (outcome.referrer.isDefinitive || copied != null || meta != null);
          unawaited(
            _claimSignals(
              carried ? outcome.referrer : null,
              generation,
              copied: copied,
              meta: meta,
            ),
          );
        }
        // Signals that were still in flight when the POST left: the native
        // referrer retry, the pasteboard alert the user answered late, the
        // paste-control URL that beat the install id.
        final lateReferrer = outcome.lateReferrer;
        if (lateReferrer != null) {
          unawaited(
            lateReferrer.then((result) => _claimSignals(result, generation)),
          );
        }
        final lateClipboard = outcome.lateClipboard;
        if (lateClipboard != null) {
          unawaited(
            lateClipboard.then(
              (link) =>
                  link == null
                      ? null
                      : _claimClipboard(
                        link,
                        source: 'clipboard',
                        generation: generation,
                      ),
            ),
          );
        }
        _claimPendingPaste();
        return const _InstallRun.settled();
      } catch (e) {
        // Downgrade the claim to a retry marker: a later try, in this
        // session or a later launch, re-POSTs with the SAME
        // install_attempt_id and says why this one failed.
        final reason =
            _canSend(generation) ? installFailureReason(e) : 'interrupted';
        await _installState.markFailed(reason);
        _log('Failed to track app install ($reason): $e');
        final details = e is AdtoError ? e.details : null;
        final retryAfterMs = details?['retry_after_ms'];
        return _InstallRun.failed(
          reason,
          retryAfter:
              retryAfterMs is int ? Duration(milliseconds: retryAfterMs) : null,
        );
      }
    } catch (e) {
      _log('Failed to track app install: $e');
      // Don't throw - this shouldn't break initialization
      return const _InstallRun.failed('other');
    }
  }

  Future<AppInfo> _getAppInfo() async {
    final packageInfo = await PackageInfo.fromPlatform();

    return AppInfo(
      appName: packageInfo.appName,
      packageName: packageInfo.packageName,
      version: packageInfo.version, // e.g. "1.0.3"
      buildNumber: packageInfo.buildNumber, // e.g. "42"
      // package_info_plus carries the installer store, signing
      // signature and package-manager install/update timestamps — no
      // custom channel read needed anymore.
      buildSignature: packageInfo.buildSignature,
      installerStore: packageInfo.installerStore,
      installTime: packageInfo.installTime,
      updateTime: packageInfo.updateTime,
    );
  }

  /// Pasteboard-based deterministic attribution (Branch NativeLink / Adjust
  /// LinkMe): on by default on iOS, opt-in on Android. The silent
  /// `hasURLs` check runs first, so the pasteboard is only READ (iOS 16+
  /// system alert, Android 12+ paste notice) when it actually holds a URL.
  /// Only a URL that parses as an AdTo link for this deployment is
  /// returned (and then cleared, like Branch); everything else is discarded
  /// client-side and never reaches the wire. The read may outlive the POST
  /// (the user answering the alert late): [late] then carries the value.
  Future<({_PastedLink? read, Future<_PastedLink?>? late})>
  _readClipboardAdToUrl(int generation) async {
    const none = (read: null, late: null);
    final config = _config;
    if (config == null) return none;
    if (!_isIOS && !_isAndroid) return none;
    if (!_readClipboard(config)) return none;
    try {
      final hasUrl = await _identifierChannel.pasteboardHasUrl().timeout(
        _auxTimeout,
      );
      if (!hasUrl || !_canSend(generation)) return none;
      final pending = _identifierChannel.readPasteboardUrl();
      try {
        final text = await pending.timeout(_pasteboardTimeout);
        return (read: await _acceptClipboardText(text), late: null);
      } on TimeoutException {
        return (
          read: null,
          late: pending.then(_acceptClipboardText).catchError((_) => null),
        );
      }
    } catch (_) {
      return none;
    }
  }

  /// The pasteboard text when it is an AdTo URL that names a click, with
  /// the mark of this read, else null. A bare share link is never
  /// sent, and nothing is cleared here; only a verdict that credits the link
  /// clears the pasteboard, against this read's mark.
  Future<_PastedLink?> _acceptClipboardText(String? raw) async {
    final text = raw?.trim() ?? '';
    if (text.isEmpty || text.length > 2048) return null;
    final uri = Uri.tryParse(text);
    if (uri == null || !uri.hasScheme) return null;
    if (_config == null || _parseAdtoUrl(uri) == null) return null;
    if (!PasteboardGate.carriesClickTag(text)) return null;
    return (url: text, mark: await _pasteboard.remember());
  }

  /// Network + carrier tier for the install payload.
  Future<({String? connectivity, String? mcc, String? mnc})>
  _collectNetworkInfo() async {
    final connectivity = await _networkService.getConnectivityType();
    final carrier = await _networkService.getCarrierInfo();
    return (connectivity: connectivity, mcc: carrier?.mcc, mnc: carrier?.mnc);
  }

  /// Build and POST the install registration for [state].
  Future<_InstallOutcome> _registerInstall(
    InstallState state,
    int generation, {
    PackageInstallInfo? pkg,
    InstallDates? dates,
  }) async {
    final config = _config!;
    final collectDeviceData = config.collectsDeviceTier;
    final persistDeviceId = config.persistDeviceId;
    final deviceInfo = _deviceService.getDeviceInfo();

    // Everything runs concurrently. The referrer read is the only
    // latency-critical piece (installReferrerTimeout, 5 s by default); every
    // other read has a 1.5 s ceiling (six unbounded reads used
    // to be able to hang the registration). All best-effort.
    final appInfoFuture = _guard(
      () => _getAppInfo(),
      timeout: const Duration(seconds: 3),
    );
    final referrerFuture = _installReferrerService.read(
      timeout: config.installReferrerTimeout,
      oemStores: _oemStoreReferrers(config),
      provider: config.installReferrerProvider,
      isAndroid: _isAndroid,
    );
    // The two reads an install is poorest without get as long as the
    // referrer read beside them already takes (install_device_reads.dart).
    final deviceReadBudget = deviceReadTimeout(
      isAndroid: Platform.isAndroid,
      aux: _auxTimeout,
      referrerTimeout: config.installReferrerTimeout,
    );
    final deviceIdFuture =
        collectDeviceData
            ? _guard(
              () =>
                  _deviceIdentityService.getDeviceId(persist: persistDeviceId),
              timeout: deviceReadBudget,
            )
            : Future<String?>.value(null);
    final hardwareFuture =
        collectDeviceData
            ? _guard(
              () => _deviceHardwareService.collect(),
              timeout: deviceReadBudget,
            )
            : Future<DeviceHardwareInfo?>.value(null);
    // The OS version goes out without the device tier too.
    final osVersionFuture =
        collectDeviceData
            ? Future<String?>.value(null)
            : _guard(
              () => _deviceHardwareService.osVersion(
                isAndroid: _isAndroid,
                isIOS: _isIOS,
              ),
              timeout: deviceReadBudget,
            );
    final networkFuture =
        collectDeviceData
            ? _guard(() => _collectNetworkInfo())
            : Future<({String? connectivity, String? mcc, String? mnc})?>.value(
              null,
            );
    final webUaFuture =
        collectDeviceData && Platform.isAndroid
            ? _guard(() => _identifierChannel.getWebViewUserAgent())
            : Future<String?>.value(null);
    final fbAppId = config.fbAppId ?? _sdkConfig.config?.fbAppId;
    final metaReferrerFuture =
        (fbAppId != null && fbAppId.trim().isNotEmpty && _isAndroid)
            ? _guard(() => _identifierChannel.getMetaReferrer(fbAppId))
            : Future<MetaReferrer?>.value(null);
    // A recovery registration happens mid-session; the
    // first-launch read would prompt again, credit whatever link the user
    // copied since and clear it. The server ignores it there anyway.
    final clipboardFuture =
        state.recoveredFrom != null
            ? Future.value((read: null, late: null))
            : (_clipboardRead ??= _readClipboardAdToUrl(generation));
    final adIdFuture = _readAdvertisingId(config);
    final adReportEndpointsFuture = _readAdReportEndpoints();
    // Decided once for the try: a refresh of the settings meanwhile can take
    // the token away (below), never ask for one that was not read.
    final wantsAsa = _wantsAppleAdsToken(config);
    final asaFuture =
        wantsAsa
            ? _readAppleAdsToken(config, state)
            : Future<String?>.value(null);

    final appInfo = await appInfoFuture;
    final deviceId = await deviceIdFuture;
    final hardware = await hardwareFuture;
    final osVersionRead = await osVersionFuture;
    final network = await networkFuture;
    final referrerRead = await referrerFuture;
    final webUserAgent = await webUaFuture;
    final metaReferrer = await metaReferrerFuture;
    final clipboard = await clipboardFuture;
    final asaToken = await asaFuture;
    final adId = await adIdFuture;
    final adReportEndpoints = await adReportEndpointsFuture;
    // Read after the awaits: iOS delivers these settings once the first
    // view appears, which can be after initialize() starts.
    final settings =
        collectDeviceData ? _deviceSettingsService.read(isIOS: _isIOS) : null;
    if (hardware != null) _cachedHardware ??= hardware;
    if (deviceId != null) _lastDeviceId ??= deviceId;
    final referrer = referrerRead.result;
    _log('Install referrer: $referrer');

    // Client install classification (Branch STATE_* + keychain dates): an
    // `update` is an existing user — the server never fingerprints it.
    final installState = classifyInstallState(
      isAndroid: Platform.isAndroid,
      firstInstallTs: pkg?.firstInstallTime ?? appInfo?.installTimeMs,
      lastUpdateTs: pkg?.lastUpdateTime ?? appInfo?.updateTimeMs,
      keychainFirstInstallTs: dates?.keychainFirstInstall,
      documentsCtimeTs: dates?.documentsCtime,
      executableCtimeTs: dates?.executableCtime,
      libraryCtimeTs: dates?.libraryCtime,
    );
    final firstInstallTs =
        Platform.isAndroid
            ? (pkg?.firstInstallTime ?? appInfo?.installTimeMs)
            : (dates?.keychainFirstInstall ??
                dates?.documentsCtime ??
                appInfo?.installTimeMs);

    // As the request that is built says: the last one built is the one the
    // server answered.
    var asa = (wanted: wantsAsa, sent: false);
    String? asaToSend() {
      final wanted = wantsAsa && _wantsAppleAdsToken(config);
      asa = (wanted: wanted, sent: wanted && asaToken != null);
      return wanted ? asaToken : null;
    }

    AdtoAppInstallRequest buildRequest() => AdtoAppInstallRequest(
      appPlatform: _deviceService.getAppPlatform(),
      appVersion: appInfo?.version,
      appBuildNumber: appInfo?.buildNumber,
      os: deviceInfo['os'] as String?,
      // device_info_plus's version; dart:io's only where it holds one.
      osVersion: installOsVersion(
        isAndroid: _isAndroid,
        hardwareVersion: hardware?.osVersion ?? osVersionRead,
        platformVersion: deviceInfo['os_version'] as String?,
      ),
      language: deviceInfo['language'] as String?,
      timezone: deviceInfo['timezone'] as String?,
      utcOffsetMin: deviceInfo['utc_offset_min'] as int?,
      installReferrer: referrer.referrer,
      deviceId: deviceId,
      deviceModel: hardware?.deviceModel,
      deviceManufacturer: hardware?.deviceManufacturer,
      deviceKind: hardware?.deviceKind,
      cpuType: hardware?.cpuType,
      osBuild: hardware?.osBuild,
      screenWidth: hardware?.screenWidth,
      screenHeight: hardware?.screenHeight,
      screenDensity: hardware?.screenDensity,
      connectivityType: network?.connectivity,
      carrierMcc: network?.mcc,
      carrierMnc: network?.mnc,
      textSize: settings?.textSize,
      darkMode: settings?.darkMode,
      highContrast: settings?.highContrast,
      reduceMotion: settings?.reduceMotion,
      packageName: appInfo?.packageName,
      isPhysicalDevice: hardware?.isPhysicalDevice,
      installerPackage: appInfo?.installerStore ?? pkg?.installer,
      installTime: appInfo?.installTimeMs ?? pkg?.firstInstallTime,
      updateTime: appInfo?.updateTimeMs ?? pkg?.lastUpdateTime,
      referrerClickTs: referrer.clickTs,
      installBeginTs: referrer.installBeginTs,
      webUserAgent: webUserAgent,
      metaReferrer: metaReferrer?.referrer,
      metaReferrerTs: metaReferrer?.ts,
      metaReferrerIsCt: metaReferrer?.isCt,
      clipboardUrl: clipboard.read?.url,
      adId: adId == null || adId.limited ? null : adId.id,
      adTrackingLimited: adId?.limited,
      // ---- contract v2 ----
      installAttemptId: state.installAttemptId,
      recoveredFrom: state.recoveredFrom,
      attempt: state.attempt,
      previousError:
          state.attempt > 1 ? previousErrorForWire(state.lastError) : null,
      createdAtClient: state.createdAt.toUtc().toIso8601String(),
      sentAtClient: DateTime.now().toUtc().toIso8601String(),
      referrerStatus: referrer.status,
      referrerAttempts: referrer.attempts,
      referrerWaitMs: referrer.waitMs,
      referrerClickServerTs: referrer.clickServerTs,
      installBeginServerTs: referrer.installBeginServerTs,
      installVersion: referrer.installVersion,
      googlePlayInstant: referrer.instant,
      referrerStore: referrer.hasReferrer ? referrer.store : null,
      // A recovery is a reinstall from the server's point of view.
      installState: state.recoveredFrom != null ? 'reinstall' : installState,
      firstInstallTs: firstInstallTs,
      asaToken: asaToSend(),
      appleAdReportsEndpoint:
          adReportEndpoints == null
              ? null
              : AdReportEndpoint.of(adReportEndpoints).name,
      metadata: {
        'flutter_plugin_version': packageVersion,
        'dart_version': deviceInfo['dart_version'],
        'platform': deviceInfo['platform'],
        'is_mobile': deviceInfo['is_mobile'],
        'api_version': 'v1',
        'logged_via': 'flutter_sdk_auto',
        'timestamp': DateTime.now().toUtc().toIso8601String(),
        // Android APK signing-key hex ('' elsewhere) — integrity review.
        if (appInfo != null && appInfo.buildSignature.isNotEmpty)
          'build_signature': appInfo.buildSignature,
        // Every store's raw read, for diagnostics (never a match input).
        if (referrer.all.isNotEmpty)
          'referrer_reads': {
            for (final e in referrer.all.entries)
              e.key: {
                'status': e.value.status,
                'attempts': e.value.attempts,
                'wait_ms': e.value.waitMs,
              },
          },
      },
    );

    _log('Logging app install automatically: ${buildRequest()}');
    final response = await _postInstallWithRetry(buildRequest, generation);
    _log('App install logged successfully: $response');

    return _InstallOutcome(
      response: response,
      referrer: referrer,
      lateReferrer: referrerRead.late,
      lateClipboard: clipboard.late,
      clipboard: clipboard.read,
      meta: metaReferrer,
      asa: asa,
    );
  }

  /// Two in-process attempts with jittered backoff; `Retry-After` honoured
  /// up to [_maxInProcessRetryAfter] (longer waits defer to the next launch,
  /// which retries with the same install_attempt_id). 4xx other than
  /// 408/429 are not retried in-process (Branch drops them, Adjust stops).
  Future<AdtoAppInstallResponse> _postInstallWithRetry(
    AdtoAppInstallRequest Function() request,
    int generation,
  ) async {
    AdtoError? last;
    for (var attempt = 1; attempt <= _installPostAttempts; attempt++) {
      if (!_canSend(generation)) throw StateError('Install consent changed');
      try {
        final json = await _api(
          'POST',
          '/api/v1/app-installs',
          body: () => request().toJson(),
          failure: 'Failed to log app install',
          stillWanted: () => _canSend(generation),
          timeout: _installPostTimeout,
        );
        final result = AdtoAppInstallResponse.fromJson(
          json as Map<String, dynamic>,
        );
        _checkNamesInstall(result);
        return result;
      } on AdtoError catch (e) {
        last = e;
        final decision = installRetryDecision(e.statusCode);
        if (!_canSend(generation) ||
            decision != RetryDecision.retryNow ||
            attempt == _installPostAttempts) {
          rethrow;
        }
        final retryAfterMs = e.details?['retry_after_ms'];
        final retryAfter =
            retryAfterMs is int ? Duration(milliseconds: retryAfterMs) : null;
        if (retryAfter != null && retryAfter > _maxInProcessRetryAfter) rethrow;
        final delay = retryAfter ?? backoffDelay(attempt);
        _log(
          'Install POST failed (${e.statusCode ?? 'network'}), retrying in ${delay.inMilliseconds} ms',
        );
        await Future<void>.delayed(delay);
      } catch (e) {
        throw AdtoError.networkError(
          'Network error while logging app install: $e',
        );
      }
    }
    throw last ?? AdtoError.networkError('Failed to log app install');
  }

  /// The server always names the install, also when it answers a claim. Another
  /// answer is from something in between, like a proxy or a gateway.
  static void _checkNamesInstall(AdtoAppInstallResponse answer) {
    if (answer.installId?.trim().isNotEmpty != true) {
      throw AdtoError.networkError(
        'Network error: the answer names no install',
      );
    }
  }

  // ---- late claims ---------------------------------------------

  /// `POST /api/v1/app-installs/:id/claim`: a deterministic signal that
  /// arrived after the registration. The server upgrades the stored
  /// verdict when the signal names a click (or synthesizes one from a
  /// self-describing referrer); an `upgraded` verdict is re-emitted on
  /// [onAppInstalled]. Returns null on the server's 404 (unknown install —
  /// nothing left to upgrade; callers stop retrying), rethrows other failures.
  /// A 404 without the server's request id and a 2xx without an install id are
  /// failures too: something in between sent them.
  Future<AdtoAppInstallResponse?> _claim(
    String installId,
    Map<String, dynamic> body, {
    bool Function()? stillOpen,
  }) async {
    final generation = _consentGeneration;
    try {
      final json = await _api(
        'POST',
        '/api/v1/app-installs/${Uri.encodeComponent(installId)}/claim',
        body: body,
        failure: 'Failed to claim install signal',
        stillWanted:
            () => _canSend(generation) && (stillOpen == null || stillOpen()),
        timeout: _installPostTimeout,
      );
      final verdict = AdtoAppInstallResponse.fromJson(
        json as Map<String, dynamic>,
      );
      _checkNamesInstall(verdict);
      _log(
        'Install claim (${body['claim_source']}): ${verdict.claim} ${verdict.claimReason ?? ''}',
      );
      if (verdict.claim == 'upgraded') {
        _appInstallSubject.add(verdict);
      }
      return verdict;
    } on AdtoError catch (e) {
      if (e.statusCode == 404 && e.requestId?.isNotEmpty == true) return null;
      rethrow;
    }
  }

  String? get _trackedInstallId =>
      _lastInstallId ?? _installState.current?.installId ?? _sdkState.installId;

  /// One claim with signals the server has not read: a referrer read after
  /// the registration, or what a replayed registration carried. The server
  /// tries them in the order it tries a registration's.
  ///
  /// A final referrer settles the question, marked claimed only once the
  /// server acknowledged it. A referrer whose status is not final goes only
  /// while the server has none from this install (`referrer_sent`), and
  /// leaves the question open. A copied link or Meta referrer in a claim that
  /// fails is not sent again: later launches do not read them.
  Future<void> _claimSignals(
    ReferrerResult? read,
    int generation, {
    _PastedLink? copied,
    MetaReferrer? meta,
  }) async {
    if (!_canSend(generation)) return;
    final installId = _trackedInstallId;
    if (installId == null || _config == null) return;
    final state = _installState.current;
    final owed =
        read != null &&
        state?.referrerClaimed != true &&
        (read.isDefinitive ||
            (read.hasReferrer && state?.referrerSent != true));
    final referrer = owed ? read : null;
    if (referrer == null && copied == null && meta == null) return;
    try {
      final verdict = await _claim(installId, {
        'claim_source':
            referrer == null && copied != null ? 'clipboard' : 'late_referrer',
        if (referrer != null) ..._referrerClaimFields(referrer),
        if (copied != null) 'clipboard_url': copied.url,
        if (meta != null) ...{
          'meta_referrer': meta.referrer,
          if (meta.ts != null) 'meta_referrer_ts': meta.ts,
          if (meta.isCt != null) 'meta_referrer_is_ct': meta.isCt,
        },
      });
      if (copied != null &&
          verdict?.claim == 'upgraded' &&
          verdict?.matchSource == 'clipboard') {
        unawaited(_pasteboard.clearIfUnchanged(copied.mark));
      }
      // Acknowledged: a final answer, or an install the server no longer
      // knows (404), settles the question.
      if (referrer != null) {
        if (referrer.isDefinitive || verdict == null) {
          await _installState.markReferrerClaimed(referrer.status);
        } else {
          await _installState.markReferrerSent();
        }
      }
      if (verdict == null) {
        _log('Install claim: unknown install, referrer retries stopped');
      }
    } catch (e) {
      _log('Install claim failed, a referrer in it is retried next launch: $e');
    }
  }

  /// What a claim says about a store referrer read.
  Map<String, dynamic> _referrerClaimFields(ReferrerResult referrer) => {
    if (referrer.hasReferrer) 'install_referrer': referrer.referrer,
    if (referrer.hasReferrer) 'referrer_store': referrer.store,
    'referrer_status': referrer.status,
    'referrer_attempts': referrer.attempts,
    'referrer_wait_ms': referrer.waitMs,
    if (referrer.clickTs != null) 'referrer_click_ts': referrer.clickTs,
    if (referrer.installBeginTs != null)
      'install_begin_ts': referrer.installBeginTs,
    if (referrer.clickServerTs != null)
      'referrer_click_server_ts': referrer.clickServerTs,
    if (referrer.installBeginServerTs != null)
      'install_begin_server_ts': referrer.installBeginServerTs,
    if (referrer.installVersion != null)
      'install_version': referrer.installVersion,
    if (referrer.instant != null) 'google_play_instant': referrer.instant,
    if (_installState.current != null)
      'attempt': _installState.current!.attempt,
  };

  /// A link pasted before there was an install to claim it on, under the
  /// consent it was pasted under.
  void _claimPendingPaste() {
    final pending = _pendingPaste;
    if (pending == null) return;
    _pendingPaste = null;
    unawaited(
      _claimClipboard(
        pending.link,
        source: 'paste_control',
        generation: pending.generation,
      ),
    );
  }

  /// An AdTo URL from the pasteboard (late alert answer) or the paste
  /// control, sent as a deterministic claim. An upgraded verdict
  /// clears the pasteboard, against the mark of the read that found it.
  Future<void> _claimClipboard(
    _PastedLink link, {
    required String source,
    required int generation,
  }) async {
    if (!_canSend(generation)) return;
    final installId = _trackedInstallId;
    if (installId == null) {
      _pendingPaste = (link: link, generation: generation);
      return;
    }
    try {
      final verdict = await _claim(installId, {
        'claim_source': source,
        'clipboard_url': link.url,
      });
      if (verdict?.claim == 'upgraded') {
        unawaited(_pasteboard.clearIfUnchanged(link.mark));
      }
    } catch (e) {
      _log('Clipboard claim failed: $e');
    }
  }

  void _onPasteControlUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null ||
        !uri.hasScheme ||
        _config == null ||
        !_sdkState.enabled) {
      return;
    }
    if (_parseAdtoUrl(uri) == null) {
      _log('Paste control: not an AdTo link, ignored');
      return;
    }
    if (!PasteboardGate.carriesClickTag(url)) {
      _log('Paste control: the link names no click, not sent');
      return;
    }
    final generation = _consentGeneration;
    unawaited(() async {
      final link = (url: url.trim(), mark: await _pasteboard.remember());
      await _claimClipboard(
        link,
        source: 'paste_control',
        generation: generation,
      );
    }());
  }

  /// Launch-time follow-ups for an install registered by an EARLIER launch:
  /// re-read a referrer that was not definitive (Adjust re-reads every
  /// session until it is sent; bounded to five launches), fetch an
  /// AdServices token that was not ready (Branch retries per open).
  Future<void> _maybeLateClaim() async {
    final config = _config;
    if (config == null || _registeredThisProcess || !_sdkState.enabled) return;
    final generation = _consentGeneration;
    try {
      final state = _installState.current;
      if (state == null || state.status != InstallStatus.tracked) return;
      final installId = state.installId ?? _trackedInstallId;
      if (installId == null) return;

      if (_isAndroid &&
          !state.referrerClaimed &&
          state.referrerLaunches < InstallStateStore.maxReferrerLaunches) {
        await _installState.bumpReferrerLaunches();
        final read = await _installReferrerService.read(
          timeout: config.installReferrerTimeout,
          oemStores: _oemStoreReferrers(config),
          provider: config.installReferrerProvider,
          isAndroid: _isAndroid,
        );
        await _claimSignals(read.result, generation);
        final late = read.late;
        if (late != null) {
          unawaited(late.then((result) => _claimSignals(result, generation)));
        }
      }

      // An app that names the token claims it until the server has it. By
      // default only a new install that still owes it does (_readAppleAdsToken).
      if (!state.asaClaimed && _wantsAppleAdsToken(config)) {
        final token = await _readAppleAdsToken(config, state);
        // The switch may be off by now, or the install another one.
        bool stillOpen() =>
            _wantsAppleAdsToken(config) &&
            _installState.current?.installAttemptId == state.installAttemptId;
        if (token != null && _canSend(generation) && stillOpen()) {
          try {
            await _claim(installId, {
              'claim_source': 'late_referrer',
              'asa_token': token,
            }, stillOpen: stillOpen);
            await _installState.markAsaClaimed(state.installAttemptId);
          } catch (e) {
            _log('AdServices token claim failed, will retry next launch: $e');
          }
        }
      }
    } catch (e) {
      _log('Late claim skipped: $e');
    }
  }

  @override
  Future<bool> willShowPasteboardPrompt({Set<AdtoCollection>? collect}) async {
    if (!Platform.isIOS) return false;
    final setting =
        collect != null
            ? collect.contains(AdtoCollection.pasteboard)
            : _config?.pasteboardSetting;
    final enabled = AdtoConfig.resolveReadClipboard(
      setting ?? _sdkConfig.config?.readClipboardOnInstall,
      isIOS: true,
    );
    if (!enabled) return false;
    // iOS 15 shows a passive "pasted from" banner, the alert is iOS 16+.
    if (iosMajorVersion(Platform.operatingSystemVersion) < 16) return false;
    try {
      final state = _installState.current ?? await _installState.load();
      if (state != null && state.status == InstallStatus.tracked) return false;
      return await _identifierChannel.pasteboardHasUrl().timeout(_auxTimeout);
    } catch (_) {
      return false;
    }
  }

  // ============================================================
  // Post-install telemetry: identify / conversion / custom
  // events, durable queue, opt-out, attribution re-pull.
  // ============================================================

  /// Resume the event queue (unless disabled) and send the init device
  /// ping (DAU/retention). Both best-effort.
  Future<void> _startTelemetry() async {
    try {
      // Restore the persisted install anchor for this launch.
      _lastInstallId ??= _sdkState.installId;
      // enabled was loaded from the persisted state file in _doInitialize.
      if (_sdkState.enabled) {
        _eventQueue.start(sender: _postEventsBatch);
        // Any events queued by a previous launch flush on the next tick.
        unawaited(_eventQueue.flush());
      }
      if (_config?.collectsDeviceTier == true && _sdkState.enabled) {
        unawaited(_sendDevicePing());
      }
    } catch (e) {
      _log('AdTo telemetry startup skipped: $e');
    }
  }

  /// The read of an unreadable state under way, so there is one at a time. No
  /// answer waits for it: an answer voids it, and the discard a saved denial
  /// owes is [_optOut].
  Future<void>? _rereading;

  /// The app came back while that read was under way: it may have been
  /// refused before the file could be read, so one more follows it.
  bool _rereadAgain = false;

  void _onResume() {
    unawaited(_retryInstall(force: true));
    if (_sdkState.unreadable) _reread();
  }

  void _reread() {
    if (_rereading != null) {
      _rereadAgain = true;
      return;
    }
    _rereading = _rereadState().whenComplete(() {
      _rereading = null;
      final again = _rereadAgain;
      _rereadAgain = false;
      // reload() refuses once the app answered.
      if (again && _initialized && _sdkState.unreadable) _reread();
    });
  }

  /// The saved choice could not be read (an iOS launch before the first
  /// unlock can't): read it again and, if it can be now, do what a start that
  /// read it does.
  Future<void> _rereadState() async {
    final generation = _consentGeneration;
    Future<void>? discard;
    try {
      final readable = await _sdkState.reload(
        onApplied: () {
          // The unread choice may have been a denial, so no link that
          // arrived meanwhile is reported, those still waiting behind the
          // launch link included. Set before any of them can see the choice.
          _discardReportsThrough = _linkArrivals;
          if (!_sdkState.denied || _config == null || !_initialized) return;
          // As for an opt-out: an enable must not overtake the discard, or a
          // failed one. Set as the denial takes effect, so that no answer can
          // come in between.
          discard = _optOut = _discardDeniedActivity()..ignore();
        },
      );
      if (discard != null) {
        await discard;
        if (identical(_optOut, discard)) _optOut = null;
        return;
      }
      if (!readable || _config == null || !_initialized) return;
      // An opt-out made meanwhile does its own discard.
      if (generation != _consentGeneration) return;
      unawaited(
        _resumeCollection().catchError((Object e) {
          _log('Collection could not start: $e');
        }),
      );
    } catch (e) {
      _log('The saved collection choice could not be applied: $e');
    }
  }

  Future<void> _discardDeniedActivity() async {
    try {
      await _eventQueue.clear();
      await _sdkState.clearLegacyContext();
    } catch (_) {
      throw AdtoError.configError(
        'Could not clear activity saved before the opt-out',
      );
    }
  }

  /// The parts of [initialize] that were skipped while collection was off.
  /// Each checks the choice itself.
  Future<void> _resumeCollection() async {
    await _loadSdkConfig();
    if (_config == null) return;
    await _startTelemetry();
    await _trackAppInstallIfNeeded();
    await _maybeLateClaim();
  }

  /// Device id for telemetry, honoring the device tier: the install-flow
  /// cache first (no second channel read), else a fresh best-effort read.
  Future<String?> _deviceIdForTelemetry() async {
    final cached = _lastDeviceId;
    if (cached != null) return cached;
    if (_config?.collectsDeviceTier != true) return null;
    try {
      final id = await _deviceIdentityService.getDeviceId(
        persist: _config?.persistDeviceId == true,
      );
      if (id != null) _lastDeviceId = id;
      return id;
    } catch (_) {
      return null;
    }
  }

  /// Marks the device active today, for the server's retention read-outs.
  /// It keeps one row per device per UTC day, so the first ping of a day is
  /// sent and the rest are skipped. Fire-and-forget.
  Future<void> _sendDevicePing() async {
    if (!_sdkState.enabled) return;
    final generation = _consentGeneration;
    // The server's UTC day, which it keeps one row per device for.
    final today = _utcDay(_serverClock.now());
    if (_sdkState.pingDay == today) return;
    try {
      final deviceId = await _deviceIdForTelemetry();
      if (deviceId == null) return;
      String? appVersion;
      try {
        appVersion = (await _getAppInfo()).version;
      } catch (_) {}
      if (!_canSend(generation)) return;
      final body = jsonEncode({
        'device_id': deviceId,
        if (appVersion != null) 'app_version': appVersion,
        'os': Platform.operatingSystem,
      });
      final response = await _httpClient
          .post(
            Uri.parse('${_config!.effectiveBaseUrl}/api/v1/device-ping'),
            headers: {
              ..._authHeaders(body),
              HttpHeaders.userAgentHeader: _sdkUserAgent,
            },
            body: body,
          )
          .timeout(_httpTimeout);
      if (response.statusCode >= 200 && response.statusCode < 300) {
        // On the server's clock as this answer told it: the first answer of
        // a launch can be this one.
        await _sdkState.setPingDay(_utcDay(_serverClock.now()));
      }
    } catch (_) {}
  }

  /// The UTC calendar day of [at], as the server counts device days.
  static String _utcDay(DateTime at) =>
      at.toUtc().toIso8601String().substring(0, 10);

  /// Queue sender: one batch to POST /api/v1/events. A 2xx removes the
  /// batch; a 4xx other than 401/408/429 drops it (it can never succeed and
  /// must not wedge the queue head); anything else keeps it
  /// for the next tick.
  Future<EventSendOutcome> _postEventsBatch(
    List<Map<String, Object?>> batch,
  ) async {
    final generation = _consentGeneration;
    try {
      await _installBeforeEvents();
      if (!_canSend(generation)) {
        return EventSendOutcome.retry;
      }
      final deviceId = await _guard(_deviceIdForTelemetry);
      // Collection turned off while this batch waited for the install
      // (up to 45 s): it must not go out after the user said no.
      if (!_canSend(generation)) {
        return EventSendOutcome.retry;
      }
      // The queue holds the phone's times; they go on the clock the batch is
      // signed on (nothing awaited in between), each by the gap known when
      // it was recorded, or the server would move them a second time.
      final events = [for (final e in batch) _serverClock.eventToSend(e)];
      final body = jsonEncode({
        if (deviceId != null) 'device_id': deviceId,
        if (_lastInstallId != null) 'install_id': _lastInstallId,
        'events': events,
      });
      final response = await _httpClient
          .post(
            Uri.parse('${_config!.effectiveBaseUrl}/api/v1/events'),
            headers: {
              ..._authHeaders(body),
              HttpHeaders.userAgentHeader: _sdkUserAgent,
            },
            body: body,
          )
          .timeout(_httpTimeout);
      // An answer that names no request is not AdTo's, such as the sign-in
      // page of a Wi-Fi network: it has not taken the events, and its no
      // drops none.
      if (response.headers['x-request-id'] == null) {
        _log(
          'Events not sent: the answer (${response.statusCode}) is not from AdTo',
        );
        return EventSendOutcome.retry;
      }
      if (response.statusCode >= 200 && response.statusCode < 300) {
        if (!_canSend(generation)) return EventSendOutcome.sent;
        // {accepted, duplicates, rejected: [{index, error}]}. Rejected
        // events never succeed on a resend, so the batch leaves the queue
        // either way; say why in debug builds.
        try {
          final result = jsonDecode(response.body);
          final rejected = result is Map ? result['rejected'] : null;
          if (rejected is List && rejected.isNotEmpty) {
            _log('Events rejected by the server: $rejected');
          }
          // The server no longer knows this install.
          if (result is Map && result['action'] == 'reregister') {
            unawaited(_recoverInstall());
          }
        } catch (_) {}
        // The connection works again: a failed install is tried now.
        if (_lastInstallId == null) unawaited(_retryInstall(force: true));
        return EventSendOutcome.sent;
      }
      if (shouldDropEventBatch(response.statusCode)) {
        _log(
          'Event batch rejected (${response.statusCode}), dropped: ${response.body}',
        );
        return EventSendOutcome.drop;
      }
      return EventSendOutcome.retry;
    } catch (_) {
      return EventSendOutcome.retry;
    }
  }

  Future<void> _enqueueEvent(
    Map<String, Object?> event, {
    bool deduplicateIdentify = false,
  }) async {
    if (_sdkState.denied) return;
    final customerId = _sdkState.customerId;
    final lastOpen = _sdkState.lastOpen;
    await _eventQueue.enqueue({
      ...event,
      if (customerId != null && event['customer_id'] == null)
        'customer_id': customerId,
      // UTC with its Z: the server compares it with its own clock (to drop events queued before an erasure).
      'client_timestamp': DateTime.now().toUtc().toIso8601String(),
      // The clock gap known now, so a send after the phone's clock changed
      // moves this time by the gap it was taken with (never sent).
      if (_serverClock.gapToRecordMs() case final gap?) eventClockGapKey: gap,
      // The re-engagement context and this process's session.
      if (lastOpen != null) ...{
        'open_slug': lastOpen.slug,
        if (lastOpen.clickId != null) 'open_click_id': lastOpen.clickId,
        'open_at': lastOpen.openedAt.toUtc().toIso8601String(),
        if (lastOpen.clockGapMs != null) openClockGapKey: lastOpen.clockGapMs,
      },
      'session_id': _sessionId,
    }, deduplicateIdentify: deduplicateIdentify);
  }

  @override
  Future<void> identify({
    required String customerId,
    String? name,
    String? email,
    String? phone,
    AdtoGender? gender,
    AdtoSignInMethod signInMethod = AdtoSignInMethod.unknown,
  }) async {
    _ensureInitialized();
    if (_sdkState.denied) return;
    final generation = _consentGeneration;
    // An unknown method is not sent, so it cannot replace one the server has.
    final method =
        signInMethod == AdtoSignInMethod.unknown ? null : signInMethod.wire;
    // Skip the event when the customer and fields match the last identify,
    // so apps can call this on every launch without duplicate rows. The key
    // of an identify without a gender or a sign-in method is the one earlier
    // versions wrote, so upgrading the SDK alone sends none.
    final identifyKey = jsonEncode([
      customerId,
      name,
      email,
      phone,
      // With a method the gender keeps its place, so neither reads as the other.
      if (gender != null || method != null) gender?.wire,
      if (method != null) method,
    ]);
    if (identifyKey == _sdkState.lastIdentify) return;
    // An identify held before consent may expire unsent. Only deduplicate
    // it while it is actually queued, and never across a logout.
    final pendingRepeat =
        !_sdkState.enabled && _sdkState.customerId == customerId;
    await _sdkState.setCustomerId(
      customerId,
      identifyKey: _sdkState.enabled ? identifyKey : null,
    );
    if (generation != _consentGeneration) return;
    await _enqueueEvent({
      'type': 'identify',
      'customer_id': customerId,
      if (name != null) 'name': name,
      if (email != null) 'email': email,
      if (phone != null) 'phone': phone,
      if (gender != null) 'gender': gender.wire,
      if (method != null) 'sign_in_method': method,
    }, deduplicateIdentify: pendingRepeat);
  }

  @override
  Future<void> trackConversion({
    required double revenue,
    String? currency,
    String? eventName,
    String? productId,
    String? transactionId,
    String? originalTransactionId,
    AdtoStore? store,
    AdtoPurchaseType? purchaseType,
    int? quantity,
    String? appStoreJws,
    AdtoTransactionType transactionType = AdtoTransactionType.purchase,
    Map<String, dynamic>? metadata,
  }) async {
    _ensureInitialized();
    if (_sdkState.denied) return;
    // NaN or infinity (a failed parse of a store price) is no amount:
    // sending it would fail the whole event, and 0 would be a wrong one.
    if (!revenue.isFinite) {
      _log('trackConversion: revenue $revenue is not a number, not tracked');
      return;
    }
    await _enqueueEvent({
      'type': 'conversion',
      'event_name':
          eventName ??
          (transactionType == AdtoTransactionType.purchase
              ? 'purchase'
              : transactionType.wire),
      'revenue': revenue,
      if (currency != null) 'currency': currency,
      if (productId != null) 'product_id': productId,
      if (transactionId != null) 'transaction_id': transactionId,
      if (originalTransactionId != null)
        'original_transaction_id': originalTransactionId,
      if (store != null) 'store': store.wire,
      if (purchaseType != null) 'purchase_type': purchaseType.wire,
      if (quantity != null) 'quantity': quantity,
      if (appStoreJws != null) 'app_store_jws': appStoreJws,
      'transaction_type': transactionType.wire,
      if (metadata != null) 'metadata': jsonSafeMetadata(metadata),
    });
  }

  @override
  Future<void> trackEvent(
    String eventName, {
    Map<String, dynamic>? data,
  }) async {
    _ensureInitialized();
    if (_sdkState.denied) return;
    await _enqueueEvent({
      'type': 'custom',
      'event_name': eventName,
      if (data != null) 'metadata': jsonSafeMetadata(data),
    });
  }

  /// The last screen reported, sent as the next one's previous_screen.
  String? _lastScreen;

  @override
  Future<void> trackScreenView(
    String name, {
    Map<String, Object?>? params,
  }) async {
    _ensureInitialized();
    if (_sdkState.denied) return;
    var screen = name.trim();
    if (screen.isEmpty) {
      _log('trackScreenView: an empty screen name is not reported');
      return;
    }
    if (screen.length > maxScreenNameLength) {
      screen = screen.substring(0, maxScreenNameLength);
    }
    final kept = screenParams(params);
    final previous = _lastScreen;
    _lastScreen = screen;
    await _enqueueEvent({
      'type': 'screen_view',
      'event_name': screen,
      if (previous != null || kept != null)
        'metadata': {
          if (previous != null) 'previous_screen': previous,
          if (kept != null) 'params': kept,
        },
    });
  }

  @override
  Future<void> flush() async {
    _ensureInitialized();
    await _eventQueue.flush();
  }

  @override
  Future<void> logout() async {
    _ensureInitialized();
    // The customer can't be read, but must not come back once it can.
    if (_sdkState.unreadable) return _sdkState.recordLogout();
    if (_sdkState.denied) return;
    // Forgotten before the first wait, so an event tracked without awaiting
    // this call has no customer. The queued ones keep theirs.
    final forgotten = _sdkState.setCustomerId(null);
    await Future.wait([forgotten, _eventQueue.flush()]);
  }

  // An enable must never overtake a denial, including one whose cleanup
  // failed. A new explicit opt-out can retry the failed operation.
  Future<void>? _optOut;

  Future<void> _saveAndClear() async {
    var saved = true;
    try {
      await _sdkState.setEnabled(false);
    } catch (_) {
      saved = false;
      // The saved state still names the customer, whose identify may be among
      // the events dropped below: the next start must not skip it as sent.
      await _sdkState.recordLogout();
    }
    // What was waiting is dropped even when the no could not be saved: the
    // next start reads the old choice, and would send it.
    _parkedLinks.clear();
    _lastScreen = null;
    _pendingPaste = null;
    _clipboardRead = null;
    var cleared = true;
    try {
      await _eventQueue.clear();
    } catch (_) {
      cleared = false;
    }
    if (!saved) {
      throw AdtoError.configError('Could not save the collection opt-out');
    }
    if (!cleared) {
      throw AdtoError.configError(
        'Opt-out saved but could not clear queued events',
      );
    }
  }

  @override
  Future<void> setEnabled(bool enabled) async {
    _ensureInitialized();
    final generation = _consentGeneration;
    if (!enabled) {
      _discardReportsThrough = _linkArrivals;
      _consentGeneration++;
      _eventQueue.stop();
      _stopInstallRetries();
      final cleanup = _optOut = _saveAndClear();
      await cleanup;
      if (identical(_optOut, cleanup)) _optOut = null;
      return;
    }
    // Settled as the call arrives: a yes over an unreadable choice deletes
    // what was stored, even if a foreground read could answer meanwhile. None
    // is applied from here on, also when the deletion fails.
    final mustClear = _sdkState.unreadable;
    if (mustClear) _sdkState.answerUnreadable();
    if (_optOut != null) await _optOut;
    if (generation != _consentGeneration) return;
    if (mustClear) {
      // The unread choice may have been a denial, so nothing queued before
      // this answer is sent. Cleared before the choice is saved: a process
      // killed in between must not send it on the next start.
      try {
        await _eventQueue.clear();
      } catch (_) {
        // Readable already: another yes cleared and answered meanwhile.
        if (_sdkState.unreadable) {
          throw AdtoError.configError('Could not clear queued events');
        }
      }
      if (generation != _consentGeneration) return;
    }
    // No link that arrived under a no, or an unread choice, is reported: those
    // that came while this answer was clearing included.
    if (_sdkState.denied) _discardReportsThrough = _linkArrivals;
    final changed = await _sdkState.setEnabled(true);
    if (!changed || generation != _consentGeneration) return;
    _eventQueue.start(sender: _postEventsBatch);
    unawaited(_eventQueue.flush());
    unawaited(_loadSdkConfig());
    // A launch that started disabled never registered the install: do it now,
    // once those settings are there.
    unawaited(
      _trackAppInstallIfNeeded().catchError((Object e) {
        _log('Install registration after setEnabled(true) failed: $e');
      }),
    );
    unawaited(_replayParkedLinks());
    if (_config?.collectsDeviceTier == true) unawaited(_sendDevicePing());
  }

  @override
  Future<bool> isEnabled() async {
    _ensureInitialized();
    return _sdkState.enabled;
  }

  @override
  Future<AdtoAppInstallResponse?> getAttributionData() async {
    _ensureInitialized();
    final cached = _appInstallSubject.valueOrNull;
    if (cached != null) return cached;
    // Collection off: no request.
    if (!_sdkState.enabled) return null;
    // By device when device data is on, else by the install id persisted
    // from the first-launch verdict.
    final generation = _consentGeneration;
    final deviceId = await _deviceIdForTelemetry();
    if (!_canSend(generation)) return null;
    final installId = _trackedInstallId;
    final String query;
    if (deviceId != null) {
      query = 'device_id=${Uri.encodeQueryComponent(deviceId)}';
    } else if (installId != null) {
      query = 'install_id=${Uri.encodeQueryComponent(installId)}';
    } else {
      return null;
    }
    try {
      final json = await _api(
        'GET',
        '/api/v1/attribution?$query',
        failure: 'Failed to fetch attribution',
        stillWanted: () => _canSend(generation),
      );
      // organic installs are a 200 with matched:false —
      // the app can tell "organic" from "unknown".
      final verdict = AdtoAppInstallResponse.fromJson(
        json as Map<String, dynamic>,
      );
      // After a no, also one followed by a yes, the answer to a question
      // asked before it is neither saved nor acted on.
      if (_canSend(generation)) {
        _lastInstallId ??= verdict.installId;
        unawaited(_sdkState.setInstallId(verdict.installId));
      }
      return verdict;
    } on AdtoError catch (e) {
      if (e.statusCode == 404) {
        // An install id the server lost: register again.
        if (e.code == 'install_not_found' && _canSend(generation)) {
          unawaited(_recoverInstall());
        }
        return null; // no install known for this device
      }
      rethrow;
    }
  }

  bool _recovering = false;

  /// The server answered `install_not_found` for the install id this
  /// SDK holds (a database restore, a retention purge, a build pointed at a
  /// fresh database). Reset the sentinel and register again with
  /// `recovered_from`; the server never fingerprints that registration.
  Future<void> _recoverInstall() async {
    final lost = _trackedInstallId;
    if (lost == null || _recovering || !_sdkState.enabled) return;
    _recovering = true;
    try {
      if (!await _installState.beginRecovery(lost)) return;
      _log('The server no longer knows install $lost - registering again');
      _lastInstallId = null;
      await _sdkState.setInstallId(null);
      _installTrackingFuture = null;
      await _trackAppInstallIfNeeded();
    } catch (e) {
      _log('Install recovery failed: $e');
    } finally {
      _recovering = false;
    }
  }

  @override
  /// Dispose resources
  Future<void> dispose() async {
    // Before the first await: a link that resolves meanwhile goes nowhere.
    _disposed = true;
    _heldClick = null;
    await _linkSubscription?.cancel();
    await _pasteControlSubscription?.cancel();
    _pasteControlSubscription = null;
    await _linkClickController.close();
    await _appInstallSubject.close();
    // Best-effort final flush, then stop the timer — queued events persist
    // on disk for the next launch.
    await _eventQueue.flush();
    _eventQueue.stop();
    _stopInstallRetries();
    _stopWatchingResume();
    _httpClient.close();
    _initialized = false;
    _config = null;
    _initFuture = null;
    _installTrackingFuture = null;
  }
}

enum _InstallRunKind { settled, inFlight, failed }

/// How one install try ended.
class _InstallRun {
  /// Registered (now or before), or given up: nothing more this session.
  const _InstallRun.settled()
    : kind = _InstallRunKind.settled,
      reason = null,
      recheckIn = null,
      retryAfter = null;

  /// Another try holds the claim: look again after [recheckIn].
  const _InstallRun.inFlight(Duration this.recheckIn)
    : kind = _InstallRunKind.inFlight,
      reason = null,
      retryAfter = null;

  /// Failed for [reason] (install_failure.dart); [retryAfter] when the
  /// server asked for a wait.
  const _InstallRun.failed(String this.reason, {this.retryAfter})
    : kind = _InstallRunKind.failed,
      recheckIn = null;

  final _InstallRunKind kind;
  final String? reason;
  final Duration? recheckIn;
  final Duration? retryAfter;
}

/// Calls [onResume] when the app comes back to the foreground.
class _ResumeObserver extends WidgetsBindingObserver {
  _ResumeObserver(this.onResume);

  final void Function() onResume;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) onResume();
  }
}

/// What one install registration produced, plus the signals still in
/// flight when the POST left.
class _InstallOutcome {
  const _InstallOutcome({
    required this.response,
    required this.referrer,
    this.lateReferrer,
    this.lateClipboard,
    this.clipboard,
    this.meta,
    this.asa = (wanted: false, sent: false),
  });

  final AdtoAppInstallResponse response;
  final ReferrerResult referrer;
  final Future<ReferrerResult>? lateReferrer;
  final Future<_PastedLink?>? lateClipboard;

  /// The pasteboard link that rode on the registration, with its read's
  /// mark (cleared only if the verdict credited it).
  final _PastedLink? clipboard;

  /// Meta's on-device referrer as it rode on the registration.
  final MetaReferrer? meta;

  /// The Apple Ads token in the request that was answered.
  final ({bool wanted, bool sent}) asa;
}

/// A link read from the pasteboard, with the pasteboard's change
/// counter at that read: the mark only this read's verdict clears against.
typedef _PastedLink = ({String url, int? mark});

/// Parses an AdTo link URL into {username, slug}.
///
/// Supported forms (public so it is unit-testable):
///  - `https://<username>.<linkRoot>/<slug>`       production subdomain mode
///    (linkRoot defaults to the API host; set `linkRootDomain` when links
///    live on a different root than the API, e.g. API `app.example.com`
///    with links `{username}.example.com`)
///  - `<baseHost>/r/<username>/<slug>`             path mode
///  - `https://localhost:3000?user=<u>/<s>`        development query mode
///  - `<scheme>://<anything>?…adto_l=<u>/<s>`        custom scheme: every scheme
///    URI the server builds names its link in adto_l, because with a deep-link
///    path the host and path are the app's own route (myapp://products/42)
///  - `adto://<username>/<slug>`                 development scheme, untagged
Map<String, String>? parseAdtoUrl(
  Uri uri,
  String baseUrl, {
  String? linkRootDomain,
  List<String> linkDomains = const [],
  String? username,
}) {
  final host = uri.host;
  final pathSegments = uri.pathSegments;

  // Development URL: localhost:3000?user=username/slug
  if (host.contains('localhost') && uri.queryParameters.containsKey('user')) {
    final userParam = uri.queryParameters['user']!;
    final parts = userParam.split('/');
    if (parts.length != 2) {
      return null;
    }
    return {'username': parts[0], 'slug': parts[1]};
  }

  // Custom scheme: the link is named by adto_l, never by the URI's shape, so
  // an app's own route (myapp://products/42) is not mistaken for a link.
  if (uri.scheme != 'http' && uri.scheme != 'https') {
    final tagged = uri.queryParameters['adto_l'];
    if (tagged != null) return _parseLinkTag(tagged);
    // Development convenience only: adto://username/slug, no tag.
    if (uri.scheme == 'adto' && host.isNotEmpty && pathSegments.isNotEmpty) {
      return {'username': host, 'slug': pathSegments[0]};
    }
    return null;
  }

  final baseHost = Uri.parse(baseUrl).host;
  // Links may hang off a different root than the API (split deployment).
  final linkRoot =
      (linkRootDomain == null || linkRootDomain.isEmpty)
          ? baseHost
          : linkRootDomain;

  // The account's custom link domain: <domain>/<slug>, or the path
  // form <domain>/r/<username>/<slug>. The username is this key's own
  // account ('' until the server named it). Hosts that are the API host or
  // under the link root are not custom domains, whatever the list says.
  final custom = linkDomains
      .map((d) => d.trim().toLowerCase().replaceAll(RegExp(r'[.]+$'), ''))
      .where((d) => d.isNotEmpty && d != baseHost && !d.endsWith('.$linkRoot'));
  if (custom.contains(host.toLowerCase())) {
    if (pathSegments.length >= 3 && pathSegments.first == 'r') {
      return {'username': pathSegments[1], 'slug': pathSegments[2]};
    }
    if (pathSegments.isEmpty) return null;
    return {'username': username ?? '', 'slug': pathSegments[0]};
  }

  // Subdomain mode: username.<linkRoot>/slug
  if (host != baseHost && host.endsWith('.$linkRoot')) {
    final username = host.substring(0, host.length - linkRoot.length - 1);
    if (username.isEmpty || username.contains('.') || pathSegments.isEmpty) {
      return null;
    }
    return {'username': username, 'slug': pathSegments[0]};
  }

  // Path mode on the backend host: only the explicit /r/<u>/<s> form
  if (host == baseHost &&
      pathSegments.length >= 3 &&
      pathSegments.first == 'r') {
    return {'username': pathSegments[1], 'slug': pathSegments[2]};
  }

  return null;
}

final RegExp _linkTagRe = RegExp(
  r'^([A-Za-z0-9][A-Za-z0-9._-]*)/([A-Za-z0-9_-]{1,128})$',
);

/// `adto_l=<username>/<slug>` (query-decoded, so `%2F` arrives as `/`).
Map<String, String>? _parseLinkTag(String value) {
  final m = _linkTagRe.firstMatch(value.trim());
  if (m == null) return null;
  return {'username': m.group(1)!, 'slug': m.group(2)!};
}

/// A link that arrived while collection was off: its click and open
/// wait for setEnabled(true) in the same consent generation.
class _ParkedLink {
  const _ParkedLink({
    required this.uri,
    required this.username,
    required this.slug,
    required this.clickId,
    required this.receivedAt,
    required this.inApp,
    required this.generation,
  });

  final Uri uri;
  final String username;
  final String slug;
  final String? clickId;
  final DateTime receivedAt;
  final bool inApp;
  final int generation;
}
