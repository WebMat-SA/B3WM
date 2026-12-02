import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:b3wm_flutter/services/file_preferences_backend.dart';

void main() {
  late Directory directory;
  late String filePath;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('b3wm_prefs_test_');
    filePath =
        '${directory.path}${Platform.pathSeparator}shared_preferences.json';
  });

  tearDown(() {
    try {
      directory.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('grava e lê chaves com múltiplas instâncias', () async {
    final first = FilePreferencesBackend(filePath: filePath);
    final second = FilePreferencesBackend(filePath: filePath);
    await first.init();
    await second.init();

    await first.setKey('b3wm_A', 1);
    await second.setKey('b3wm_B', 2);

    expect(first.readAll()['b3wm_A'], 1);
    expect(first.readAll()['b3wm_B'], 2);
    expect(second.readAll()['b3wm_A'], 1);
    expect(second.readAll()['b3wm_B'], 2);
  });

  test('mescla campos de config sem sobrescrever o outro lado', () async {
    final first = FilePreferencesBackend(filePath: filePath);
    final second = FilePreferencesBackend(filePath: filePath);
    await first.init();
    await second.init();

    final base = <String, dynamic>{'threshold': 250, 'opacity': 0.7};
    final localFirst = <String, dynamic>{'threshold': 600, 'opacity': 0.7};
    final localSecond = <String, dynamic>{'threshold': 250, 'opacity': 0.9};

    await first.mergeJsonKey('b3wm_Config_WINFUT', base, localFirst);
    await second.mergeJsonKey('b3wm_Config_WINFUT', base, localSecond);

    final raw = jsonDecode(File(filePath).readAsStringSync()) as Map;
    final merged =
        jsonDecode(raw['flutter.b3wm_Config_WINFUT'] as String) as Map;

    expect(merged['threshold'], 600);
    expect(merged['opacity'], 0.9);
  });

  test('mesmo campo alterado nas duas instâncias usa a última gravação',
      () async {
    final first = FilePreferencesBackend(filePath: filePath);
    final second = FilePreferencesBackend(filePath: filePath);
    await first.init();
    await second.init();

    final base = <String, dynamic>{'threshold': 250};
    final localFirst = <String, dynamic>{'threshold': 600};
    final localSecond = <String, dynamic>{'threshold': 700};

    await first.mergeJsonKey('b3wm_Config_WINFUT', base, localFirst);
    await second.mergeJsonKey('b3wm_Config_WINFUT', base, localSecond);

    final raw = jsonDecode(File(filePath).readAsStringSync()) as Map;
    final merged =
        jsonDecode(raw['flutter.b3wm_Config_WINFUT'] as String) as Map;

    expect(merged['threshold'], 700);
  });

  test('escritas concorrentes preservam ambas as chaves', () async {
    final first = FilePreferencesBackend(filePath: filePath);
    final second = FilePreferencesBackend(filePath: filePath);
    await first.init();
    await second.init();

    await Future.wait([
      first.setKey('b3wm_A', 1),
      second.setKey('b3wm_B', 2),
      first.setKey('b3wm_C', 3),
      second.setKey('b3wm_D', 4),
    ]);

    final raw = jsonDecode(File(filePath).readAsStringSync()) as Map;
    expect(raw['flutter.b3wm_A'], 1);
    expect(raw['flutter.b3wm_B'], 2);
    expect(raw['flutter.b3wm_C'], 3);
    expect(raw['flutter.b3wm_D'], 4);
  });

  test('arquivo corrompido é colocado em quarentena', () async {
    File(filePath).writeAsStringSync('{invalido');
    final backend = FilePreferencesBackend(filePath: filePath);
    await backend.init();

    expect(backend.readAll(), isEmpty);
    expect(
      directory
          .listSync()
          .whereType<File>()
          .any((file) => file.path.contains('.corrupt-')),
      isTrue,
    );
  });
}
