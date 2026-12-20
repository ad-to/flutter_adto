/// A customer's gender, as `identify()` takes it.
enum AdtoGender {
  female('f'),
  male('m');

  const AdtoGender(this.wire);

  /// The value on the wire.
  final String wire;
}
