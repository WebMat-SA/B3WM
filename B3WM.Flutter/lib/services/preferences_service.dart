import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../app_log.dart';
import 'preferences_backend.dart';

class SharedPreferencesBackend implements PreferencesBackend {
  SharedPreferences? _prefs;

  @override
  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
  }

  @override
  Map<String, Object?> readAll() {
    final prefs = _prefs;
    if (prefs == null) return <String, Object?>{};
    return {
      for (final key in prefs.getKeys()) key: prefs.get(key),
    };
  }

  @override
  Future<bool> setKey(String key, Object? value) {
    final prefs = _prefs;
    if (prefs == null) return Future<bool>.value(false);
    switch (value) {
      case String v:
        return prefs.setString(key, v);
      case int v:
        return prefs.setInt(key, v);
      case double v:
        return prefs.setDouble(key, v);
      case bool v:
        return prefs.setBool(key, v);
      case List<String> v:
        return prefs.setStringList(key, v);
      default:
        return Future<bool>.value(false);
    }
  }

  @override
  Future<bool> removeKey(String key) {
    final prefs = _prefs;
    return prefs?.remove(key) ?? Future<bool>.value(false);
  }

  @override
  Future<bool> mergeJsonKey(
    String key,
    Map<String, dynamic> base,
    Map<String, dynamic> current,
  ) =>
      setKey(key, jsonEncode(current));

  @override
  Future<void> flush() => Future<void>.value();
}

class PreferencesService {
  static const _prefix = 'b3wm_';

  final PreferencesBackend _backend;

  PreferencesService({PreferencesBackend? backend})
      : _backend = backend ?? SharedPreferencesBackend();

  Future<void> init() async {
    try {
      await _backend.init();
    } catch (e) {
      logD('[prefs] erro ao inicializar persistência: $e');
    }
  }

  final Map<String, Object?> _pending = {};

  Map<String, Object?> _all() {
    final all = Map<String, Object?>.from(_backend.readAll());
    all.addAll(_pending);
    return all;
  }

  Object? _value(String key) => _all()['$_prefix$key'];

  Future<bool> _write(
    String key,
    Object? value,
    Future<bool> Function(String fullKey) write,
  ) {
    final fullKey = '$_prefix$key';
    _pending[fullKey] = value;
    return write(fullKey).then((ok) {
      if (ok && _sameValue(_pending[fullKey], value)) {
        _pending.remove(fullKey);
      }
      return ok;
    });
  }

  bool _sameValue(Object? a, Object? b) {
    try {
      return jsonEncode(a) == jsonEncode(b);
    } catch (_) {
      return identical(a, b);
    }
  }

  void markPendingObject(String key, Map<String, dynamic> current) {
    _pending['$_prefix$key'] = jsonEncode(current);
  }

  void clearPendingObject(String key) {
    _pending.remove('$_prefix$key');
  }

  String? getString(String key) {
    final value = _value(key);
    return value is String ? value : null;
  }

  Future<bool> setString(String key, String value) =>
      _write(key, value, (fullKey) => _backend.setKey(fullKey, value));

  int? getInt(String key) {
    final value = _value(key);
    if (value is int) return value;
    if (value is num) return value.toInt();
    return null;
  }

  Future<bool> setInt(String key, int value) =>
      _write(key, value, (fullKey) => _backend.setKey(fullKey, value));

  double? getDouble(String key) {
    final value = _value(key);
    if (value is num) return value.toDouble();
    return null;
  }

  Future<bool> setDouble(String key, double value) =>
      _write(key, value, (fullKey) => _backend.setKey(fullKey, value));

  bool? getBool(String key) {
    final value = _value(key);
    return value is bool ? value : null;
  }

  Future<bool> setBool(String key, bool value) =>
      _write(key, value, (fullKey) => _backend.setKey(fullKey, value));

  List<String>? getStringList(String key) {
    final value = _value(key);
    if (value is List) return value.map((e) => e.toString()).toList();
    return null;
  }

  Future<bool> setStringList(String key, List<String> value) =>
      _write(key, value, (fullKey) => _backend.setKey(fullKey, value));

  T? getObject<T>(String key, T Function(Map<String, dynamic>) fromJson) {
    final str = getString(key);
    if (str == null) return null;
    try {
      return fromJson(jsonDecode(str) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  Future<bool> setObject(String key, Map<String, dynamic> toJson) =>
      setString(key, jsonEncode(toJson));

  Future<bool> mergeObject(
    String key,
    Map<String, dynamic> base,
    Map<String, dynamic> current,
  ) {
    final fullKey = '$_prefix$key';
    final value = jsonEncode(current);
    _pending[fullKey] = value;
    return _backend.mergeJsonKey(fullKey, base, current).then((ok) {
      if (ok && _sameValue(_pending[fullKey], value)) {
        _pending.remove(fullKey);
      }
      return ok;
    });
  }

  Future<bool> remove(String key) {
    _pending.remove('$_prefix$key');
    return _backend.removeKey('$_prefix$key');
  }

  Future<void> flush() => _backend.flush();

  Set<String> getKeys() => _all().keys.toSet();

  List<String> getConfigSymbols() {
    const fullPrefix = '${_prefix}Config_';
    final out = <String>[];
    for (final k in getKeys()) {
      if (k.startsWith(fullPrefix)) {
        final symbol = k.substring(fullPrefix.length).trim().toUpperCase();
        if (symbol.isNotEmpty && !out.contains(symbol)) out.add(symbol);
      }
    }
    out.sort();
    return out;
  }

  List<int>? getIntList(String key) {
    final str = getString(key);
    if (str == null) return null;
    try {
      return (jsonDecode(str) as List).cast<int>();
    } catch (_) {
      return null;
    }
  }

  Future<bool> setIntList(String key, List<int> value) =>
      setString(key, jsonEncode(value));

  Map<int, int>? getIntIntMap(String key) {
    final str = getString(key);
    if (str == null) return null;
    try {
      final map = jsonDecode(str) as Map<String, dynamic>;
      return map.map((k, v) => MapEntry(int.parse(k), v as int));
    } catch (_) {
      return null;
    }
  }

  Future<bool> setIntIntMap(String key, Map<int, int> value) {
    final map = value.map((k, v) => MapEntry(k.toString(), v));
    return setString(key, jsonEncode(map));
  }
}
