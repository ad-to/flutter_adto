# Changelog

All notable changes to flutter_adto are listed here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- **A hint when the lines for Apple's ad reports are missing (iOS).** Apple can send AdTo copies of the
  reports that ad networks get about your installs, when the app's `Info.plist` names AdTo's address.
  For an account that has begun this setup, the SDK now prints once in each launch which lines to
  paste into `ios/Runner/Info.plist`, or that another tool gets reports. It does so with
  `enableDebugLogging` only. `diagnostics()` has the same text in its warnings. The README has
  [the lines](README.md#apples-ad-reports).
- The registration of an install says whether the lines are there, in the new field
  `apple_ad_reports_endpoint` (iOS): `adto` (both lines), `partial` (one of the two), `other` or
  `none`. Another address is never sent.
- `AdtoSdkConfig.appleAdReports` and `AdtoSdkConfig.appleAdReportsEndpoint`, also in
  `diagnostics().serverConfig`.

This takes a new native build. A Dart-only update says nothing about the lines.

## [1.5.3] - 2026-12-31

**Read this before you update an iPhone app: the Apple Ads token is now on by default.** While it
is on, your App Store privacy answers need **Advertising Data**. To keep it off, use the Apple Ads
switch in the dashboard (Integrations → Apple Ads) or pass a `collect` set without
`AdtoCollection.appleSearchAdsToken`. An app that already passes a `collect` set sees no change.

### Changed

- **The Apple Ads token is now on by default on iPhone**, so the dashboard shows which Apple Ads
  campaign brought an install without a change in your code. The user sees no prompt, and the
  advertising id is still never read. Android has no such token.
  - **To turn it off:** use the Apple Ads switch in the dashboard (Integrations → Apple
    Ads), or pass a `collect` set without `AdtoCollection.appleSearchAdsToken`. A `collect` set
    is exact, as before: it wins over the switch, so an app that already passes one sees no
    change.
  - **App Store privacy answers:** include Advertising Data (linked to the user, for analytics
    and developer advertising). The SDK's privacy manifest now declares it. The SDK itself uses
    none of it for tracking. If you connect an ad network in the dashboard, check your App Store
    answers for that too.
  - **On the first launch:** to prevent the SDK from reading or sending the token even then, pass
    `collect` without `AdtoCollection.appleSearchAdsToken`. The dashboard switch takes effect once the SDK
    receives the setting. Before then, the SDK may send a token, which the server discards when the
    switch is off.
  - By default only a new install sends the token. A phone that had the app before sends none, also
    when an update brings the SDK or this version. When a new install's token was not ready at the
    first launch, a later launch sends it.
  - On iOS 16.1 to 16.5 reading the token resets SKAdNetwork conversion values set before it. There
    only the first try of a new install reads it, unless `collect` names it.

### Added

- `AdtoSdkConfig.appleAdsToken` (also in `diagnostics().serverConfig`) and
  `AdtoConfig.appleSearchAdsTokenSetting`. `AdtoConfig.collectsAppleSearchAdsToken` is now true
  without a `collect` set.

### Fixed

- **The dashboard's pasteboard and Apple Ads switches did not count at the first
  `setEnabled(true)`.** An app that starts with `enabled: false` read the pasteboard and the Apple
  Ads token before it had the dashboard's settings, so with the pasteboard switched off there an
  iPhone could still show the paste question. The install now waits for the settings, for at most
  2.5 seconds and only when none are saved, as a start with collection on does. `setEnabled` itself
  does not wait. For these two switches an app that passes a `collect` set was not affected. The
  Facebook App ID from the dashboard now counts for that registration too: on Android it went out
  without Meta's install referrer.
- **A blank advertising id or one of zeros was sent as a real one** when it came from an app's own
  `advertisingIdProvider`. It now counts as limited: the install carries `ad_tracking_limited: true`
  and no id. `flutter_adto_adid` already did this.
- **A store referrer or Apple Ads token sent after the registration could be lost.** An answer
  without an install id, such as a JSON answer from a proxy or gateway on the way, counted as
  AdTo's. The referrer or token is now sent again at a later launch.
- **The iOS privacy manifest did not list all that the SDK sends.** New in it: Coarse Location (the
  place AdTo finds from the IP address; the SDK never asks for the location), Product Interaction,
  Other Diagnostic Data and Other Data Types. Your app's events (Other Usage Data) are now marked as
  linked to the user. Device ID and User ID now also name App Functionality. The SDK sends nothing
  new, but compare your App Store privacy answers with the list.
- **An answer that is not AdTo's could end the registration of an install.** A 2xx without an
  install id counted as registered, and a 404 without AdTo's request id ended the retries of a late
  store referrer or Apple Ads token. Both are now tried again.
- **A Wi-Fi sign-in page could take or discard events.** An answer that is not AdTo's (it has no
  `x-request-id`) counted as sent when it was a 2xx, and dropped the batch when it was a 4xx. The
  events now stay queued for the next send. A refusal by AdTo still drops them.
- **A failed send of events was repeated for every new event.** From 20 waiting events on, each
  one sent the batch again: 60 events without a connection made 41 requests. After a send that
  failed and is to be repeated, new events now wait for the next 30-second send. `flush()` still
  sends at once.
- **A tap could go unclaimed when the answer to the first registration was lost.** The server
  answers a later try with its first verdict and does not read what came with that try. A store
  referrer, copied link or Meta referrer that only the later try had is now claimed after it, in
  one claim that the server reads as it reads a registration.
- **A link pasted with `AdtoPasteButton` was never claimed** when `setEnabled(false)` and then
  `setEnabled(true)` came while the first registration was on its way, and the paste after them.
  It is now claimed when that registration is answered.
- **On an account with several apps, `createLink` and `createReferralLink` made the link for the
  oldest one.** Both now send `package_name` and `platform`. When the dashboard has that package
  name or bundle ID, a new link belongs to the app that made it; otherwise it still goes to the
  oldest app. `appId` still wins.
- **`diagnostics()` said that a link host the user had chosen by hand opens the browser.** On
  Android its links open the app, on that phone only, unless opening supported links is turned
  off for the app, and the warning now says so.
- **An opt-out that could not be saved kept the queued events**, which the next start sent.
  `setEnabled(false)` now clears them even when it throws because the choice could not be saved,
  and the next start forgets the customer, so the same `identify` is sent again.
- **Closing the app during a write could register the install a second time**: the file that
  records the registration was written in place, and a half-written one read as none. It and
  the cached settings are now replaced in one step, with their times in UTC.
- **Without the device tier, the install had no OS version on Android** and a text such as
  `Version 17.5 (Build 21F79)` on iOS. It now sends the plain version (`14`, `17.5`).
- **Without the device tier, link clicks had no OS version.** They now send the plain version too.
- **An event tracked right after a `logout()` you did not await still had the old customer**, and
  an `identify` made then was undone. `logout()` now forgets the customer at once; the events
  already queued keep theirs and are sent.
- **The answer to a `getAttributionData()` call made before `setEnabled(false)` could still save
  its install id, or register the install again** after a later yes. It now does neither.
- **App settings that arrived after `setEnabled(false)` were saved on the device.** They are not
  saved now.

## [1.5.2] - 2026-12-25

### Changed

- **`setEnabled(false)` now deletes what was waiting instead of holding it.** This reverses
  1.5.0. Queued events and held link reports are deleted, the customer, last link open and
  previous screen are forgotten, and tracking and `identify` are ignored until you enable
  collection again; call `identify` again then. What 1.5.0 or 1.5.1 held under a saved no is
  deleted at the first start after the upgrade. With `enabled: false` and no choice yet,
  activity still waits for the first choice: if you call `setEnabled(false)` at start to mean
  "not asked yet", use `enabled: false` instead.
- **`setEnabled` can throw an `AdtoError` of type `configuration`** when it can't save a no or
  clear the queue, so handle the error, also where you don't `await` it. Collection stays off
  in this process; call it again. A choice that was never
  saved ends with the process, and the next launch can send the events queued earlier. Under a
  saved no, `initialize` also throws if it can't clear them.
- **A saved choice that can't be read turns collection off** (a file error, or a storage folder
  the SDK can't find; on Android no other folder stands in for `noBackupFilesDir`).
  `initialize` does not throw, a warning is printed, `isEnabled()` returns `false`, and nothing
  saved is sent, changed or deleted. The SDK reads again when the app returns to the
  foreground, unless `setEnabled` was called, and at the next start. A `logout` is applied once
  the choice can be read, and a link opened meanwhile is never reported.
- A damaged state file keeps the choice it still names. One that names none keeps collection
  off until a `setEnabled` call succeeds, so pass your consent manager's answer to it at every
  start. An app without a consent manager calls `setEnabled(true)` when `isEnabled()` is false
  and nobody opted out. Over an unreadable choice, `setEnabled(true)` first deletes the events
  stored earlier.

### Fixed

- **A store referrer that answered after `setEnabled(false)` was still sent.** Install retries
  and clock corrections stop after an opt-out too.
- While waiting for consent, `identify` for A, then B, then A again (without a sign-in method)
  left B as the customer, and the same `identify` repeated after a restart was queued twice.
- In-app and platform links reach `onLinkClick` in the order they arrived, also when the first
  takes longer to resolve.
- **Android: the Samsung and Xiaomi store referrers can now be read**, in apps that add the
  store's library. The SDK asked for class names Samsung's library does not have, and release
  builds removed the classes of both libraries. The plugin now ships the keep rules; apps
  change nothing. A Galaxy Store that refuses the read does not crash the app, and a slow one
  does not hold the main thread.
- **Android: a referrer that names an AdTo click now wins** over one that does not. Before, the
  later install time alone decided.
- **Android: a store that was slow on the first launch is asked again.** When the store that
  installed the app has not answered, later launches read again, at most five times.

## [1.5.1] - 2026-12-24

### Added

- `identify()` takes an optional `signInMethod` (`AdtoSignInMethod`): how the customer signed
  up or signed in.
- Custom implementations of `FlutterAdto`, including test fakes, must add `signInMethod` to
  `identify`.

## [1.5.0] - 2026-12-21

### Added

- `identify()` takes an optional `gender` (`AdtoGender.female` or `AdtoGender.male`).
- Custom implementations of `FlutterAdto`, including test fakes, must add `gender` to
  `identify`.

### Changed

- **`setEnabled(false)` holds data instead of discarding it.** Events tracked while
  collection is off stay on the device for up to 7 days, and links that open the app stay
  in memory for this process; both are sent if the user turns collection back on. The
  `setEnabled` documentation used to say new events were discarded and the queue cleared.
- **`getInitialLink()` no longer hangs on a stalled platform read.** After 1.5 seconds it
  returns a click with an error instead.

### Fixed

- **The first listener can subscribe after `initialize()`.** With no `onLinkClick`
  listener, the SDK holds the most recent valid click and delivers it to the first
  listener that subscribes within 60 seconds. A click already returned by `handleUrl`
  or `getInitialLink()` is not held, and `handleUrl` drops an older held one.
- **The launch link counts once.** Reading `getInitialLink()` and receiving the same link
  from app_links now produce one click and one app open, whichever arrives first.
  An active `onLinkClick` listener receives one event.
- **`initialize()` no longer waits for link resolution.** Incoming links have 4 seconds
  instead of 30 to resolve, including any custom-domain account lookup. If time runs out,
  the app receives the link without `linkResolution`. The event can arrive before or
  after `initialize()` returns.
- **Links received during startup keep their arrival times and order.** The SDK listens
  from the start of `initialize()`. If the platform stalls while reading the launch link,
  the SDK releases waiting links after 1.5 seconds and still handles a late answer.
- **Saving the event queue is atomic.** Writes run one at a time and replace the queue
  file in one step, so an interrupted write leaves the previous file intact.
- **A full queue no longer loses unsent events when a batch finishes.** Concurrent
  flushes wait for the same send. A stalled device ID lookup no longer blocks delivery.
- **Invalid event data no longer throws from `trackEvent` or `trackConversion`.**
  Dates become ISO-8601 UTC strings, enums use their names and objects with `toJson()`
  use its result. Unsupported values, including cycles and non-finite numbers, are
  omitted or replaced by null in lists. A conversion with non-finite revenue is skipped.
- **Pending requests respect changes to consent.** Event batches, link reports and device
  pings check consent again after waiting for install or device details. Events tracked
  while collection is off stay on the device for up to 7 days. Enabling collection
  resumes delivery even if a previous flush was still waiting. A repeat `identify` while
  collection is off is skipped instead of queued once per call.
- **The saved SDK state is written atomically, one write at a time.** Two writes close
  together, such as the install id and the launch link after consent, could leave a mixed
  file and lose the consent choice, customer id and install id on the next launch.
- **A link passed to `handleUrl` reaches `onLinkClick` after an earlier link that is still
  resolving**, so a slow launch link cannot route the app back after a later tap.

## [1.4.1] - 2026-12-14

### Fixed

- **pub.dev's static analysis passes again.** Doc comments that pub.dev read as HTML, and
  `if`, `for` and `while` bodies without braces, are fixed. No API or behaviour change.

### Changed

- **CI runs the lints pub.dev checks.** `analysis_options.yaml` includes `package:lints/core.yaml`
  instead of `flutter_lints`, so a lint pub.dev would report fails the build first.

### Added

- An example for `flutter_adto_adid` that shows how to use the advertising ID provider with
  flutter_adto.

## [1.4.0] - 2026-12-14

### Added

- **A URL per platform for phones without the app.** `createLink` and `updateLink` take
  `iosRedirectUrl` and `androidRedirectUrl`, and `AdtoLink` and `AdtoRoutingRule` read them.
  On create, omitting a platform URL leaves its link-level override unset unless `redirectUrl`
  supplies it. On update, omission keeps the saved URL unless the shorthand supplies it, and
  `''` clears it. A matching rule can provide its own URL, with unset fields using the link's
  values.
- Custom implementations of `FlutterAdto`, including test fakes, must add `iosRedirectUrl` and
  `androidRedirectUrl` to `createLink` and `updateLink`.
- **`AdtoAppInstallResponse.countedAs`** says what the install counts as in AdTo's reports:
  `'install'`, `'reinstall'` or `'update'`. A reinstall after a long absence (the periods are
  set per app on AdTo) counts as a new install: `countedAs` reads `'install'` while
  `isReinstall` stays `true`.

### Deprecated

- **`redirectUrl`**, the one URL both platforms shared. As a `createLink` or `updateLink`
  argument it still sends `redirect_url`, which the server reads as both platforms' URL (a
  platform given its own URL in the same call keeps it). `AdtoLink.redirectUrl` and
  `AdtoRoutingRule.redirectUrl` are always `null`. Read the two new fields. The next major
  version will remove `redirectUrl`.

## [1.3.0] - 2026-12-11

### Added

- **`AdtoAppInstallResponse.network`** says which ad network has the install: Apple Ads (from
  the AdServices token) or Meta (from the Play install referrer, once the app's key is saved on
  AdTo). `touch` (`AdtoAdNetworkTouch`) names the campaign, ad group and ad with their ids, the
  names when the network sends them (`adName` too), and where Meta's ad ran (`publisher` such as
  `instagram` or `facebook`, `placement` such as `instagram_reels`). A network has the install
  only when no AdTo link is credited, so `matched` and `type` keep their meanings. `null` while
  no network was asked.
- **`AdtoError.cause`** holds the original error behind a network failure, for example a
  `SocketException` when the phone is offline or a `TimeoutException` when the server is slow.
  Use it to tell "no internet" apart from a real bug. Report `message`, not `cause`: the
  cause's text can include the request URL.
- When `getAttributionData()` fails before the server answers, the result is unknown, not
  organic. Try again later.

### Fixed

- **Phones whose clock is wrong** (a wrong time zone, a time set by hand) sign their calls, and
  send their events' times, on the server's clock, learned from the `Date` header of the API's
  answers. A call the server refused for the clock (`stale_timestamp`) is sent once more on it, so
  link opens and clicks from such phones are no longer lost.

- **Network error messages no longer include the request URL.** The URL can contain the device
  id, which then ended up in crash reports. The message still says what went wrong, for example
  `Failed host lookup: 'api.adto.app'`.

## [1.2.0] - 2026-11-25

### Added

- **`AdtoClickParams.query`: your own link parameters, even after an install.** For
  `https://you.adto.app/shop?product=camera&ref=u_1` the app gets
  `{product: camera, ref: u_1}`. It works the same when the link opens the app and when it
  leads to a new install. At most 20 parameters (2 KB); AdTo's own (`adto_*`) and `utm_*`
  parameters are left out. For a `medium`-confidence install, read it from
  `routing.clickParams.query`.

### Changed

- **`clickParams` is no longer `null` when a link has only your own parameters.**
  `https://you.adto.app/shop?product=camera` now gives click params with only `query` set. A URL
  with no parameters at all still gives `null`.

## [1.1.0] - 2026-11-22

### Added

- **`AdtoLink.forwardQuery`**: whether the link passes a tap's parameters on to its web
  destination.
- **`AdtoLink.createdVia`**: where the link was made: `dashboard`, `api`, `sdk` or `mcp`
  (`null` for older links).
- **`AdtoAppInstallRequest.previousError`**: when the SDK retries an install, it tells the
  server in a short word why the last try failed, for example `timeout` or `dns`.

### Fixed

- **iOS: the "Allow Paste" alert no longer freezes the app.** The app keeps working while the
  alert is open.
- **A failed install is retried in the same session.** Before, it waited for the next launch,
  so the dashboard showed customers without an install. The SDK now tries again after 30
  seconds, then at longer gaps (up to every 10 minutes). After a connection failure it also
  tries again when the app returns to the foreground. A busy server still gets the longer gaps.
- **The SDK keeps trying for 14 days.** Before, it gave up after ten failed launches. Installs
  that an older version gave up on are tried again while they are under 14 days old.
- **Events wait for the install.** Before the install is registered, events wait up to 45
  seconds for it, so `identify` is linked to the install. `flush()`, `logout()` and `dispose()`
  can take that long in this case.
- **Reopening the app right after closing it no longer skips the install.**
- **App opens on later launches now include the device id**, unless you turned device data off
  in `AdtoConfig.collect`.
- **A retry reuses the first pasteboard read**, so iOS doesn't show the paste alert twice.

## [1.0.1] - 2026-11-17

### Fixed

- **Slow Android phones now send the device info with the install.** About 2% of Android
  installs arrived without a device id or model because the read timed out. It now waits as
  long as `installReferrerTimeout` (5 seconds by default). Normal launches are not slower.
- **Android no longer sends a build string as the OS version.** If the version can't be read,
  none is sent.

## [1.0.0] - 2026-11-12

First release of flutter_adto, the Flutter SDK for AdTo.

- Package `flutter_adto`, plus `flutter_adto_adid` for the advertising id.
- iOS works with Swift Package Manager or CocoaPods.
- The API is at `https://api.adto.app`, and links are on `<username>.adto.app`.
