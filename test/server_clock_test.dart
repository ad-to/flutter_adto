import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_adto/src/services/server_clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

void main() {
  final phoneStart = DateTime.utc(2026, 12, 1, 21);
  Map<String, String> answer(DateTime server, {bool fromApi = true}) => {
    'date': HttpDate.format(server),
    if (fromApi) 'x-request-id': 'r-1',
  };

  test('learns the gap from an API answer and adds it to the phone clock', () {
    var phone = phoneStart;
    final clock = ServerClock(deviceNow: () => phone);
    expect(clock.now(), phone);
    clock.observe(answer(phoneStart.add(const Duration(hours: 1))));
    expect(clock.offset, const Duration(hours: 1));
    phone = phone.add(const Duration(seconds: 5));
    expect(clock.now(), DateTime.utc(2026, 12, 1, 22, 0, 5));
  });

  test('keeps a gap under a minute as none', () {
    final clock = ServerClock(deviceNow: () => phoneStart);
    clock.observe(answer(phoneStart.add(const Duration(seconds: 59))));
    expect(clock.offset, Duration.zero);
    expect(clock.now(), phoneStart);
  });

  test('goes back to the phone clock once the phone clock is right again', () {
    var phone = phoneStart;
    final clock = ServerClock(deviceNow: () => phone);
    clock.observe(answer(phoneStart.add(const Duration(hours: 1))));
    expect(clock.offset, const Duration(hours: 1));
    phone = phone.add(const Duration(hours: 1));
    clock.observe(answer(phone));
    expect(clock.offset, Duration.zero);
  });

  test(
    'ignores an answer that is not the API one (no x-request-id) and a Date it cannot read',
    () {
      final clock = ServerClock(deviceNow: () => phoneStart);
      clock.observe(
        answer(phoneStart.add(const Duration(hours: 1)), fromApi: false),
      );
      clock.observe({'date': 'not a date', 'x-request-id': 'r-1'});
      clock.observe({});
      expect(clock.offset, Duration.zero);
    },
  );

  test('shiftIso moves an ISO time and leaves anything else', () {
    expect(
      shiftIso('2026-12-01T21:00:00.000Z', const Duration(hours: 1)),
      '2026-12-01T22:00:00.000Z',
    );
    expect(shiftIso('soon', const Duration(hours: 1)), 'soon');
    expect(shiftIso(null, const Duration(hours: 1)), isNull);
  });

  group('sendSigned', () {
    http.Response answer(int status, {String? code, DateTime? server}) =>
        http.Response(
          code == null
              ? '{"ok":true}'
              : jsonEncode({
                'error': {'code': code, 'message': 'x', 'request_id': 'r'},
              }),
          status,
          headers: {
            if (server != null) 'date': HttpDate.format(server),
            if (server != null) 'x-request-id': 'r-1',
          },
        );

    /// A phone three hours behind: the first answer is a clock refusal that
    /// tells the time, the second is served.
    ({
      ServerClock clock,
      List<int> sends,
      Future<http.Response> Function() send,
    })
    phone({Duration firstTakes = Duration.zero, int? secondStatus}) {
      final clock = ServerClock();
      final sends = <int>[];
      Future<http.Response> send() async {
        sends.add(sends.length + 1);
        if (sends.length == 1) {
          await Future<void>.delayed(firstTakes);
          final r = answer(
            401,
            code: 'stale_timestamp',
            server: DateTime.now().add(const Duration(hours: 3)),
          );
          clock.observe(r.headers);
          return r;
        }
        return answer(secondStatus ?? 200);
      }

      return (clock: clock, sends: sends, send: send);
    }

    test('a clock refusal that told the time is sent once more', () async {
      final p = phone();
      final r = await sendSigned(
        p.clock,
        p.send,
        timeout: const Duration(seconds: 5),
      );
      expect(r.statusCode, 200);
      expect(p.sends, [1, 2]);
    });

    test('nothing is sent once the caller gave up', () async {
      final p = phone(firstTakes: const Duration(milliseconds: 200));
      await expectLater(
        sendSigned(p.clock, p.send, timeout: const Duration(milliseconds: 50)),
        throwsA(isA<TimeoutException>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(p.sends, [1]);
    });

    test('not when the caller no longer wants it (collection off)', () async {
      final p = phone();
      final r = await sendSigned(
        p.clock,
        p.send,
        timeout: const Duration(seconds: 5),
        stillWanted: () => false,
      );
      expect(r.statusCode, 401);
      expect(p.sends, [1]);
    });

    test(
      'not another 401, and not a refusal that told no other time',
      () async {
        final clock = ServerClock();
        var sends = 0;
        Future<http.Response> send(http.Response r) async {
          sends++;
          clock.observe(r.headers);
          return r;
        }

        await sendSigned(
          clock,
          () => send(
            answer(
              401,
              code: 'invalid_signature',
              server: DateTime.now().add(const Duration(hours: 3)),
            ),
          ),
          timeout: const Duration(seconds: 5),
        );
        expect(sends, 1);
        // The clock now knows the gap: a second refusal teaches nothing new.
        await sendSigned(
          clock,
          () => send(
            answer(
              401,
              code: 'stale_timestamp',
              server: DateTime.now().add(const Duration(hours: 3)),
            ),
          ),
          timeout: const Duration(seconds: 5),
        );
        expect(sends, 2);
      },
    );
  });

  group('eventToSend', () {
    const hour = Duration(hours: 1);
    final at = '2026-12-01T21:00:00.000Z';
    ServerClock clockWithGap(Duration gap) {
      final phone = DateTime.utc(2026, 12, 1, 21);
      return ServerClock(deviceNow: () => phone)..observe({
        'date': HttpDate.format(phone.add(gap)),
        'x-request-id': 'r',
      });
    }

    test('moves each time by the gap known when it was recorded', () {
      // Recorded while the phone's clock was right; the clock was moved
      // three hours back since.
      final sent = clockWithGap(hour * 3).eventToSend({
        'client_timestamp': at,
        eventClockGapKey: 0,
        'open_at': at,
        openClockGapKey: hour.inMilliseconds,
      });
      expect(sent['client_timestamp'], at);
      expect(sent['open_at'], '2026-12-01T22:00:00.000Z');
      expect(sent.containsKey(eventClockGapKey), isFalse);
      expect(sent.containsKey(openClockGapKey), isFalse);
    });

    test('a time recorded before any answer moves by the gap known now', () {
      final sent = clockWithGap(
        hour,
      ).eventToSend({'client_timestamp': at, 'open_at': at});
      expect(sent['client_timestamp'], '2026-12-01T22:00:00.000Z');
      expect(sent['open_at'], '2026-12-01T22:00:00.000Z');
    });

    test('while no answer told the time, the phone times go as they are', () {
      final sent = ServerClock().eventToSend({
        'client_timestamp': at,
        eventClockGapKey: hour.inMilliseconds,
      });
      expect(sent, {'client_timestamp': at});
    });
  });
}
