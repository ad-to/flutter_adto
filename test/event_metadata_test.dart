import 'dart:convert';

import 'package:flutter_adto/src/services/event_metadata.dart';
import 'package:flutter_test/flutter_test.dart';

enum _Tier { gold }

class _WithJson {
  Map<String, Object?> toJson() => {'id': 7, 'at': DateTime.utc(2026, 12, 15)};
}

class _Opaque {}

void main() {
  test('null stays null', () {
    expect(jsonSafeMetadata(null), isNull);
  });

  test('JSON values pass unchanged', () {
    final input = {
      's': 'x',
      'i': 3,
      'd': 1.5,
      'b': true,
      'n': null,
      'list': [1, 'a'],
      'map': {'k': 'v'},
    };
    expect(jsonSafeMetadata(input), input);
  });

  test('what JSON cannot carry is converted or left out, never thrown', () {
    final cycle = <String, Object?>{};
    cycle['self'] = cycle;
    final safe =
        jsonSafeMetadata({
          'at': DateTime.utc(2026, 12, 15, 9, 30),
          'local': DateTime(2026, 12, 15),
          'tier': _Tier.gold,
          'obj': _WithJson(),
          'nan': double.nan,
          'inf': double.infinity,
          'opaque': _Opaque(),
          'list': [double.nan, 1, _Opaque(), DateTime.utc(2026)],
          1: 'number key',
          _Opaque(): 'object key',
          'cycle': cycle,
        })!;
    expect(safe['at'], '2026-12-15T09:30:00.000Z');
    expect(safe['local'], DateTime(2026, 12, 15).toUtc().toIso8601String());
    expect(safe['tier'], 'gold');
    expect(safe['obj'], {'id': 7, 'at': '2026-12-15T00:00:00.000Z'});
    expect(safe.containsKey('nan'), isFalse);
    expect(safe.containsKey('inf'), isFalse);
    expect(safe.containsKey('opaque'), isFalse);
    expect(safe['list'], [null, 1, null, '2026-01-01T00:00:00.000Z']);
    expect(safe['1'], 'number key');
    expect(safe.values, isNot(contains('object key')));
    expect(() => jsonEncode(safe), returnsNormally);
  });
}
