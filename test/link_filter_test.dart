import 'package:flutter_adto/src/services/link_deduper.dart';
import 'package:flutter_adto/src/services/link_filter.dart';
import 'package:flutter_adto/src/services/platform_version.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('isSensitiveUrl', () {
    test('social-login callback schemes are sensitive', () {
      for (final u in [
        'fb123456://authorize/?code=abc',
        'li12345://callback',
        'pdk99://pinterest',
        'twitterkit-abc://authorize',
        'com.googleusercontent.apps.123-xyz:/oauth2redirect?code=4/abc',
        'myoauthscheme://done',
        'custom://x?access_token=AAA',
        'https://demo.adto.app/promo?id_token=eyJ',
        'https://demo.adto.app/promo#access_token=AAA&state=1',
      ]) {
        expect(isSensitiveUrl(Uri.parse(u)), isTrue, reason: u);
      }
    });

    test('AdTo links and ordinary deep links are not', () {
      for (final u in [
        'https://demo.adto.app/welcome?adto_click=abc&adto_deeplink=voucher%3Fcode%3DX',
        'myapp://demo/welcome/products/42?color=black',
        'http://localhost:8787/r/demo/e2e',
        'https://demo.adto.app/promo?token_hint=1', // not an exact token key
      ]) {
        expect(isSensitiveUrl(Uri.parse(u)), isFalse, reason: u);
      }
    });
  });

  group('LinkDeduper', () {
    test(
      'the cold-start URL is processed once per process, echoes inside the window fold',
      () {
        final d = LinkDeduper(window: const Duration(seconds: 10));
        final t0 = DateTime(2026, 10, 12, 12);
        const url = 'https://demo.adto.app/welcome';
        expect(d.shouldProcess(url, initial: true, now: t0), isTrue);
        // uriLinkStream delivers the same link right after getInitialLink
        expect(
          d.shouldProcess(
            url,
            initial: false,
            now: t0.add(const Duration(seconds: 1)),
          ),
          isFalse,
        );
        // the host app calls getInitialLink() minutes later: still consumed
        expect(
          d.shouldProcess(
            url,
            initial: true,
            now: t0.add(const Duration(minutes: 30)),
          ),
          isFalse,
        );
        expect(d.wasConsumedInitial(url), isTrue);
        // a genuinely new tap on the same link an hour later is a new open
        expect(
          d.shouldProcess(
            url,
            initial: false,
            now: t0.add(const Duration(hours: 1)),
          ),
          isTrue,
        );
      },
    );

    test(
      'identical stream deliveries within the window are one open; after it, two',
      () {
        final d = LinkDeduper(window: const Duration(seconds: 10));
        final t0 = DateTime(2026, 10, 12, 12);
        const url = 'myapp://demo/promo?adto_click=1';
        expect(d.shouldProcess(url, initial: false, now: t0), isTrue);
        expect(
          d.shouldProcess(
            url,
            initial: false,
            now: t0.add(const Duration(seconds: 2)),
          ),
          isFalse,
        );
        expect(
          d.shouldProcess(
            url,
            initial: false,
            now: t0.add(const Duration(seconds: 11)),
          ),
          isTrue,
        );
      },
    );

    test(
      'the launch link the stream replayed first is not processed again by getInitialLink',
      () {
        final d = LinkDeduper(window: const Duration(seconds: 10));
        final t0 = DateTime(2026, 12, 15, 12);
        const url = 'https://demo.adto.app/welcome';
        // app_links replays the launch link on the stream as Dart listens,
        // before getInitialLink answers with the same URL.
        expect(d.shouldProcess(url, initial: false, now: t0), isTrue);
        expect(
          d.shouldProcess(
            url,
            initial: true,
            now: t0.add(const Duration(milliseconds: 300)),
          ),
          isFalse,
        );
        expect(d.wasConsumedInitial(url), isTrue);
      },
    );

    test(
      'a link the stream delivered is never processed again as the initial one, even later',
      () {
        final d = LinkDeduper(window: const Duration(seconds: 10));
        final t0 = DateTime(2026, 12, 15, 12);
        const url = 'https://demo.adto.app/welcome';
        // Started without a link; app_links then reports the first link
        // the stream delivered as the initial one.
        expect(d.shouldProcess(url, initial: false, now: t0), isTrue);
        expect(
          d.shouldProcess(
            url,
            initial: true,
            now: t0.add(const Duration(minutes: 5)),
          ),
          isFalse,
        );
      },
    );

    test('the first stream link stays consumed after 100 other links', () {
      final d = LinkDeduper();
      final t = DateTime.utc(2026);
      const first = 'https://demo.adto.app/first';
      expect(d.shouldProcess(first, initial: false, now: t), isTrue);
      for (var i = 0; i < 100; i++) {
        d.shouldProcess('https://demo.adto.app/$i', initial: false, now: t);
      }
      expect(
        d.shouldProcess(
          first,
          initial: true,
          now: t.add(const Duration(hours: 1)),
        ),
        isFalse,
      );
    });

    test('an in-app tap does not consume a later platform launch', () {
      final d = LinkDeduper();
      final t = DateTime.utc(2026);
      const link = 'https://demo.adto.app/spring';
      expect(
        d.shouldProcess(link, initial: false, inApp: true, now: t),
        isTrue,
      );
      expect(
        d.shouldProcess(
          link,
          initial: true,
          now: t.add(const Duration(hours: 1)),
        ),
        isTrue,
      );
    });

    test('different URLs never collide', () {
      final d = LinkDeduper();
      expect(d.shouldProcess('a://u/s', initial: true), isTrue);
      expect(d.shouldProcess('a://u/t', initial: true), isTrue);
    });
  });

  test('the iOS versions where reading the Apple Ads token resets the '
      'conversion values', () {
    for (final (version, resets) in [
      ('Version 16.0.3 (Build 20A392)', false),
      ('Version 16.1 (Build 20B82)', true),
      ('Version 16.5.1 (Build 20F75)', true),
      ('16.5', true),
      ('Version 16.6 (Build 20G75)', false),
      ('Version 16.7.10 (Build 20H350)', false),
      ('Version 15.7.1 (Build 19H117)', false),
      ('Version 17.1 (Build 21B74)', false),
      ('17', false),
      // What cannot be read counts as one of them.
      ('16', true),
      ('', true),
      ('unknown', true),
      ('16.x', true),
      ('17.x', true),
      ('iOS 17.1', true),
    ]) {
      expect(
        attributionTokenResetsConversionValues(version),
        resets,
        reason: version,
      );
    }
  });

  group('iosMajorVersion', () {
    test('parses Platform.operatingSystemVersion shapes', () {
      expect(iosMajorVersion('Version 17.5 (Build 21F79)'), 17);
      expect(iosMajorVersion('Version 16.0.3 (Build 20A392)'), 16);
      expect(iosMajorVersion('15.7'), 15);
      expect(iosMajorVersion(''), 0);
      expect(iosMajorVersion('unknown'), 0);
    });
  });
}
