/// Cases this SDK is known not to follow, and where that is in the code. The
/// case still runs: it must fail as [fails] says, so an entry whose
/// difference is gone, or has changed, fails the test. Flutter is the
/// reference the cases are written from, so nothing belongs here for long.
class KnownDifference {
  const KnownDifference({
    required this.id,
    required this.fails,
    required this.why,
    required this.code,
  });

  final String id;

  /// How the failure begins, the same on every platform of the case.
  final String fails;
  final String why;
  final String code;
}

const knownDifferences = <KnownDifference>[];
