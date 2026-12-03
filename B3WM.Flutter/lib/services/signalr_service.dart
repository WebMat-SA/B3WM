import 'dart:async';
import 'package:signalr_core/signalr_core.dart' as signalr;
import '../models/bar_storage_item.dart';
import '../models/bubble_storage_item.dart';
import '../models/volume_level_storage_item.dart';
import '../models/structure_storage_item.dart';
import '../models/signal_event.dart';
import '../models/throttling_data.dart';
import '../models/extreme_storage_item.dart';
import '../models/vwap_history_point.dart';
import '../models/market_window.dart';
import 'api_service.dart';
import '../app_log.dart';

enum SignalRStatus { disconnected, connecting, connected, reconnecting }

class SignalRService {
  static const _baseReconnectDelayMs = 2000;
  static const _maxReconnectDelayMs = 30000;

  signalr.HubConnection? _hubConnection;
  final String _hubUrl;
  final ApiService _apiService;

  String? _symbol;
  int? _timeFrame;
  DateTime? _lastBarTime;
  DateTime? _lastBubbleTime;
  bool _started = false;
  bool _disposed = false;
  bool _restoring = false;
  int _reconnectAttempt = 0;
  Timer? _reconnectTimer;
  Future<void>? _connectInFlight;
  Future<void>? _missedBubblesInFlight;
  SignalRStatus _status = SignalRStatus.disconnected;

  bool get isConnected =>
      _status == SignalRStatus.connected &&
      _hubConnection?.state == signalr.HubConnectionState.connected;
  bool get isReconnecting =>
      _status == SignalRStatus.reconnecting ||
      _status == SignalRStatus.connecting;
  SignalRStatus get status => _status;
  bool get started => _started;

  /// Backoff exponencial (2s, 4s, 8s...) com teto de 30s.
  static Duration nextReconnectDelay(int attempt) {
    final exponent = attempt < 0 ? 0 : (attempt > 5 ? 5 : attempt);
    final ms = _baseReconnectDelayMs * (1 << exponent);
    return Duration(
        milliseconds: ms > _maxReconnectDelayMs ? _maxReconnectDelayMs : ms);
  }

  void Function(BarStorageItem)? onCloseBar;
  void Function(BubbleStorageItem)? onNewBubble;
  void Function(VolumeLevelStorageItem)? onVolumeUpdate;
  void Function(BarStorageItem)? onCurrentBar;

  /// Snapshot ao vivo da barra diária (TF 1440), que chega no mesmo payload
  /// do throttling — espelha o caminho da barra corrente intraday.
  void Function(BarStorageItem)? onDailyBar;
  void Function(StructureStorageItem)? onNewStructure;
  void Function(SignalEvent)? onSignal;
  void Function(ExtremeStorageItem)? onExtreme;
  void Function(List<BarStorageItem>)? onMissedBars;
  void Function(List<BubbleStorageItem>)? onMissedBubbles;
  void Function(VwapHistoryPoint)? onVwapUpdate;
  void Function(List<VwapHistoryPoint>)? onVwapHistory;

  /// Janela vigente (intraday + diário) empurrada pelo backend a cada
  /// fechamento de candle — o app não calcula mais o automode localmente.
  void Function(MarketWindow)? onMarketWindow;

  /// Disparado após qualquer reconexão (automática ou por retry próprio).
  /// O backend guarda o estado por conexão, então a tela precisa se
  /// re-registrar (ex.: `SetMarketWindowRequest`).
  void Function()? onConnectionRestored;

  /// Mudanças de estado para a UI (conectado/reconectando/desconectado).
  void Function(SignalRStatus)? onStateChanged;

  SignalRService({required String hubUrl, required ApiService apiService})
      : _hubUrl = hubUrl,
        _apiService = apiService;

  void _setStatus(SignalRStatus status) {
    if (_status == status) return;
    _status = status;
    if (!_disposed) onStateChanged?.call(status);
  }

  Future<void> startConnection(String symbol, int? timeFrame) async {
    final symbolChanged = _symbol != symbol;
    _symbol = symbol;
    _timeFrame = timeFrame;
    if (symbolChanged) {
      _lastBarTime = null;
      _lastBubbleTime = null;
    }
    _restoring = false;

    _started = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnectAttempt = 0;

    // Serializa com uma conexão em andamento para não vazar/sobrepor hubs.
    final inFlight = _connectInFlight;
    if (inFlight != null) {
      try {
        await inFlight;
      } catch (_) {}
    }
    _reconnectTimer?.cancel();
    _reconnectTimer = null;

    await _safeStopCurrentHub();
    await _connect();
  }

  Future<void> _connect() async {
    if (!_started || _disposed) return;
    if (_connectInFlight != null) return;
    final future = _connectInternal();
    _connectInFlight = future;
    try {
      await future;
    } finally {
      if (identical(_connectInFlight, future)) _connectInFlight = null;
    }
  }

  Future<void> _connectInternal() async {
    // Garante no máximo UMA conexão viva: se ainda houver uma conexão
    // corrente (ex.: timer de reconnect disparado após um stop intencional),
    // encerra antes de criar a nova. Sem isso sobravam sockets "zumbis"
    // recebendo os mesmos eventos e duplicando bubbles na tela.
    await _safeStopCurrentHub();

    _setStatus(SignalRStatus.connecting);

    final connection = signalr.HubConnectionBuilder()
        .withUrl(_hubUrl)
        .withAutomaticReconnect()
        .build();

    // Só a conexão corrente pode despachar eventos/estado. Conexões antigas
    // que ainda estejam fechando são ignoradas para não duplicar dados.
    bool isCurrent() => identical(_hubConnection, connection);

    connection.onreconnecting((Exception? error) {
      if (!isCurrent()) return;
      logD('[signalr] reconectando: $error');
      _setStatus(SignalRStatus.reconnecting);
    });

    connection.onreconnected((String? connectionId) async {
      if (!isCurrent()) return;
      logD('[signalr] reconectado: $connectionId');
      _reconnectAttempt = 0;
      _setStatus(SignalRStatus.connected);
      await _notifyRestored();
    });

    connection.onclose((Exception? error) {
      // Fechamento de conexão substituída/parada de propósito não deve
      // agendar um reconnect (era o que criava conexões paralelas).
      if (!isCurrent()) return;
      logD('[signalr] conexão encerrada: $error');
      _hubConnection = null;
      _scheduleReconnect();
    });

    connection.on('ReceiveOnCloseBar', (List<dynamic>? args) {
      if (isCurrent()) _handleCloseBar(args);
    });
    connection.on('ReceiveOnBubble', (List<dynamic>? args) {
      if (isCurrent()) _handleBubble(args);
    });
    connection.on('ReceiveOnStructure', (List<dynamic>? args) {
      if (isCurrent()) _handleStructure(args);
    });
    connection.on('ReceiveThrottlingData', (List<dynamic>? args) {
      if (isCurrent()) _handleThrottlingData(args);
    });
    connection.on('ReceiveOnSignal', (List<dynamic>? args) {
      if (isCurrent()) _handleSignal(args);
    });
    connection.on('ReceiveOnExtreme', (List<dynamic>? args) {
      if (isCurrent()) _handleExtreme(args);
    });
    connection.on('ReceiveVwapUpdate', (List<dynamic>? args) {
      if (isCurrent()) _handleVwapUpdate(args);
    });
    connection.on('ReceiveVwapHistory', (List<dynamic>? args) {
      if (isCurrent()) _handleVwapHistory(args);
    });
    connection.on('ReceiveOnMarketWindow', (List<dynamic>? args) {
      if (isCurrent()) _handleMarketWindow(args);
    });

    _hubConnection = connection;

    try {
      await connection.start();
      _reconnectAttempt = 0;
      _setStatus(SignalRStatus.connected);

      final wasRestoring = _restoring;
      _restoring = false;

      await _joinGroup();
      if (wasRestoring) {
        // Conexão recriada após onclose: repõe grupo, dados perdidos e
        // re-registra a janela de mercado no novo connectionId.
        await _notifyRestored(joinGroup: false);
      }
    } catch (e) {
      logD('[signalr] falha ao conectar: $e');
      if (identical(_hubConnection, connection)) _hubConnection = null;
      await _safeStopHub(connection);
      _scheduleReconnect();
    }
  }

  void _scheduleReconnect() {
    if (!_started || _disposed) return;
    if (_reconnectTimer != null) return;

    final delay = nextReconnectDelay(_reconnectAttempt);
    _reconnectAttempt++;
    _setStatus(SignalRStatus.reconnecting);
    logD('[signalr] tentativa $_reconnectAttempt em ${delay.inSeconds}s');
    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      _restoring = true;
      _connect();
    });
  }

  /// Reforça a conexão sem interromper um reconnect em andamento. Usado pelo
  /// watchdog como rede de segurança.
  Future<void> ensureConnected() async {
    if (!_started || _disposed) return;
    if (_status == SignalRStatus.connecting ||
        _status == SignalRStatus.reconnecting) {
      return;
    }
    final state = _hubConnection?.state;
    if (state == signalr.HubConnectionState.connected ||
        state == signalr.HubConnectionState.connecting ||
        state == signalr.HubConnectionState.reconnecting) {
      return;
    }
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _restoring = true;
    await _connect();
  }

  Future<void> _joinGroup() async {
    final connection = _hubConnection;
    if (connection == null || _symbol == null) return;
    try {
      await connection.invoke('JoinGroup', args: [_symbol!]);
    } catch (e) {
      logD('[signalr] JoinGroup falhou: $e');
    }
  }

  Future<void> _notifyRestored({bool joinGroup = true}) async {
    if (!isConnected) return;
    if (joinGroup) await _joinGroup();
    await _tryFetchMissedBars();
    await _tryFetchMissedBubbles();
    if (isConnected) onConnectionRestored?.call();
  }

  Future<void> _safeStopHub(signalr.HubConnection? connection) async {
    if (connection == null) return;
    try {
      await connection.stop();
    } catch (_) {}
  }

  Future<void> _safeStopCurrentHub() async {
    final connection = _hubConnection;
    _hubConnection = null;
    await _safeStopHub(connection);
  }

  Future<void> stopConnection() async {
    _started = false;
    _restoring = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnectAttempt = 0;
    await _safeStopCurrentHub();
    _setStatus(SignalRStatus.disconnected);
  }

  void _handleCloseBar(List<dynamic>? args) {
    if (args == null || args.isEmpty) return;
    final json = args[0] as Map<String, dynamic>;
    final bar = BarStorageItem.fromJson(json);
    _lastBarTime = bar.date;
    onCloseBar?.call(bar);
  }

  /// Cursor do último bubble conhecido. Só avança (nunca retrocede), para o
  /// `since` do reconnect não re-solicitar um lote já recebido.
  void _advanceBubbleTime(DateTime time) {
    if (_lastBubbleTime == null || time.isAfter(_lastBubbleTime!)) {
      _lastBubbleTime = time;
    }
  }

  /// Semeia o cursor de bubbles com o histórico já carregado pela tela.
  /// Evita refetch de um lote antigo na primeira reconexão.
  void seedBubbleCursor(DateTime? time) {
    if (time == null) return;
    _advanceBubbleTime(time);
  }

  void _handleBubble(List<dynamic>? args) {
    if (args == null || args.isEmpty) return;
    final json = args[0] as Map<String, dynamic>;
    final bubble = BubbleStorageItem.fromJson(json);
    _advanceBubbleTime(bubble.date);
    onNewBubble?.call(bubble);
  }

  void _handleStructure(List<dynamic>? args) {
    if (args == null || args.isEmpty) return;
    final json = args[0] as Map<String, dynamic>;
    final structure = StructureStorageItem.fromJson(json);
    onNewStructure?.call(structure);
  }

  void _handleThrottlingData(List<dynamic>? args) {
    if (args == null || args.isEmpty) return;
    final json = args[0] as Map<String, dynamic>;
    final data = ThrottlingData.fromJson(json);

    BarStorageItem? currentBar;
    VolumeLevelStorageItem? currentVolume;

    if (_timeFrame != null) {
      currentBar =
          data.candle.where((c) => c.timeFrame == _timeFrame).firstOrNull;
    }
    // A barra 1440 vinha no payload mas era descartada pelo filtro acima —
    // por isso o candle diário nunca atualizava como o 2min.
    final dailyBar = data.candle.where((c) => c.timeFrame == 1440).firstOrNull;
    currentVolume = data.volume;

    if (currentBar != null) {
      _lastBarTime = currentBar.date;
      onCurrentBar?.call(currentBar);
    }
    if (dailyBar != null) {
      onDailyBar?.call(dailyBar);
    }
    if (currentVolume != null) {
      onVolumeUpdate?.call(currentVolume);
    }
    // VWAP fonte única do servidor (throttling 4x/s): atualiza ponto do minuto.
    if (data.vwap != null) {
      onVwapUpdate?.call(data.vwap!);
    }
  }

  void _handleVwapUpdate(List<dynamic>? args) {
    if (args == null || args.isEmpty) return;
    try {
      final json = args[0] as Map<String, dynamic>;
      final point = VwapHistoryPoint.fromJson(json);
      onVwapUpdate?.call(point);
    } catch (e) {
      logD('Failed to parse VwapUpdate: $e');
    }
  }

  void _handleVwapHistory(List<dynamic>? args) {
    if (args == null || args.isEmpty) return;
    try {
      final list = (args[0] as List)
          .map((e) => VwapHistoryPoint.fromJson(e as Map<String, dynamic>))
          .toList();
      onVwapHistory?.call(list);
    } catch (e) {
      logD('Failed to parse VwapHistory: $e');
    }
  }

  void _handleMarketWindow(List<dynamic>? args) {
    if (args == null || args.isEmpty) return;
    try {
      final json = args[0] as Map<String, dynamic>;
      onMarketWindow?.call(MarketWindow.fromJson(json));
    } catch (e) {
      logD('Failed to parse MarketWindow: $e');
    }
  }

  /// Registra no backend o pedido de janela desta conexão (auto/manual da
  /// tela). O backend devolve a janela vigente e passa a empurrá-la via
  /// `ReceiveOnMarketWindow` no fechamento de candle.
  Future<MarketWindow?> subscribeMarketWindow({
    required String symbol,
    required int timeFrame,
    bool profileAuto = true,
    DateTime? profileFrom,
    DateTime? profileTo,
    DateTime? rangeFrom,
    DateTime? rangeTo,
    bool dailyAuto = true,
    DateTime? dailyFrom,
    DateTime? dailyTo,
  }) async {
    if (_hubConnection == null || !isConnected) return null;
    try {
      final result =
          await _hubConnection!.invoke('SetMarketWindowRequest', args: [
        {
          'symbol': symbol,
          'timeFrame': timeFrame,
          'profileAuto': profileAuto,
          'profileFrom': profileFrom?.toIso8601String(),
          'profileTo': profileTo?.toIso8601String(),
          'rangeFrom': rangeFrom?.toIso8601String(),
          'rangeTo': rangeTo?.toIso8601String(),
          'dailyAuto': dailyAuto,
          'dailyFrom': dailyFrom?.toIso8601String(),
          'dailyTo': dailyTo?.toIso8601String(),
        }
      ]);
      if (result is Map) {
        return MarketWindow.fromJson(Map<String, dynamic>.from(result));
      }
    } catch (e) {
      logD('Failed to subscribe MarketWindow: $e');
    }
    return null;
  }

  void _handleSignal(List<dynamic>? args) {
    if (args == null || args.isEmpty) return;
    final json = args[0] as Map<String, dynamic>;
    final signal = SignalEvent.fromJson(json);
    onSignal?.call(signal);
  }

  void _handleExtreme(List<dynamic>? args) {
    if (args == null || args.isEmpty) return;
    final json = args[0] as Map<String, dynamic>;
    final extreme = ExtremeStorageItem.fromJson(json);
    onExtreme?.call(extreme);
  }

  Future<void> _tryFetchMissedBars() async {
    if (_symbol == null || _timeFrame == null || _lastBarTime == null) return;
    try {
      final missed = await _apiService.getLiveBarsSince(
          _symbol!, _timeFrame!, _lastBarTime!);
      if (missed.isNotEmpty) {
        onMissedBars?.call(missed);
      }
    } catch (e) {
      logD('Failed to fetch missed bars: $e');
    }
  }

  Future<void> _tryFetchMissedBubbles() async {
    if (_symbol == null || _lastBubbleTime == null) return;
    // Single-flight: notificações de restauração concorrentes (auto-reconnect
    // + watchdog) não devem buscar o mesmo lote em paralelo.
    final inFlight = _missedBubblesInFlight;
    if (inFlight != null) {
      await inFlight;
      return;
    }
    final future = _fetchMissedBubbles();
    _missedBubblesInFlight = future;
    try {
      await future;
    } finally {
      if (identical(_missedBubblesInFlight, future)) {
        _missedBubblesInFlight = null;
      }
    }
  }

  Future<void> _fetchMissedBubbles() async {
    final symbol = _symbol;
    final since = _lastBubbleTime;
    if (symbol == null || since == null) return;
    try {
      final missed = await _apiService.getLiveBubblesSince(symbol, since);
      if (missed.isEmpty) return;
      onMissedBubbles?.call(missed);
      // Avança o cursor para o bubble mais recente do lote, senão a próxima
      // reconexão re-solicita e re-anexa exatamente o mesmo conjunto.
      var newest = missed.first.date;
      for (final b in missed) {
        if (b.date.isAfter(newest)) newest = b.date;
      }
      _advanceBubbleTime(newest);
    } catch (e) {
      logD('Failed to fetch missed bubbles: $e');
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    await stopConnection();
  }
}
