library flutter_adto;

import 'dart:async';

import 'src/adto_impl.dart';
import 'src/models/models.dart';

// Export all models and types
export 'src/models/models.dart';
export 'src/models/adto_link_extension.dart';
export 'src/widgets/adto_navigator_observer.dart';
export 'src/widgets/adto_paste_button.dart';

/// Abstract interface for Flutter AdTo plugin
///
/// This interface provides functionality similar to Firebase Dynamic Links
/// but using your own AdTo backend.
abstract interface class FlutterAdto {
  /// Factory constructor that returns the singleton instance
  factory FlutterAdto() => FlutterAdtoImpl.instance;

  /// Initialize the plugin with configuration
  Future<void> initialize(AdtoConfig config);

  /// Create a permanent link. Only [slug] is required: a null [target]
  /// inherits the app's fallback URL. The routing, social-preview and
  /// tracking fields match the dashboard's create form.
  ///
  /// [iosRedirectUrl] and [androidRedirectUrl] are where an iPhone or iPad,
  /// and an Android phone, without the app go when the link supplies the
  /// destination. An omitted field leaves that override unset unless the
  /// deprecated [redirectUrl] supplies it.
  Future<AdtoLink> createLink({
    required String slug,
    String? target,
    Map<String, dynamic>? metadata,
    String? appId,
    String? iosDeepLinkPath,
    String? androidDeepLinkPath,
    String? iosRedirectUrl,
    String? androidRedirectUrl,
    @Deprecated(
      'Use iosRedirectUrl and androidRedirectUrl. Still sets both on the server.',
    )
    String? redirectUrl,
    String? fallbackUrl,
    String? ogTitle,
    String? ogDescription,
    String? ogImageUrl,
    String? label,
    String? campaign,
    String? adgroup,
    String? creative,
  });

  /// Compare this build with the dashboard's record of the app: the
  /// bundle ID or package, the iOS URL scheme in Info.plist, and on Android
  /// 12+ whether the system verified App Links for each link host. Warnings
  /// are also logged with `enableDebugLogging`. Never throws for a setup
  /// problem and never blocks the SDK: it only reports.
  Future<AdtoDiagnostics> diagnostics();

  /// The referral link of one of your customers ([customerId], the id
  /// you pass to [identify]). Created on the first call, the same link on
  /// every later one; needs no `links:write` key. A new user who installs
  /// through it and signs up is recorded as their referral, and your webhook
  /// receives `referral.converted`.
  Future<AdtoLink> createReferralLink({
    required String customerId,
    String? campaign,
  });

  /// Update a permanent link. A null argument keeps the stored value; pass
  /// `''` to clear a field (e.g. `target: ''` to inherit the app fallback).
  /// For [iosRedirectUrl] and [androidRedirectUrl], the deprecated
  /// [redirectUrl] sets or clears each platform omitted from the call.
  Future<AdtoLink> updateLink(
    String slug, {
    String? target,
    Map<String, dynamic>? metadata,
    String? iosDeepLinkPath,
    String? androidDeepLinkPath,
    String? iosRedirectUrl,
    String? androidRedirectUrl,
    @Deprecated(
      'Use iosRedirectUrl and androidRedirectUrl. Still sets both on the server.',
    )
    String? redirectUrl,
    String? fallbackUrl,
    String? ogTitle,
    String? ogDescription,
    String? ogImageUrl,
    String? label,
    String? campaign,
    String? adgroup,
    String? creative,
  });

  /// One page of permanent links, newest first. [limit] is 1 to 200
  /// (default 50); pass the previous page's [AdtoLinkPage.nextCursor] as
  /// [cursor] for the next one.
  Future<AdtoLinkPage> getLinks({int? limit, String? cursor});

  /// Get a specific permanent link by slug
  Future<AdtoLink> getLink(String slug);

  /// Delete a permanent link: it stops working and leaves the lists, while
  /// its clicks and the installs, events and app opens attributed to it
  /// stay (the dashboard can restore it). [permanently] also deletes that
  /// history, which cannot be undone.
  Future<void> deleteLink(String slug, {bool permanently = false});

  /// Create a temporary link ([ttlSeconds] is clamped to 60 s – 30 days).
  Future<AdtoTempLink> createTempLink({
    String? target,
    String? slug,
    int ttlSeconds = 900,
    String? ogTitle,
    String? ogDescription,
    String? ogImageUrl,
  });

  /// Update a temporary link (null keeps, `''` clears).
  Future<AdtoTempLink> updateTempLink(
    String slug, {
    String? target,
    String? ogTitle,
    String? ogDescription,
    String? ogImageUrl,
  });

  /// Get a specific temporary link by slug
  Future<AdtoTempLink> getTempLink(String slug);

  /// Delete a temporary link, like [deleteLink]: [permanently] also deletes
  /// its recorded data.
  Future<void> deleteTempLink(String slug, {bool permanently = false});

  /// Resolve a link by username and slug (public endpoint)
  Future<AdtoLinkResolution> resolveLink(String username, String slug);

  /// Broadcasts incoming link clicks. With no listener, the SDK holds the
  /// most recent valid click and delivers it to the first listener that
  /// subscribes within 60 seconds, even after [initialize] returns. A
  /// [handleUrl] click is not held. Route on this stream or on
  /// [getInitialLink], not both.
  Stream<AdtoLinkClick> get onLinkClick;

  /// Stream of app install events
  Stream<AdtoAppInstallResponse> get onAppInstalled;

  /// Get the current app install response (if available)
  AdtoAppInstallResponse? get currentAppInstall;

  /// Returns the latest click for the launch URL, or null if the app was not
  /// opened by a link. A click read this way is not held for a later
  /// [onLinkClick] listener.
  Future<AdtoLinkClick?> getInitialLink();

  /// An AdTo link tapped inside the app's own UI, such as a link in
  /// a chat message or a feed. iOS and Android never hand a Universal Link or
  /// an App Link back to the app that shows it, so pass the URL here: it is
  /// routed like a link that opened the app ([onLinkClick] emits it, with
  /// `inApp` true, once), and counted as an app open, not as a click. The
  /// return value is that click: it is not replayed to a listener that
  /// subscribes later.
  /// Returns null for a URL that is not an AdTo link (open
  /// it yourself) and for an authentication callback.
  Future<AdtoLinkClick?> handleUrl(String url);

  /// Bind the app's own user identity to this device's install attribution.
  ///
  /// [customerId] is your user id; [name], [email] and [phone] are optional
  /// and stored server-side with the customer record. Later conversion and
  /// custom events carry the id until [logout] or an explicit opt-out.
  ///
  /// [gender]: The customer's gender, sent to Meta with the customer's
  /// other details.
  ///
  /// [signInMethod]: How the customer signed up or signed in, for example
  /// `signInMethod: AdtoSignInMethod.google`. Leave it out when the app does
  /// not know it, as when it restores a session at launch.
  ///
  /// The first identify of a new [customerId] on a fresh install (≤ 30 days)
  /// is the customer's 'signup' lead — call it right after signup and login.
  /// Existing users identified for the first time on an older install are
  /// not counted.
  ///
  /// A repeat call with the same [customerId], [name], [email], [phone],
  /// [gender] and [signInMethod] as the last one is skipped, so calling this
  /// on every launch is safe; changing any field (or a [logout]) sends a new
  /// identify.
  Future<void> identify({
    required String customerId,
    String? name,
    String? email,
    String? phone,
    AdtoGender? gender,
    AdtoSignInMethod signInMethod = AdtoSignInMethod.unknown,
  });

  /// Track a revenue conversion; revenue reaches the dashboard's per-link
  /// analytics, converted to the account's currency.
  ///
  /// Pass the store's [transactionId] (and [store]) so a purchase reported
  /// twice, after a restore or a reinstall, counts once. A renewal names the
  /// subscription's first purchase as [originalTransactionId] and is credited
  /// to the same link. Report a refund with [transactionType]
  /// `AdtoTransactionType.refund` and the refunded amount as [revenue]; it
  /// is subtracted. A `cancel` (auto-renew turned off) counts nothing.
  ///
  /// On iOS with StoreKit 2, pass the transaction's `jwsRepresentation` as
  /// [appStoreJws] (with `in_app_purchase`, the purchase's
  /// `verificationData.serverVerificationData`): the server verifies Apple's
  /// signature and takes the transaction id, price and currency from it, so
  /// the purchase counts as store-verified.
  ///
  /// A [revenue] that is NaN or infinite is no amount: nothing is tracked
  /// (a debug log says why). [metadata] is made JSON-safe as in
  /// [trackEvent].
  Future<void> trackConversion({
    required double revenue,
    String? currency,
    String? eventName,
    String? productId,
    String? transactionId,
    String? originalTransactionId,
    AdtoStore? store,
    AdtoPurchaseType? purchaseType,
    int? quantity,
    String? appStoreJws,
    AdtoTransactionType transactionType = AdtoTransactionType.purchase,
    Map<String, dynamic>? metadata,
  });

  /// Track a custom event.
  ///
  /// [data] is sent as JSON: a `DateTime` as its ISO-8601 UTC string, an
  /// enum as its name, an object with `toJson()` as what that returns. NaN
  /// and infinite numbers and any other object are left out (null inside a
  /// list), so a value JSON cannot carry never throws or loses the event.
  Future<void> trackEvent(String eventName, {Map<String, dynamic>? data});

  /// Report a screen the app showed: the dashboard lists the screens
  /// people reached after a link opened the app. Screen views count in no
  /// event total. [name] is cut to 200 characters; [params] keeps only
  /// strings (cut to 256 characters), finite numbers and booleans. Keep
  /// personal data out of both. `AdtoNavigatorObserver` calls this for
  /// every page route.
  Future<void> trackScreenView(String name, {Map<String, Object?>? params});

  /// Force-send the queued events now (they otherwise flush at 20 events
  /// or every 30 seconds).
  Future<void> flush();

  /// Forget the customer identity set by [identify] and flush queued events.
  /// The customer is forgotten at once, so an event tracked after this call
  /// has none, awaited or not; the events already queued keep theirs.
  /// While the saved choice can't be read (see [setEnabled]), the logout is
  /// recorded and applied once it can.
  Future<void> logout();

  /// Save the collection choice across launches, overriding [AdtoConfig.enabled].
  ///
  /// Before the first choice, a false config value queues events (including
  /// [identify]) on disk and holds the last 10 link reports in this process.
  /// Choosing true sends them. A flush drops events older than seven days.
  ///
  /// Choosing false stops collection immediately and saves the denial before
  /// clearing queued events and held reports. It forgets the
  /// customer, previous screen and last link open, and ignores tracking and
  /// [identify] until enabled again. Choosing true resumes collection and
  /// registers the install if needed. Call [identify] again to set a customer.
  ///
  /// Throws [AdtoError] of type [AdtoErrorType.configuration] if saving
  /// the denial fails twice or clearing the queue fails. Collection stays
  /// off in this process. Retry `setEnabled(false)` before enabling again.
  /// The queued events are cleared all the same, but an unsaved choice is lost
  /// on restart: the next launch may collect again. With a saved denial,
  /// [initialize] retries cleanup before starting and throws if it fails.
  ///
  /// If the saved choice exists but can't be read (file protection, an I/O or
  /// permission error, an unknown storage folder), collection is off. The SDK
  /// reads again when the app comes back to the foreground (unless this has
  /// been called) and at the next start. [initialize] does not throw for it:
  /// links still arrive, tracking and [identify] are ignored, and nothing
  /// saved is sent, changed or deleted. A link opened meanwhile is never
  /// reported, also after the choice has been read. A file that is not valid
  /// JSON (a write cut short) gives the choice it still names; one that names
  /// none (an empty file), or is valid JSON of the wrong shape, keeps
  /// collection off until a call to this succeeds, so pass your consent
  /// manager's answer here at every start. One warning per start is printed
  /// even without [AdtoConfig.enableDebugLogging].
  ///
  /// Calling this over an unreadable choice is a new answer. When the call
  /// succeeds, the events queued earlier have been discarded and are never
  /// sent. Saving the choice and deleting those events are separate steps.
  /// True deletes them first: if that fails it throws [AdtoError] of type
  /// [AdtoErrorType.configuration] and replaces nothing stored; once they are
  /// deleted it succeeds even if the yes can't be saved, and the next start
  /// reads the previous saved choice again. False saves the denial first and
  /// throws the same error if either step fails: a saved denial stays saved,
  /// and the next start deletes the events. After a failed call collection
  /// stays off in this process, so a later call tries again. That lasts for
  /// this process only: if the app ends before a choice is saved, the next
  /// launch reads the previous saved choice again, and a saved yes sends the
  /// events still queued. [identify] and tracking calls are ignored until the
  /// queue cleanup succeeds, including ones made after this call.
  ///
  /// While off, the SDK makes no automatic requests or pasteboard reads.
  /// Parsed links still reach [onLinkClick] without server resolution.
  /// Requests already sent can finish. Explicit calls such as [createLink]
  /// and [resolveLink] still go out.
  Future<void> setEnabled(bool enabled);

  /// Whether collection is on: the choice saved by [setEnabled], else
  /// [AdtoConfig.enabled] (true by default). False while the saved choice
  /// can't be read.
  Future<bool> isEnabled();

  /// The install verdict: the cached first-launch response, re-pulled from
  /// GET /api/v1/attribution when the cache is empty (app restarts, a
  /// failed first call). Organic installs come back with `matched: false`;
  /// null only when the server knows no install for this device.
  Future<AdtoAppInstallResponse?> getAttributionData();

  /// Whether the first-launch pasteboard read would show the iOS 16+
  /// system "Allow paste" alert on this launch: iOS 16+, the read enabled
  /// for the platform ([collect] stands in for `AdtoConfig.collect` before
  /// [initialize]; else the config, the dashboard, then the platform
  /// default), the install not yet registered, and the pasteboard
  /// holding a URL (checked silently). Callable before [initialize], so an
  /// onboarding screen can explain the alert first (Branch's
  /// `willShowPasteboardToast`). Always false on Android.
  Future<bool> willShowPasteboardPrompt({Set<AdtoCollection>? collect});

  /// Dispose resources
  Future<void> dispose();
}
