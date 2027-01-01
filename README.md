<p align="center">
  <a href="https://adto.app/?utm_source=flutter_adto&amp;utm_medium=readme"><img src=".github/adto-readme.png" alt="AdTo: Flutter SDK" width="800"></a>
</p>

<div align="center">

# flutter_adto

*Deep links and install attribution for Flutter apps, with AdTo*

[![Pub Version](https://img.shields.io/pub/v/flutter_adto?label=flutter_adto)](https://pub.dev/packages/flutter_adto)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue?style=flat-square)](LICENSE)
![Flutter >= 3.29](https://img.shields.io/badge/Flutter->=3.29-02569B?style=flat-square&logo=flutter&logoColor=white)
![iOS 15+](https://img.shields.io/badge/iOS-15%2B-000000?style=flat-square&logo=apple&logoColor=white)
![Android 7+](https://img.shields.io/badge/Android-7%2B%20%28API%2024%29-3DDC84?style=flat-square&logo=android&logoColor=white)
[![Documentation](https://img.shields.io/badge/Docs-docs.adto.app-141414?style=flat-square)](https://docs.adto.app/sdk/installation/)

[Install](#install) • [Setup](#setup) • [Open links](#open-links) • [Install attribution](#install-attribution) • [Events](#events) • [Create links](#create-links) • [Privacy](#privacy) • [Testing](#testing)

</div>

With [AdTo](https://adto.app/?utm_source=flutter_adto&utm_medium=readme) you make links to your app. This package lets your Flutter app:

- **Open links.** A link opens your app when it is installed, and the store when it is not.
- **Remember the link after the install.** A new user lands on the page they tapped, even after
  going through the store.
- **Know where installs come from.** See which link brought each new user.
- **Track events.** Sign-ups, purchases and anything else, per link.

## Install

```yaml
dependencies:
  flutter_adto: ^1.5.3
```

You need Flutter 3.29 or newer, iOS 15+ and Android 7+ (API 24).

## Setup

### 1. Get your SDK key

Sign up at [dashboard.adto.app](https://dashboard.adto.app/login?tab=signup&utm_source=flutter_adto&utm_medium=readme) and pick a username. Your
links will live on `<username>.adto.app`. Your **SDK key** (`adto_pub_…`) is in Dashboard →
Settings.

Only the SDK key goes in the app. The account key (`adto_…`) is for servers and must stay
secret.

### 2. Let your app open your links

**Android:** add this to `android/app/src/main/AndroidManifest.xml`:

```xml
<intent-filter android:autoVerify="true">
    <action android:name="android.intent.action.VIEW" />
    <category android:name="android.intent.category.DEFAULT" />
    <category android:name="android.intent.category.BROWSABLE" />
    <data android:scheme="https" android:host="YOUR_USERNAME.adto.app" />
</intent-filter>
```

**iOS:** turn on the Associated Domains capability in your Apple Developer account, then add
this to `ios/Runner/Runner.entitlements` (create the file if it is missing):

```xml
<key>com.apple.developer.associated-domains</key>
<array>
    <string>applinks:YOUR_USERNAME.adto.app</string>
</array>
```

Tip: the dashboard's Apps page shows these lines already filled in for your app. Using your own
domain? See [Platform setup](https://docs.adto.app/sdk/platform-setup/).

### 3. Start the SDK

```dart
import 'package:flutter_adto/flutter_adto.dart';

final adto = FlutterAdto();

await adto.initialize(AdtoConfig(
  apiKey: 'adto_pub_your_sdk_key',
  enableDebugLogging: true,
));
```

That's it. All other options are in the [API reference](doc/api-reference.md#adtoconfig).

## Open links

Listen to `onLinkClick`, ideally before `initialize()`. You don't have to: the link that
opened the app is delivered to the first listener if it subscribes within 60 seconds of
the link arriving. If several links arrive before you subscribe, you get the most recent
one.

```dart
adto.onLinkClick.listen((linkClick) {
  // Route on adto_deeplink when the URL carries one, else on the link's own path.
  final route = linkClick.clickParams?.deepLink ?? linkClick.linkResolution?.deepLinkPath;
  if (route != null) _openRoute(route);
});
```

`await adto.getInitialLink()` is the alternative for the launch link: it returns the
latest click for the launch URL, and logs no extra open. Route on one of the two, not
both.

The SDK skips repeats of the same URL within 10 seconds and delivers later taps again.
If the user taps an AdTo link inside your app, pass it to `adto.handleUrl(url)` and route
on the click it returns: that click is not replayed to a later listener.
See [Handle links](https://docs.adto.app/sdk/initialize-and-handle-links/).

## Install attribution

On the first launch, the SDK registers the install and tells you which link it came from:

```dart
adto.onAppInstalled.listen((install) {
  if (install.matched) {
    print('Credited to the link ${install.username}/${install.slug}');
  } else if (install.routing != null) {
    print('Not credited, but probably came from a link: ${install.routing!.deepLink}');
  } else {
    print('No link found');
  }
});

// On any later launch:
final verdict = await adto.getAttributionData();
```

**Routing vs credit.** Use the verdict for two different things. *Routing* opens the page the
user tapped. *Credit* counts the install for a link in your reports. Being wrong about routing
costs little, so routing is given more often than credit:

- **Credit:** read `matched`. It can be `true` only at `matchConfidence` `guaranteed` or
  `high`, and the app's fraud rules can still withhold it (`fraudFlags` lists the rules the
  install tripped).
- **Routing:** read `install.routing?.deepLink ?? install.deepLink`. At `medium` confidence
  there is a route but no credit (`matched: false`).
- At `low` confidence there is neither.

```dart
adto.onAppInstalled.listen((install) {
  final route = install.routing?.deepLink ?? install.deepLink;
  if (route != null) _openRoute(route);          // medium or better
  if (install.matched) _creditInstall(install);  // high or guaranteed only
});
```

Good to know:

- `onAppInstalled` can fire **more than once**. If better evidence arrives later, you get an
  upgraded verdict. `adto.currentAppInstall` always holds the latest.
- **No internet on the first launch?** The SDK tries again: after 30 seconds, when the app
  comes back to the foreground, and on later launches for up to 14 days.
- Users who already had the app and just updated it are never matched to a link by a guess.

### How AdTo knows

When it can, AdTo uses exact signals instead of a guess:

- **Android:** Google Play passes the tapped link to the app (the *install referrer*). Nothing
  to set up. The SDK also reads the Huawei, vivo, Samsung and Xiaomi store referrers (Samsung
  and Xiaomi need their client library in the app), but none of those four stores is confirmed
  to pass the link through yet.
- **iOS:** the AdTo web page copies the link, and the app reads it on the first launch. On
  iOS 16+ the user sees an "Allow Paste" alert. `adto.willShowPasteboardPrompt()` tells you
  beforehand, and `AdtoPasteButton` lets the user paste without the alert.
- **Apple Ads (iPhone):** Apple tells AdTo which campaign brought the install. On by default,
  see [Privacy](#privacy).
- **Optional:** Meta install referrer (`fbAppId`).

Full details: [Deterministic attribution](https://docs.adto.app/sdk/deterministic-attribution/).

## Events

Events are saved on the phone and sent in batches. The dashboard shows them per link.

```dart
// Call after sign-up, after every sign-in, and at launch when a session is restored.
// Pass name, email, phone and gender whenever the app has them. Pass signInMethod only right
// after the user signs up or signs in, and leave it out at launch.
await adto.identify(
  customerId: user.id,
  name: user.name,
  email: user.email,
  phone: user.phone,
  gender: user.gender, // AdtoGender.female or AdtoGender.male
  signInMethod: AdtoSignInMethod.google, // email, google, apple, facebook, github, phone, guest or other
);

// A purchase. The same transactionId is counted only once.
await adto.trackConversion(
  revenue: 9.99,
  currency: 'USD',
  transactionId: purchase.transactionId,
  store: AdtoStore.appStore,
);

await adto.trackEvent('level_up', data: {'level': 3});
await adto.trackScreenView('product', params: {'id': 42});
// Or track every screen at once:
// MaterialApp(navigatorObservers: [AdtoNavigatorObserver()])

await adto.flush();   // send now
await adto.logout();  // forget the user, then send what is queued
```

An identical `identify` is skipped, and the first one on a new install is the user's signup lead.
Never pass a placeholder such as `"N/A"`; leave a field out when the app doesn't have it.

### Ask for consent first

To send nothing until the user agrees, start with `enabled: false`:

```dart
await adto.initialize(AdtoConfig(apiKey: 'adto_pub_your_sdk_key', enabled: false));

// Later, when the user agrees:
await adto.setEnabled(true);
```

Before the first answer, `enabled: false` queues events (including `identify`) on disk
and holds the last 10 link reports in memory for this process. If the user agrees,
`setEnabled(true)` sends the held reports and events. The queue drops events older
than seven days when it flushes. The first time, the install waits up to 2.5 seconds for
your dashboard settings, so a pasteboard or Apple Ads switch that is off there counts.
If they do not arrive in that time, the defaults apply; pass a `collect` set to be sure.

**If the user declines or withdraws consent, call `await adto.setEnabled(false)`.**
Collection stops immediately. The SDK saves the denial before clearing queued events
and held link reports. It forgets the customer, last link open and previous screen
and ignores tracking and `identify` calls until you enable collection again.

If saving fails twice or clearing the queue fails, the call throws an `AdtoError`
of type `configuration`. Collection stays off in this process. Retry
`await adto.setEnabled(false)` before enabling again. The queued events are cleared
even when the denial could not be saved, but a denial that was never saved is lost on
restart: the next launch may use the previous choice or the starting value, and
collect again. If it was saved, it stays in force: at the next start `initialize`
clears any leftover events without sending them, and throws if cleanup still fails.

Enabling again resumes collection and registers the install if needed. Call `identify`
again if you want new events associated with a customer.

**If the saved choice can't be read** (locked file protection, an I/O or permission
error, or a storage folder the SDK can't find), collection is off. `initialize` does not
throw for it: links still arrive, tracking and `identify` are ignored, and nothing saved
is sent, changed or deleted. A link opened meanwhile is never reported, also after the
choice has been read. The SDK reads again when the app comes back to the
foreground (unless you have called `setEnabled` by then) and at the next start, and
applies what it finds. `isEnabled()` returns
`false` meanwhile.

A file that is not valid JSON (a write cut short) gives the choice it still names. One
that names none (an empty file, the usual result of an interrupted write), or is valid
JSON of the wrong shape, keeps collection off on every start until a `setEnabled` call
succeeds. **If you use a consent manager, pass its answer to `setEnabled`
at every start**, so such a file doesn't leave a consenting user untracked. An app
without a consent manager calls `setEnabled(true)` when `isEnabled()` is `false` and
nobody opted out.

The SDK prints one warning per start in either case, even without `enableDebugLogging`.

A call to `setEnabled` is a new answer. When it succeeds, the events queued earlier
have been discarded and are never sent. Saving the choice and deleting those events
are two separate steps:

- `setEnabled(true)` deletes the events first and saves the yes after. If they can't
  be deleted, it throws an `AdtoError` of type `configuration` and replaces nothing
  stored. Once they are deleted it succeeds even if the yes can't be saved: collection
  is on, and the next start reads the previous saved choice again.
- `setEnabled(false)` saves the denial first and deletes the events after. It throws
  the same error if either step fails. A denial that was saved stays saved, and the
  next start deletes the events before anything else.

After a failed call, collection stays off in this process; call it again. That lasts
for this process only: if the app ends before a choice is saved, the next launch reads
the previous saved choice again, and a saved yes sends the events still queued.
Tracking and `identify` calls are ignored until the queue cleanup succeeds, including
ones made after `setEnabled(true)`. A `logout` made meanwhile is recorded and
applied once the saved state can be read. If the storage folder itself can't be found,
it is kept only until the app's process ends.

In both cases, while collection is off the SDK makes no automatic requests or
pasteboard reads. Links still reach `onLinkClick` without server resolution. Requests
already sent can finish, and explicit calls such as `createLink()` still go out.

See [Events](https://docs.adto.app/sdk/events/) and
[Revenue](https://docs.adto.app/sdk/revenue/).

## Create links

Your app can make AdTo links too, for example a share button:

```dart
final link = await adto.createLink(
  slug: 'my-link',                  // the only required field
  target: 'https://example.com',
  iosDeepLinkPath: 'products/42',
  androidDeepLinkPath: 'products/42',
  campaign: 'spring',
);

// A link that expires after one hour:
final temp = await adto.createTempLink(target: 'https://example.com', ttlSeconds: 3600);

// One invite link per user:
final invite = await adto.createReferralLink(customerId: user.id);
```

Creating or changing links needs an SDK key with the `links:write` permission (referral links
don't). More: [Create links from the app](https://docs.adto.app/sdk/create-links-from-the-app/).

## Privacy

The SDK sends:

- **Basic device info:** an app-specific device id (not the advertising id), the model, the
  OS, the screen size, the network type and display settings such as text size and dark mode.
- **The tapped link:** from the store on Android, or the copied link on iOS.
- **The Apple Ads token (iPhone):** AdTo asks Apple with it which of your Apple Ads campaigns
  brought the install. It is on by default and shows no prompt. To turn it off, use the
  **Apple Ads** switch in Dashboard → Integrations → Apple Ads, or pass a `collect` set
  without `AdtoCollection.appleSearchAdsToken`. To prevent the SDK from reading or sending the
  token even on the first launch, pass that `collect` set: the dashboard switch takes effect once
  the SDK receives the setting. Before then, the SDK may send a token, which the server discards
  when the switch is off. By default only new installs send it. While it is on, include
  **Advertising Data** in your App Store privacy answers.
- **What you send:** the data you pass to `identify` and the track calls.

It **never** reads the advertising id (IDFA or GAID), so you don't need the App Tracking
Transparency prompt. If you want the advertising id, add
[`flutter_adto_adid`](packages/flutter_adto_adid).

You can turn each part off with `AdtoConfig.collect`, and `setEnabled(false)` stops
automatic collection. What to declare in the App Store and Play Store forms:
[Device data and privacy](https://docs.adto.app/sdk/device-data-and-privacy/).

## Apple's ad reports

Apple can send you copies of the reports that ad networks get about your installs, from SKAdNetwork
and AdAttributionKit. To have them sent to AdTo, add these lines to `ios/Runner/Info.plist`, at the
top level:

```xml
<key>NSAdvertisingAttributionReportEndpoint</key>
<string>https://adto.app</string>
<key>AttributionCopyEndpoint</key>
<string>https://adto.app</string>
```

- **Add both lines.** Each one is for another of Apple's two frameworks, so with one of them AdTo gets
  only a part of the reports.
- **Each key takes one address.** If another tool's address is there, replacing it stops the reports
  to that tool.
- **Apple sends nothing until the app has set its conversion value once.** This SDK does not do that
  yet, so for now another SDK or your own code has to.
- **The SDK can tell you when the lines are missing.** When you have begun the setup in the
  dashboard, it prints what is missing once in each launch with `enableDebugLogging: true`, and
  `diagnostics()` lists it.

## Testing

Keep test installs out of your real numbers. In Dashboard → Settings → Test environment, create
a test account (`t-<username>`). Use its key in debug builds:

```dart
await adto.initialize(AdtoConfig(
  apiKey: kReleaseMode ? liveSdkKey : testSdkKey,
));
```

In debug builds, also add `t-<username>.adto.app` to the associated domains and intent filter.

To test a fresh install:

1. Delete the app from the phone. On Android, `adb shell pm clear <package>` is not enough:
   Google Play keeps the original install's referrer until the app is installed again.
2. Tap one of your AdTo links.
3. Install the app again and open it. `onAppInstalled` fires.

On a phone that had the app before, AdTo normally counts this as a reinstall (`isReinstall`),
which can still match the link. For an Android phone to count as new,
[erase it in the dashboard](https://docs.adto.app/dashboard/installs/) before you install again.
An iPhone remembers the app in its Keychain, so use one that never had it.

You get `matched: true` only when an exact signal reaches the app. On Android, that is the
app installed from Google Play through the link (an app that was not installed through the
link has no matching store referrer). On iOS, it is the link copied by the AdTo page, with
"Allow Paste" tapped. Without one, you may get a route at `medium` confidence with
`matched: false`.

Something not working? `adto.diagnostics()` checks your build against the dashboard and lists
what is wrong:

```dart
final report = await adto.diagnostics();
for (final warning in report.warnings) print(warning);
// e.g. "Android App Links: go.acme.com is not verified, so its links open the browser."
```

It compares the bundle ID or package, the iOS URL scheme, App Links verification per host (Android
12+), and whether the key belongs to the live account or its test environment. More:
[Testing](https://docs.adto.app/sdk/testing/).

## More

- [Documentation](https://docs.adto.app/sdk/installation/): setup, attribution, events, privacy
  and troubleshooting.
- [`doc/api-reference.md`](doc/api-reference.md): every class and method.
- [`llms.txt`](llms.txt): the same reference in one file, for AI coding tools.
- [`example/`](example): a Flutter app with every flow. Copy `env/dev.json.example` to
  `env/dev.json`, then `flutter run --dart-define-from-file=env/dev.json`.
- [React Native SDK](https://github.com/ad-to/react-native-adto), which matches this one: the
  same wire contract and test fixtures, and the same Kotlin and Swift for the native reads.

## Development

```bash
dart format --output=none --set-exit-if-changed lib test tool example/lib
flutter analyze
flutter test
```

See [CONTRIBUTING.md](CONTRIBUTING.md) for the native builds and the rest of the checks.
