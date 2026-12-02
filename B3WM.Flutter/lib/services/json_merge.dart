class JsonDiffNode {
  final Map<String, dynamic> changes;

  const JsonDiffNode(this.changes);
}

class JsonDeleted {
  const JsonDeleted();
}

const JsonDeleted jsonDeleted = JsonDeleted();

Map<String, dynamic> diffJson(
  Map<String, dynamic> base,
  Map<String, dynamic> local,
) {
  final result = <String, dynamic>{};
  final keys = <String>{...base.keys, ...local.keys};
  for (final key in keys) {
    final hasBase = base.containsKey(key);
    final hasLocal = local.containsKey(key);
    if (!hasLocal) {
      result[key] = jsonDeleted;
      continue;
    }
    final localValue = local[key];
    if (!hasBase) {
      result[key] = _copyValue(localValue);
      continue;
    }
    final baseValue = base[key];
    if (baseValue is Map && localValue is Map) {
      final child = diffJson(
        _asStringMap(baseValue),
        _asStringMap(localValue),
      );
      if (child.isNotEmpty) result[key] = JsonDiffNode(child);
    } else if (!_deepEquals(baseValue, localValue)) {
      result[key] = _copyValue(localValue);
    }
  }
  return result;
}

Map<String, dynamic> applyJsonDiff(
  Map<String, dynamic> remote,
  Map<String, dynamic> diff,
) {
  final result = _copyMap(remote);
  for (final entry in diff.entries) {
    final value = entry.value;
    if (value is JsonDeleted) {
      result.remove(entry.key);
    } else if (value is JsonDiffNode) {
      final current = result[entry.key];
      final childRemote =
          current is Map ? _asStringMap(current) : <String, dynamic>{};
      result[entry.key] = applyJsonDiff(childRemote, value.changes);
    } else {
      result[entry.key] = _copyValue(value);
    }
  }
  return result;
}

Map<String, dynamic> mergeJsonMaps(
  Map<String, dynamic> base,
  Map<String, dynamic> local,
  Map<String, dynamic> remote,
) =>
    applyJsonDiff(remote, diffJson(base, local));

Map<String, dynamic> _asStringMap(Map<dynamic, dynamic> value) =>
    value.map((key, item) => MapEntry(key.toString(), item));

Map<String, dynamic> _copyMap(Map<dynamic, dynamic> value) =>
    value.map((key, item) => MapEntry(key.toString(), _copyValue(item)));

Object? _copyValue(Object? value) {
  if (value is Map) return _copyMap(value);
  if (value is List) return value.map(_copyValue).toList();
  return value;
}

bool _deepEquals(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final key in a.keys) {
      if (!b.containsKey(key)) return false;
      if (!_deepEquals(a[key], b[key])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_deepEquals(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}
