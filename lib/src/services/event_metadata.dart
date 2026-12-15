/// How deep [jsonSafeMetadata] follows nested maps and lists; deeper
/// values (and cycles) are left out.
const int _maxDepth = 32;

/// Leaves [_jsonSafe] returns for a value that cannot be sent.
const Object _omit = Object();

/// [metadata] as JSON can carry it, so an event is never lost to a value
/// `jsonEncode` rejects: a `DateTime` becomes its ISO-8601 UTC string, an
/// enum its name, and an object with `toJson()` what that returns. NaN and
/// infinite numbers, and any other object, are left out of a map and become
/// null in a list. Map keys that are numbers or booleans become strings;
/// other non-string keys are left out. Null when [metadata] is null.
Map<String, Object?>? jsonSafeMetadata(Map<Object?, Object?>? metadata) {
  if (metadata == null) return null;
  return _map(metadata, 0);
}

Map<String, Object?> _map(Map<Object?, Object?> input, int depth) {
  final out = <String, Object?>{};
  input.forEach((key, value) {
    final String name;
    if (key is String) {
      name = key;
    } else if (key is num || key is bool) {
      name = '$key';
    } else {
      return;
    }
    final safe = _jsonSafe(value, depth + 1);
    if (!identical(safe, _omit)) out[name] = safe;
  });
  return out;
}

Object? _jsonSafe(Object? value, int depth) {
  if (depth > _maxDepth) return _omit;
  if (value == null || value is bool || value is String) return value;
  if (value is num) return value.isFinite ? value : _omit;
  if (value is DateTime) return value.toUtc().toIso8601String();
  if (value is Enum) return value.name;
  if (value is Map) return _map(value, depth);
  if (value is Iterable) {
    return [
      for (final item in value)
        switch (_jsonSafe(item, depth + 1)) {
          final safe when identical(safe, _omit) => null,
          final safe => safe,
        },
    ];
  }
  try {
    // ignore: avoid_dynamic_calls
    final json = (value as dynamic).toJson();
    return _jsonSafe(json as Object?, depth + 1);
  } catch (_) {
    return _omit;
  }
}
