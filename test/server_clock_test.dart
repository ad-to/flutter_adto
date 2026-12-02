import 'dart:io';

import 'package:flutter_adto/src/services/server_clock.dart';
import 'package:flutter_test/flutter_test.dart';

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
}
