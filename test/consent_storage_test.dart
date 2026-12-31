import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_adto/flutter_adto.dart';
import 'package:flutter_adto/src/services/event_queue_service.dart';
import 'package:flutter_adto/src/services/install_state_store.dart';
import 'package:flutter_adto/src/services/sdk_config_store.dart';
import 'package:flutter_adto/src/services/sdk_state_store.dart';
import 'package:flutter_adto/src/services/sdk_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'sdk_harness_test.dart' show Harness;

bool _isLinkReport(String path) =>
    path.contains('/resolve/') ||
    path.contains('/clicks') ||
    path.contains('/app-opens');

void main() {
  const key = 'adto_0123456789abcdef0123456789abcdef';
  const config = AdtoConfig(apiKey: key);
  final storageError = throwsA(
    isA<AdtoError>().having((e) => e.type, 'type', AdtoErrorType.configuration),
  );
  late Harness h;
  late File state;
  late File queue;

  setUp(() async {
    _LockableFile.locked = true;
    _LockableFile.hold = null;
    _LockableFile.failAfter = null;
    h = Harness();
    await h.setUp();
    state = File('${h.dir.path}/.adto_sdk_state.json');
    queue = File('${h.dir.path}/.adto_event_queue.jsonl');
  });
  tearDown(() => h.tearDown());

  Future<void> expectSilent() async {
    final sdk = FlutterAdto();
    expect(await sdk.isEnabled(), isFalse);
    await sdk.trackEvent('denied');
    await sdk.flush();
    await h.settle();
    expect(h.paths, isEmpty);
  }

  Future<void> restartDenied() async {
    await h.relaunch();
    await FlutterAdto().initialize(config);
    await expectSilent();
    expect(EventQueueService().pendingCount, 0);
    expect(await queue.readAsString(), isEmpty);
    expect(SdkStateStore().customerId, isNull);
    await FlutterAdto().setEnabled(true);
    await h.settle();
    expect(h.paths, isNot(contains('POST /api/v1/events')));
  }

  test(
    'failed denial retries once, reports an error and stops delivery',
    () async {
      final sdk = FlutterAdto();
      await sdk.initialize(config);
      await h.settle();
      await sdk.trackEvent('before');
      h.requests.clear();
      var attempts = 0;
      await IOOverrides.runZoned(
        () async {
          final denial = sdk.setEnabled(false);
          expect(SdkStateStore().denied, isTrue);
          await expectLater(denial, storageError);
        },
        createFile: (path) {
          if (path == '${state.path}.tmp') {
            attempts++;
            throw const FileSystemException('state unavailable');
          }
          return Zone.root.run(() => File(path));
        },
      );
      expect(attempts, 2);
      await expectLater(sdk.setEnabled(true), storageError);
      await expectSilent();
      expect(await queue.readAsString(), isEmpty);
      await sdk.setEnabled(false);
      await sdk.setEnabled(true);
      await h.settle();
      expect(h.paths, isNot(contains('POST /api/v1/events')));
    },
  );

  test('what waited under a no that could not be saved is not sent by the '
      'next start', () async {
    final sdk = FlutterAdto();
    await sdk.initialize(const AdtoConfig(apiKey: key, enabled: false));
    await sdk.trackEvent('before');
    await IOOverrides.runZoned(
      () => expectLater(sdk.setEnabled(false), storageError),
      createFile: (path) {
        if (path == '${state.path}.tmp') {
          throw const FileSystemException('state unavailable');
        }
        return Zone.root.run(() => File(path));
      },
    );
    // Nothing says no on disk, so the next start collects.
    await h.relaunch();
    final next = FlutterAdto();
    await next.initialize(config);
    expect(await next.isEnabled(), isTrue);
    await next.flush();
    await h.settle();
    expect(h.paths, isNot(contains('POST /api/v1/events')));
  });

  test(
    'the same identify is sent again after a no that could not be saved',
    () async {
      final sdk = FlutterAdto();
      await sdk.initialize(config);
      await sdk.identify(customerId: 'A');
      await IOOverrides.runZoned(
        () => expectLater(sdk.setEnabled(false), storageError),
        createFile: (path) {
          if (path == '${state.path}.tmp') {
            throw const FileSystemException('state unavailable');
          }
          return Zone.root.run(() => File(path));
        },
      );
      expect(h.paths, isNot(contains('POST /api/v1/events')));
      await h.relaunch();
      final next = FlutterAdto();
      await next.initialize(config);
      await next.identify(customerId: 'A');
      await next.flush();
      await h.until(() => h.paths.contains('POST /api/v1/events'));
      final sent = h.requests.where((r) => r.url.path == '/api/v1/events');
      final events = jsonDecode(sent.single.body)['events'] as List;
      expect(events.single, containsPair('type', 'identify'));
      expect(events.single, containsPair('customer_id', 'A'));
      expect(File('${h.dir.path}/.adto_logout.json').existsSync(), isFalse);
    },
  );

  test('a transient denial failure recovers before a racing enable', () async {
    final sdk = FlutterAdto();
    await sdk.initialize(const AdtoConfig(apiKey: key, enabled: false));
    await sdk.trackEvent('before');
    var failed = false;
    bool? savedAtClear;
    await IOOverrides.runZoned(
      () async {
        await Future.wait([sdk.setEnabled(false), sdk.setEnabled(true)]);
      },
      createFile: (path) {
        if (path == '${state.path}.tmp' && !failed) {
          failed = true;
          throw const FileSystemException('transient');
        }
        if (path == '${queue.path}.tmp' && state.existsSync()) {
          savedAtClear =
              jsonDecode(state.readAsStringSync())['enabled'] as bool?;
        }
        return Zone.root.run(() => File(path));
      },
    );
    expect(savedAtClear, isFalse);
    expect(await sdk.isEnabled(), isTrue);
    await h.settle();
    expect(h.paths, isNot(contains('POST /api/v1/events')));
  });

  test('a kill at the first queue write leaves a durable denial', () async {
    final sdk = FlutterAdto();
    await sdk.initialize(const AdtoConfig(apiKey: key, enabled: false));
    await sdk.identify(customerId: 'before');
    // Capture exactly the files a new process would see when cleanup starts.
    late String stateAtKill;
    late String queueAtKill;
    await IOOverrides.runZoned(
      () async {
        await sdk.setEnabled(false);
      },
      createFile: (path) {
        if (path == '${queue.path}.tmp') {
          stateAtKill = state.readAsStringSync();
          queueAtKill = queue.readAsStringSync();
        }
        return Zone.root.run(() => File(path));
      },
    );
    expect(jsonDecode(stateAtKill)['enabled'], isFalse);
    expect(queueAtKill, contains('before'));
    await state.writeAsString(stateAtKill);
    await queue.writeAsString(queueAtKill);
    await restartDenied();
  });

  test(
    'failed queue cleanup reports an error and startup discards leftovers',
    () async {
      final sdk = FlutterAdto();
      await sdk.initialize(const AdtoConfig(apiKey: key, enabled: false));
      await sdk.trackEvent('before');
      final blocked = await Directory('${queue.path}.tmp').create();
      await expectLater(sdk.setEnabled(false), storageError);
      expect(jsonDecode(await state.readAsString())['enabled'], isFalse);
      await expectLater(sdk.setEnabled(true), storageError);
      await expectSilent();
      expect(await queue.readAsString(), contains('before'));
      await h.relaunch();
      await expectLater(FlutterAdto().initialize(config), storageError);
      expect(EventQueueService().pendingCount, 0);
      expect(h.paths, isEmpty);
      await blocked.delete();
      await File('${queue.path}.tmp').writeAsString('{"partial":');
      await restartDenied();
      expect(await File('${queue.path}.tmp').exists(), isFalse);
    },
  );

  group('a saved choice that cannot be read', () {
    const link = 'https://demo.adto.app/spring';
    final savedDenial = jsonEncode({'enabled': false, 'install_id': 'kept'});
    final damaged = {
      'empty': '',
      'cut before the choice': '{"enabled":fal',
      'not an object': '[false]',
      'enabled of the wrong type': '{"enabled":"false","customer_id":"old"}',
      'enabled null': '{"enabled":null}',
    };
    late String leftover;

    /// What an earlier launch left: [saved] and one unsent event.
    Future<void> leave(String saved) async {
      leftover =
          '${jsonEncode({'type': 'custom', 'event_name': 'old_event', 'client_event_id': 'old-1', 'client_timestamp': DateTime.now().toUtc().toIso8601String()})}\n';
      await state.writeAsString(saved);
      await queue.writeAsString(leftover);
    }

    /// Runs [body] while reading the state file fails, as under iOS file
    /// protection. Writes to it would still go through.
    Future<void> whileUnreadable(Future<void> Function() body) =>
        IOOverrides.runZoned(
          () async {
            await h.relaunch();
            await body();
          },
          createFile:
              (path) =>
                  path == state.path
                      ? _LockableFile(Zone.root.run(() => File(path)))
                      : Zone.root.run(() => File(path)),
        );

    /// A session that must send nothing and leave the disk as it was.
    Future<void> expectClosedSession(String saved) async {
      final sdk = FlutterAdto();
      final clicks = <AdtoLinkClick>[];
      final sub = sdk.onLinkClick.listen(clicks.add);
      final printed = <String>[];
      await runZoned(
        () => sdk.initialize(
          const AdtoConfig(apiKey: key, enableDebugLogging: true),
        ),
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line),
        ),
      );
      await h.settle();
      expect(
        printed.where((line) => line.startsWith('Warning:')),
        hasLength(1),
      );
      expect(await sdk.isEnabled(), isFalse);
      await sdk.identify(customerId: 'during');
      await sdk.trackEvent('during');
      await sdk.trackScreenView('during');
      await sdk.trackConversion(revenue: 1);
      await sdk.handleUrl('https://demo.adto.app/summer');
      await sdk.logout();
      await sdk.flush();
      // Writes other parts of the SDK make must not replace the file either.
      await SdkStateStore().setInstallId('other');
      await SdkStateStore().setPingDay('2026-12-20');
      await h.settle();
      await sub.cancel();

      expect(h.paths, isEmpty);
      expect(clicks.map((c) => c.slug), contains('spring'));
      expect(await queue.readAsString(), leftover);
      expect(await state.readAsString(), saved);
    }

    test('a read error: nothing sent, saved data left as it was', () async {
      await leave(savedDenial);
      h.initialLink = link;
      await whileUnreadable(() => expectClosedSession(savedDenial));
    });

    for (final MapEntry(key: name, value: saved) in damaged.entries) {
      test(
        'a damaged file ($name): nothing sent, saved data left as it was',
        () async {
          await leave(saved);
          h.initialLink = link;
          await h.relaunch();
          await expectClosedSession(saved);
        },
      );
    }

    test('the next start reads again and honours the denial', () async {
      await leave(savedDenial);
      h.initialLink = link;
      await whileUnreadable(() => expectClosedSession(savedDenial));
      h.initialLink = null;
      await h.relaunch();
      await FlutterAdto().initialize(config);
      await expectSilent();
      expect(jsonDecode(await state.readAsString())['enabled'], isFalse);
      expect(await queue.readAsString(), isEmpty);
    });

    test('setEnabled(true) sends new events and nothing from before', () async {
      await leave(savedDenial);
      h.initialLink = link;
      await whileUnreadable(() async {
        final sdk = FlutterAdto();
        await sdk.initialize(config);
        await h.settle();
        await sdk.handleUrl('https://demo.adto.app/summer');
        expect(h.paths, isEmpty);
        await sdk.setEnabled(true);
        expect(await sdk.isEnabled(), isTrue);
        await sdk.trackEvent('new_event');
        await sdk.flush();
        await h.settle();
      });
      final events = h.requests.where((r) => r.url.path == '/api/v1/events');
      final sent = events.map((r) => r.body).join();
      expect(sent, contains('new_event'));
      expect(sent, isNot(contains('old_event')));
      expect(sent, isNot(contains('during')));
      expect(
        h.paths.where((p) => p.contains('click') || p.contains('app-opens')),
        isEmpty,
        reason: 'links opened before the answer are not reported',
      );
      expect(jsonDecode(await state.readAsString())['enabled'], isTrue);
    });

    test('setEnabled(false) saves the denial and clears the queue', () async {
      await leave('{');
      await h.relaunch();
      await FlutterAdto().initialize(config);
      await FlutterAdto().setEnabled(false);
      expect(jsonDecode(await state.readAsString())['enabled'], isFalse);
      expect(await queue.readAsString(), isEmpty);
      await expectSilent();
    });

    test(
      'setEnabled(true) stays off if the old queue cannot be deleted',
      () async {
        await leave('{');
        await h.relaunch();
        await FlutterAdto().initialize(config);
        final blocked = await Directory('${queue.path}.tmp').create();
        await expectLater(FlutterAdto().setEnabled(true), storageError);
        expect(SdkStateStore().unreadable, isTrue);
        await expectSilent();
        expect(await state.readAsString(), '{');
        await blocked.delete();
        await FlutterAdto().setEnabled(true);
        await h.settle();
        expect(await FlutterAdto().isEnabled(), isTrue);
        expect(h.paths, isNot(contains('POST /api/v1/events')));
      },
    );

    test('a first install, with nothing saved, collects as before', () async {
      expect(await state.exists(), isFalse);
      await h.relaunch();
      await FlutterAdto().initialize(config);
      await FlutterAdto().trackEvent('first');
      await FlutterAdto().flush();
      await h.settle();
      expect(await FlutterAdto().isEnabled(), isTrue);
      expect(h.paths, contains('POST /api/v1/app-installs'));
      expect(h.paths, contains('POST /api/v1/events'));
    });

    /// Initializes as an app does, with debug logging off, and returns what
    /// was printed.
    Future<List<String>> start([AdtoConfig options = config]) async {
      final printed = <String>[];
      await runZoned(
        () => FlutterAdto().initialize(options),
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line),
        ),
      );
      await h.settle();
      return printed;
    }

    File marker() => File('${h.dir.path}/.adto_logout.json');

    String sentEvents() =>
        h.requests
            .where((r) => r.url.path == '/api/v1/events')
            .map((r) => r.body)
            .join();

    final cutInACharacter = utf8.encode(
      '{"enabled":false,"customer_id":"Ren\u00e9',
    );
    for (final MapEntry(key: name, value: bytes)
        in {
          'after it': utf8.encode(
            '{"enabled":false,"customer_id":"old","install_',
          ),
          'inside a character': cutInACharacter.sublist(
            0,
            cutInACharacter.length - 1,
          ),
        }.entries) {
      test('a truncated file that keeps a no ($name) is a denial', () async {
        await leave('');
        await state.writeAsBytes(bytes);
        await h.relaunch();
        expect(await start(), isEmpty);
        await expectSilent();
        expect(await queue.readAsString(), isEmpty);
        // Rewritten, without the customer the damaged file still held.
        expect(jsonDecode(await state.readAsString()), {'enabled': false});
        await FlutterAdto().setEnabled(true);
        await h.settle();
        expect(sentEvents(), isNot(contains('old_event')));
      });
    }

    test('a truncated file that keeps a yes is a yes', () async {
      await leave('{ "enabled" : true,"customer_id":"old","install_');
      await h.relaunch();
      await start(const AdtoConfig(apiKey: key, enabled: false));
      expect(await FlutterAdto().isEnabled(), isTrue);
      await FlutterAdto().flush();
      await h.settle();
      expect(sentEvents(), contains('old_event'));
    });

    test('an empty file stays off, and says so on every start', () async {
      await leave('');
      for (var launch = 0; launch < 2; launch++) {
        await h.relaunch();
        final printed = await start();
        expect(printed, hasLength(1));
        expect(printed.single, startsWith('Warning:'));
        expect(printed.single, contains('corrupt'));
        await expectSilent();
        expect(await state.readAsString(), isEmpty);
        expect(await queue.readAsString(), leftover);
      }
    });

    test('a read error is warned about with debug logging off', () async {
      await leave(savedDenial);
      await whileUnreadable(() async {
        final printed = await start();
        expect(printed, hasLength(1));
        expect(printed.single, contains('could not be read'));
      });
    });

    final savedCustomer = jsonEncode({
      'enabled': true,
      'customer_id': 'old-customer',
      'last_identify': 'old-key',
      'install_id': 'kept',
    });

    test(
      'a logout while unreadable is applied at the next readable start',
      () async {
        await state.writeAsString(savedCustomer);
        await whileUnreadable(() async {
          await start();
          await FlutterAdto().logout();
          await FlutterAdto().identify(customerId: 'ignored');
          expect(await state.readAsString(), savedCustomer);
          expect(await marker().exists(), isTrue);
        });
        await h.relaunch();
        await start();
        expect(SdkStateStore().customerId, isNull);
        expect(SdkStateStore().lastIdentify, isNull);
        final saved = jsonDecode(await state.readAsString()) as Map;
        expect(saved.keys, isNot(contains('customer_id')));
        expect(saved.keys, isNot(contains('last_identify')));
        expect(await marker().exists(), isFalse);
        await FlutterAdto().trackEvent('after');
        await FlutterAdto().flush();
        await h.settle();
        expect(sentEvents(), contains('after'));
        expect(sentEvents(), isNot(contains('old-customer')));
      },
    );

    test('a customer identified after a fresh answer is kept', () async {
      await state.writeAsString(savedCustomer);
      await whileUnreadable(() async {
        await start();
        await FlutterAdto().logout();
        await FlutterAdto().setEnabled(true);
        await FlutterAdto().identify(customerId: 'new-customer');
        await h.settle();
      });
      expect(await marker().exists(), isFalse);
      await h.relaunch();
      await start();
      expect(SdkStateStore().customerId, 'new-customer');
    });

    /// Starts while the state file is locked, as before the first unlock,
    /// then runs [body] with the means to unlock it and return to the app.
    Future<void> lockedStart(
      Future<void> Function(Future<void> Function() comeBack) body,
    ) async {
      final file = _LockableFile(state);
      await IOOverrides.runZoned(
        () async {
          await h.relaunch();
          await start();
          await body(() async {
            final binding = TestWidgetsFlutterBinding.instance;
            binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
            binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          });
        },
        createFile: (path) {
          if (path == state.path) return file;
          return Zone.root.run(() => File(path));
        },
      );
    }

    test('coming back reads again: a saved denial clears leftovers', () async {
      await leave(savedDenial);
      _LockableFile.locked = true;
      await lockedStart((comeBack) async {
        await comeBack();
        await h.settle();
        expect(await queue.readAsString(), leftover, reason: 'still locked');
        _LockableFile.locked = false;
        await comeBack();
        await h.until(() => queue.readAsStringSync().isEmpty);
        expect(await queue.readAsString(), isEmpty);
        await expectSilent();
        expect(SdkStateStore().unreadable, isFalse);
      });
    });

    test('coming back reads again: a saved yes starts collecting', () async {
      await leave(savedCustomer);
      _LockableFile.locked = true;
      await lockedStart((comeBack) async {
        expect(h.paths, isEmpty);
        _LockableFile.locked = false;
        await comeBack();
        await h.settle();
        expect(await FlutterAdto().isEnabled(), isTrue);
        expect(SdkStateStore().customerId, 'old-customer');
        await FlutterAdto().trackEvent('new_event');
        await FlutterAdto().flush();
        await h.settle();
        expect(h.paths, contains('POST /api/v1/app-installs'));
        expect(sentEvents(), contains('old_event'));
        expect(sentEvents(), contains('new_event'));
      });
    });

    test('a logout made while coming back wins over the saved file', () async {
      await leave(savedCustomer);
      await lockedStart((comeBack) async {
        _LockableFile.locked = false;
        final read = _LockableFile.hold = Completer<void>();
        await comeBack();
        await pumpEventQueue();
        final logout = FlutterAdto().logout();
        read.complete();
        await logout;
        // The marker goes last, after the state is written.
        await h.until(() => !marker().existsSync());
        expect(SdkStateStore().unreadable, isFalse);
        expect(SdkStateStore().customerId, isNull);
        expect(await state.readAsString(), isNot(contains('old-customer')));
        expect(await marker().exists(), isFalse);
      });
    });

    test('one more read follows a refused one, however often the app came '
        'back, and no more', () async {
      await leave(savedCustomer);
      await lockedStart((comeBack) async {
        final read = Completer<void>();
        _LockableFile.failAfter = read.future;
        _LockableFile.reads = 0;
        await comeBack();
        await comeBack();
        await comeBack();
        await pumpEventQueue();
        expect(_LockableFile.reads, 1);
        read.complete();
        await h.settle();
        expect(_LockableFile.reads, 2);
        expect(await FlutterAdto().isEnabled(), isFalse);
        _LockableFile.failAfter = null;
        _LockableFile.locked = false;
        await comeBack();
        await h.settle();
        expect(await FlutterAdto().isEnabled(), isTrue);
      });
    });

    for (final MapEntry(key: name, value: choice)
        in {'yes': savedCustomer, 'denial': savedDenial}.entries) {
      test(
        'coming back while an enable fails to clear leaves it off (a saved $name)',
        () async {
          await leave(choice);
          await lockedStart((comeBack) async {
            final blocked = await Directory('${queue.path}.tmp').create();
            final enable = expectLater(
              FlutterAdto().setEnabled(true),
              storageError,
            );
            _LockableFile.locked = false;
            await comeBack();
            await enable;
            await h.settle();
            expect(await FlutterAdto().isEnabled(), isFalse);
            expect(SdkStateStore().unreadable, isTrue);
            expect(await state.readAsString(), choice);
            expect(h.paths, isEmpty);
            await blocked.delete();
            await FlutterAdto().setEnabled(true);
            await h.settle();
            expect(await FlutterAdto().isEnabled(), isTrue);
            expect(sentEvents(), isNot(contains('old_event')));
          });
        },
      );
    }

    /// Runs [body] with the queue's replacement waiting for [release], which
    /// says whether it then goes through.
    Future<void> whileReplacingQueue(
      Future<bool> release,
      Future<void> Function() body,
    ) => IOOverrides.runZoned(
      body,
      createFile: (path) {
        final file = Zone.root.run(() => File(path));
        return path == '${queue.path}.tmp' ? _HeldFile(file, release) : file;
      },
    );

    for (final readFirst in [true, false]) {
      final order =
          readFirst
              ? 'given while a foreground read is under way'
              : 'still clearing when the app comes back';
      test('a yes $order deletes what was stored', () async {
        await leave(savedCustomer);
        await lockedStart((comeBack) async {
          _LockableFile.locked = false;
          final read = _LockableFile.hold = Completer<void>();
          if (readFirst) {
            await comeBack();
            await pumpEventQueue();
          }
          final replace = Completer<bool>();
          await whileReplacingQueue(replace.future, () async {
            final enable = FlutterAdto().setEnabled(true);
            await pumpEventQueue();
            if (!readFirst) await comeBack();
            read.complete();
            await h.settle();
            expect(await FlutterAdto().isEnabled(), isFalse);
            expect(h.paths, isEmpty, reason: 'the old events are still there');
            replace.complete(true);
            await enable;
          });
          await FlutterAdto().trackEvent('new_event');
          await FlutterAdto().flush();
          await h.settle();
          expect(await FlutterAdto().isEnabled(), isTrue);
          expect(sentEvents(), contains('new_event'));
          expect(sentEvents(), isNot(contains('old_event')));
        });
      });
    }

    for (final order in ['the yes, then the read', 'the read, then the yes']) {
      test('keeps off after a failed clear over a saved yes: $order', () async {
        await leave(savedCustomer);
        await lockedStart((comeBack) async {
          _LockableFile.locked = false;
          final read = _LockableFile.hold = Completer<void>();
          final replace = Completer<bool>();
          await whileReplacingQueue(replace.future, () async {
            if (order == 'the read, then the yes') {
              await comeBack();
              await pumpEventQueue();
            }
            final refused = expectLater(
              FlutterAdto().setEnabled(true),
              storageError,
            );
            await pumpEventQueue();
            if (order == 'the yes, then the read') await comeBack();
            read.complete();
            await h.settle();
            replace.complete(false);
            await refused;
          });
          // Nor does a later read bring the saved yes back past the clear.
          await comeBack();
          await h.settle();
          expect(await FlutterAdto().isEnabled(), isFalse);
          await FlutterAdto().flush();
          await h.settle();
          expect(h.paths, isEmpty);
          expect(await state.readAsString(), savedCustomer);
          expect(await queue.readAsString(), leftover);

          await FlutterAdto().setEnabled(true);
          await h.settle();
          await FlutterAdto().flush();
          await h.settle();
          expect(await FlutterAdto().isEnabled(), isTrue);
          expect(sentEvents(), isNot(contains('old_event')));
        });
      });
    }

    test(
      'a second yes is not refused for a clear the first one made',
      () async {
        await leave('{');
        await h.relaunch();
        await start();
        var replacements = 0;
        await IOOverrides.runZoned(
          () => Future.wait([
            FlutterAdto().setEnabled(true),
            FlutterAdto().setEnabled(true),
          ]),
          createFile: (path) {
            if (path == '${queue.path}.tmp' && ++replacements == 2) {
              throw const FileSystemException('queue unavailable');
            }
            return Zone.root.run(() => File(path));
          },
        );
        expect(replacements, 2);
        expect(await FlutterAdto().isEnabled(), isTrue);
      },
    );

    test('a link buffered while unreadable is not reported once coming back '
        'reads a saved yes', () async {
      await leave(savedCustomer);
      // The launch link read is slow, so stream links wait behind it.
      h.initialLinkHold = Completer<void>();
      h.initialLink = link;
      final file = _LockableFile(state);
      await IOOverrides.runZoned(
        () async {
          await h.relaunch();
          final sdk = FlutterAdto();
          final clicks = <AdtoLinkClick>[];
          final sub = sdk.onLinkClick.listen(clicks.add);
          final initialized = sdk.initialize(config);
          await h.settle();
          h.emitLink('https://demo.adto.app/summer');
          await pumpEventQueue();
          expect(await sdk.isEnabled(), isFalse);

          _LockableFile.locked = false;
          TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await h.settle();
          expect(await sdk.isEnabled(), isTrue);
          h.initialLinkHold!.complete();
          await initialized;
          await h.settle();
          await sub.cancel();

          expect(clicks.map((c) => c.slug), containsAll(['spring', 'summer']));
          expect(h.paths.where(_isLinkReport), isEmpty);

          // A link that arrives from here on is reported.
          h.emitLink('https://demo.adto.app/autumn');
          await h.settle();
          expect(h.paths, contains('POST /api/v1/app-opens'));
        },
        createFile:
            (path) =>
                path == state.path ? file : Zone.root.run(() => File(path)),
      );
    });

    test(
      'coming back again during a read that fails reads once more',
      () async {
        await leave(savedCustomer);
        await lockedStart((comeBack) async {
          final read = Completer<void>();
          _LockableFile.failAfter = read.future;
          await comeBack();
          await pumpEventQueue();
          // Readable now, but the read under way was refused before.
          _LockableFile.failAfter = null;
          _LockableFile.locked = false;
          await comeBack();
          await pumpEventQueue();
          expect(await FlutterAdto().isEnabled(), isFalse);
          read.complete();
          await h.settle();
          expect(await FlutterAdto().isEnabled(), isTrue);
          expect(SdkStateStore().customerId, 'old-customer');
        });
      },
    );

    test(
      'a link that arrives while a yes is clearing is not reported',
      () async {
        await leave('');
        await h.relaunch();
        // The launch link read is slow, so stream links wait behind it.
        h.initialLinkHold = Completer<void>();
        final sdk = FlutterAdto();
        final clicks = <AdtoLinkClick>[];
        final sub = sdk.onLinkClick.listen(clicks.add);
        final initialized = sdk.initialize(config);
        await h.settle();
        final replace = Completer<bool>();
        await whileReplacingQueue(replace.future, () async {
          final enable = sdk.setEnabled(true);
          await pumpEventQueue();
          h.emitLink('https://demo.adto.app/summer');
          await pumpEventQueue();
          expect(await sdk.isEnabled(), isFalse);
          replace.complete(true);
          await enable;
        });
        h.initialLinkHold!.complete();
        await initialized;
        await h.settle();
        await sub.cancel();
        expect(await sdk.isEnabled(), isTrue);
        expect(clicks.map((c) => c.slug), contains('summer'));
        expect(
          h.paths.where(
            (p) =>
                p.contains('/resolve/') ||
                p.contains('/clicks') ||
                p.contains('/app-opens'),
          ),
          isEmpty,
        );
      },
    );

    for (final first in ['yes', 'no']) {
      test(
        'a later yes does not wait for a read that a $first made void',
        () async {
          await leave(savedCustomer);
          await lockedStart((comeBack) async {
            _LockableFile.locked = false;
            final read = _LockableFile.hold = Completer<void>();
            await comeBack();
            await pumpEventQueue();
            if (first == 'yes') await FlutterAdto().setEnabled(true);
            await FlutterAdto().setEnabled(false);
            await FlutterAdto()
                .setEnabled(true)
                .timeout(const Duration(seconds: 5));
            expect(await FlutterAdto().isEnabled(), isTrue);
            expect(read.isCompleted, isFalse);
            read.complete();
            await h.settle();
            expect(await FlutterAdto().isEnabled(), isTrue);
          });
        },
      );
    }

    // Files that are odd to decode or to look into, as in the React Native
    // SDK's table. The first batch names a no at the top level.
    for (final saved in [
      '\uFEFF{"nested":{"enabled":true},"enabled":false}',
      '\uFEFF{"enabled":false}',
      '\uFEFF\uFEFF{"enabled":false}',
      '\n\uFEFF{"nested":{"enabled":true},"enabled":false}',
      ' \r\n\t{"enabled":false}',
      '{"nested":{"enabled":true},"enabled":false}x',
      r'{"was":"a } \" \"enabled\":true","enabled":false,"cus',
      '{"customer_id":"old","enabled":false,"las',
      '{"enabled":false}{"enabled":true}',
      '{"enabled":false}\u0000\u0000',
    ]) {
      test(
        'only the top-level denial is taken from ${jsonEncode(saved)}',
        () async {
          await leave(saved);
          await h.relaunch();
          expect(await start(), isEmpty);
          await expectSilent();
          expect(await queue.readAsString(), isEmpty);
        },
      );
    }

    for (final MapEntry(key: name, value: bytes)
        in {
          for (final saved in [
            '\uFEFF[{"enabled":true}]',
            '\uFEFF"enabled":true',
            '[{"enabled":true}]x',
            '{"nested":{"enabled":true},"cus',
            '{"nested":[{"enabled":true',
            '{"was":"a } b","of":{"enabled":true}',
            '{"enabled":1,"was":{"enabled":true}}x',
            r'{"was":"\"enabled\":true',
            '{"x":1}{"enabled":true}',
            r'"{\"enabled\":true',
          ])
            jsonEncode(saved): utf8.encode(saved),
          for (final bigEndian in [false, true])
            'UTF-16 ${bigEndian ? 'BE' : 'LE'}': [
              ...bigEndian ? [0xfe, 0xff] : [0xff, 0xfe],
              for (final unit in '{"enabled":true}'.codeUnits)
                ...bigEndian ? [0, unit] : [unit, 0],
            ],
        }.entries) {
      test('no choice is taken from $name', () async {
        await leave('');
        await state.writeAsBytes(bytes);
        await h.relaunch();
        final printed = await start();
        expect(printed.single, contains('corrupt'));
        await expectSilent();
        expect(await state.readAsBytes(), bytes);
        expect(await queue.readAsString(), leftover);
      });
    }

    test('a yes behind a byte-order mark is applied', () async {
      await leave('\uFEFF{"enabled":true,"customer_id":"old"}');
      await h.relaunch();
      expect(await start(), isEmpty);
      expect(await FlutterAdto().isEnabled(), isTrue);
      expect(SdkStateStore().customerId, 'old');
    });

    test('a bad byte does not let the wrong shape pass as a yes', () async {
      await leave('');
      await state.writeAsBytes([
        ...utf8.encode('[{"enabled":true,"customer_id":"'),
        0xff,
        ...utf8.encode('"}]'),
      ]);
      await h.relaunch();
      final printed = await start();
      expect(printed.single, contains('corrupt'));
      await expectSilent();
      expect(await queue.readAsString(), leftover);
    });

    test(
      'a storage folder that fails to resolve is not "nothing saved"',
      () async {
        await leave(savedDenial);
        await h.relaunch();
        var failed = false;
        SdkStorage().overrideForTest(() async {
          if (failed) return h.dir;
          failed = true;
          throw const PathNotFoundException(
            'support',
            OSError('No such file or directory', 2),
          );
        });
        await SdkStateStore().resetForTest();
        await start();
        expect(failed, isTrue);
        expect(h.paths, isEmpty);
        expect(SdkStateStore().unreadable, isTrue);
        expect(await state.readAsString(), savedDenial);
        expect(await queue.readAsString(), leftover);
        await expectSilent();
        final binding = TestWidgetsFlutterBinding.instance;
        binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await h.until(() => queue.readAsStringSync().isEmpty);
        expect(SdkStateStore().unreadable, isFalse);
        expect(await queue.readAsString(), isEmpty);
        await expectSilent();
      },
    );

    for (final readable in [true, false]) {
      test('a logout marker that exists() misses still logs out '
          '(${readable ? 'it can be read' : 'it cannot be read'})', () async {
        await state.writeAsString(savedCustomer);
        await marker().writeAsString('{}');
        final unseen = marker().path;
        await IOOverrides.runZoned(
          () async {
            await h.relaunch();
            await start();
            await FlutterAdto().trackEvent('after');
            await FlutterAdto().flush();
            await h.settle();
          },
          createFile: (path) {
            final file = Zone.root.run(() => File(path));
            return path == unseen
                ? _UnseenFile(file, readable: readable)
                : file;
          },
        );
        expect(sentEvents(), contains('after'));
        expect(sentEvents(), isNot(contains('old-customer')));
        expect(await state.readAsString(), isNot(contains('old-customer')));
      });
    }

    test('an opt-out made while coming back wins over a saved yes', () async {
      await leave(savedCustomer);
      _LockableFile.locked = true;
      await lockedStart((comeBack) async {
        _LockableFile.locked = false;
        await comeBack();
        await FlutterAdto().setEnabled(false);
        await h.settle();
        await expectSilent();
        expect(jsonDecode(await state.readAsString())['enabled'], isFalse);
      });
    });

    test('a failed discard on coming back blocks an enable', () async {
      await leave(savedDenial);
      _LockableFile.locked = true;
      await lockedStart((comeBack) async {
        final blocked = await Directory('${queue.path}.tmp').create();
        _LockableFile.locked = false;
        await comeBack();
        await expectLater(FlutterAdto().setEnabled(true), storageError);
        await expectSilent();
        await blocked.delete();
        await FlutterAdto().setEnabled(false);
        expect(await queue.readAsString(), isEmpty);
      });
    });
  });

  group('an Android no-backup directory that is unknown', () {
    const channel = MethodChannel('adto_device_identifiers');
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    String? noBackup;
    late Directory saved;

    setUp(() async {
      noBackup = null;
      saved = await Directory(
        '${h.dir.path}/no_backup/adto',
      ).create(recursive: true);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => call.method == 'getNoBackupDirectory' ? noBackup : null,
      );
      // The folder an earlier version fell back to: nothing is saved there.
      messenger.setMockMethodCallHandler(
        paths,
        (_) async => '${h.dir.path}/support',
      );
      // Every store resolves its file through SdkStorage.
      SdkStorage.debugIsAndroid = true;
      SdkStorage().overrideForTest(null);
      await SdkStateStore().resetForTest();
      await InstallStateStore().resetForTest();
      await EventQueueService().resetForTest();
      SdkConfigStore().resetForTest();
    });
    tearDown(() {
      SdkStorage.debugIsAndroid = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(paths, null);
    });

    Future<void> comeBack() async {
      noBackup = '${h.dir.path}/no_backup';
      final binding = TestWidgetsFlutterBinding.instance;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await h.settle();
    }

    test('it is unreadable, not "nothing saved"', () async {
      await File(
        '${saved.path}/.adto_sdk_state.json',
      ).writeAsString('{"enabled":false,"customer_id":"old"}');
      await FlutterAdto().initialize(config);
      await h.settle();
      await expectSilent();
      expect(SdkStateStore().unreadable, isTrue);
      await comeBack();
      expect(SdkStateStore().unreadable, isFalse);
      await expectSilent();
      expect(
        jsonDecode(
          await File('${saved.path}/.adto_sdk_state.json').readAsString(),
        ),
        {'enabled': false},
      );
    });

    test('a saved yes collects once it is known', () async {
      await File(
        '${saved.path}/.adto_sdk_state.json',
      ).writeAsString('{"enabled":true,"customer_id":"old"}');
      await FlutterAdto().initialize(config);
      // Held in memory: there is nowhere to record it yet.
      await FlutterAdto().logout();
      await comeBack();
      expect(SdkStateStore().customerId, isNull);
      h.answer =
          (request) async =>
              request.url.path == '/api/v1/events'
                  ? http.Response('', 503)
                  : null;
      await FlutterAdto().trackEvent('kept');
      expect(
        await File('${saved.path}/.adto_event_queue.jsonl').readAsString(),
        contains('kept'),
      );
    });

    test('a yes is refused until it is known, and no read stands in', () async {
      final file = File('${saved.path}/.adto_sdk_state.json');
      await file.writeAsString('{"enabled":true,"customer_id":"old"}');
      await FlutterAdto().initialize(config);
      await expectLater(FlutterAdto().setEnabled(true), storageError);
      await comeBack();
      expect(await FlutterAdto().isEnabled(), isFalse);
      expect(h.paths, isEmpty);
      await FlutterAdto().setEnabled(true);
      await h.settle();
      expect(await FlutterAdto().isEnabled(), isTrue);
    });
  });

  test('the choice is written first', () async {
    final sdk = FlutterAdto();
    await sdk.initialize(config);
    await sdk.identify(customerId: 'user-1');
    await sdk.setEnabled(false);
    await sdk.setEnabled(true);
    await sdk.identify(customerId: 'user-2');
    expect(await state.readAsString(), startsWith('{"enabled":true,'));
    expect(await state.readAsString(), contains('user-2'));
  });
}

/// A state file that is there but cannot be read while [locked].
class _LockableFile implements File {
  _LockableFile(this._file);

  static bool locked = true;

  /// When set, a read that is allowed answers only once this completes.
  static Completer<void>? hold;

  /// When set, a read fails, once this completes.
  static Future<void>? failAfter;

  static int reads = 0;

  final File _file;

  @override
  String get path => _file.path;

  @override
  Future<bool> exists() async => true;

  void _check() {
    if (locked) throw FileSystemException('Operation not permitted', path);
  }

  @override
  Future<Uint8List> readAsBytes() async {
    reads++;
    final refused = failAfter;
    if (refused != null) {
      await refused;
      throw FileSystemException('Operation not permitted', path);
    }
    _check();
    await hold?.future;
    return _file.readAsBytes();
  }

  @override
  Future<String> readAsString({Encoding encoding = utf8}) async {
    _check();
    return _file.readAsString(encoding: encoding);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A file that opens once [_release] answers, and fails if it says false.
class _HeldFile implements File {
  _HeldFile(this._file, this._release);

  final File _file;
  final Future<bool> _release;

  @override
  String get path => _file.path;

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    if (!await _release) throw FileSystemException('Cannot open', path);
    return _file.open(mode: mode);
  }

  @override
  Future<File> rename(String newPath) => _file.rename(newPath);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A file that is there, though exists() answers false, as it does when the
/// file system can't look at it.
class _UnseenFile implements File {
  _UnseenFile(this._file, {required this.readable});

  final File _file;
  final bool readable;

  @override
  String get path => _file.path;

  @override
  Future<bool> exists() async => false;

  @override
  Future<Uint8List> readAsBytes() async {
    if (!readable) throw FileSystemException('Operation not permitted', path);
    return _file.readAsBytes();
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      _file.delete(recursive: recursive);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
