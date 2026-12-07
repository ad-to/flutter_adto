import 'package:flutter/material.dart';
import 'package:flutter_adto/flutter_adto.dart';
import 'package:share_plus/share_plus.dart';

import 'catalog.dart';
import 'shop_app.dart';

/// The catalog: every product, each opening its page.
class ProductsScreen extends StatelessWidget {
  const ProductsScreen({super.key, required this.app});
  final ShopApp app;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Shop')),
      body: Column(
        children: [
          ListenableBuilder(
            listenable: app,
            builder: (context, _) => _StatusBanner(app: app),
          ),
          Expanded(
            child: GridView.builder(
              padding: const EdgeInsets.all(16),
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 220,
                mainAxisSpacing: 12,
                crossAxisSpacing: 12,
                childAspectRatio: 0.8,
              ),
              itemCount: products.length,
              itemBuilder: (context, i) => _ProductCard(product: products[i]),
            ),
          ),
        ],
      ),
    );
  }
}

class _ProductCard extends StatelessWidget {
  const _ProductCard({required this.product});
  final Product product;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap:
            () => Navigator.of(
              context,
            ).pushNamed('product', arguments: {'product_id': product.id}),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(child: _ProductImage(product: product, iconSize: 56)),
            Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    product.name,
                    style: text.titleSmall,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 4),
                  Text(product.priceLabel, style: text.bodyMedium),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// One product, and the button that shares it.
class ProductScreen extends StatefulWidget {
  const ProductScreen({super.key, required this.app, required this.product});
  final ShopApp app;
  final Product product;

  @override
  State<ProductScreen> createState() => _ProductScreenState();
}

class _ProductScreenState extends State<ProductScreen> {
  bool _sharing = false;

  @override
  Widget build(BuildContext context) {
    final product = widget.product;
    final text = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(title: Text(product.name)),
      body: ListView(
        children: [
          AspectRatio(
            aspectRatio: 1.6,
            child: _ProductImage(product: product, iconSize: 120),
          ),
          Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(product.name, style: text.headlineSmall),
                const SizedBox(height: 4),
                Text(product.priceLabel, style: text.titleLarge),
                const SizedBox(height: 16),
                Text(product.description, style: text.bodyLarge),
                const SizedBox(height: 32),
                Builder(
                  // The share sheet anchors to the button on iPad.
                  builder:
                      (buttonContext) => FilledButton.icon(
                        icon:
                            _sharing
                                ? const SizedBox.square(
                                  dimension: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                                : const Icon(Icons.ios_share),
                        label: const Text('Share'),
                        onPressed:
                            _sharing || widget.app.status != 'ready'
                                ? null
                                : () => _share(buttonContext),
                      ),
                ),
                const SizedBox(height: 12),
                Text(
                  'Friends who tap the link land on this page: in the app when '
                  'they have it, after installing it when they do not.',
                  style: text.bodySmall,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _share(BuildContext buttonContext) async {
    final messenger = ScaffoldMessenger.of(context);
    final box = buttonContext.findRenderObject() as RenderBox?;
    setState(() => _sharing = true);
    try {
      final product = widget.product;
      final url = await widget.app.shareUrl(product);
      final result = await SharePlus.instance.share(
        ShareParams(
          text: '${product.name}, ${product.priceLabel}\n$url',
          subject: product.name,
          sharePositionOrigin:
              box == null ? null : box.localToGlobal(Offset.zero) & box.size,
        ),
      );
      if (result.status != ShareResultStatus.dismissed) {
        await widget.app.adto.trackEvent(
          'product_shared',
          data: {'product_id': product.id},
        );
      }
    } on AdtoError catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text('Could not make the link: ${e.message}')),
      );
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }
}

/// The product's picture: an icon on its color, so the example needs no
/// image assets or network.
class _ProductImage extends StatelessWidget {
  const _ProductImage({required this.product, required this.iconSize});
  final Product product;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: product.color.withValues(alpha: 0.15),
      child: Icon(product.icon, size: iconSize, color: product.color),
    );
  }
}

class _StatusBanner extends StatelessWidget {
  const _StatusBanner({required this.app});
  final ShopApp app;

  @override
  Widget build(BuildContext context) {
    final message = switch (app.status) {
      'no-key' =>
        'No ADTO_API_KEY: run with --dart-define-from-file=env/dev.json.',
      'failed' => 'AdTo failed to start: ${app.error}',
      _ => null,
    };
    if (message == null) return const SizedBox.shrink();
    return MaterialBanner(
      content: Text(message),
      actions: const [SizedBox.shrink()],
    );
  }
}
