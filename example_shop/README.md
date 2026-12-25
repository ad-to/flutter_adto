# Shop, a flutter_adto example

A product catalog where every product can be shared. The shared link opens the product's page:
straight in the app when it is installed, and after the install when it is not.

| Flow | What the app calls |
|---|---|
| Share a product | `createLink(slug: 'product-<id>', iosDeepLinkPath: 'products/<id>', …)`, then the system share sheet |
| The same product shared again (any device) | the `409` from `createLink`, then `getLink('product-<id>')` |
| A tap with the app installed opens the product | `onLinkClick`, `clickParams.deepLink ?? linkResolution.deepLinkPath` |
| A tap before the install opens the product after it | `onAppInstalled`, `deepLink ?? routing.deepLink` |
| Shares are counted | `trackEvent('product_shared', data: {'product_id': …})` |
| Every screen is reported, with the product | `AdtoNavigatorObserver(captureParams: {'product_id'})` |

Each product gets one permanent link, so the dashboard's links page shows clicks, installs and
opens per product. The link carries the product's name and price as its social preview.

## Run it

1. In the dashboard, register the app on the Apps page: bundle ID `app.adto.shop` with your team
   ID, package `app.adto.shop` with your signing certificate's SHA-256 fingerprint.
2. Create an SDK key (Settings → SDK keys) with the `links:write` scope, so the app can create
   the product links, and the env file:

   ```bash
   cp env/dev.json.example env/dev.json
   ```

   | Key | Meaning |
   |---|---|
   | `ADTO_API_KEY` | The SDK key (`adto_pub_…`), never the account key. |
   | `ADTO_BASE_URL` | The API: `https://api.adto.app`. |
   | `ADTO_LINK_ROOT_DOMAIN` | Where links live: `adto.app`. |
   | `ADTO_SHARE_LINK` | Optional. For a key without `links:write`: a link you made in the dashboard (`https://you.adto.app/shop`); each share adds `adto_deeplink=products/<id>` to it. |

3. Replace `YOUR_USERNAME` with your username in `android/app/src/main/AndroidManifest.xml` and
   `ios/Runner/Runner.entitlements`, and enable Associated Domains for the app ID in your Apple
   Developer account. The `adto://` scheme works without this.
4. Run:

   ```bash
   flutter run --dart-define-from-file=env/dev.json
   ```

Without a key the catalog still opens, with a banner saying how to configure it, and Share is
disabled.

## Try it

- **Installed:** open a product, tap Share, send the link to yourself, and tap it in Messages or
  Notes (not pasted into Safari's address bar): the app opens on that product.
- **Not installed:** uninstall, tap the link (it goes to the store), install your build again and
  launch: the app opens on the product. A build you install yourself is matched on the click's
  device signals (`routing`, `medium` confidence or better); an install from Google Play carries
  the click in its install referrer and is matched deterministically.
- **Without the host set up**, the `adto://` scheme opens the app on a link:

  ```bash
  adb shell am start -a android.intent.action.VIEW -d "adto://<you>/product-camera"
  xcrun simctl openurl booted "adto://<you>/product-camera"
  ```

  The link must exist: share the product once first.

## Tests

```bash
flutter test   # the catalog without a key, opening a product, link routing, the route parser
```
