import 'package:flutter_adto/flutter_adto.dart';
import 'package:flutter_test/flutter_test.dart';

AdtoAppInstallResponse verdict(Object? network) =>
    AdtoAppInstallResponse.fromJson({
      'matched': false,
      'type': 'organic',
      'install_id': 'i1',
      'network': network,
    });

void main() {
  test('no network asked, a pending answer, and one no network has', () {
    final none = verdict(null);
    expect(none.network, isNull);
    expect(none.toJson().containsKey('network'), isFalse);

    final pending = verdict({'status': 'pending', 'touch': null});
    expect(pending.network?.isPending, isTrue);
    expect(pending.network?.touch, isNull);

    // Apple answered, but a credited link or nobody has the install.
    final nobody = verdict({'status': 'resolved', 'touch': null});
    expect(nobody.network?.isPending, isFalse);
    expect(nobody.network?.touch, isNull);
    expect(nobody.toJson()['network'], {'status': 'resolved', 'touch': null});
  });

  test('a view-through with no time reads as sent and round-trips', () {
    final r = verdict({
      'status': 'resolved',
      'touch': {
        'network': 'apple_ads',
        'kind': 'view',
        'touched_at': null,
        'campaign_id': '542370539',
        'campaign_name': null,
        'ad_group_id': '542317095',
        'ad_group_name': null,
        'ad_id': null,
        'claim_id': null,
      },
    });
    final touch = r.network!.touch!;
    expect(touch.isView, isTrue);
    expect(touch.isClick, isFalse);
    expect(touch.touchedAt, isNull);
    expect(touch.adId, isNull);
    final again = AdtoAppInstallResponse.fromJson(r.toJson());
    expect(again.network?.touch?.campaignId, '542370539');
    expect(again.network?.touch?.kind, 'view');
  });

  test('a network, kind and status a later server adds still parse', () {
    final r = verdict({
      'status': 'partial',
      'touch': {
        'network': 'other_ads',
        'kind': 'engaged_view',
        'touched_at': '2026-11-01T08:30:00.000Z',
        'campaign_id': 120210000000000,
        'campaign_name': 'Autumn',
        'ad_group_id': 'as_1',
        'ad_group_name': 'Lookalike',
        'ad_id': 'cr_9',
        'ad_name': 'Creator video 3',
        'publisher': 'instagram',
        'placement': 'instagram_reels',
        'claim_id': 'clm_1',
      },
    });
    expect(r.network?.status, 'partial');
    expect(r.network?.isPending, isFalse);
    final touch = r.network!.touch!;
    expect(touch.network, 'other_ads');
    expect(touch.kind, 'engaged_view');
    expect(touch.isClick, isFalse);
    expect(touch.isView, isFalse);
    expect(touch.touchedAt, DateTime.utc(2026, 11, 1, 8, 30));
    expect(
      touch.campaignId,
      '120210000000000',
      reason: 'a number reads as text',
    );
    expect(touch.campaignName, 'Autumn');
    expect(touch.adGroupName, 'Lookalike');
    expect(touch.adName, 'Creator video 3');
    expect(touch.publisher, 'instagram');
    expect(touch.placement, 'instagram_reels');
    expect(touch.claimId, 'clm_1');
  });
}
