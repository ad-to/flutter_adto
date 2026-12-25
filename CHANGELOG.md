# Changelog

All notable changes to flutter_adto are listed here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Unreleased

### Changed

- **`setEnabled(false)` discards data instead of holding it.** This reverses 1.5.0, which
  kept queued events and held link reports for a later yes. An opt-out now deletes them,
  forgets the customer, last open and previous screen, and ignores tracking and identity
  changes until enabled again. What 1.5.0 still holds under a saved no is deleted at the
  first start after the upgrade. Starting with `enabled: false` still holds activity
  until the first choice.
- `setEnabled(false)` stops collection immediately and saves the denial before cleanup.
  It throws an `AdtoError` of type `configuration` if saving fails twice or queue cleanup
  fails. Collection stays off in this process. Startup retries cleanup under a saved
  denial and fails if cleanup cannot finish. A denial that was never saved ends with the
  process: the next launch can send the events queued earlier.
- If the saved choice can't be read, the SDK sends nothing until it can, or until a new
  `setEnabled` call succeeds. It reads again when the app comes back to the foreground
  (unless `setEnabled` has been called) and at the next start, and prints one warning
  per start even without debug logging. `isEnabled()` returns `false` meanwhile, and a
  `logout` is applied once the state can be read. A link opened meanwhile is never
  reported. `setEnabled(true)` first deletes the stored events: calls are ignored until
  the queue cleanup succeeds. Once it succeeds, those events are never sent. If it
  fails, collection stays off until the app's process ends or a later call succeeds: the
  next launch reads the previous saved choice again, and a saved yes sends them.
- A state file cut short gives the choice it still names. One that names none (an empty
  file), or is valid JSON of the wrong shape, keeps collection off until a `setEnabled`
  call succeeds: apps with a consent manager should pass its answer at every start.
- If the SDK's storage folder can't be found (on Android, `noBackupFilesDir`), it no
  longer uses another folder. The saved choice counts as unreadable.

### Fixed

- Resolving a link, which is unsigned, is no longer sent again after a clock refusal.
- Install attempts, retries and clock corrections stop after opt-out.
- While waiting for consent, switching from A to B and back to A credits A. Repeating
  the latest identical `identify` after a restart no longer queues it twice.
- In-app and platform links reach `onLinkClick` in arrival order even when the first
  link takes longer to resolve.
- **Android: the Samsung Galaxy Store referrer was never read.** The SDK asked for class names
  that Samsung's library does not have. This concerns only apps that add the store's library. A
  Galaxy Store that refuses the read ends it as `error` without affecting the app, and a slow
  one does not hold the main thread.
- **Android: release builds lost the Samsung and Xiaomi referrers.** Code shrinking (R8, on by
  default in Flutter) removed the classes the SDK looks up by name in both store libraries. The
  plugin now ships the keep rules; apps change nothing. This concerns only apps that add the
  store's library.
- **Android: a referrer without AdTo's click could win over the one that has it.** When stores
  answer differently, a referrer that names a click now wins; before, the later install time
  alone decided.
- **Android: a store that was slow on the first launch was not asked again.** When the store that
  installed the app has not answered (`timeout`, `service_unavailable` or `error`), later
  launches read again, at most five times.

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
