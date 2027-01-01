import 'package:flutter_adto/src/services/ad_report_endpoint.dart';
import 'package:flutter_test/flutter_test.dart';

/// What the two Info.plist keys for Apple's copies of ad reports say.
void main() {
  const skAdNetwork = 'NSAdvertisingAttributionReportEndpoint';
  const adAttributionKit = 'AttributionCopyEndpoint';

  test('the address of AdTo, also with a slash or capital letters', () {
    for (final address in [
      'https://adto.app',
      'https://adto.app/',
      'https://AdTo.App',
      'https://ADTO.APP/',
    ]) {
      for (final key in [skAdNetwork, adAttributionKit]) {
        expect(
          AdReportEndpoint.of({key: address}),
          AdReportEndpoint.adto,
          reason: '$key $address',
        );
      }
    }
  });

  test('one key with it is enough', () {
    const other = 'https://tool.example.com';
    for (final keys in [
      {skAdNetwork: other, adAttributionKit: 'https://adto.app'},
      {skAdNetwork: 'https://adto.app', adAttributionKit: other},
    ]) {
      expect(AdReportEndpoint.of(keys), AdReportEndpoint.adto);
    }
  });

  test('every other address is another one', () {
    for (final address in [
      'https://tool.example.com',
      'http://adto.app',
      'https://adto.app//',
      'https://adto.app/reports',
      'https://adto.app.example.com',
      'https://notadto.app',
      'https://www.adto.app',
      'adto.app',
    ]) {
      expect(
        AdReportEndpoint.of({adAttributionKit: address}),
        AdReportEndpoint.other,
        reason: address,
      );
    }
  });

  test('a key that is missing or blank is none', () {
    for (final keys in [
      <String, String>{},
      {skAdNetwork: ''},
      {skAdNetwork: ' ', adAttributionKit: '\n'},
    ]) {
      expect(AdReportEndpoint.of(keys), AdReportEndpoint.none);
    }
    expect(
      AdReportEndpoint.of({skAdNetwork: ' ', adAttributionKit: 'https://a.b'}),
      AdReportEndpoint.other,
    );
  });
}
