import 'dart:convert';
import 'dart:io' show HttpDate;

import 'package:http/http.dart' as http;

import 'sdk_signature.dart';

/// A gap under this is no gap: Date is to the second and the answer took
/// time to arrive.
const Duration clockGapMin = Duration(minutes: 1);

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

  /// Server time minus phone time; zero until an answer said otherwise.
  Duration get offset => _offset;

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
  }
}

/// An ISO time moved by [offset]; anything else as it was.
Object? shiftIso(Object? value, Duration offset) {
  if (value is! String || offset == Duration.zero) return value;
  final t = DateTime.tryParse(value);
  return t == null ? value : t.toUtc().add(offset).toIso8601String();
}

/// The SDK's HTTP client: every answer tells [clock] the server's time, and
/// a signed call the server refused for the phone's clock (stale_timestamp)
/// is signed again on the server's time and sent once more: the refusal
/// counted nothing. Not an event batch, whose event times must be on the
/// clock it is signed on: the queue sends it again, on the new time.
class ServerClockClient extends http.BaseClient {
  ServerClockClient(this._inner, {ServerClock? clock})
    : clock = clock ?? ServerClock();

  final http.Client _inner;
  final ServerClock clock;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await _inner.send(request);
    clock.observe(response.headers);
    final sentTs = int.tryParse(request.headers['x-adto-timestamp'] ?? '');
    final auth = request.headers['authorization'];
    if (response.statusCode != 401 ||
        sentTs == null ||
        auth == null ||
        request is! http.Request ||
        request.url.path.endsWith('/api/v1/events')) {
      return response;
    }
    final bytes = await response.stream.toBytes();
    final read = http.StreamedResponse(
      Stream.value(bytes),
      response.statusCode,
      contentLength: bytes.length,
      request: response.request,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
    if (_errorCode(bytes) != 'stale_timestamp') return read;
    final apiKey =
        auth
            .replaceFirst(RegExp(r'^Bearer\s+', caseSensitive: false), '')
            .trim();
    final resigned = sdkSignatureHeaders(
      apiKey,
      utf8.decode(request.bodyBytes),
      now: clock.now(),
    );
    // The answer told no other time: sending again would be refused again.
    final moved = int.parse(resigned['x-adto-timestamp']!) - sentTs;
    if (moved.abs() < clockGapMin.inSeconds) return read;
    final again =
        http.Request(request.method, request.url)
          ..headers.addAll(request.headers)
          ..headers.addAll(resigned)
          ..followRedirects = request.followRedirects
          ..maxRedirects = request.maxRedirects
          ..persistentConnection = request.persistentConnection
          ..bodyBytes = request.bodyBytes;
    final answer = await _inner.send(again);
    clock.observe(answer.headers);
    return answer;
  }

  @override
  void close() => _inner.close();
}

/// The error code of an API error body, or null.
String? _errorCode(List<int> bytes) {
  try {
    final body = jsonDecode(utf8.decode(bytes));
    final error = body is Map ? body['error'] : null;
    final code = error is Map ? error['code'] : null;
    return code is String ? code : null;
  } catch (_) {
    return null;
  }
}
