# Changelog

All notable changes to flutter_adto are listed here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Unreleased

### Changed

- **Events tracked while collection is off are discarded, and `setEnabled(false)` clears the
  queue,** as `setEnabled`'s documentation said. They used to be kept on the device and sent
  after `setEnabled(true)`. This includes events tracked before consent when the app starts
  with `AdtoConfig(enabled: false)`, and events an earlier version kept on the device while
  collection was off, which the first launch with collection off discards.

### Fixed

- **A link that opens the app is counted once.** app_links replays the launch link on its
  stream as soon as the SDK listens, so a cold start through a link logged two clicks and two
  app opens and `onLinkClick` emitted twice. The replay now folds into the cold-start link.
- **`initialize()` no longer waits for the cold-start link to be resolved,** and an incoming
  link waits at most 4 seconds for its resolution instead of 30 before it reaches
  `onLinkClick` without `linkResolution`. The click and the open are still reported at once.
  `onLinkClick` may now emit the cold-start link after `initialize()` returns; listen before
  calling it, as the README says.
- **A link that arrives while `initialize()` runs is no longer lost.** The SDK listens for links
  from the start of `initialize()` and handles them right after the cold-start link.
- **The event queue survives the app being killed while it is saved.** The queue file was
  emptied and written again on every event, so a kill at that moment lost every queued event,
  and events tracked at the same time could overwrite each other. It is now written to a
  temporary file that replaces it in one step, one write at a time. The file's format is
  unchanged.
- **A value JSON cannot carry no longer throws from `trackEvent` or `trackConversion`.** A
  `DateTime` in `data` or `metadata` threw `JsonUnsupportedObjectError` into the app and the
  event was lost. It is now sent as its ISO-8601 UTC string, an enum as its name and an object
  with `toJson()` as what that returns; NaN, infinite numbers and other objects are left out.
  A `revenue` that is NaN or infinite tracks nothing (a debug log says why).
- **An event batch is no longer sent after `setEnabled(false)`.** A batch waiting for the
  install registration (up to 45 seconds) was posted when the wait ended, even if collection had
  been turned off meanwhile.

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
