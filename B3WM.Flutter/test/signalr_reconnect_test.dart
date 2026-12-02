import 'package:flutter_test/flutter_test.dart';
import 'package:b3wm_flutter/services/signalr_service.dart';

void main() {
  group('SignalRService.nextReconnectDelay', () {
    test('cresce exponencialmente a partir de 2s', () {
      expect(SignalRService.nextReconnectDelay(0), const Duration(seconds: 2));
      expect(SignalRService.nextReconnectDelay(1), const Duration(seconds: 4));
      expect(SignalRService.nextReconnectDelay(2), const Duration(seconds: 8));
      expect(SignalRService.nextReconnectDelay(3), const Duration(seconds: 16));
    });

    test('respeita o teto de 30s e tentativas inválidas', () {
      expect(SignalRService.nextReconnectDelay(4), const Duration(seconds: 30));
      expect(SignalRService.nextReconnectDelay(10), const Duration(seconds: 30));
      expect(SignalRService.nextReconnectDelay(-1), const Duration(seconds: 2));
    });
  });
}
