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
  return _map(metadata, Set<Object>.identity()..add(metadata));
}

Map<String, Object?> _map(Map<Object?, Object?> input, Set<Object> path) {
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
    final safe = _jsonSafe(value, path);
    if (!identical(safe, _omit)) out[name] = safe;
  });
  return out;
}

Object? _jsonSafe(Object? value, Set<Object> path) {
  if (path.length > _maxDepth) return _omit;
  if (value == null || value is bool || value is String) return value;
  if (value is num) return value.isFinite ? value : _omit;
  if (value is DateTime) return value.toUtc().toIso8601String();
  if (value is Enum) return value.name;
  // Follow a shared value on each path, but never recurse into a cycle.
  if (!path.add(value)) return _omit;
  try {
    if (value is Map) return _map(value, path);
    if (value is Iterable) {
      final list = <Object?>[];
      for (final item in value) {
        // Even a list of zeros cannot fit more items in a 32 KB event.
        // A lazy iterable may never end.
        if (list.length >= 16 * 1024) return _omit;
        final safe = _jsonSafe(item, path);
        list.add(identical(safe, _omit) ? null : safe);
      }
      return list;
    }
    // ignore: avoid_dynamic_calls
    final json = (value as dynamic).toJson();
    return _jsonSafe(json as Object?, path);
  } catch (_) {
    return _omit;
  } finally {
    path.remove(value);
  }
}
