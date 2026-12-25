import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shop/catalog.dart';
import 'package:shop/main.dart';
import 'package:shop/shop_app.dart';

void main() {
  testWidgets('without a key the catalog shows and says how to configure it', (
    tester,
  ) async {
    await tester.pumpWidget(ShopRoot(app: ShopApp()));
    await tester.pumpAndSettle();
    // The navigator observer reports the screen after 350 ms (and, with no
    // AdTo running, drops it).
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Shop'), findsOneWidget);
    expect(find.text('Studio Headphones'), findsOneWidget);
    expect(find.textContaining('ADTO_API_KEY'), findsOneWidget);
  });

  testWidgets('a product page opens from the catalog; Share waits for AdTo', (
    tester,
  ) async {
    await tester.pumpWidget(ShopRoot(app: ShopApp()));
    await tester.tap(find.text('Pocket Camera'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('€389.00'), findsOneWidget);
    final share = tester.widget<FilledButton>(
      find.ancestor(
        of: find.text('Share'),
        matching: find.byType(FilledButton),
      ),
    );
    expect(share.onPressed, isNull);
  });

  testWidgets('a link that names a product opens its page', (tester) async {
    final app = ShopApp();
    await tester.pumpWidget(ShopRoot(app: app));
    await tester.pumpAndSettle();
    app.openRoute('products/watch');
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('€229.00'), findsOneWidget);
    expect(app.pendingRoute, isNull);
  });

  test('deep-link routes name products', () {
    expect(productForRoute('products/camera')?.name, 'Pocket Camera');
    expect(productForRoute('/products/mug?ref=share')?.name, 'Thermal Mug');
    expect(productForRoute('products/unknown'), isNull);
    expect(productForRoute('settings'), isNull);
    expect(productForRoute(null), isNull);
  });
}
