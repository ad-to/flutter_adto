/// How a customer signed up or signed in, as `identify()` takes it.
///
/// ```dart
/// await adto.identify(
///   customerId: user.id,
///   signInMethod: AdtoSignInMethod.google,
/// );
/// ```
enum AdtoSignInMethod {
  /// Not known, the default: `identify()` sends no method.
  unknown('unknown'),

  /// Email and password.
  email('email'),
  google('google'),
  apple('apple'),
  facebook('facebook'),
  github('github'),

  /// A phone number.
  phone('phone'),

  /// A guest or anonymous account.
  guest('guest'),

  /// Any other method.
  other('other');

  const AdtoSignInMethod(this.wire);

  /// The value on the wire. [unknown] is never sent.
  final String wire;
}
