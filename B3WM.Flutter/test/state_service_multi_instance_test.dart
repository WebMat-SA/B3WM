import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:b3wm_flutter/models/symbol_config.dart';
import 'package:b3wm_flutter/services/api_service.dart';
import 'package:b3wm_flutter/services/audio_service.dart';
import 'package:b3wm_flutter/services/file_preferences_backend.dart';
import 'package:b3wm_flutter/services/preferences_service.dart';
import 'package:b3wm_flutter/services/signalr_service.dart';
import 'package:b3wm_flutter/services/state_service.dart';

class _NoopSignalRService extends SignalRService {
  _NoopSignalRService({required super.hubUrl, required super.apiService});

  @override
  Future<void> startConnection(String symbol, int? timeFrame) async {}

  @override
  Future<void> stopConnection() async {}
}

ApiService _stubApi() => ApiService(
      baseUrl: 'http://test.local',
      client: MockClient((request) async {
        final path = request.url.path;
        if (path.contains('GetVolume')) {
          return http.Response('null', 200);
        }
        if (path.contains('/GetStructure/')) {
          return http.Response(
            jsonEncode([
              {
                'date': DateTime.now().toIso8601String(),
                'symbol': 'WINFUT',
                'timeFrame': 2,
                'upBorder': 101000.0,
                'downBorder': 99000.0,
                'upAuxBorder': 102000.0,
                'downAuxBorder': 98000.0,
                'rangeUsed': 250.0,
              },
            ]),
            200,
          );
        }
        return http.Response('[]', 200);
      }),
    );

void main() {
  late Directory directory;
  late String filePath;
  final services = <StateService>[];

  setUp(() {
    directory = Directory.systemTemp.createTempSync('b3wm_state_multi_test_');
    filePath =
        '${directory.path}${Platform.pathSeparator}shared_preferences.json';
  });

  tearDown(() {
    for (final service in services) {
      service.reset();
    }
    services.clear();
    try {
      directory.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<PreferencesService> createPrefs() async {
    final prefs = PreferencesService(
      backend: FilePreferencesBackend(filePath: filePath),
    );
    await prefs.init();
    return prefs;
  }

  Future<StateService> createService() async {
    final api = _stubApi();
    final service = StateService(
      apiService: api,
      signalRService:
          _NoopSignalRService(hubUrl: 'http://test.local/hub', apiService: api),
      preferencesService: await createPrefs(),
      audioService: AudioService(),
    );
    services.add(service);
    await service.setSymbol('WINFUT');
    return service;
  }

  Future<void> seedConfig() async {
    final prefs = await createPrefs();
    final config = SymbolConfig.withDefaults('WINFUT')
      ..thresholdBubble = 250
      ..bubbleOpacity = 0.7;
    await prefs.setString('Config_WINFUT', jsonEncode(config.toJson()));
  }

  Map<String, dynamic> readConfig() {
    final raw = jsonDecode(File(filePath).readAsStringSync()) as Map;
    return jsonDecode(raw['flutter.b3wm_Config_WINFUT'] as String)
        as Map<String, dynamic>;
  }

  test('instância ociosa não sobrescreve alteração de outra', () async {
    await seedConfig();
    final first = await createService();
    final second = await createService();

    second.setBubbleOpacity(0.9);
    await second.flushConfigs();

    await first.flushConfigs();

    final config = readConfig();
    expect(config['bubbleOpacity'], 0.9);
    expect(config['thresholdBubble'], 250);
  });

  test('campos diferentes do mesmo símbolo sobrevivem', () async {
    await seedConfig();
    final first = await createService();
    final second = await createService();

    first.setThresholdBubble(600);
    await first.flushConfigs();

    second.setBubbleOpacity(0.9);
    await second.flushConfigs();

    final config = readConfig();
    expect(config['thresholdBubble'], 600);
    expect(config['bubbleOpacity'], 0.9);
  });

  test('mesmo campo usa a última instância que gravou', () async {
    await seedConfig();
    final first = await createService();
    final second = await createService();

    first.setThresholdBubble(600);
    await first.flushConfigs();

    second.setThresholdBubble(700);
    await second.flushConfigs();

    expect(readConfig()['thresholdBubble'], 700);
  });
}
