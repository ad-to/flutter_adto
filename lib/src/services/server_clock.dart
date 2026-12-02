import 'dart:convert';
import 'dart:io' show HttpDate;

import 'package:http/http.dart' as http;

/// A gap under this is no gap: Date is to the second and the answer took
/// time to arrive.
const Duration clockGapMin = Duration(minutes: 1);

/// On a queued event: the clock gap the SDK knew when the event was queued
/// (its `client_timestamp`), in milliseconds. Kept on the device, never sent.
const String eventClockGapKey = '_adto_clock_gap_ms';

/// On a queued event: the clock gap the SDK knew when the link in its
/// `open_at` opened the app, in milliseconds. Kept on the device, never sent.
const String openClockGapKey = '_adto_open_clock_gap_ms';

/// How far the phone's clock is from AdTo's, learned from the Date header of
/// the API's own answers (they carry an x-request-id; a proxy's or a captive
/// portal's do not). A phone set to the wrong time zone, or to a time by
/// hand, signs every call outside the server's ±30-minute window: the server
/// still serves the calls a repeat cannot change and refuses the others
/// (clicks, link opens, links) with stale_timestamp. Signed on the server's
/// time, every call is in the window. Only signing, the event times sent and
/// the ping day use it; the rest of the SDK keeps the phone's clock. Not
/// stored: each launch learns it again from its first answer.
class ServerClock {
  ServerClock({DateTime Function()? deviceNow})
    : _deviceNow = deviceNow ?? DateTime.now;

  final DateTime Function() _deviceNow;
  Duration _offset = Duration.zero;
  bool _known = false;

  /// Server time minus phone time; zero until an answer said otherwise.
  Duration get offset => _offset;

  /// Whether an answer of this launch told the server's time.
  bool get known => _known;

  /// The time on the server's clock, as far as the phone knows it.
  DateTime now() => _deviceNow().add(_offset);

  /// Learns the gap from an answer's headers (lower-case names, as
  /// package:http gives them); an answer that is not the API's changes
  /// nothing.
  void observe(Map<String, String> headers) {
    if (headers['x-request-id'] == null) return;
    final date = headers['date'];
    if (date == null) return;
    final DateTime server;
    try {
      server = HttpDate.parse(date);
    } catch (_) {
      return;
    }
    final gap = server.difference(_deviceNow());
    _offset = gap.abs() >= clockGapMin ? gap : Duration.zero;
    _known = true;
  }

  /// The gap to note on something recorded now, or null while no answer
  /// told the time.
  int? gapToRecordMs() => _known ? _offset.inMilliseconds : null;

  /// A queued event as it is sent: its phone times moved to the server's
  /// clock, each by the gap known when it was recorded (or, recorded before
  /// any answer, by today's), and the on-device notes left out. While no
  /// answer of this launch told the time the batch is signed on the phone's
  /// clock, so its times stay on it too and the server moves both alike.
  Map<String, Object?> eventToSend(Map<String, Object?> event) {
    final sent =
        Map<String, Object?>.of(event)
          ..remove(eventClockGapKey)
          ..remove(openClockGapKey);
    if (!_known) return sent;
    Duration gapOf(Object? recorded) =>
        recorded is int ? Duration(milliseconds: recorded) : _offset;
    sent['client_timestamp'] = shiftIso(
      event['client_timestamp'],
      gapOf(event[eventClockGapKey]),
    );
    if (event.containsKey('open_at')) {
      sent['open_at'] = shiftIso(
        event['open_at'],
        gapOf(event[openClockGapKey]),
      );
    }
    return sent;
  }
}

/// An ISO time moved by [offset]; anything else as it was.
Object? shiftIso(Object? value, Duration offset) {
  if (value is! String || offset == Duration.zero) return value;
  final t = DateTime.tryParse(value);
  return t == null ? value : t.toUtc().add(offset).toIso8601String();
}

/// Whether the server refused the call for the phone's clock.
bool refusedForClock(http.Response response) {
  if (response.statusCode != 401) return false;
  try {
    final body = jsonDecode(response.body);
    final error = body is Map ? body['error'] : null;
    return error is Map && error['code'] == 'stale_timestamp';
  } catch (_) {
    return false;
  }
}

/// One signed call. [send] signs as it sends, so a second send is signed
/// again. A call the server refused for the phone's clock (stale_timestamp),
/// when that answer told [clock] a different time, is sent once more on it:
/// the refusal counted nothing. Only within [timeout] from the start, so
/// nothing is sent after the caller gave up, and only while [stillWanted]
/// says so (a report of the SDK's own: collection still on). An event batch
/// does not come here: its event times must be on the clock it is signed
/// on, and the queue sends it again on the new time.
Future<http.Response> sendSigned(
  ServerClock clock,
  Future<http.Response> Function() send, {
  required Duration timeout,
  bool Function()? stillWanted,
}) async {
  final watch = Stopwatch()..start();
  final gapBefore = clock.offset;
  final first = await send().timeout(timeout);
  if (!refusedForClock(first)) return first;
  final moved = (clock.offset - gapBefore).abs();
  final left = timeout - watch.elapsed;
  if (moved < clockGapMin || left <= Duration.zero) return first;
  if (stillWanted != null && !stillWanted()) return first;
  return send().timeout(left);
}

/// The SDK's HTTP client: every answer tells [clock] the server's time.
class ServerClockClient extends http.BaseClient {
  ServerClockClient(this._inner, {ServerClock? clock})
    : clock = clock ?? ServerClock();

  final http.Client _inner;
  final ServerClock clock;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await _inner.send(request);
    clock.observe(response.headers);
    return response;
  }

  @override
  void close() => _inner.close();
}
