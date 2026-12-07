import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_adto/flutter_adto.dart';

import 'catalog.dart';

/// The example's link to AdTo: initialization, the links that open the app,
/// the install verdict, and the share link of each product.
///
/// Configure with `flutter run --dart-define-from-file=env/dev.json`
/// (env/*.json is gitignored; see env/dev.json.example).
class ShopApp extends ChangeNotifier {
  ShopApp({FlutterAdto? adto}) : adto = adto ?? FlutterAdto();

  final FlutterAdto adto;

  static const String envApiKey = String.fromEnvironment('ADTO_API_KEY');
  static const String envBaseUrl = String.fromEnvironment('ADTO_BASE_URL');
  static const String envLinkRoot = String.fromEnvironment(
    'ADTO_LINK_ROOT_DOMAIN',
  );

  /// Optional: a link made in the dashboard (`https://you.adto.app/shop`).
  /// Used for sharing when the SDK key cannot create links (no
  /// `links:write`): each share adds `adto_deeplink=products/<id>` to it.
  static const String envShareLink = String.fromEnvironment('ADTO_SHARE_LINK');

  String status = envApiKey.isEmpty ? 'no-key' : 'starting';
  String? error;

  /// Where a link wants the user to go, taken once the app can navigate.
  String? pendingRoute;

  final _subscriptions = <StreamSubscription<Object?>>[];
  final _shareUrls = <String, Future<String>>{};

  Future<void> start() async {
    if (envApiKey.isEmpty) return;
    // Subscribe before initialize: the link that opened the app is
    // reported while it runs.
    _subscriptions.add(adto.onLinkClick.listen(_onLink));
    // A new install from a shared product: the deferred deep link.
    _subscriptions.add(adto.onAppInstalled.listen(_onInstall));
    try {
      await adto.initialize(
        AdtoConfig(
          apiKey: envApiKey,
          baseUrl: envBaseUrl.isEmpty ? null : envBaseUrl,
          linkRootDomain: envLinkRoot.isEmpty ? null : envLinkRoot,
          enableDebugLogging: kDebugMode,
        ),
      );
      status = 'ready';
    } on AdtoError catch (e) {
      status = 'failed';
      error = e.message;
    }
    notifyListeners();
  }

  void _onLink(AdtoLinkClick click) {
    // adto_deeplink on the shared URL first, then the link's own path.
    final route =
        click.clickParams?.deepLink ?? click.linkResolution?.deepLinkPath;
    debugPrint('Opened by /${click.slug} → ${route ?? 'no route'}');
    if (route != null) openRoute(route);
  }

  void _onInstall(AdtoAppInstallResponse install) {
    // Routing needs only medium confidence; credit (matched) needs more.
    final route = install.deepLink ?? install.routing?.deepLink;
    if (route != null) openRoute(route);
  }

  /// Sends the user to [route] (`products/<id>`) once the app can navigate.
  void openRoute(String route) {
    pendingRoute = route;
    notifyListeners();
  }

  String? takePendingRoute() {
    final r = pendingRoute;
    pendingRoute = null;
    return r;
  }

  /// The URL to share for [product]: its own AdTo link, `product-<id>`,
  /// created by the first share and reused by every later one (on any
  /// device: the slug is the account's). Tapped with the app installed it
  /// opens the product page; without, it goes to the store and the product
  /// page opens after the install.
  Future<String> shareUrl(Product product) =>
      _shareUrls[product.id] ??= _linkFor(product).catchError((Object e) {
        _shareUrls.remove(product.id); // try again on the next share
        throw e;
      });

  Future<String> _linkFor(Product product) async {
    final slug = 'product-${product.id}';
    try {
      final link = await adto.createLink(
        slug: slug,
        iosDeepLinkPath: product.route,
        androidDeepLinkPath: product.route,
        ogTitle: product.name,
        ogDescription: '${product.priceLabel} · ${product.description}',
        campaign: 'product_share',
        metadata: {'product_id': product.id},
      );
      return link.url;
    } on AdtoError catch (e) {
      // Someone shared this product before: the link already exists.
      if (e.statusCode == 409) return (await adto.getLink(slug)).url;
      // The key cannot create links: share the dashboard link instead.
      if ((e.statusCode == 401 || e.statusCode == 403) &&
          envShareLink.isNotEmpty) {
        final base = Uri.parse(envShareLink);
        return base
            .replace(
              queryParameters: {
                ...base.queryParameters,
                'adto_deeplink': product.route,
              },
            )
            .toString();
      }
      rethrow;
    }
  }

  @override
  void dispose() {
    for (final s in _subscriptions) {
      s.cancel();
    }
    super.dispose();
  }
}
