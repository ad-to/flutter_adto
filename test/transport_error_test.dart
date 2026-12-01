import 'dart:io';

import 'package:flutter_adto/flutter_adto.dart';
import 'package:flutter_adto/src/services/install_failure.dart';
import 'package:flutter_adto/src/services/transport_error.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

void main() {
  final url = Uri.parse(
    'https://api.adto.app/api/v1/attribution?device_id=a1b2c3d4e5f60718',
  );

  String reason(String text) =>
      installFailureReason(AdtoError.networkError('Network error: $text'));

  group('transportErrorText', () {
    test('a ClientException keeps its message and leaves its URL out', () {
      final text = transportErrorText(
        http.ClientException(
          'Connection closed before full header was received',
          url,
        ),
        url,
      );
      expect(
        text,
        'ClientException: Connection closed before full header was received',
      );
      expect(reason(text), 'connection');
    });

    test('a SocketException reads as dart:io writes it', () {
      const error = SocketException(
        "Failed host lookup: 'api.adto.app'",
        osError: OSError('No address associated with hostname', 7),
      );
      final text = transportErrorText(error, url);
      expect(text, error.toString());
      expect(reason(text), 'dns');
    });

    test('a TLS failure keeps its text and its reason', () {
      const error = HandshakeException('CERTIFICATE_VERIFY_FAILED');
      final text = transportErrorText(error, url);
      expect(text, error.toString());
      expect(reason(text), 'tls');
    });

    test('any other error that names the request keeps only its path', () {
      final text = transportErrorText(StateError('no answer from $url'), url);
      expect(text, 'Bad state: no answer from /api/v1/attribution');
      expect(text, isNot(contains('device_id')));
    });

    test('a FormatException keeps its message, not the text it parsed', () {
      final text = transportErrorText(
        const FormatException(
          'Invalid port',
          'http://api.adto.app:12ab/api/v1/attribution?device_id=a1b2c3d4e5f60718',
          24,
        ),
        url,
      );
      expect(text, 'FormatException: Invalid port');
    });

    test('an id the request sent is left out wherever it shows up', () {
      final text = transportErrorText(
        ArgumentError(
          "Unsupported scheme 'ftp' in URI ftp://example.com/?device_id=a1b2c3d4e5f60718",
        ),
        url,
      );
      expect(text, isNot(contains('a1b2c3d4e5f60718')));
      expect(text, contains("Unsupported scheme 'ftp'"));
    });
  });

  group('a redirect that keeps the query', () {
    const id = 'a1b2c3d4e5f60718';
    late HttpServer server;
    tearDown(() => server.close(force: true));

    /// What a real client throws when the server redirects to [location],
    /// as the error's text.
    Future<String> textAfterRedirectTo(String location) async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) {
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set(HttpHeaders.locationHeader, location)
          ..close();
      });
      final request = Uri.parse(
        'http://127.0.0.1:${server.port}/api/v1/attribution?device_id=$id',
      );
      final client = http.Client();
      Object? error;
      try {
        await client.get(request);
      } catch (e) {
        error = e;
      } finally {
        client.close();
      }
      expect(error, isNotNull, reason: 'the redirect fails');
      return transportErrorText(error!, request);
    }

    for (final (name, location, reason) in [
      (
        'a malformed Location',
        'http://[::1/api/v1/attribution?device_id=$id',
        'FormatException: Missing end `]` to match `[` in host',
      ),
      (
        'a Location with a bad port',
        'http://127.0.0.1:12ab/api/v1/attribution?device_id=$id',
        'FormatException: Invalid port',
      ),
      (
        'a Location with another scheme',
        'ftp://example.com/api/v1/attribution?device_id=$id',
        "Unsupported scheme 'ftp'",
      ),
    ]) {
      test('to $name: the reason stays, the device id does not', () async {
        final text = await textAfterRedirectTo(location);
        expect(text, contains(reason));
        expect(text, isNot(contains(id)));
      });
    }
  });
}
