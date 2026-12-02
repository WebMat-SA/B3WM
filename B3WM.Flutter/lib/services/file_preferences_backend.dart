import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../app_log.dart';
import 'json_merge.dart';
import 'preferences_backend.dart';

class FilePreferencesBackend implements PreferencesBackend {
  FilePreferencesBackend({
    String? filePath,
    this.lockTimeout = const Duration(seconds: 5),
  }) : _explicitPath = filePath;

  static const String _filePrefix = 'flutter.';

  final String? _explicitPath;
  final Duration lockTimeout;

  File? _file;
  File? _lockFile;
  Map<String, Object?> _cache = <String, Object?>{};
  String? _cacheSignature;
  Future<void> _writeChain = Future<void>.value();

  String get filePath => _file?.path ?? _explicitPath ?? '';

  @override
  Future<void> init() async {
    final path = _explicitPath ?? await _defaultPath();
    _file = File(path);
    await _file!.parent.create(recursive: true);
    _lockFile = File('$path.lock');
    if (!await _lockFile!.exists()) {
      await _lockFile!.create(recursive: true);
    }
    _removeStaleTemps();
    _refreshIfChangedSync();
  }

  Future<String> _defaultPath() async {
    final directory = await getApplicationSupportDirectory();
    return '${directory.path}${Platform.pathSeparator}shared_preferences.json';
  }

  @override
  Map<String, Object?> readAll() {
    _refreshIfChangedSync();
    return Map<String, Object?>.from(_cache);
  }

  @override
  Future<bool> setKey(String key, Object? value) => _enqueue(() async {
        try {
          return await _withLock(() async {
            final raw = _readRawLocked() ?? <String, Object?>{};
            raw[_fileKey(key)] = value;
            await _writeAtomic(raw);
            _applyRaw(raw);
            return true;
          });
        } catch (e) {
          logD('[prefs] erro ao gravar $key: $e');
          return false;
        }
      });

  @override
  Future<bool> removeKey(String key) => _enqueue(() async {
        try {
          return await _withLock(() async {
            final raw = _readRawLocked() ?? <String, Object?>{};
            if (raw.remove(_fileKey(key)) == null) return true;
            await _writeAtomic(raw);
            _applyRaw(raw);
            return true;
          });
        } catch (e) {
          logD('[prefs] erro ao remover $key: $e');
          return false;
        }
      });

  @override
  Future<bool> mergeJsonKey(
    String key,
    Map<String, dynamic> base,
    Map<String, dynamic> current,
  ) =>
      _enqueue(() async {
        try {
          return await _withLock(() async {
            final raw = _readRawLocked() ?? <String, Object?>{};
            final remote = _decodeRemote(raw[_fileKey(key)]);
            final merged = remote == null || remote.isEmpty
                ? _copyMap(current)
                : mergeJsonMaps(base, current, remote);
            raw[_fileKey(key)] = jsonEncode(merged);
            await _writeAtomic(raw);
            _applyRaw(raw);
            return true;
          });
        } catch (e) {
          logD('[prefs] erro ao mesclar $key: $e');
          return false;
        }
      });

  @override
  Future<void> flush() => _writeChain;

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _writeChain = _writeChain.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, stack) {
        completer.completeError(e, stack);
      }
    });
    return completer.future;
  }

  Future<T> _withLock<T>(Future<T> Function() action) async {
    final deadline = DateTime.now().add(lockTimeout);
    var delay = const Duration(milliseconds: 5);
    while (true) {
      final raf = await _lockFile!.open(mode: FileMode.append);
      var locked = false;
      try {
        try {
          await raf.lock(FileLock.exclusive);
          locked = true;
        } catch (e) {
          if (DateTime.now().isAfter(deadline)) rethrow;
        }
        if (locked) return await action();
      } finally {
        if (locked) {
          try {
            await raf.unlock();
          } catch (_) {}
        }
        try {
          await raf.close();
        } catch (_) {}
      }
      await Future<void>.delayed(delay);
      final next = delay.inMilliseconds * 2;
      delay = Duration(milliseconds: next > 100 ? 100 : next);
    }
  }

  Map<String, Object?>? _readRawLocked() {
    final file = _file;
    if (file == null) return null;
    if (!file.existsSync()) return <String, Object?>{};
    try {
      return _readRawSync(file);
    } catch (e) {
      logD('[prefs] arquivo inválido: $e');
      _quarantineCorruptSync();
      return null;
    }
  }

  Map<String, Object?> _readRawSync(File file) {
    final content = file.readAsStringSync();
    if (content.trim().isEmpty) return <String, Object?>{};
    final decoded = jsonDecode(content);
    if (decoded is! Map) {
      throw const FormatException('raiz não é um objeto JSON');
    }
    return decoded.map(
      (key, value) => MapEntry(key.toString(), value),
    );
  }

  void _refreshIfChangedSync() {
    final file = _file;
    if (file == null) return;
    if (!file.existsSync()) {
      if (_cache.isNotEmpty) _cache = <String, Object?>{};
      _cacheSignature = null;
      return;
    }
    final signature = _signature();
    if (signature != null && signature == _cacheSignature) return;
    try {
      final raw = _readRawSync(file);
      _cache = _logicalMap(raw);
      _cacheSignature = signature;
    } catch (e) {
      logD('[prefs] erro ao ler preferências: $e');
      _quarantineCorruptSync();
      _cache = <String, Object?>{};
      _cacheSignature = null;
    }
  }

  void _applyRaw(Map<String, Object?> raw) {
    _cache = _logicalMap(raw);
    _cacheSignature = _signature();
  }

  Map<String, Object?> _logicalMap(Map<String, Object?> raw) {
    final result = <String, Object?>{};
    for (final entry in raw.entries) {
      final key = entry.key.startsWith(_filePrefix)
          ? entry.key.substring(_filePrefix.length)
          : entry.key;
      result[key] = entry.value;
    }
    return result;
  }

  String _fileKey(String key) =>
      key.startsWith(_filePrefix) ? key : '$_filePrefix$key';

  Map<String, dynamic>? _decodeRemote(Object? value) {
    if (value is! String || value.isEmpty) return null;
    try {
      final decoded = jsonDecode(value);
      if (decoded is! Map) return null;
      return decoded.map(
        (key, item) => MapEntry(key.toString(), item),
      );
    } catch (e) {
      logD('[prefs] JSON de config inválido: $e');
      return null;
    }
  }

  Map<String, dynamic> _copyMap(Map<String, dynamic> value) => value.map(
        (key, item) => MapEntry(key.toString(), _copyValue(item)),
      );

  Object? _copyValue(Object? value) {
    if (value is Map) {
      return value.map(
        (key, item) => MapEntry(key.toString(), _copyValue(item)),
      );
    }
    if (value is List) return value.map(_copyValue).toList();
    return value;
  }

  String? _signature() {
    final file = _file;
    if (file == null || !file.existsSync()) return null;
    final stat = file.statSync();
    return '${stat.modified.microsecondsSinceEpoch}:${stat.size}';
  }

  Future<void> _writeAtomic(Map<String, Object?> raw) async {
    final file = _file!;
    final temp = File(
      '${file.path}.tmp-$pid-${DateTime.now().microsecondsSinceEpoch}',
    );
    final raf = await temp.open(mode: FileMode.write);
    try {
      await raf.writeString(jsonEncode(raw));
      await raf.flush();
    } finally {
      await raf.close();
    }
    try {
      await temp.rename(file.path);
    } catch (e) {
      try {
        await temp.copy(file.path);
        await temp.delete();
      } catch (_) {
        try {
          await temp.delete();
        } catch (_) {}
        rethrow;
      }
    }
  }

  void _removeStaleTemps() {
    final file = _file;
    if (file == null || !file.parent.existsSync()) return;
    final prefix = '${_basename(file.path)}.tmp-';
    final cutoff = DateTime.now().subtract(const Duration(hours: 1));
    try {
      for (final entity in file.parent.listSync(followLinks: false)) {
        if (entity is! File) continue;
        if (!_basename(entity.path).startsWith(prefix)) continue;
        try {
          if (entity.statSync().modified.isBefore(cutoff)) {
            entity.deleteSync();
          }
        } catch (_) {}
      }
    } catch (e) {
      logD('[prefs] falha ao limpar temporários: $e');
    }
  }

  void _quarantineCorruptSync() {
    final file = _file;
    if (file == null || !file.existsSync()) return;
    final stamp = DateTime.now()
        .toIso8601String()
        .replaceAll(':', '-')
        .replaceAll('.', '-');
    final backup = '${file.path}.corrupt-$stamp';
    try {
      file.renameSync(backup);
      logD('[prefs] arquivo corrompido movido para $backup');
    } catch (e) {
      logD('[prefs] falha ao mover arquivo corrompido: $e');
    }
  }

  String _basename(String path) {
    final index = path.lastIndexOf(Platform.pathSeparator);
    return index < 0 ? path : path.substring(index + 1);
  }
}
