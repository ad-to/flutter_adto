import 'package:flutter/material.dart';
import 'package:flutter_adto/flutter_adto.dart';

import 'catalog.dart';
import 'screens.dart';
import 'shop_app.dart';

/// Shop: a product catalog built on flutter_adto. Share a product, and the
/// link opens its page, in the app or after the install; see README.md.
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final app = ShopApp()..start();
  runApp(ShopRoot(app: app));
}

class ShopRoot extends StatefulWidget {
  const ShopRoot({super.key, required this.app});
  final ShopApp app;

  @override
  State<ShopRoot> createState() => _ShopRootState();
}

class _ShopRootState extends State<ShopRoot> {
  final _navigator = GlobalKey<NavigatorState>();
  // Each screen is reported as a screen view, with the product id.
  final _screens = AdtoNavigatorObserver(captureParams: {'product_id'});

  @override
  void initState() {
    super.initState();
    widget.app.addListener(_followLinks);
    // A link that arrived before the first frame.
    WidgetsBinding.instance.addPostFrameCallback((_) => _followLinks());
  }

  @override
  void dispose() {
    widget.app.removeListener(_followLinks);
    super.dispose();
  }

  /// A link opened the app (or brought the install) on a product: show it
  /// above the catalog.
  void _followLinks() {
    final navigator = _navigator.currentState;
    if (navigator == null || widget.app.pendingRoute == null) return;
    final product = productForRoute(widget.app.takePendingRoute());
    if (product == null) return;
    navigator.pushNamedAndRemoveUntil(
      'product',
      (route) => route.isFirst,
      arguments: {'product_id': product.id},
    );
  }

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    return MaterialApp(
      title: 'Shop',
      navigatorKey: _navigator,
      navigatorObservers: [_screens],
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.indigo),
      ),
      initialRoute: 'products',
      onGenerateRoute: (settings) {
        final id = (settings.arguments as Map?)?['product_id'];
        final product = products.where((p) => p.id == id).firstOrNull;
        final page =
            product != null && settings.name == 'product'
                ? ProductScreen(app: app, product: product)
                : ProductsScreen(app: app);
        return MaterialPageRoute(settings: settings, builder: (_) => page);
      },
    );
  }
}
