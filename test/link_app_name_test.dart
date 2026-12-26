import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_adto/flutter_adto.dart';
import 'package:flutter_adto/src/adto_impl.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'sdk_harness_test.dart' show Harness, config;

/// A link is made without the app's name when it cannot be read. In a file
/// of its own: package_info_plus keeps the first answer it gets, and no
/// test here may give it one.
void main() {
  const packageInfo = MethodChannel('dev.fluttercommunity.plus/package_info');
  late Harness h;
  late int reads;

  setUp(() async {
    h = Harness()..mockPackageInfo = false;
    await h.setUp();
    reads = 0;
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
    FlutterAdtoImpl.debugIsAndroid = true;
    addTearDown(() => FlutterAdtoImpl.debugIsAndroid = null);
  });

  Map<String, dynamic> sent(String path) =>
      jsonDecode(h.requests.lastWhere((r) => r.url.path == path).body)
          as Map<String, dynamic>;

  for (final (what, answer) in <(String, Future<Object?> Function())>[
    ('fails', () async => throw PlatformException(code: 'unavailable')),
    ('never answers', () => Completer<Object?>().future),
  ]) {
    test('a read of the app name that $what leaves the link without '
        'it', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(packageInfo, (_) {
            reads++;
            return answer();
          });
      await FlutterAdto().initialize(config);
      await FlutterAdto().createLink(slug: 'spring');
      expect(sent('/api/v1/links'), {'slug': 'spring'});
      await FlutterAdto().createReferralLink(customerId: 'alice');
      expect(sent('/api/v1/referral-links'), {'customer_id': 'alice'});
      expect(reads, greaterThan(0));
    });
  }
}
