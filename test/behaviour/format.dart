import 'dart:convert';
import 'dart:io';

/// Reading, checking and comparing behaviour-cases.json (README.md beside
/// this file). No SDK code here: the runner drives the SDK.
typedef Json = Map<String, Object?>;

/// A case that is written wrong: a name the format does not have, or a value
/// of the wrong kind. Never skipped.
class FormatError implements Exception {
  FormatError(this.message);
  final String message;
  @override
  String toString() => 'FormatError: $message';
}

/// What a case expected and did not get.
class CaseFailure implements Exception {
  CaseFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

class BehaviourCase {
  BehaviourCase(this.json)
    : id = json['id'] as String,
      topic = json['topic'] as String,
      platforms =
          (json['platforms'] as List?)?.cast<String>() ??
          const ['android', 'ios'],
      nativeOnly = json['native_only'] as String?,
      start = (json['start'] as Json?) ?? const {},
      steps = (json['steps'] as List).cast<Json>();

  final Json json;
  final String id;
  final String topic;
  final List<String> platforms;
  final String? nativeOnly;
  final Json start;
  final List<Json> steps;
}

class BehaviourFile {
  BehaviourFile(this.json) {
    _checkFile(json);
    cases = [for (final c in json['cases'] as List) BehaviourCase(c as Json)];
  }

  factory BehaviourFile.read(String path) =>
      BehaviourFile(jsonDecode(File(path).readAsStringSync()) as Json);

  final Json json;
  late final List<BehaviourCase> cases;

  Json get config => json['config'] as Json;
  Json get setups => json['setups'] as Json;
  Json get answers => json['answers'] as Json;
  Json get referrers => json['referrers'] as Json;
}

// ---- the names the format has ----------------------------------------

typedef _Check = void Function(Object? value, String at);

Never _bad(String at, String what) => throw FormatError('$at: $what');

void _string(Object? v, String at) {
  if (v is! String || v.isEmpty) _bad(at, 'not a text');
}

void _bool(Object? v, String at) {
  if (v is! bool) _bad(at, 'not true or false');
}

void _int(Object? v, String at) {
  if (v is! int) _bad(at, 'not a whole number');
}

void _any(Object? v, String at) {}

void _duration(Object? v, String at) {
  _string(v, at);
  if (parseDuration(v as String).isNegative) _bad(at, 'time goes forward');
}

void _offset(Object? v, String at) {
  _string(v, at);
  parseDuration(v as String);
}

_Check _oneOf(Set<String> names) => (v, at) {
  if (!names.contains(v)) _bad(at, '"$v" is none of ${names.join(', ')}');
};

_Check _list(_Check item) => (v, at) {
  if (v is! List) _bad(at, 'not a list');
  for (final (i, x) in v.indexed) {
    item(x, '$at[$i]');
  }
};

/// Any names, each value checked by [item].
_Check _map(_Check item) => (v, at) {
  if (v is! Json) _bad(at, 'not an object');
  for (final e in v.entries) {
    item(e.value, '$at.${e.key}');
  }
};

/// Only the names in [fields]; those in [need] must be there.
_Check _object(Map<String, _Check> fields, {Set<String> need = const {}}) => (
  v,
  at,
) {
  if (v is! Json) _bad(at, 'not an object');
  for (final e in v.entries) {
    final check = fields[e.key];
    if (check == null) _bad(at, 'unknown name "${e.key}"');
    check(e.value, '$at.${e.key}');
  }
  for (final name in need) {
    if (!v.containsKey(name)) _bad(at, '"$name" is missing');
  }
};

final _none = _object({});

/// A value with matchers anywhere in it.
void _expected(Object? v, String at) {
  if (v is List) return _list(_expected)(v, at);
  if (v is! Json) return;
  final matcher = _matcherOf(v, at);
  if (matcher == null) return _map(_expected)(v, at);
  switch (matcher) {
    case r'$absent' || r'$present':
      if (v[matcher] != true) _bad(at, '$matcher takes true');
    case r'$save' || r'$same':
      _string(v[matcher], at);
    case r'$time' || r'$day':
      _offset(v[matcher], at);
    case r'$count':
      _int(v[matcher], at);
    case r'$not':
      break;
    default:
      _bad(at, 'unknown matcher $matcher');
  }
}

/// The name of the matcher [v] is, or null for a plain object.
String? _matcherOf(Json v, String at) {
  final names = v.keys.where((k) => k.startsWith(r'$'));
  if (names.isEmpty) return null;
  if (v.length != 1) _bad(at, 'a matcher stands alone');
  return names.single;
}

/// The contents of a file: an object, a list of JSON lines, or one of
/// [special].
_Check _fileContents(Set<String> special, _Check inner) => (v, at) {
  if (v is List) return _list(inner)(v, at);
  if (v is! Json) _bad(at, 'not an object or a list');
  final name = _matcherOf(v, at);
  if (name == null) return _map(inner)(v, at);
  if (!special.contains(name)) _bad(at, 'unknown file contents $name');
  if (name == r'$text') {
    if (v[name] is! String) _bad(at, r'$text takes a text');
  } else {
    _bool(v[name], at);
  }
};

/// A value written to a file at the start: only times are computed.
void _startValue(Object? v, String at) {
  if (v is List) return _list(_startValue)(v, at);
  if (v is! Json) return;
  final name = _matcherOf(v, at);
  if (name == null) return _map(_startValue)(v, at);
  if (name != r'$time' && name != r'$day') _bad(at, 'unknown value $name');
  _offset(v[name], at);
}

final _files = _map(
  _fileContents({r'$text', r'$unreadable', r'$write_fails'}, _startValue),
);

final _answerFields = _object({
  'status': _int,
  'body': _map(_any),
  'wire': _string,
  'headers': _map(_string),
  'delay': _duration,
  'offline': _bool,
  'checks_clock': _bool,
});

void _answer(Object? v, String at) =>
    v is List ? _list(_answerFields)(v, at) : _answerFields(v, at);

final _answers = _map(_answer);

/// A step can also take an answer back (null).
final _answersStep = _map((v, at) {
  if (v != null) _answer(v, at);
});

const _stores = {'google_play', 'huawei', 'samsung', 'xiaomi', 'vivo'};

final _referrers = _object(
  {
    'delay': _duration,
    'stores': (v, at) {
      _map(
        _object(
          {
            'status': _string,
            'referrer': _string,
            'install_begin_ts': _int,
            'installer': _bool,
          },
          need: {'status'},
        ),
      )(v, at);
      for (final store in (v as Json).keys) {
        _oneOf(_stores)(store, at);
      }
    },
  },
  need: {'stores'},
);

final _infoPlist = _object({
  'NSAdvertisingAttributionReportEndpoint': _string,
  'AttributionCopyEndpoint': _string,
});

final _clicks = _list(_click);
final _click = _object({
  'url': _string,
  'slug': _string,
  'username': _string,
  'in_app': _bool,
  'resolved': _bool,
});

final _requests = _list(
  _object(
    {
      'send': (v, at) {
        _string(v, at);
        if (!RegExp(r'^(GET|POST|PUT|DELETE) /\S+$').hasMatch(v as String)) {
          _bad(at, 'not "METHOD /path"');
        }
      },
      'body': _expected,
      'headers': _expected,
    },
    need: {'send'},
  ),
);

final _expect = _object({
  'requests': _requests,
  'all_requests': _requests,
  'links': _map(_clicks),
  'installs': _map(
    _list(_object({'matched': _bool, 'install_id': _string, 'claim': _string})),
  ),
  'returned': _map((v, at) {
    if (v != null) _click(v, at);
  }),
  'enabled': _bool,
  'files': _map(_fileContents({r'$text', r'$absent'}, _expected)),
  'referrer_reads': _int,
});

final Map<String, _Check> _steps = {
  'launch': _object({
    'config': _object({'enabled': _bool}),
    'link': _string,
    'link_twice': _bool,
    'from_recents': _bool,
    'background': _bool,
    'process': _oneOf({'other'}),
  }),
  'close': _none,
  'background': _none,
  'foreground': _none,
  'link': _string,
  'handle_url': _object({'url': _string, 'as': _string}, need: {'url', 'as'}),
  'initial_link': _object({'as': _string}, need: {'as'}),
  'listen': _object({'links': _string, 'installs': _string}),
  'set_enabled': _bool,
  'identify': _object(
    {
      'customer_id': _string,
      'name': _string,
      'email': _string,
      'phone': _string,
      'gender': _oneOf({'female', 'male'}),
      'sign_in_method': _string,
    },
    need: {'customer_id'},
  ),
  'logout': _none,
  'track_event': _object(
    {'name': _string, 'data': _map(_any), 'times': _int},
    need: {'name'},
  ),
  'track_conversion': _object(
    {
      'revenue': (v, at) {
        if (v is! num && v != 'NaN') _bad(at, 'not a number or "NaN"');
      },
      'currency': _string,
      'event_name': _string,
      'transaction_id': _string,
      'store': _oneOf({'app_store', 'play'}),
      'transaction_type': _oneOf({'purchase', 'refund', 'cancel'}),
    },
    need: {'revenue'},
  ),
  'flush': _none,
  'wait': _duration,
  'answers': _answersStep,
  'referrers': _referrers,
  'files': _files,
  'together': (v, at) {
    _list(_step)(v, at);
    for (final (i, step) in (v as List).indexed) {
      _oneOf(_together)(stepName(step as Json), '$at[$i]');
    }
  },
  'expect': _expect,
};

/// The steps that can share a turn: calls, and links that arrive.
const _together = {
  'launch',
  'link',
  'handle_url',
  'set_enabled',
  'identify',
  'logout',
  'track_event',
  'track_conversion',
  'flush',
};

/// The steps that can carry `"fails": true`.
const _canFail = {'launch', 'set_enabled'};

/// The one name of [step] that says what it does.
String stepName(Json step) => step.keys.firstWhere(
  (k) => k != 'fails',
  orElse: () => throw FormatError('a step without a name'),
);

void _step(Object? v, String at) {
  if (v is! Json) _bad(at, 'not an object');
  final name = stepName(v);
  final check = _steps[name];
  if (check == null) _bad(at, 'unknown step "$name"');
  for (final other in v.keys) {
    if (other == name) continue;
    if (other != 'fails' || !_canFail.contains(name)) {
      _bad(at, 'unknown name "$other" beside "$name"');
    }
    _bool(v[other], '$at.$other');
  }
  check(v[name], '$at.$name');
}

void _checkFile(Json json) {
  if (json['format'] != 1) _bad('format', 'this runner reads format 1');
  final setups = json['setups'];
  _object(
    {
      'format': _int,
      'about': _string,
      'config': _object(
        {'api_key': _string, 'base_url': _string, 'link_root_domain': _string},
        need: {'api_key', 'base_url', 'link_root_domain'},
      ),
      'setups': _map(_files),
      'answers': _answers,
      'referrers': _referrers,
      'cases': _list((v, at) {
        final id = v is Json ? v['id'] : null;
        _object(
          {
            'id': _string,
            'topic': _string,
            'about': _string,
            'source': _list(_string),
            'platforms': _list(_oneOf({'android', 'ios'})),
            'native_only': _string,
            'start': _object({
              'setup': _oneOf({...(setups as Json).keys}),
              'files': _files,
              'answers': _answers,
              'referrers': _referrers,
              'server_ahead': _offset,
              'info_plist': _infoPlist,
            }),
            'steps': _list(_step),
          },
          need: {'id', 'topic', 'about', 'source', 'steps'},
        )(v, id is String ? id : at);
      }),
    },
    need: {'format', 'config', 'setups', 'answers', 'referrers', 'cases'},
  )(json, 'file');
  final ids = <String>{};
  for (final c in (json['cases'] as List).cast<Json>()) {
    if (!ids.add(c['id'] as String)) _bad('${c['id']}', 'used twice');
  }
}

// ---- time ------------------------------------------------------------

/// `90s`, `-7d`, `1500ms`.
Duration parseDuration(String text) {
  final m = RegExp(r'^(-?\d+)(ms|s|m|h|d)$').firstMatch(text);
  if (m == null) throw FormatError('"$text" is not a time such as 30s or -7d');
  final n = int.parse(m.group(1)!);
  return switch (m.group(2)!) {
    'ms' => Duration(milliseconds: n),
    's' => Duration(seconds: n),
    'm' => Duration(minutes: n),
    'h' => Duration(hours: n),
    _ => Duration(days: n),
  };
}

// ---- comparing -------------------------------------------------------

/// Compares what a case expects with what happened; remembers `$save`.
class Matcher {
  Matcher({required this.day});

  /// The UTC day (`YYYY-MM-DD`) that is [offset] from the case's clock now.
  final String Function(Duration offset) day;
  final Map<String, Object?> _saved = {};

  /// Null when [actual] is as [expected] says, else what is wrong. [now] is
  /// the moment `$time` counts from and [slack] how far a time may be off.
  String? difference(
    Object? expected,
    Object? actual, {
    required DateTime now,
    required Duration slack,
    String at = '',
  }) {
    String? inner(Object? e, Object? a, String at) =>
        difference(e, a, now: now, slack: slack, at: at);
    final name = at.isEmpty ? 'the value' : at;
    if (expected is Json) {
      final matcher = _matcherOf(expected, name);
      if (matcher != null) {
        return _match(matcher, expected[matcher], actual, now, slack, name);
      }
      if (actual is! Json) return '$name is ${jsonEncode(actual)}, no object';
      for (final e in expected.entries) {
        final where = at.isEmpty ? e.key : '$at.${e.key}';
        final value = e.value;
        if (value is Json && value.containsKey(r'$absent')) {
          if (actual.containsKey(e.key)) {
            return '$where is ${jsonEncode(actual[e.key])}, expected none';
          }
          continue;
        }
        if (!actual.containsKey(e.key)) return '$where is missing';
        final wrong = inner(value, actual[e.key], where);
        if (wrong != null) return wrong;
      }
      return null;
    }
    if (expected is List) {
      if (actual is! List) return '$name is ${jsonEncode(actual)}, no list';
      if (actual.length != expected.length) {
        return '$name has ${actual.length} entries, expected '
            '${expected.length}: ${jsonEncode(actual)}';
      }
      for (var i = 0; i < expected.length; i++) {
        final wrong = inner(expected[i], actual[i], '$at[$i]');
        if (wrong != null) return wrong;
      }
      return null;
    }
    return expected == actual
        ? null
        : '$name is ${jsonEncode(actual)}, expected ${jsonEncode(expected)}';
  }

  String? _match(
    String matcher,
    Object? value,
    Object? actual,
    DateTime now,
    Duration slack,
    String name,
  ) {
    switch (matcher) {
      case r'$present':
        return actual == null ? '$name is null' : null;
      case r'$save':
        if (actual == null) return '$name is null';
        _saved[value as String] = actual;
        return null;
      case r'$same':
        if (!_saved.containsKey(value)) {
          throw FormatError('$name: nothing was saved as "$value"');
        }
        return actual == _saved[value]
            ? null
            : '$name is ${jsonEncode(actual)}, expected the same as before: '
                '${jsonEncode(_saved[value])}';
      case r'$not':
        return actual == value ? '$name is ${jsonEncode(actual)}' : null;
      case r'$count':
        final n = actual is List ? actual.length : null;
        return n == value ? null : '$name has $n entries, expected $value';
      case r'$day':
        final expected = day(parseDuration(value as String));
        return actual == expected ? null : '$name is $actual, not $expected';
      case r'$time':
        final time = _time(actual);
        if (time == null) return '$name is ${jsonEncode(actual)}, no time';
        final off = time.difference(now.add(parseDuration(value as String)));
        return off.abs() <= slack
            ? null
            : '$name is $actual, ${off.inSeconds} s from the expected $value';
    }
    throw FormatError('$name: unknown matcher $matcher');
  }

  /// An ISO text, or seconds since 1970 as the signature header has them.
  static DateTime? _time(Object? value) {
    if (value is! String) return null;
    final seconds = int.tryParse(value);
    return seconds == null
        ? DateTime.tryParse(value)
        : DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
  }
}
