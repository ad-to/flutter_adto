# Use the advertising ID provider

On iOS, add `NSUserTrackingUsageDescription` to `Info.plist` and call
`requestTracking()` while the app is active. Replace the sample API key
with your own.

```dart
import 'package:flutter_adto/flutter_adto.dart';
import 'package:flutter_adto_adid/flutter_adto_adid.dart';

// iOS: the ATT prompt, once. Ask before initialize() so the install
// registration can carry the IDFA; the app must be active.
await AdtoAdId.requestTracking();

await FlutterAdto().initialize(const AdtoConfig(
  apiKey: 'adto_pub_your_sdk_key',
  advertisingIdProvider: AdtoAdId.provider,
));
```

See the [Flutter example app](https://github.com/ad-to/flutter_adto/blob/main/example/lib/app.dart)
for an example that lets the user opt in.
