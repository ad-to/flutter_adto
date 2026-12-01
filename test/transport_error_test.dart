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
  });
}
