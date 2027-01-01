import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_adto/flutter_adto.dart';
import 'package:flutter_adto/src/adto_impl.dart';
import 'package:flutter_test/flutter_test.dart' hide Matcher;
import 'package:http/http.dart' as http;

import '../sdk_harness_test.dart' show Harness;
import 'format.dart';

/// Runs one case of behaviour-cases.json against the real SDK: the harness of
/// sdk_harness_test.dart for the plugins and the network, with files in memory
/// and timers that only move when a step says that time passes.
///
/// Dart cannot replace `DateTime.now()`. So when time passes, the timers move
/// forward and the times the SDK saved move back by as much: the SDK sees the
/// same distances. What it holds in memory cannot be moved, so a case checks
/// the time of something made before a `wait` only after a relaunch.
Future<void> runCase(
  BehaviourFile file,
  BehaviourCase behaviourCase,
  String platform,
) async {
  String day() => DateTime.now().toUtc().toIso8601String().substring(0, 10);
  // A run over midnight UTC would see two days: it starts again.
  while (true) {
    final started = day();
    Object? failure;
    try {
      await _Run(file, behaviourCase, platform).run();
    } catch (e) {
      failure = e;
    }
    if (day() != started) continue;
    if (failure != null) throw failure;
    return;
  }
}

/// Requests the SDK makes for itself, checked by `all_requests` or when a case
/// lists them.
bool _isBackground(String send) =>
    send == 'GET /api/v1/sdk-config' ||
    send == 'POST /api/v1/device-ping' ||
    send.startsWith('GET /api/v1/resolve/');

const _stateFile = '.adto_sdk_state.json';

class _Sent {
  _Sent(this.send, this.headers, this.body) : at = DateTime.now();
  final String send;
  final Map<String, String> headers;
  final Object? body;
  final DateTime at;

  @override
  String toString() => '$send ${body == null ? '' : jsonEncode(body)}';
}

class _Call {
  _Call(this.name, {required this.fails});
  final String name;
  final bool fails;
  bool done = false;
  Object? error;
}

/// A list something is added to and a case checks bit by bit.
class _Log<T> {
  final all = <T>[];
  int checked = 0;
  List<T> get unchecked => all.sublist(checked);
  List<T> take() {
    final news = unchecked;
    checked = all.length;
    return news;
  }
}

class _Run {
  _Run(this.file, this.behaviourCase, this.platform);

  final BehaviourFile file;
  final BehaviourCase behaviourCase;
  final String platform;

  final harness = Harness();
  final time = _VirtualTime();
  final phone = <String, _StoredFile>{};
  final problems = <String>[];
  final started = Stopwatch()..start();
  late final Zone zone;
  late final Matcher matcher = Matcher(day: _day);

  final requests = _Log<_Sent>();
  final calls = <_Call>[];
  final links = <String, _Log<AdtoLinkClick>>{};
  final installs = <String, _Log<AdtoAppInstallResponse>>{};
  final returned = <String, AdtoLinkClick?>{};
  int referrerReadsBefore = 0;
  final clockStart = DateTime.now();

  bool running = false;
  final answers = <String, List<Json>>{};
  final answered = <String, int>{};
  Duration serverAhead = Duration.zero;

  /// When the last registration was answered, and the least time the SDK
  /// leaves between a try's end and one the app coming back starts.
  Duration? installAnsweredAt;
  late Duration installRetrySpacing;

  TestWidgetsFlutterBinding get binding => TestWidgetsFlutterBinding.instance;

  Future<void> run() async {
    await harness.setUp();
    final realDirectory = harness.dir;
    final messenger = binding.defaultBinaryMessenger;
    // No plugin call leaves for the engine, whose answer would take real time.
    messenger.allMessagesHandler =
        (_, handler, message) =>
            handler == null ? Future.value() : handler(message);
    zone = IOOverrides.runZoned(
      () => Zone.current.fork(
        specification: time.specification(
          (error) => problems.add('an error nobody caught: $error'),
        ),
      ),
      createFile: (path) => _MemoryFile(phone, path, problems),
    );
    try {
      harness.dir = Directory('/adto');
      harness.answer = _answer;
      harness.deviceId = 'device-1';
      FlutterAdtoImpl.debugIsIOS = platform == 'ios';
      FlutterAdtoImpl.debugIsAndroid = platform == 'android';
      await _newProcess();
      _prepare();
      for (final (i, step) in behaviourCase.steps.indexed) {
        final name = 'step ${i + 1} (${stepName(step)})';
        try {
          await _step(step);
          _checkCalls();
        } on CaseFailure catch (e) {
          throw CaseFailure('$name: ${e.message}');
        }
      }
      _checkNothingLeft();
    } finally {
      time.timers.clear();
      await _newProcess();
      time.timers.clear();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      FlutterAdtoImpl.debugIsIOS = null;
      FlutterAdtoImpl.debugIsAndroid = null;
      messenger.allMessagesHandler = null;
      harness.dir = realDirectory;
      await harness.tearDown();
    }
  }

  // ---- the phone and the server ---------------------------------------

  void _prepare() {
    final start = behaviourCase.start;
    final setup = start['setup'];
    if (setup != null) _writeFiles(file.setups[setup] as Json);
    _writeFiles(start['files'] as Json? ?? const {});
    _setAnswers(start['answers'] as Json? ?? const {});
    _setReferrers(start['referrers'] as Json? ?? file.referrers);
    harness.adReportEndpoints = start['info_plist'] as Json? ?? const {};
    final ahead = start['server_ahead'] as String?;
    if (ahead != null) serverAhead = parseDuration(ahead);
  }

  /// The process ends and its place is taken by one that has not started.
  Future<void> _newProcess() async {
    running = false;
    // With its timers go the answers that were still on their way.
    time.timers.clear();
    calls.clear();
    links.clear();
    installs.clear();
    harness
      ..initialLink = null
      ..replayInitialLinkOnListen = false
      ..launchedFromHistory = false;
    var reset = false;
    zone.run(() => unawaited(harness.relaunch().then((_) => reset = true)));
    await _settle();
    if (!reset) throw StateError('the last process did not come to rest');
    FlutterAdtoImpl.instance.linkNow = () => clockStart.add(time.now);
    referrerReadsBefore = harness.installReferrerReads;
    installRetrySpacing = FlutterAdtoImpl.installRetrySpacing;
    installAnsweredAt = null;
  }

  void _writeFiles(Json files) {
    for (final MapEntry(key: name, value: contents) in files.entries) {
      final stored = phone.putIfAbsent(name, _StoredFile.new);
      if (contents is List) {
        stored
          ..text = contents.map((e) => '${jsonEncode(_startValue(e))}\n').join()
          ..unreadable = false;
      } else if (contents is Json && contents.containsKey(r'$text')) {
        stored
          ..text = contents[r'$text'] as String
          ..unreadable = false;
      } else if (contents is Json && contents.containsKey(r'$unreadable')) {
        stored
          ..text ??= ''
          ..unreadable = contents[r'$unreadable'] as bool;
      } else if (contents is Json && contents.containsKey(r'$write_fails')) {
        stored.writeFails = contents[r'$write_fails'] as bool;
      } else {
        stored
          ..text = jsonEncode(_startValue(contents))
          ..unreadable = false;
      }
    }
  }

  Object? _startValue(Object? value) {
    if (value is List) return value.map(_startValue).toList();
    if (value is! Json) return value;
    final at = value[r'$time'];
    if (at != null) {
      final moment = DateTime.now().add(parseDuration(at as String));
      return moment.toUtc().toIso8601String();
    }
    final day = value[r'$day'];
    if (day != null) return _day(parseDuration(day as String));
    return value.map((k, v) => MapEntry(k, _startValue(v)));
  }

  void _setAnswers(Json changes) {
    for (final MapEntry(key: path, value: answer) in changes.entries) {
      answered.remove(path);
      if (answer == null) {
        answers.remove(path);
      } else {
        answers[path] = answer is List ? answer.cast<Json>() : [answer as Json];
      }
    }
  }

  void _setReferrers(Json referrers) {
    harness.installReferrersHold = _Delay(
      parseDuration(referrers['delay'] as String? ?? '0s'),
    );
    harness.installReferrers = {
      for (final e in (referrers['stores'] as Json).entries)
        e.key: {
          for (final f in (e.value as Json).entries)
            f.key == 'install_begin_ts' ? 'installBeginTs' : f.key: f.value,
          'attempts': 1,
          'waitMs': 5,
        },
    };
  }

  /// The case's answer for [path], else the file's own: the exact path, then
  /// a pattern, then `*`.
  Json _answerFor(String path) {
    for (final table in [answers, file.answers]) {
      final key =
          table.containsKey(path)
              ? path
              : table.keys.firstWhere(
                (k) => k != '*' && _matchesPath(k, path),
                orElse: () => '*',
              );
      final entry = table[key];
      if (entry == null) continue;
      if (entry is Json) return entry;
      final list = (entry as List).cast<Json>();
      final n = answered.update(key, (n) => n + 1, ifAbsent: () => 0);
      return list[n < list.length ? n : list.length - 1];
    }
    throw FormatError('no answer for $path');
  }

  static bool _matchesPath(String pattern, String path) {
    final a = pattern.split('/'), b = path.split('/');
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != '*' && a[i] != b[i]) return false;
    }
    return true;
  }

  Future<http.Response?> _answer(http.Request request) async {
    final path = request.url.path;
    requests.all.add(
      _Sent(
        '${request.method} $path',
        request.headers,
        request.body.isEmpty ? null : jsonDecode(request.body),
      ),
    );
    final answer = _answerFor(path);
    await Future<void>.delayed(
      parseDuration(answer['delay'] as String? ?? '0s'),
    );
    if (path == '/api/v1/app-installs') installAnsweredAt = time.now;
    _setSpacing();
    if (answer['offline'] == true) {
      throw http.ClientException('No connection', request.url);
    }
    final serverNow = DateTime.now().add(serverAhead);
    final headers = {
      'content-type': 'application/json',
      'date': HttpDate.format(serverNow),
      'x-request-id': 'r-${requests.all.length}',
      ...?(answer['headers'] as Json?)?.cast<String, String>(),
    };
    if (answer['checks_clock'] == true) {
      final signed = int.parse(request.headers['x-adto-timestamp']!);
      final off = serverNow.millisecondsSinceEpoch ~/ 1000 - signed;
      if (off.abs() > 30 * 60) {
        return http.Response(
          '{"error":{"code":"stale_timestamp","message":"The clock is off",'
          '"request_id":"r"}}',
          401,
          headers: headers,
        );
      }
    }
    final wire = answer['wire'];
    final body = answer['body'] ?? _answerBody(path);
    return http.Response(
      wire != null ? _wire(wire as String) : jsonEncode(body),
      answer['status'] as int? ?? 200,
      headers: headers,
    );
  }

  /// A real answer of the server, read outside the case's files.
  static String _wire(String name) => Zone.root.run(
    () => File('test/fixtures/wire/$name.json').readAsStringSync(),
  );

  /// An answer that names no body has the file's own for that path.
  Object? _answerBody(String path) {
    for (final MapEntry(:key, :value) in file.answers.entries) {
      if (key != '*' && !_matchesPath(key, path)) continue;
      final answer = value as Json;
      final wire = answer['wire'];
      return wire == null ? answer['body'] : jsonDecode(_wire(wire as String));
    }
    return null;
  }

  // ---- time ------------------------------------------------------------

  /// The case's clock starts at noon UTC, whatever the real one says.
  static const _noon = Duration(hours: 12);

  int _dayNumber(Duration sinceStart) =>
      ((_noon + sinceStart).inMilliseconds / Duration.millisecondsPerDay)
          .floor();

  String _day(Duration offset) {
    final days = _dayNumber(time.now + offset) - _dayNumber(time.now);
    final today = DateTime.now().toUtc();
    return DateTime.utc(
      today.year,
      today.month,
      today.day + days,
    ).toIso8601String().substring(0, 10);
  }

  /// Runs what is ready: no time passes. Every event-loop turn empties the
  /// microtask queue, and all else the SDK waits for is a timer of [time].
  Future<void> _settle() async {
    for (var idle = 0; idle < 2; idle++) {
      await _turn();
      while (time.fireDue()) {
        idle = 0;
        await _turn();
      }
    }
  }

  /// One turn of the real event loop.
  Future<void> _turn() {
    final done = Completer<void>();
    Zone.root.run(() => Timer.run(done.complete));
    return done.future;
  }

  Future<void> _wait(Duration duration) async {
    final end = time.now + duration;
    while (true) {
      await _settle();
      final next = time.nextDue;
      if (next == null || next > end) break;
      _pass(next - time.now);
    }
    _pass(end - time.now);
    await _settle();
  }

  void _pass(Duration duration) {
    final days = _dayNumber(time.now + duration) - _dayNumber(time.now);
    time.now += duration;
    for (final MapEntry(key: name, value: stored) in phone.entries) {
      stored.moveBack(duration, days: name == _stateFile ? days : 0);
    }
    _setSpacing();
  }

  /// The SDK measures this one with the real clock, which stands still here.
  void _setSpacing() {
    final at = installAnsweredAt;
    if (at == null) return;
    final left = installRetrySpacing - (time.now - at);
    FlutterAdtoImpl.installRetrySpacing =
        left.isNegative ? Duration.zero : left;
  }

  // ---- steps -----------------------------------------------------------

  FlutterAdto get sdk => FlutterAdto();

  Future<void> _step(Json step) async {
    final name = stepName(step);
    final value = step[name];
    switch (name) {
      case 'close':
        if (!running) throw FormatError('close: the app is not running');
        _checkDeliveries();
        await _newProcess();
      case 'background' || 'foreground':
        zone.run(
          () => binding.handleAppLifecycleStateChanged(
            name == 'background'
                ? AppLifecycleState.paused
                : AppLifecycleState.resumed,
          ),
        );
      case 'listen':
        for (final MapEntry(key: what, value: name)
            in (value as Json).entries) {
          _listen(what, name as String);
        }
      case 'wait':
        await _wait(parseDuration(value as String));
      case 'answers':
        _setAnswers(value as Json);
      case 'referrers':
        _setReferrers(value as Json);
      case 'files':
        _writeFiles(value as Json);
      case 'together':
        for (final part in (value as List).cast<Json>()) {
          _callStep(part);
        }
      case 'expect':
        await _expect(value as Json);
        return;
      default:
        _callStep(step);
    }
    await _settle();
  }

  void _callStep(Json step) {
    final name = stepName(step);
    final value = step[name];
    final fields = value is Json ? value : const <String, Object?>{};
    String? text(String key) => fields[key] as String?;
    void call(Future<void> Function() body) {
      final call = _Call(name, fails: step['fails'] == true);
      calls.add(call);
      zone.run(
        () => unawaited(
          Future.sync(body).then(
            (_) => call.done = true,
            onError: (Object e) {
              call.done = true;
              call.error = e;
            },
          ),
        ),
      );
    }

    T byWire<T>(List<T> values, String Function(T) wire, String text) =>
        values.firstWhere(
          (v) => wire(v) == text,
          orElse: () => throw FormatError('$name: unknown value "$text"'),
        );

    switch (name) {
      case 'launch':
        if (running) throw FormatError('launch: the app is already running');
        for (final only in ['background', 'process']) {
          if (fields.containsKey(only)) {
            throw FormatError('launch.$only: Flutter starts with the app');
          }
        }
        running = true;
        harness
          ..initialLink = text('link')
          ..replayInitialLinkOnListen = fields['link_twice'] == true
          ..launchedFromHistory = fields['from_recents'] == true;
        final config = fields['config'] as Json?;
        call(
          () => sdk.initialize(
            AdtoConfig(
              apiKey: file.config['api_key'] as String,
              baseUrl: file.config['base_url'] as String,
              linkRootDomain: file.config['link_root_domain'] as String,
              enabled: config?['enabled'] as bool? ?? true,
            ),
          ),
        );
      case 'link':
        zone.run(() => harness.emitLink(value as String));
      case 'handle_url':
        final as = text('as')!;
        call(() async => returned[as] = await sdk.handleUrl(text('url')!));
      case 'initial_link':
        final as = text('as')!;
        call(() async => returned[as] = await sdk.getInitialLink());
      case 'set_enabled':
        call(() => sdk.setEnabled(value as bool));
      case 'identify':
        final gender = text('gender');
        final method = text('sign_in_method') ?? 'unknown';
        final genders = {'female': AdtoGender.female, 'male': AdtoGender.male};
        call(
          () => sdk.identify(
            customerId: text('customer_id')!,
            name: text('name'),
            email: text('email'),
            phone: text('phone'),
            gender: gender == null ? null : genders[gender],
            signInMethod: byWire(
              AdtoSignInMethod.values,
              (v) => v.wire,
              method,
            ),
          ),
        );
      case 'logout':
        call(sdk.logout);
      case 'track_event':
        for (var i = 0; i < (fields['times'] as int? ?? 1); i++) {
          call(
            () => sdk.trackEvent(text('name')!, data: fields['data'] as Json?),
          );
        }
      case 'track_conversion':
        final revenue = fields['revenue'];
        final store = text('store');
        call(
          () => sdk.trackConversion(
            revenue:
                revenue == 'NaN' ? double.nan : (revenue as num).toDouble(),
            currency: text('currency'),
            eventName: text('event_name'),
            transactionId: text('transaction_id'),
            store:
                store == null
                    ? null
                    : byWire<AdtoStore>(AdtoStore.values, (v) => v.wire, store),
            transactionType: byWire(
              AdtoTransactionType.values,
              (v) => v.wire,
              text('transaction_type') ?? 'purchase',
            ),
          ),
        );
      case 'flush':
        call(sdk.flush);
      default:
        throw FormatError('unknown step "$name"');
    }
  }

  void _listen(String what, String as) {
    if (links.containsKey(as) || installs.containsKey(as)) {
      throw FormatError('listen: "$as" is already listening');
    }
    zone.run(() {
      if (what == 'links') {
        final log = links[as] = _Log();
        sdk.onLinkClick.listen(log.all.add);
      } else {
        final log = installs[as] = _Log();
        sdk.onAppInstalled.listen(log.all.add);
      }
    });
  }

  // ---- checks ----------------------------------------------------------

  Duration get _slack => started.elapsed + const Duration(seconds: 2);

  void _same(Object? expected, Object? actual, String at, {DateTime? now}) {
    final wrong = matcher.difference(
      expected,
      actual,
      now: now ?? DateTime.now(),
      slack: _slack,
      at: at,
    );
    if (wrong != null) throw CaseFailure(wrong);
  }

  Future<void> _expect(Json expect) async {
    for (final MapEntry(key: what, value: value) in expect.entries) {
      switch (what) {
        case 'requests' || 'all_requests':
          _expectRequests(
            (value as List).cast<Json>(),
            all: what == 'all_requests',
          );
        case 'links':
          for (final MapEntry(key: name, value: clicks)
              in (value as Json).entries) {
            final log = links[name];
            if (log == null) throw FormatError('nobody listens as "$name"');
            _same(clicks, log.take().map(_clickJson).toList(), 'links.$name');
          }
        case 'installs':
          for (final MapEntry(key: name, value: list)
              in (value as Json).entries) {
            final log = installs[name];
            if (log == null) throw FormatError('nobody listens as "$name"');
            _same(
              list,
              log.take().map(_verdictJson).toList(),
              'installs.$name',
            );
          }
        case 'returned':
          for (final MapEntry(key: name, value: click)
              in (value as Json).entries) {
            if (!returned.containsKey(name)) {
              throw CaseFailure('returned.$name: the call has not returned');
            }
            final got = returned[name];
            _same(
              click,
              got == null ? null : _clickJson(got),
              'returned.$name',
            );
          }
        case 'enabled':
          bool? enabled;
          zone.run(() => unawaited(sdk.isEnabled().then((v) => enabled = v)));
          await _settle();
          _same(value, enabled, 'enabled');
        case 'files':
          for (final e in (value as Json).entries) {
            _expectFile(e.key, e.value);
          }
        case 'referrer_reads':
          _same(
            value,
            harness.installReferrerReads - referrerReadsBefore,
            'referrer_reads',
          );
        default:
          throw FormatError('unknown expectation "$what"');
      }
    }
  }

  void _expectRequests(List<Json> expected, {required bool all}) {
    final listed = {for (final e in expected) e['send'] as String};
    final sent = [
      for (final r in requests.take())
        if (all || !_isBackground(r.send) || listed.contains(r.send)) r,
    ];
    for (final send in {...listed, ...sent.map((r) => r.send)}) {
      final want = expected.where((e) => e['send'] == send).toList();
      final got = sent.where((r) => r.send == send).toList();
      if (want.length != got.length) {
        throw CaseFailure(
          '$send: ${got.length} sent, expected ${want.length}'
          '${got.isEmpty ? '' : '\n  ${got.join('\n  ')}'}',
        );
      }
      for (final (i, request) in got.indexed) {
        final at = got.length == 1 ? send : '$send no. ${i + 1}';
        final body = want[i]['body'], headers = want[i]['headers'];
        if (body != null) {
          _same(body, request.body, '$at body', now: request.at);
        }
        if (headers != null) {
          _same(headers, request.headers, '$at headers', now: request.at);
        }
      }
    }
  }

  void _expectFile(String name, Object? expected) {
    final text = phone[name]?.text;
    final special = expected is Json ? expected : const <String, Object?>{};
    if (special.containsKey(r'$absent')) {
      if (text != null) throw CaseFailure('$name is there: $text');
    } else if (special.containsKey(r'$text')) {
      _same(special[r'$text'], text, name);
    } else if (expected is List) {
      final lines = const LineSplitter().convert(text ?? '');
      _same(expected, [
        for (final line in lines)
          if (line.isNotEmpty) jsonDecode(line),
      ], name);
    } else {
      if (text == null) throw CaseFailure('$name is not there');
      Object? contents;
      try {
        contents = jsonDecode(text);
      } on FormatException {
        throw CaseFailure('$name is not JSON: $text');
      }
      _same(expected, contents, name);
    }
  }

  static Json _clickJson(AdtoLinkClick c) => {
    'url': c.originalUrl,
    'slug': c.slug,
    'username': c.username,
    'in_app': c.inApp,
    'resolved': c.linkResolution != null,
  };

  static Json _verdictJson(AdtoAppInstallResponse v) => {
    'matched': v.matched,
    'install_id': v.installId,
    'claim': v.claim,
  };

  /// A call that failed though the case does not say so, or did not though it
  /// does.
  void _checkCalls() {
    if (problems.isNotEmpty) throw CaseFailure(problems.join('\n'));
    for (final call in calls) {
      if (!call.fails && call.error != null) {
        throw CaseFailure('${call.name} failed: ${call.error}');
      }
      if (call.fails && call.error == null) {
        throw CaseFailure('${call.name} did not fail');
      }
    }
    calls.removeWhere((c) => c.done);
  }

  void _checkDeliveries() {
    for (final MapEntry(key: name, value: log)
        in {...links, ...installs}.entries) {
      if (log.unchecked.isNotEmpty) {
        throw CaseFailure(
          'delivered to "$name" and not expected: ${log.unchecked}',
        );
      }
    }
  }

  void _checkNothingLeft() {
    _checkDeliveries();
    final left = requests.unchecked.where((r) => !_isBackground(r.send));
    if (left.isNotEmpty) {
      throw CaseFailure('sent and not expected: ${left.join('\n  ')}');
    }
  }
}

// ---- virtual time ------------------------------------------------------

/// The timers of the SDK's zone, on a clock only the runner moves.
class _VirtualTime {
  Duration now = Duration.zero;
  final timers = <_VirtualTimer>[];

  Duration? get nextDue => _next?.due;

  /// The earliest timer; of those due together, the one made first.
  _VirtualTimer? get _next => timers.fold<_VirtualTimer?>(
    null,
    (first, t) => first == null || t.due < first.due ? t : first,
  );

  bool fireDue() {
    final timer = _next;
    if (timer == null || timer.due > now) return false;
    timer.fire();
    return true;
  }

  ZoneSpecification specification(void Function(Object) onError) =>
      ZoneSpecification(
        createTimer:
            (_, _, _, duration, f) =>
                _VirtualTimer(this, duration, (_) => f(), repeats: false),
        createPeriodicTimer:
            (_, _, _, period, f) =>
                _VirtualTimer(this, period, f, repeats: true),
        handleUncaughtError: (_, _, _, error, _) => onError(error),
      );
}

class _VirtualTimer implements Timer {
  _VirtualTimer(
    this.time,
    Duration wait,
    this.callback, {
    required this.repeats,
  }) : wait = wait.isNegative ? Duration.zero : wait {
    due = time.now + this.wait;
    time.timers.add(this);
  }

  final _VirtualTime time;
  final Duration wait;
  final void Function(Timer) callback;
  final bool repeats;
  late Duration due;

  void fire() {
    tick++;
    time.timers.remove(this);
    if (repeats) {
      due += wait;
      time.timers.add(this);
    }
    callback(this);
  }

  @override
  int tick = 0;
  @override
  bool get isActive => time.timers.contains(this);
  @override
  void cancel() => time.timers.remove(this);
}

/// Holds each referrer read for [_wait] of the case's time.
class _Delay implements Completer<void> {
  _Delay(this._wait);
  final Duration _wait;
  @override
  Future<void> get future => Future.delayed(_wait);
  @override
  bool get isCompleted => false;
  @override
  void complete([FutureOr<void>? value]) {}
  @override
  void completeError(Object error, [StackTrace? stackTrace]) {}
}

// ---- files in memory ---------------------------------------------------

class _StoredFile {
  String? text;
  bool unreadable = false;
  bool writeFails = false;

  static final _iso = RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d');

  /// Moves every time in the file [by] back, and `ping_day` by [days].
  void moveBack(Duration by, {required int days}) {
    final before = text;
    if (before == null || by == Duration.zero) return;
    final moved = [
      for (final line in before.split('\n')) _moveLine(line, by, days),
    ];
    text = moved.join('\n');
  }

  static String _moveLine(String line, Duration by, int days) {
    final Object? json;
    try {
      json = jsonDecode(line);
    } on FormatException {
      return line;
    }
    Object? move(Object? v, [String? key]) {
      if (v is List) return v.map(move).toList();
      if (v is Json) return v.map((k, x) => MapEntry(k, move(x, k)));
      if (v is! String) return v;
      if (key == 'ping_day') {
        final day = DateTime.parse('${v}T00:00:00Z');
        return DateTime.utc(
          day.year,
          day.month,
          day.day - days,
        ).toIso8601String().substring(0, 10);
      }
      return _iso.hasMatch(v)
          ? DateTime.parse(v).subtract(by).toIso8601String()
          : v;
    }

    return jsonEncode(move(json));
  }
}

/// The part of [File] the SDK uses, on the case's files. Each operation ends
/// in a later event-loop turn, as a real one does.
class _MemoryFile implements File {
  _MemoryFile(this._phone, this.path, this._problems);

  final Map<String, _StoredFile> _phone;
  final List<String> _problems;

  @override
  final String path;

  String get _name => path.split('/').last;
  _StoredFile? get _stored => _phone[_name];

  Future<T> _later<T>(T Function() body) => Future(body);

  String _read() {
    final text = _stored?.text;
    if (text == null) {
      throw PathNotFoundException(path, const OSError('No such file', 2));
    }
    if (_stored!.unreadable) {
      throw FileSystemException('Cannot be read', path);
    }
    return text;
  }

  /// A write to the temporary file beside it counts as one to the file.
  void _write(String text) {
    final target = _phone[_name.replaceFirst(RegExp(r'\.tmp$'), '')];
    if (target?.writeFails == true) {
      throw FileSystemException('Cannot be written', path);
    }
    _phone.putIfAbsent(_name, _StoredFile.new)
      ..text = text
      ..unreadable = false;
  }

  @override
  Future<bool> exists() => _later(() => _stored?.text != null);
  @override
  Future<String> readAsString({Encoding encoding = utf8}) => _later(_read);
  @override
  Future<Uint8List> readAsBytes() =>
      _later(() => Uint8List.fromList(utf8.encode(_read())));
  @override
  Future<List<String>> readAsLines({Encoding encoding = utf8}) =>
      _later(() => const LineSplitter().convert(_read()));

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) => _later(() {
    _write(contents);
    return this;
  });

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) => _later(() {
    _write('');
    return _MemoryWriter(this);
  });

  @override
  Future<File> rename(String newPath) => _later(() {
    final to = _MemoryFile(_phone, newPath, _problems);
    to._write(_read());
    _stored!.text = null;
    return to;
  });

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) => _later(() {
    _read();
    _stored!.text = null;
    return this;
  });

  @override
  Object? noSuchMethod(Invocation invocation) {
    _problems.add('the runner has no File.${invocation.memberName}');
    return super.noSuchMethod(invocation);
  }
}

class _MemoryWriter implements RandomAccessFile {
  _MemoryWriter(this._file);
  final _MemoryFile _file;

  @override
  String get path => _file.path;

  @override
  Future<RandomAccessFile> writeString(
    String string, {
    Encoding encoding = utf8,
  }) => _file._later(() {
    _file._write(_file._read() + string);
    return this;
  });
  @override
  Future<RandomAccessFile> flush() => _file._later(() => this);
  @override
  Future<void> close() => _file._later(() {});

  @override
  Object? noSuchMethod(Invocation invocation) {
    _file._problems.add('the runner has no RandomAccessFile method');
    return super.noSuchMethod(invocation);
  }
}
