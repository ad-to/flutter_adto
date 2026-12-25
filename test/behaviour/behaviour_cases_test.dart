import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'format.dart' hide Matcher;
import 'known_differences.dart';
import 'runner.dart';

/// Runs behaviour-cases.json, the behaviour every AdTo SDK shares (README.md
/// beside it), against this SDK.
void main() {
  const path = 'test/behaviour/behaviour-cases.json';
  final file = BehaviourFile.read(path);
  final here = file.cases.where((c) => c.nativeOnly == null).toList();

  setUpAll(() => _printSummary(file, knownDifferences));

  test('the known differences name cases that run here', () {
    checkKnown(file, knownDifferences);
  });

  for (final c in here) {
    final known = knownDifferences.where((d) => d.id == c.id).firstOrNull;
    for (final platform in c.platforms) {
      test('${c.id} ($platform)', () async {
        await _runAsListed(file, c, platform, known);
      });
    }
  }

  group('the runner', () {
    /// The file with one case, [steps], and [more] on that case.
    BehaviourFile only(List<Object?> steps, [Json more = const {}]) {
      final json = jsonDecode(jsonEncode(file.json)) as Json;
      json['cases'] = [
        {
          'id': 'made-up',
          'topic': 'none',
          'about': 'A case of the runner\'s own tests.',
          'source': <String>['none'],
          'start': {'setup': 'installed'},
          'steps': steps,
          ...more,
        },
      ];
      return BehaviourFile(jsonDecode(jsonEncode(json)) as Json);
    }

    Future<void> run(List<Object?> steps, [KnownDifference? known]) {
      final made = only(steps);
      return _runAsListed(made, made.cases.single, 'android', known);
    }

    Matcher failure(String text) => throwsA(
      isA<CaseFailure>().having((e) => e.message, 'message', contains(text)),
    );

    const link = {'link': 'https://demo.adto.app/spring'};
    const launch = {'launch': <String, Object?>{}};
    const track = {
      'track_event': {'name': 'a'},
    };
    const flush = {'flush': <String, Object?>{}};

    for (final (what, steps, more) in <(String, List<Object?>, Json)>[
      (
        'step',
        [
          {'jump': <String, Object?>{}},
        ],
        {},
      ),
      (
        'field of a step',
        [
          {
            'launch': {'fast': true},
          },
        ],
        {},
      ),
      (
        'expectation',
        [
          {
            'expect': {'mood': 'good'},
          },
        ],
        {},
      ),
      (
        'matcher',
        [
          {
            'expect': {
              'requests': [
                {
                  'send': 'POST /x',
                  'body': {
                    'a': {r'$like': 1},
                  },
                },
              ],
            },
          },
        ],
        {},
      ),
      ('field of a case', [launch], {'note': 'x'}),
      (
        'step in a case that is for native SDKs only',
        [
          {'jump': <String, Object?>{}},
        ],
        {'native_only': 'x'},
      ),
    ]) {
      test('refuses a $what it does not know', () {
        expect(() => only(steps, more), throwsA(isA<FormatError>()));
      });
    }

    test('fails on a request a case does not expect', () async {
      await expectLater(run([launch, track, flush]), failure('not expected'));
      await expectLater(
        run([
          launch,
          track,
          flush,
          {
            'expect': {'requests': <Object?>[]},
          },
        ]),
        failure('1 sent, expected 0'),
      );
    });

    test('fails on a request that is missing or different', () async {
      Json events(String name) => {
        'expect': {
          'requests': [
            {
              'send': 'POST /api/v1/events',
              'body': {
                'events': [
                  {'event_name': name},
                ],
              },
            },
          ],
        },
      };
      await run([launch, track, flush, events('a')]);
      await expectLater(run([launch, events('a')]), failure('0 sent'));
      await expectLater(
        run([launch, track, flush, events('b')]),
        failure('event_name is "a", expected "b"'),
      );
    });

    test('fails on a delivery a case does not expect', () async {
      await expectLater(
        run([
          {
            'listen': {'links': 'a'},
          },
          launch,
          link,
          {
            'expect': {
              'requests': [
                {'send': 'POST /api/v1/clicks'},
                {'send': 'POST /api/v1/app-opens'},
              ],
            },
          },
        ]),
        failure('delivered to "a" and not expected'),
      );
    });

    test('fails on a call that fails, or does not though it should', () async {
      await expectLater(run([track]), failure('track_event failed'));
      await expectLater(
        run([
          launch,
          {'set_enabled': true, 'fails': true},
        ]),
        failure('set_enabled did not fail'),
      );
    });

    test('fails when a known difference is gone or has changed', () async {
      KnownDifference known(String fails, {String id = 'made-up'}) =>
          KnownDifference(id: id, fails: fails, why: 'x', code: 'x');
      const wrong = [
        launch,
        {
          'expect': {'enabled': false},
        },
      ];
      await run(wrong, known('step 2 (expect): enabled is true'));
      await expectLater(
        run(wrong, known('step 2 (expect): requests')),
        failure('fails in another way'),
      );
      await expectLater(
        run([launch], known('step 2 (expect): enabled is true')),
        failure('no longer fails'),
      );
      expect(
        () => checkKnown(only([launch]), [known('x', id: 'nobody')]),
        failure('nobody'),
      );
    });
  });
}

/// Runs [c]; with a [known] difference it must fail, and as that one says.
Future<void> _runAsListed(
  BehaviourFile file,
  BehaviourCase c,
  String platform,
  KnownDifference? known,
) async {
  if (known == null) return runCase(file, c, platform);
  try {
    await runCase(file, c, platform);
  } on CaseFailure catch (e) {
    if (e.message.startsWith(known.fails)) return;
    throw CaseFailure(
      '${c.id} is a known difference, but it fails in another way: ${e.message}',
    );
  }
  throw CaseFailure(
    '${c.id} no longer fails: take it out of known_differences.dart',
  );
}

void checkKnown(BehaviourFile file, List<KnownDifference> known) {
  final here = {
    for (final c in file.cases)
      if (c.nativeOnly == null) c.id,
  };
  final seen = <String>{};
  for (final d in known) {
    if (!here.contains(d.id)) throw CaseFailure('${d.id}: no such case here');
    if (!seen.add(d.id)) throw CaseFailure('${d.id}: listed twice');
  }
}

void _printSummary(BehaviourFile file, List<KnownDifference> known) {
  final native = file.cases.where((c) => c.nativeOnly != null).toList();
  // ignore: avoid_print
  print(
    [
      'behaviour-cases.json: ${file.cases.length - native.length} of '
          '${file.cases.length} cases run here, ${known.length} of them '
          'known differences.',
      for (final d in known) '  differs: ${d.id}: ${d.why} (${d.code})',
      '${native.length} cases are for native SDKs only:',
      for (final c in native) '  not run: ${c.id}: ${c.nativeOnly}',
    ].join('\n'),
  );
}
