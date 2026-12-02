import 'package:flutter_test/flutter_test.dart';

import 'package:b3wm_flutter/services/json_merge.dart';

void main() {
  group('mergeJsonMaps', () {
    test('preserva campos remotos diferentes', () {
      final base = <String, dynamic>{'bubbleOpacity': 0.7, 'threshold': 250};
      final local = <String, dynamic>{'bubbleOpacity': 0.9, 'threshold': 250};
      final remote = <String, dynamic>{'bubbleOpacity': 0.7, 'threshold': 500};

      final merged = mergeJsonMaps(base, local, remote);

      expect(merged['bubbleOpacity'], 0.9);
      expect(merged['threshold'], 500);
    });

    test('mescla o bloco daily campo a campo', () {
      final base = <String, dynamic>{
        'daily': <String, dynamic>{'yZoom': 1.0, 'panelFraction': 0.3},
      };
      final local = <String, dynamic>{
        'daily': <String, dynamic>{'yZoom': 2.0, 'panelFraction': 0.3},
      };
      final remote = <String, dynamic>{
        'daily': <String, dynamic>{'yZoom': 1.0, 'panelFraction': 0.5},
      };

      final merged = mergeJsonMaps(base, local, remote);
      final daily = merged['daily'] as Map<String, dynamic>;

      expect(daily['yZoom'], 2.0);
      expect(daily['panelFraction'], 0.5);
    });

    test('remove chaves removidas localmente', () {
      final base = <String, dynamic>{
        'agentThresholds': <String, dynamic>{'3': 900, '39': 1000},
      };
      final local = <String, dynamic>{
        'agentThresholds': <String, dynamic>{'39': 1000},
      };
      final remote = <String, dynamic>{
        'agentThresholds': <String, dynamic>{'3': 900, '39': 1000},
      };

      final merged = mergeJsonMaps(base, local, remote);
      final thresholds = merged['agentThresholds'] as Map<String, dynamic>;

      expect(thresholds.containsKey('3'), isFalse);
      expect(thresholds['39'], 1000);
    });

    test('trata listas como campo atômico', () {
      final base = <String, dynamic>{
        'selectedAgents': <int>[1, 2],
      };
      final local = <String, dynamic>{
        'selectedAgents': <int>[1, 2, 3],
      };
      final remote = <String, dynamic>{
        'selectedAgents': <int>[1, 2, 4],
      };

      final merged = mergeJsonMaps(base, local, remote);

      expect(merged['selectedAgents'], <int>[1, 2, 3]);
    });

    test('mesmo campo alterado nas duas pontas usa o local', () {
      final base = <String, dynamic>{'threshold': 250};
      final local = <String, dynamic>{'threshold': 600};
      final remote = <String, dynamic>{'threshold': 700};

      final merged = mergeJsonMaps(base, local, remote);

      expect(merged['threshold'], 600);
    });

    test('preserva campos novos que só existem no remoto', () {
      final base = <String, dynamic>{'threshold': 250};
      final local = <String, dynamic>{'threshold': 600};
      final remote = <String, dynamic>{
        'threshold': 700,
        'newField': true,
      };

      final merged = mergeJsonMaps(base, local, remote);

      expect(merged['threshold'], 600);
      expect(merged['newField'], true);
    });
  });
}
