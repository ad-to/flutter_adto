import 'dart:io';

import 'package:flutter_adto/src/services/ad_report_endpoint.dart';
import 'package:flutter_test/flutter_test.dart';

/// What the two Info.plist keys for Apple's copies of ad reports say.
void main() {
  const skAdNetwork = 'NSAdvertisingAttributionReportEndpoint';
  const adAttributionKit = 'AttributionCopyEndpoint';
  const adto = 'https://adto.app';
  const other = 'https://tool.example.com';

  // Apple uses only the domain, so what else is in the address changes nothing.
  for (final address in [
    'https://adto.app',
    'https://adto.app/',
    'https://adto.app//',
    'HTTPS://AdTo.App/',
    'https://adto.app/reports?a=b#c',
    'https://adto.app?a=b',
    'https://adto.app:443',
    'https://adto.app:8443/reports',
    'https://www.adto.app',
    'https://a-1.b.ADTO.app/x',
    ' https://adto.app',
    'https://adto.app \n',
    '\t https://acme.adto.app/ ',
  ]) {
    test('"$address" is the address of AdTo', () {
      expect(
        AdReportEndpoint.of({skAdNetwork: address, adAttributionKit: address}),
        AdReportEndpoint.adto,
      );
    });
  }

  for (final address in [
    other,
    'http://adto.app',
    'adto.app',
    '//adto.app',
    'https:adto.app',
    'https://',
    'https://adto.app.example.com',
    'https://adto.app.',
    'https://myadto.app',
    'https://notadto.app/adto.app',
    'https://adtoXapp',
    'https://example.com/https://adto.app',
    'https://example.com?https://adto.app',
    'https://example.com/.adto.app',
    'https://example.com#.adto.app',
    'https://adto.app@example.com',
    'https://adto.app:443@example.com',
    'https://user@adto.app',
    'https://adto.app:44a',
    'https://.adto.app',
    'x https://adto.app',
    'https://adto.app x',
    'https:// adto.app',
  ]) {
    test('"$address" is another address', () {
      expect(
        AdReportEndpoint.of({skAdNetwork: address, adAttributionKit: address}),
        AdReportEndpoint.other,
      );
    });
  }

  test('one key of the two is a part, whatever the other one holds', () {
    for (final (one, two) in [
      (skAdNetwork, adAttributionKit),
      (adAttributionKit, skAdNetwork),
    ]) {
      for (final rest in [null, '', ' \n', other]) {
        expect(
          AdReportEndpoint.of({one: adto, if (rest != null) two: rest}),
          AdReportEndpoint.partial,
          reason: '$two: $rest',
        );
      }
    }
  });

  test('without AdTo, one other address is another tool', () {
    for (final keys in [
      {skAdNetwork: other},
      {adAttributionKit: other},
      {skAdNetwork: ' ', adAttributionKit: other},
    ]) {
      expect(AdReportEndpoint.of(keys), AdReportEndpoint.other);
    }
  });

  test('a key that is missing or blank is none', () {
    for (final keys in [
      <String, String>{},
      {skAdNetwork: ''},
      {skAdNetwork: ' ', adAttributionKit: '\n'},
      {'AnotherKey': adto},
    ]) {
      expect(AdReportEndpoint.of(keys), AdReportEndpoint.none);
    }
  });

  // No test here runs the Swift code. The example build compiles it.
  test(
    'the native read keeps a key whose value is no text, as another one',
    () {
      final swift =
          File(
            'ios/flutter_adto/Sources/flutter_adto/AdtoDevice.swift',
          ).readAsStringSync();
      expect(swift, contains(r'.mapValues { $0 as? String ?? "not a text" }'));
      expect(
        AdReportEndpoint.of({skAdNetwork: 'not a text'}),
        AdReportEndpoint.other,
      );
    },
  );
}
