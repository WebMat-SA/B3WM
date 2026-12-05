import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import '../models/bar_storage_item.dart';
import '../models/config_backup.dart';
import '../models/bubble_storage_item.dart';
import '../models/volume_level.dart';
import '../models/volume_level_storage_item.dart';
import '../models/structure_storage_item.dart';
import '../models/structure_change_item.dart';
import '../models/symbol_config.dart' show DateRangeMode, SymbolConfig;
import '../models/daily_analysis_config.dart';
import '../models/defaults.dart';
import 'api_service.dart';
import 'strategy_service.dart';
import 'signalr_service.dart';
import 'preferences_service.dart';
import 'audio_service.dart';
import 'trading_service.dart';
import '../models/trade_models.dart';
import '../models/extreme_storage_item.dart';
import '../models/pivot_storage_item.dart';
import '../models/vwap_history_point.dart';
import '../models/market_window.dart';
import '../app_log.dart';

class StateService extends ChangeNotifier {
  final ApiService _apiService;
  final SignalRService _signalRService;
  final PreferencesService _preferencesService;
  final AudioService _audioService;
  final TradingApiService? _tradingApiService;

  StateService({
    required ApiService apiService,
    required SignalRService signalRService,
    required PreferencesService preferencesService,
    required AudioService audioService,
    TradingApiService? tradingApiService,
    StrategyService? strategyService,
  })  : _apiService = apiService,
        _signalRService = signalRService,
        _preferencesService = preferencesService,
        _audioService = audioService,
        _tradingApiService = tradingApiService,
        _strategyService = strategyService ?? StrategyService(),
        _ownsStrategyService = strategyService == null {
    _init();
  }

  // --- State ---
  String _symbol = '';
  String get symbol => _symbol;

  bool _isLoading = false;
  bool get isLoading => _isLoading;

  final int _throttlingDelayMs = 500;
  int get throttlingDelayMs => _throttlingDelayMs;

  List<BarStorageItem> _bars = [];
  List<BarStorageItem> get bars => _bars;

  List<BarStorageItem> get barsTimeFrameFilter =>
      _bars.where((b) => b.timeFrame == _currentConfig.timeFrame).toList()
        ..sort((a, b) => a.date.compareTo(b.date));

  BarStorageItem? _currentBar;
  BarStorageItem? get currentBar => _currentBar;

  List<BubbleStorageItem> _bubbles = [];
  List<BubbleStorageItem> get bubbles => _bubbles;

  List<VolumeLevel> _volumeLevels = [];
  List<VolumeLevel> get volumeLevels => _volumeLevels;

  List<VolumeLevel>? _filteredVolumeLevels;
  List<VolumeLevel>? get filteredVolumeLevels => _filteredVolumeLevels;

  bool _volumeFilterActive = false;
  bool get volumeFilterActive => _volumeFilterActive;

  List<StructureStorageItem> _structures = [];
  List<StructureStorageItem> get structures => _structures;

  List<StructureStorageItem> get structuresTimeFrameFilter => _structures
      .where(
          (s) => s.timeFrame == _currentConfig.timeFrame && s.symbol == _symbol)
      .toList();

  double? _lastUpBorder;
  double? _lastDownBorder;
  final List<StructureChangeItem> _structureChanges = [];
  List<StructureChangeItem> get structureChanges => _structureChanges;

  List<StructureChangeItem> get visibleStructureChanges => _structureChanges;

  List<PositionInfo> _positions = [];
  List<PositionInfo> get positions => _positions;

  List<OrderInfo> _orders = [];
  List<OrderInfo> get orders => _orders;

  /// Volume usado pelas ordens disparadas pelo gráfico. Espelha o campo de
  /// quantidade do painel de trading e é persistido entre aberturas.
  int _tradingVolume = 1;
  int get tradingVolume => _tradingVolume;
  void setTradingVolume(int value) {
    _tradingVolume = value < 1 ? 1 : value;
    _preferencesService.setInt('TradingVolume', _tradingVolume);
  }

  List<HistoryDeal> _history = [];
  List<HistoryDeal> get history => _history;

  /// Filtro "Hoje" do histórico de trades. Fica no StateService para o
  /// polling de background respeitar a mesma janela exibida pelo drawer e
  /// é persistido entre aberturas.
  bool _historyTodayOnly = true;
  bool get historyTodayOnly => _historyTodayOnly;

  /// Última aba aberta no drawer de configurações (0..7).
  int _drawerTabIndex = 0;
  int get drawerTabIndex => _drawerTabIndex;

  /// Última aba aberta no drawer de configurações do painel diário (0..3).
  int _dailyDrawerTabIndex = 0;
  int get dailyDrawerTabIndex => _dailyDrawerTabIndex;

  /// Strategy selecionada na aba de estratégias (nome estável do backend).
  String _selectedStrategy = '';
  String get selectedStrategy => _selectedStrategy;

  Timer? _tradingPollTimer;
  Timer? _tradingHistoryPollTimer;
  bool _tradingRefreshInFlight = false;
  bool _tradingHistoryRefreshInFlight = false;

  /// VWAP fonte única do servidor (histórico por minuto). O gráfico desenha
  /// apenas estes pontos — sem cálculo local.
  List<VwapHistoryPoint> _vwapHistory = [];
  List<VwapHistoryPoint> get vwapHistory => _vwapHistory;

  // --- Per-symbol configs ---
  final Map<String, SymbolConfig> _configs = {};

  SymbolConfig get _currentConfig =>
      _configs.putIfAbsent(_symbol, () => _loadConfigForSymbol(_symbol));

  int get timeFrame => _currentConfig.timeFrame;
  DateRangeMode get dateRangeMode => _currentConfig.dateRangeMode;
  int get lookbackDays => _currentConfig.lookbackDays;
  bool get bubbleVisible => _currentConfig.bubbleVisible;
  double get bubbleOpacity => _currentConfig.bubbleOpacity;
  double get bubbleSizeMin => _currentConfig.bubbleSizeMin;
  double get bubbleSizeMax => _currentConfig.bubbleSizeMax;
  int get thresholdBubble => _currentConfig.thresholdBubble;

  bool get profileVisible => _currentConfig.profileVisible;
  double get profileSizeH => _currentConfig.profileSizeH;
  double get profileSizeV => _currentConfig.profileSizeV;
  double get profileOpacity => _currentConfig.profileOpacity;
  bool get profileAutoByPriceStructure =>
      _currentConfig.profileAutoByPriceStructure;

  bool get structureVisible => _currentConfig.structureVisible;
  bool get structureAuxVisible => _currentConfig.structureAuxVisible;
  double get structureOpacity => _currentConfig.structureOpacity;

  /// Range INTRADAY (nunca o 1440: o diário vive em `dailyStructureRangeUpd`
  /// e trafega por rotas/histórico próprios).
  double get structureRangeUpd => _currentConfig.structureRangeUpd;

  /// Valor exibido no slider intraday. No modo ATR barra reflete o range
  /// efetivo do último candle do timeframe atual (somente leitura); no
  /// manual é o valor configurado.
  double get structureRangeUpdDisplay {
    if (_currentConfig.structureRangeMode ==
        Defaults.structureRangeModeAtrBar) {
      return _latestRangeUsed(_structures,
              timeFrame: _currentConfig.timeFrame) ??
          _currentConfig.structureRangeUpd;
    }
    return _currentConfig.structureRangeUpd;
  }

  /// Modo do range intraday: manual | atr_leg | atr_bar.
  String get structureRangeMode => _currentConfig.structureRangeMode;

  double? _latestRangeUsed(List<StructureStorageItem> structures,
      {required int timeFrame}) {
    double? latest;
    DateTime? latestDate;
    for (final s in structures) {
      if (s.symbol != _symbol || s.timeFrame != timeFrame) continue;
      final range = s.rangeUsed;
      if (range == null || range <= 0) continue;
      if (latestDate == null || s.date.isAfter(latestDate)) {
        latestDate = s.date;
        latest = range;
      }
    }
    return latest;
  }

  String get colorBuyer => _currentConfig.colorBuyer;
  String get colorSeller => _currentConfig.colorSeller;

  List<int> get selectedAgents => _currentConfig.selectedAgents;
  List<int> get knownAgents => _currentConfig.knownAgents;
  Map<int, int> get agentThresholds =>
      Map.unmodifiable(_currentConfig.agentThresholds);

  bool get bubbleAmountFilter => _currentConfig.bubbleAmountFilter;
  bool get bubbleAgentsFilter => _currentConfig.bubbleAgentsFilter;
  bool get bubbleSoundEnabled => _currentConfig.bubbleSoundEnabled;
  double get bubbleSoundVolume => _currentConfig.bubbleSoundVolume;

  bool get tradingHistoryVisible => _currentConfig.tradingHistoryVisible;
  bool get positionVisible => _currentConfig.positionVisible;
  bool get openOrdersVisible => _currentConfig.openOrdersVisible;

  /// Timeline ⓘ das estratégias no gráfico intraday (faixa inteira).
  /// Display puro (paridade com os outros *Visible): nunca trava com
  /// estratégia armada, persistido por símbolo em `Config_$symbol`.
  bool get strategyTimelineVisible => _currentConfig.strategyTimelineVisible;

  bool get tradingPanelVisible => _currentConfig.tradingPanelVisible;
  bool get tradingConfigExpanded => _currentConfig.tradingConfigExpanded;
  bool get tradingAccountExpanded => _currentConfig.tradingAccountExpanded;
  bool get tradingOrdersExpanded => _currentConfig.tradingOrdersExpanded;
  bool get tradingPositionsExpanded => _currentConfig.tradingPositionsExpanded;
  bool get tradingHistoryExpanded => _currentConfig.tradingHistoryExpanded;

  bool _isStructureUpdating = false;
  bool get isStructureUpdating => _isStructureUpdating;

  // Data-driven (not persisted config)
  final Set<int> _allBubbleAgents = {};

  /// Agentes visíveis no drawer: os do dia carregado mais os já conhecidos
  /// e/ou selecionados (persistidos), para a lista não "sumir" ao trocar de dia.
  /// `knownAgents` é o histórico de longo prazo por símbolo (já detectados).
  Set<int> get allBubbleAgents {
    if (_symbol.isEmpty) return _allBubbleAgents;
    return {
      ..._allBubbleAgents,
      ..._currentConfig.selectedAgents,
      ..._currentConfig.knownAgents,
    };
  }

  /// Limites únicos do zoom Y (preço) — Fase B-1.
  /// Unifica o clamp da roda (`MapFlowChart._handleScroll`), dos botões `−/+`
  /// e da API programática [setYZoom]. Faixa `0.3..10.0` = superset dos antigos
  /// `0.9..10.0` (roda) e `0.3..5.0` (setYZoom): nenhuma regressão de alcance.
  /// Persistido por símbolo e separado intraday/diário (`SymbolConfig.yZoom`
  /// vs `DailyAnalysisConfig.yZoom`): cada `MapFlowChart` mantém `_yZoom`
  /// local e espelha via `previewYZoom` (arrasto) + `commitYZoom` (fim do
  /// gesto), evitando contaminação 1D <> intraday por `notifyListeners`.
  static const double minYZoom = 0.3;
  static const double maxYZoom = 10.0;

  /// Zoom Y INTRADAY persistido por símbolo (`Config_$symbol` → `yZoom`).
  double get yZoom => _currentConfig.yZoom;

  /// Zoom Y DIÁRIO persistido por símbolo (`Config_$symbol` → `daily.yZoom`).
  double get dailyYZoom => _currentConfig.daily.yZoom;

  /// Ajuste imediato com persistência (uso programático / compat).
  /// O arrasto no label Y usa [previewYZoom] + [commitYZoom] para não
  /// gerar um write no disco por evento de drag.
  void setYZoom(double v, {bool isDaily = false}) {
    if (isDaily) {
      _currentConfig.daily.yZoom = v.clamp(minYZoom, maxYZoom);
    } else {
      _currentConfig.yZoom = v.clamp(minYZoom, maxYZoom);
    }
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  /// Preview durante o arrasto no label Y: atualiza a config em memória
  /// sem tocar o disco e sem `notifyListeners` (o repaint já acontece via
  /// `setState` local do `MapFlowChart`; notificar aqui reconstruiria a
  /// árvore inteira a cada evento de drag). O valor é persistido em
  /// [commitYZoom] ao fim do gesto.
  void previewYZoom(double v, {required bool isDaily}) {
    final clamped = v.clamp(minYZoom, maxYZoom);
    if (isDaily) {
      if (_currentConfig.daily.yZoom == clamped) return;
      _currentConfig.daily.yZoom = clamped;
    } else {
      if (_currentConfig.yZoom == clamped) return;
      _currentConfig.yZoom = clamped;
    }
  }

  /// Persiste o zoom Y atual (chamado ao fim do arrasto no label Y).
  /// Salva o `Config_$symbol` inteiro (cobre intraday + diário).
  Future<void> commitYZoom() => _saveConfigForSymbol(_symbol);

  /// Limites da escala X absoluta do `InteractiveViewer` (`m[0]`).
  /// Piso `0.001` mantém o limite abaixo do menor fit possível do canvas
  /// virtual, sem impedir que históricos densos caibam na viewport;
  /// teto `5.0` = teto do pinch/zoom X.
  static const double minXZoom = 0.001;
  static const double maxXZoom = 5.0;

  /// Zoom X INTRADAY persistido por símbolo (`Config_$symbol` → `xZoom`).
  /// `null` = auto-fit.
  double? get xZoom => _currentConfig.xZoom;

  /// Zoom X DIÁRIO persistido por símbolo (`Config_$symbol` → `daily.xZoom`).
  /// `null` = auto-fit.
  double? get dailyXZoom => _currentConfig.daily.xZoom;

  /// Posição do viewport INTRADAY (`panX`/`panY` do `Config_$symbol`).
  /// `null` = posição do auto-fit.
  double? get panX => _currentConfig.panX;
  double? get panY => _currentConfig.panY;

  /// Posição do viewport DIÁRIO (`daily.panX`/`daily.panY`).
  double? get dailyPanX => _currentConfig.daily.panX;
  double? get dailyPanY => _currentConfig.daily.panY;

  /// Ajuste imediato com persistência (uso programático e reset do gráfico).
  void setXZoom(double? v, {bool isDaily = false}) {
    final clamped = v?.clamp(minXZoom, maxXZoom).toDouble();
    if (isDaily) {
      _currentConfig.daily.xZoom = clamped;
    } else {
      _currentConfig.xZoom = clamped;
    }
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  /// Preview do viewport durante scroll/pinch/pan/arrasto-Y: atualiza escala
  /// e posição em memória sem tocar o disco e sem `notifyListeners` (a matriz
  /// já está aplicada no `TransformationController` local; notificar aqui
  /// reconstruiria a árvore inteira a cada evento). Retorna `true` se algo
  /// mudou. O chamador agenda [commitXZoom] com debounce (scroll não tem
  /// evento de fim) ou imediatamente (fim de gesto).
  bool previewViewport({
    required bool isDaily,
    required double scale,
    required double tx,
    required double ty,
  }) {
    if (!scale.isFinite || scale <= 0 || !tx.isFinite || !ty.isFinite) {
      return false;
    }
    final s = scale.clamp(minXZoom, maxXZoom).toDouble();
    if (isDaily) {
      final d = _currentConfig.daily;
      if (d.xZoom == s && d.panX == tx && d.panY == ty) return false;
      d.xZoom = s;
      d.panX = tx;
      d.panY = ty;
      return true;
    }
    final c = _currentConfig;
    if (c.xZoom == s && c.panX == tx && c.panY == ty) return false;
    c.xZoom = s;
    c.panX = tx;
    c.panY = ty;
    return true;
  }

  /// Reseta a vista do gráfico (botão ⟲ / Espaço) com persistência:
  /// Y volta a 1.0 e o viewport X/pan volta ao auto-fit (`null`).
  void resetChartView({required bool isDaily}) {
    if (isDaily) {
      final d = _currentConfig.daily;
      d.yZoom = 1.0;
      d.xZoom = null;
      d.panX = null;
      d.panY = null;
    } else {
      final c = _currentConfig;
      c.yZoom = 1.0;
      c.xZoom = null;
      c.panX = null;
      c.panY = null;
    }
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  /// Persiste o zoom X atual. Salva o `Config_$symbol` inteiro
  /// (cobre intraday + diário).
  Future<void> commitXZoom() => _saveConfigForSymbol(_symbol);

  bool get isConnected => _signalRService.isConnected;
  bool get isReconnecting => _signalRService.isReconnecting;

  // Config setters
  // Navegação (símbolo) NUNCA trava: só troca o que é exibido e recarregado
  // do servidor. Já o timeframe TRAVA com estratégia armada: a sessão usa a
  // foto do PLAY e trocar o TF no meio embaralha candles/estruturas da tela
  // com o que a estratégia avalia. Símbolo segue livre (só olhar outro
  // gráfico), inclusive com estratégia rodando (botão play superior).
  Future<void> setTimeFrame(int v) async {
    if (_guardLocked('setTimeFrame')) return;
    // Migração #12: 1D saiu do seletor principal (só intraday).
    if (v == 1440) v = 2;
    _currentConfig.timeFrame = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
    await loadData();
  }

  void setBubbleVisible(bool v) {
    _currentConfig.bubbleVisible = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setBubbleOpacity(double v) {
    _currentConfig.bubbleOpacity = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  /// Ajusta o Min/Max (px) mantendo `min <= max` e dentro de [5, 200].
  void setBubbleSizeMin(double v) {
    _currentConfig.bubbleSizeMin =
        v.clamp(SymbolConfig.bubbleSizePxMin, _currentConfig.bubbleSizeMax);
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setBubbleSizeMax(double v) {
    _currentConfig.bubbleSizeMax =
        v.clamp(_currentConfig.bubbleSizeMin, SymbolConfig.bubbleSizePxMax);
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setThresholdBubble(int v) {
    if (_guardLocked('setThresholdBubble')) return;
    _currentConfig.thresholdBubble = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setProfileVisible(bool v) {
    _currentConfig.profileVisible = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setProfileSizeH(double v) {
    _currentConfig.profileSizeH = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setProfileSizeV(double v) {
    _currentConfig.profileSizeV = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setProfileOpacity(double v) {
    _currentConfig.profileOpacity = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setProfileAutoByPriceStructure(bool v) {
    if (_guardLocked('setProfileAutoByPriceStructure')) return;
    _currentConfig.profileAutoByPriceStructure = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
    if (v) {
      // ignore: discarded_futures
      refreshMarketWindow();
      _applyStructureAutoFilter();
    } else {
      _applyVolumeFilter(0, barsTimeFrameFilter.length);
    }
  }

  void setStructureVisible(bool v) {
    _currentConfig.structureVisible = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setStructureAuxVisible(bool v) {
    _currentConfig.structureAuxVisible = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setStructureOpacity(double v) {
    _currentConfig.structureOpacity = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setStructureRangeUpd(double v) {
    if (_guardLocked('setStructureRangeUpd')) return;
    _currentConfig.structureRangeUpd = v;
    _isStructureUpdating = true;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  // --- Análise diária (issue #12): configs escopadas ao widget diário ---
  /// Range DIÁRIO (só 1440). Independente de [structureRangeUpd] (intraday).
  double get dailyStructureRangeUpd => _currentConfig.daily.structureRangeUpd;

  /// Valor exibido no slider diário. No modo ATR barra reflete o range
  /// efetivo do último candle 1440 (somente leitura); no manual é o valor
  /// configurado.
  double get dailyStructureRangeUpdDisplay {
    if (_currentConfig.daily.structureRangeMode ==
        Defaults.structureRangeModeAtrBar) {
      return _latestRangeUsed(_structures1440History, timeFrame: 1440) ??
          _currentConfig.daily.structureRangeUpd;
    }
    return _currentConfig.daily.structureRangeUpd;
  }

  /// Modo do range do 1440: manual | atr_leg | atr_bar.
  String get dailyStructureRangeMode => _currentConfig.daily.structureRangeMode;
  bool get dailyStructureVisible => _currentConfig.daily.structureVisible;
  bool get dailyStructureAuxVisible => _currentConfig.daily.structureAuxVisible;
  double get dailyStructureOpacity => _currentConfig.daily.structureOpacity;
  bool get dailyProfileVisible => _currentConfig.daily.profileVisible;
  bool get dailyProfileAutoByPriceStructure =>
      _currentConfig.daily.profileAutoByPriceStructure;
  double get dailyProfileSizeH => _currentConfig.daily.profileSizeH;
  double get dailyProfileSizeV => _currentConfig.daily.profileSizeV;
  double get dailyProfileOpacity => _currentConfig.daily.profileOpacity;
  bool get dailyPanelVisible => _currentConfig.daily.panelVisible;
  double get dailyPanelFraction => _currentConfig.daily.panelFraction;

  void setDailyPanelVisible(bool v) {
    _currentConfig.daily.panelVisible = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
    if (v) {
      loadDailyAll();
    } else {
      _stopDailyLiveRefresh();
    }
  }

  void setDailyPanelFraction(double v) {
    _currentConfig.daily.panelFraction = v.clamp(0.3, 0.7);
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  /// Preview durante o arrasto da divisória: atualiza a UI sem tocar o
  /// disco (evita uma rajada de writes por pixel arrastado). O valor é
  /// persistido em [commitDailyPanelFraction] ao fim do gesto.
  void previewDailyPanelFraction(double v) {
    _currentConfig.daily.panelFraction = v.clamp(0.3, 0.7);
    notifyListeners();
  }

  /// Persiste a fração atual (chamado ao fim do arrasto). Aguardado pelo
  /// chamador para que o valor sobreviva ao fechar o programa.
  Future<void> commitDailyPanelFraction() => _saveConfigForSymbol(_symbol);

  void setDailyStructureVisible(bool v) {
    _currentConfig.daily.structureVisible = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setDailyStructureAuxVisible(bool v) {
    _currentConfig.daily.structureAuxVisible = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setDailyStructureOpacity(double v) {
    _currentConfig.daily.structureOpacity = v.clamp(0.0, 1.0);
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setDailyProfileVisible(bool v) {
    _currentConfig.daily.profileVisible = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  /// Auto Mode do Volume 1D (paridade com o intraday): ligado = janela da
  /// última perna do 1440, recalculada a cada push de estrutura; desligado =
  /// janela manual do slider de período.
  void setDailyProfileAutoByPriceStructure(bool v) {
    if (_guardLocked('setDailyProfileAutoByPriceStructure')) return;
    _currentConfig.daily.profileAutoByPriceStructure = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
    if (v) {
      // ignore: discarded_futures
      refreshMarketWindow();
      _applyDailyStructureAutoFilter();
    } else {
      // Mantém a seleção vigente ao desligar o Auto Mode: reancora na janela
      // auto carregada em vez de jogar para o full histórico. Sem perfil
      // carregado (from/to nulos), cai no histórico completo.
      _loadDailyManualRange();
    }
  }

  void setDailyProfileSizeH(double v) {
    _currentConfig.daily.profileSizeH = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setDailyProfileSizeV(double v) {
    _currentConfig.daily.profileSizeV = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setDailyProfileOpacity(double v) {
    _currentConfig.daily.profileOpacity = v.clamp(0.0, 1.0);
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  // --- Filtro de período do Volume 1D (paridade com o intraday) ---
  // Índices sobre `_dailyBars` ordenados. Em auto-mode derivam da última
  // perna do 1440; em manual vêm do slider (só aplicados em onChangeEnd).
  int _dailyRangeStart = 0;
  int _dailyRangeEnd = 0;
  int get dailyRangeStart => _dailyRangeStart;
  int get dailyRangeEnd => _dailyRangeEnd;

  /// Aplica a janela manual do Volume 1D e recarrega perfil + topos juntos
  /// no mesmo from/to (paridade com `applyVolumeFilterAndSyncExtremes`).
  /// Chamado pelo slider diário em onChangeEnd (release do arrasto).
  Future<void> applyDailyVolumeFilterAndSyncExtremes(int start, int end) async {
    if (_guardLocked('applyDailyVolumeFilterAndSyncExtremes')) return;
    final count = _dailyBars.length;
    if (count == 0) return;
    _dailyRangeStart = start.clamp(0, count - 1);
    _dailyRangeEnd = end.clamp(_dailyRangeStart + 1, count);
    // Borda superior no último candle = "acompanhar novos candles".
    _currentConfig.daily.profileManualFollowLast = _dailyRangeEnd >= count;
    notifyListeners();
    final bars = List.of(_dailyBars)..sort((a, b) => a.date.compareTo(b.date));
    DateTime dayOnly(DateTime d) => DateTime(d.year, d.month, d.day);
    final from = dayOnly(bars[_dailyRangeStart].date);
    final lastIdx = (_dailyRangeEnd - 1).clamp(0, bars.length - 1);
    final to = dayOnly(bars[lastIdx].date);
    // Persiste a janela manual por data: índices deslocam quando o
    // histórico é recarregado (reabrir o splitter/reiniciar o app).
    _currentConfig.daily.profileManualFrom = from;
    _currentConfig.daily.profileManualTo = to;
    await _saveConfigForSymbol(_symbol);
    await loadDailyProfileAndExtremes(from: from, to: to);
  }

  /// Modo manual do Volume 1D ao (re)carregar o histórico: reancora a
  /// janela do usuário por DATA sobre as novas `_dailyBars` em vez de
  /// resetá-la para o full histórico. Sem janela salva (primeira vez),
  /// usa o histórico completo. Chamado por `loadDailyAll` e pelo Confirm
  /// da estrutura diária.
  Future<void> _loadDailyManualRange() async {
    final bars = List.of(_dailyBars)..sort((a, b) => a.date.compareTo(b.date));
    if (bars.isEmpty) {
      _dailyRangeStart = 0;
      _dailyRangeEnd = 0;
      await loadDailyProfileAndExtremes();
      return;
    }

    DateTime dayOnly(DateTime d) => DateTime(d.year, d.month, d.day);
    final from = _dailyProfileFrom ?? _currentConfig.daily.profileManualFrom;
    final to = _dailyProfileTo ?? _currentConfig.daily.profileManualTo;

    if (from == null || to == null) {
      _dailyRangeStart = 0;
      _dailyRangeEnd = bars.length;
      await loadDailyProfileAndExtremes();
      return;
    }

    final f = dayOnly(from);
    final t = dayOnly(to);
    var start = bars.length;
    for (var i = 0; i < bars.length; i++) {
      if (!dayOnly(bars[i].date).isBefore(f)) {
        start = i;
        break;
      }
    }
    var end = 0;
    for (var i = 0; i < bars.length; i++) {
      if (!dayOnly(bars[i].date).isAfter(t)) end = i + 1;
    }
    // A borda superior estava no último candle quando aplicada: acompanha
    // os candles diários que surgiram desde então.
    if (_currentConfig.daily.profileManualFollowLast) {
      end = bars.length;
    }
    if (start >= end) {
      // Janela fora do histórico recarregado (ex.: > 120 dias): full.
      _dailyRangeStart = 0;
      _dailyRangeEnd = bars.length;
      await loadDailyProfileAndExtremes();
      return;
    }

    _dailyRangeStart = start.clamp(0, bars.length - 1);
    _dailyRangeEnd = end.clamp(_dailyRangeStart + 1, bars.length);
    final actualFrom = dayOnly(bars[_dailyRangeStart].date);
    final actualTo = dayOnly(bars[_dailyRangeEnd - 1].date);
    _currentConfig.daily.profileManualFrom = actualFrom;
    _currentConfig.daily.profileManualTo = actualTo;
    await _saveConfigForSymbol(_symbol);
    await loadDailyProfileAndExtremes(from: actualFrom, to: actualTo);
  }

  /// Estende a janela manual 1D quando um novo candle diário aparece e o
  /// usuário ancorou a borda superior no último candle disponível (ver
  /// [DailyAnalysisConfig.profileManualFollowLast]). Recarrega perfil + topos
  /// com o novo `to`; não notifica (chamadores já notificam).
  void _maybeExtendDailyManualRange() {
    if (_isDailyLoading) return;
    if (_currentConfig.daily.profileAutoByPriceStructure) return;
    if (!_currentConfig.daily.profileManualFollowLast) return;
    final bars = List.of(_dailyBars)..sort((a, b) => a.date.compareTo(b.date));
    if (bars.isEmpty) return;
    final end = _dailyRangeEnd.clamp(0, bars.length);
    if (end <= 0) return;
    DateTime dayOnly(DateTime d) => DateTime(d.year, d.month, d.day);
    final lastIncluded = dayOnly(bars[end - 1].date);
    final newLast = dayOnly(bars[bars.length - 1].date);
    if (!newLast.isAfter(lastIncluded)) return;

    final start = _dailyRangeStart.clamp(0, bars.length - 1);
    _dailyRangeStart = start;
    _dailyRangeEnd = bars.length;
    final from = dayOnly(bars[start].date);
    _currentConfig.daily.profileManualFrom = from;
    _currentConfig.daily.profileManualTo = newLast;
    _saveConfigForSymbol(_symbol);
    // ignore: discarded_futures
    loadDailyProfileAndExtremes(from: from, to: newLast);
  }

  /// Auto Mode 1D: janela = última perna do 1440 resolvida pelo BACKEND
  /// (fonte única), recarregando perfil + topos. Sem o snapshot, usa o
  /// fallback de 60 dias de `resolveDailyWindow`.
  Future<void> _applyDailyStructureAutoFilter() async {
    final bars = List.of(_dailyBars)..sort((a, b) => a.date.compareTo(b.date));
    if (bars.isEmpty) return;
    final (from, to) = resolveDailyWindow();
    DateTime dayOnly(DateTime d) => DateTime(d.year, d.month, d.day);
    var start = 0;
    for (int i = bars.length - 1; i >= 0; i--) {
      if (!dayOnly(bars[i].date).isAfter(from)) {
        start = i;
        break;
      }
    }
    _dailyRangeStart = start.clamp(0, bars.length - 1);
    _dailyRangeEnd = bars.length;
    logD('[dailyAuto] apply from=$from to=$to '
        'idx=$_dailyRangeStart..$_dailyRangeEnd bars=${bars.length} '
        'hist=${_structures1440History.length}');
    notifyListeners();
    await loadDailyProfileAndExtremes(from: from, to: to);
  }

  bool _isDailyStructureUpdating = false;
  bool get isDailyStructureUpdating => _isDailyStructureUpdating;
  // Recálculo automático do Range 1D: dispara só ao terminar a mudança
  // (onChangeEnd do slider) ou após debounce parado — nunca por pixel.
  Timer? _dailyStructureDebounce;
  bool _isDailyStructureConfirmRunning = false;
  bool get isDailyStructureConfirmRunning => _isDailyStructureConfirmRunning;
  bool _dailyStructureConfirmPending = false;
  void setDailyStructureRangeUpd(double v) {
    if (_guardLocked('setDailyStructureRangeUpd')) return;
    _currentConfig.daily.structureRangeUpd = v;
    _isDailyStructureUpdating = true;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
    // Debounce: se o usuário parar com o slider pressionado, confirma
    // sozinho; ao soltar, o onChangeEnd confirma de imediato (cancela aqui).
    _dailyStructureDebounce?.cancel();
    _dailyStructureDebounce = Timer(const Duration(milliseconds: 900), () {
      scheduleDailyStructureConfirm();
    });
  }

  /// Agenda o recálculo diário: `immediate=true` (fim do gesto) cancela o
  /// debounce e confirma na hora; senão, confirma se há mudança pendente.
  void scheduleDailyStructureConfirm({bool immediate = false}) {
    if (immediate) _dailyStructureDebounce?.cancel();
    if (_symbol.isEmpty || !_isDailyStructureUpdating) return;
    // ignore: discarded_futures
    confirmStructureRangeUpdDaily();
  }

  // Alias de compatibilidade com a seção diária da issue #10.
  double get structureRangeUpdDaily => dailyStructureRangeUpd;
  void setStructureRangeUpdDaily(double v) => setDailyStructureRangeUpd(v);

  /// Confirma a distância diária: regenera só o 1440 no servidor, recarrega
  /// o histórico 1440 e refaz perfil + extremos diários na janela atual
  /// (a âncora pode mudar com a nova distância). Guarda anti-concorrência:
  /// regen com janela longa é caro — se já há um em voo, o novo valor vira
  /// "pendente" (mais recente vence) em vez de paralelizar.
  Future<void> confirmStructureRangeUpdDaily() async {
    if (_symbol.isEmpty) return;
    if (_isDailyStructureConfirmRunning) {
      _dailyStructureConfirmPending = true;
      return;
    }
    _dailyStructureDebounce?.cancel();
    _isDailyStructureConfirmRunning = true;
    _isDailyStructureUpdating = true;
    notifyListeners();
    try {
      await _apiService.setStructureDistanceForTimeFrame(
          _symbol, 1440, _currentConfig.daily.structureRangeUpd);
      await refreshDailyStructureHistory();
      _dailyExtremes = null;
      _dailyProfileLevels = [];
      _dailyPivot = null;
      // Nova distância pode mover a última perna: re-deriva a janela
      // (auto) ou mantém os índices manuais (clamp na carga).
      if (_currentConfig.daily.profileAutoByPriceStructure) {
        await _applyDailyStructureAutoFilter();
      } else {
        await _loadDailyManualRange();
      }
      await loadDailyPivot();
    } catch (e) {
      logD('[dailyStructure] confirm error: $e');
    } finally {
      _isDailyStructureConfirmRunning = false;
      // Sem pendência nova: mudança aplicada, limpa o flag (some o botão).
      // Com pendência: mantém o flag e roda de novo com o valor mais recente.
      if (_dailyStructureConfirmPending) {
        _dailyStructureConfirmPending = false;
        notifyListeners();
        await confirmStructureRangeUpdDaily();
      } else {
        _isDailyStructureUpdating = false;
        notifyListeners();
      }
    }
  }

  /// Troca o método do range 1D (manual | atr_leg | atr_bar), regenera o 1440
  /// no backend e refaz histórico/perfil/extremos/pivot diários.
  Future<void> setDailyStructureRangeMode(String mode) async {
    if (_guardLocked('setDailyStructureRangeMode')) return;
    final normalized = Defaults.normalizeStructureRangeMode(mode);
    final previous = _currentConfig.daily.structureRangeMode;
    if (previous == normalized || _isDailyStructureConfirmRunning) return;

    _currentConfig.daily.structureRangeMode = normalized;
    _isDailyStructureConfirmRunning = true;
    _isDailyStructureUpdating = true;
    notifyListeners();
    _saveConfigForSymbol(_symbol);

    try {
      await _apiService.setStructureModeForTimeFrame(_symbol, 1440, normalized);
      await refreshDailyStructureHistory();
      _dailyExtremes = null;
      _dailyProfileLevels = [];
      _dailyPivot = null;
      if (_currentConfig.daily.profileAutoByPriceStructure) {
        await _applyDailyStructureAutoFilter();
      } else {
        await _loadDailyManualRange();
      }
      await loadDailyPivot();
    } catch (e) {
      _currentConfig.daily.structureRangeMode = previous;
      _saveConfigForSymbol(_symbol);
      logD('[dailyStructureMode] error: $e');
    } finally {
      _isDailyStructureConfirmRunning = false;
      _isDailyStructureUpdating = false;
      notifyListeners();
    }
  }

  void setExtremeVisible(bool v) {
    _currentConfig.extremeVisible = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setExtremeOpacity(double v) {
    _currentConfig.extremeOpacity = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setExtremeNoiseSensitivity(double v) {
    if (_guardLocked('setExtremeNoiseSensitivity')) return;
    _currentConfig.extremeNoiseSensitivity = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
    _scheduleExtremeConfigSync();
  }

  void setExtremeMinimumProminence(double v) {
    if (_guardLocked('setExtremeMinimumProminence')) return;
    _currentConfig.extremeMinimumProminence = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
    _scheduleExtremeConfigSync();
  }

  void setExtremeTopColor(String v) {
    _currentConfig.extremeTopColor = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setExtremeValleyColor(String v) {
    _currentConfig.extremeValleyColor = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setExtremeIncludeDaily(bool v) {
    _currentConfig.extremeIncludeDaily = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
    if (v && _dailyExtremes == null && _symbol.isNotEmpty) {
      // ignore: discarded_futures
      loadDailyExtremes();
    }
  }

  // --- Análise diária: topos/vales (issue #12, escopados ao widget) ---
  bool get dailyExtremeVisible => _currentConfig.daily.extremeVisible;
  double get dailyExtremeOpacity => _currentConfig.daily.extremeOpacity;
  double get dailyExtremeNoiseSensitivity =>
      _currentConfig.daily.extremeNoiseSensitivity;
  double get dailyExtremeMinimumProminence =>
      _currentConfig.daily.extremeMinimumProminence;
  String get dailyExtremeTopColor => _currentConfig.daily.extremeTopColor;
  String get dailyExtremeValleyColor => _currentConfig.daily.extremeValleyColor;

  void setDailyExtremeTopColor(String v) {
    _currentConfig.daily.extremeTopColor = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setDailyExtremeValleyColor(String v) {
    _currentConfig.daily.extremeValleyColor = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setDailyExtremeVisible(bool v) {
    _currentConfig.daily.extremeVisible = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setDailyExtremeOpacity(double v) {
    _currentConfig.daily.extremeOpacity = v.clamp(0.0, 1.0);
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setDailyExtremeNoiseSensitivity(double v) {
    if (_guardLocked('setDailyExtremeNoiseSensitivity')) return;
    _currentConfig.daily.extremeNoiseSensitivity = v;
    _dailyExtremeConfigVersion++;
    if (_isDailyExtremeLoading) _dailyExtremeReloadPending = true;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
    _scheduleDailyExtremeConfigSync();
  }

  void setDailyExtremeMinimumProminence(double v) {
    if (_guardLocked('setDailyExtremeMinimumProminence')) return;
    _currentConfig.daily.extremeMinimumProminence = v;
    _dailyExtremeConfigVersion++;
    if (_isDailyExtremeLoading) _dailyExtremeReloadPending = true;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
    _scheduleDailyExtremeConfigSync();
  }

  // --- Pivot Tradicional diário (issue #14): só visible/opacity/lineCount ---
  bool get dailyPivotVisible => _currentConfig.daily.pivotVisible;
  double get dailyPivotOpacity => _currentConfig.daily.pivotOpacity;
  int get dailyPivotLineCount => _currentConfig.daily.pivotLineCount;

  void setDailyPivotVisible(bool v) {
    _currentConfig.daily.pivotVisible = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setDailyPivotOpacity(double v) {
    _currentConfig.daily.pivotOpacity = v.clamp(0.0, 1.0);
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setDailyPivotLineCount(int v) {
    if (_guardLocked('setDailyPivotLineCount')) return;
    v = v.clamp(2, 5);
    if (_currentConfig.daily.pivotLineCount == v) return;
    _currentConfig.daily.pivotLineCount = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
    _scheduleDailyPivotSync();
  }

  Timer? _dailyPivotSyncTimer;

  /// Debounce do lineCount 1D (paridade com `_scheduleDailyExtremeConfigSync`):
  /// recarrega o pivot ~800ms após parar de arrastar — sem botão Atualizar,
  /// mudou a config já aparece no gráfico.
  void _scheduleDailyPivotSync() {
    _dailyPivotSyncTimer?.cancel();
    _dailyPivotSyncTimer = Timer(const Duration(milliseconds: 800), () {
      // ignore: discarded_futures
      loadDailyPivot();
    });
  }

  Timer? _dailyExtremeConfigTimer;

  /// Debounce do Noise/Prominence 1D (paridade com `_scheduleExtremeConfigSync`
  /// do intraday): recarrega os topos na janela vigente ~800ms após parar de
  /// arrastar — sem botão Atualizar, a mudança já aparece no gráfico.
  void _scheduleDailyExtremeConfigSync() {
    _dailyExtremeConfigTimer?.cancel();
    _dailyExtremeConfigTimer = Timer(const Duration(milliseconds: 800), () {
      // ignore: discarded_futures
      loadDailyExtremes();
    });
  }

  void setVwapVisible(bool v) {
    _currentConfig.vwapVisible = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setVwapOpacity(double v) {
    _currentConfig.vwapOpacity = v.clamp(0.0, 1.0);
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setVwapColor(String v) {
    _currentConfig.vwapColor = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setColorBuyer(String v) {
    _currentConfig.colorBuyer = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setColorSeller(String v) {
    _currentConfig.colorSeller = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  /// Confirma o range INTRADAY: regenera só os timeframes < 1440 no
  /// servidor. Nunca toca no 1440 (que tem range próprio em
  /// `dailyStructureRangeUpd`); itens 1440 vindos na resposta são descartados.
  Future<void> confirmStructureRangeUpd() async {
    await setMinDistanceStructure(_currentConfig.structureRangeUpd);
    _isStructureUpdating = false;
    notifyListeners();
  }

  /// Troca o método do range intraday no backend e recarrega as estruturas.
  /// Componentes que dependem da estrutura (volume automode, chart, JEV)
  /// passam a consumir a série nova.
  Future<void> setStructureRangeMode(String mode) async {
    if (_guardLocked('setStructureRangeMode')) return;
    final normalized = Defaults.normalizeStructureRangeMode(mode);
    final previous = _currentConfig.structureRangeMode;
    if (previous == normalized) return;

    _currentConfig.structureRangeMode = normalized;
    _isStructureUpdating = true;
    notifyListeners();
    _saveConfigForSymbol(_symbol);

    try {
      // O endpoint troca o modo e regenera; a série canônica é relida pela
      // mesma rota do load normal (cobre multi-day e a data exibida).
      await _apiService.setStructureMode(_symbol, normalized);
      final structures = await _fetchStructures(_displayDate ?? DateTime.now(),
          allowRetry: true);
      if (structures.isEmpty) {
        logD(
            '[structureMode] $normalized sem estruturas; mantendo série anterior');
      } else {
        _structures = structures.where((s) => s.timeFrame != 1440).toList();
        _recomputeStructureChanges(_structures);
        logD('[structureMode] $normalized: ${_structures.length} estruturas, '
            'TFs=${_structures.map((s) => s.timeFrame).toSet()}');
      }
      await refreshMarketWindow();
      _applyStructureAutoFilter();
    } catch (e) {
      _currentConfig.structureRangeMode = previous;
      _saveConfigForSymbol(_symbol);
      logD('[structureMode] error: $e');
    } finally {
      _isStructureUpdating = false;
      notifyListeners();
    }
  }

  void setBubbleAmountFilter(bool v) {
    if (_guardLocked('setBubbleAmountFilter')) return;
    _currentConfig.bubbleAmountFilter = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setBubbleAgentsFilter(bool v) {
    if (_guardLocked('setBubbleAgentsFilter')) return;
    _currentConfig.bubbleAgentsFilter = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setBubbleSoundEnabled(bool v) {
    _currentConfig.bubbleSoundEnabled = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setBubbleSoundVolume(double v) {
    _currentConfig.bubbleSoundVolume = v.clamp(0.0, 1.0);
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setTradingHistoryVisible(bool v) {
    _currentConfig.tradingHistoryVisible = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setPositionVisible(bool v) {
    _currentConfig.positionVisible = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setOpenOrdersVisible(bool v) {
    _currentConfig.openOrdersVisible = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setStrategyTimelineVisible(bool v) {
    _currentConfig.strategyTimelineVisible = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setTradingPanelVisible(bool v) {
    _currentConfig.tradingPanelVisible = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setTradingConfigExpanded(bool v) {
    _currentConfig.tradingConfigExpanded = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setTradingAccountExpanded(bool v) {
    _currentConfig.tradingAccountExpanded = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setTradingOrdersExpanded(bool v) {
    _currentConfig.tradingOrdersExpanded = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setTradingPositionsExpanded(bool v) {
    _currentConfig.tradingPositionsExpanded = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setTradingHistoryExpanded(bool v) {
    _currentConfig.tradingHistoryExpanded = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  /// Mantido por compat (backups/JSONs antigos). UI da aba Período removida
  /// (issue #18): o fluxo é sempre intraday + histórico incremental via
  /// [loadPreviousHistory]. O modo multiDay segue carregável se vier do disco.
  Future<void> setDateRangeMode(DateRangeMode mode) async {
    if (_guardLocked('setDateRangeMode')) return;
    if (_currentConfig.dateRangeMode == mode) return;
    _currentConfig.dateRangeMode = mode;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
    await loadData();
  }

  Future<void> setLookbackDays(int days) async {
    if (_guardLocked('setLookbackDays')) return;
    final clamped = days.clamp(1, 30);
    if (_currentConfig.lookbackDays == clamped) return;
    _currentConfig.lookbackDays = clamped;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
    if (_currentConfig.dateRangeMode == DateRangeMode.multiDay) {
      await loadData();
    }
  }

  // --- Extreme detection ---
  bool get extremeVisible => _currentConfig.extremeVisible;
  double get extremeOpacity => _currentConfig.extremeOpacity;
  double get extremeNoiseSensitivity => _currentConfig.extremeNoiseSensitivity;
  double get extremeMinimumProminence =>
      _currentConfig.extremeMinimumProminence;
  String get extremeTopColor => _currentConfig.extremeTopColor;
  String get extremeValleyColor => _currentConfig.extremeValleyColor;
  bool get extremeIncludeDaily => _currentConfig.extremeIncludeDaily;

  // --- Pivot Tradicional intraday (issue #14): só visible/opacity/lineCount ---
  bool get pivotVisible => _currentConfig.pivotVisible;
  double get pivotOpacity => _currentConfig.pivotOpacity;
  int get pivotLineCount => _currentConfig.pivotLineCount;

  void setPivotVisible(bool v) {
    _currentConfig.pivotVisible = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setPivotOpacity(double v) {
    _currentConfig.pivotOpacity = v.clamp(0.0, 1.0);
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setPivotLineCount(int v) {
    if (_guardLocked('setPivotLineCount')) return;
    v = v.clamp(2, 5);
    if (_currentConfig.pivotLineCount == v) return;
    _currentConfig.pivotLineCount = v;
    notifyListeners();
    _saveConfigForSymbol(_symbol);
    _schedulePivotIntradaySync();
  }

  Timer? _pivotIntradaySyncTimer;

  /// Debounce do lineCount intraday (paridade com `_scheduleDailyExtremeConfigSync`):
  /// recarrega o pivot ~800ms após parar de arrastar — sem botão Atualizar,
  /// mudou a config já aparece no gráfico.
  void _schedulePivotIntradaySync() {
    _pivotIntradaySyncTimer?.cancel();
    _pivotIntradaySyncTimer = Timer(const Duration(milliseconds: 800), () {
      // ignore: discarded_futures
      loadPivotIntraday();
    });
  }

  // --- VWAP ---
  bool get vwapVisible => _currentConfig.vwapVisible;
  double get vwapOpacity => _currentConfig.vwapOpacity;
  String get vwapColor => _currentConfig.vwapColor;

  /// Data efetiva em exibição (dia carregado no gráfico).
  DateTime? _displayDate;
  DateTime? get displayDate => _displayDate;

  /// Tela toda para rodar estratégias: o SymbolConfig vigente serializado,
  /// mesmo schema do export da aba Backup.
  Map<String, dynamic> get currentScreenConfig => _currentConfig.toJson();

  /// Trava de filtros com estratégia armada (rodar estratégias, issues #22/#38):
  /// o lock acompanha o escopo da config mutável — hoje o `SymbolConfig` é por
  /// símbolo, então sessões de WINFUT não travam a tela de WDOFUT. Enquanto
  /// houver sessão ativa NO SÍMBOLO ATUAL, só os setters funcionais/de filtro
  /// recusam mudanças (PLAY congela a foto; para alterar: PAUSE/STOP, edita,
  /// PLAY de novo). Travam: threshold/agents/filtros de bubble, auto-mode e
  /// janela de volume, range de estrutura, noise/prominence, lineCount de
  /// pivot e dateRange/lookback.
  /// Nunca travam (só display local, sem cadeado): visibilidade (*Visible),
  /// opacidade (*Opacity), tamanho visual (*Size), cores, layout/expansão
  /// (panelFraction, trading*Expanded), som (setBubbleSound*), navegação de
  /// símbolo (setSymbol), opacidade do overlay e olho por sessão.
  ///
  /// O lock é derivado de [_strategySessions] (fonte única), nunca de um
  /// booleano paralelo: pausar/parar destrava o símbolo automaticamente.
  Set<String> get lockedSymbols => _strategySessions
      .where((s) => !s.paused && s.symbol.isNotEmpty)
      .map((s) => s.symbol.toUpperCase())
      .toSet();

  bool isSymbolLocked(String symbol) =>
      symbol.isNotEmpty && lockedSymbols.contains(symbol.toUpperCase());

  /// Lock da tela atual (config é por símbolo; strategy/TF não a dividem).
  bool get configLocked => isSymbolLocked(_symbol);

  /// Indicador global de execução (não usar para travar config: a config é
  /// por símbolo — use [configLocked]).
  bool get strategiesArmed => lockedSymbols.isNotEmpty;

  /// Identidade das sessões ativas, independente do lock de config.
  /// Permite o mesmo símbolo em TFs/strategies diferentes no futuro e serve
  /// para bloquear apenas PLAY duplicado exato.
  Set<({String strategy, String symbol, int timeFrame})>
      get activeSessionKeys => _strategySessions
          .where((s) => !s.paused)
          .map((s) => (
                strategy: s.strategy,
                symbol: s.symbol.toUpperCase(),
                timeFrame: s.triggerTimeFrame,
              ))
          .toSet();

  bool hasActiveSession({
    required String strategy,
    required String symbol,
    required int timeFrame,
  }) =>
      activeSessionKeys.contains((
        strategy: strategy,
        symbol: symbol.toUpperCase(),
        timeFrame: timeFrame,
      ));

  bool _guardLocked(String what) {
    if (!configLocked) return false;
    logD('[lock] $what bloqueado em $_symbol: pause a estratégia para alterar');
    return true;
  }

  // --- Sessões de estratégia (fonte única p/ aba + overlay do gráfico) ---
  // Poll compartilhado de 10s (gatilho típico é 2min); liga sob demanda e
  // fica ligado pelo tempo de vida do app. Aba e overlay consomem daqui.
  final StrategyService _strategyService;
  final bool _ownsStrategyService;
  List<StrategySession> _strategySessions = [];
  List<StrategySession> get strategySessions => _strategySessions;
  Timer? _strategyPollTimer;

  Future<void> refreshStrategySessions() async {
    try {
      _strategySessions = await _strategyService.state();
      // Histórico dos dias na tela (não bloqueia o refresh).
      // ignore: discarded_futures
      ensureStrategyHistoryFor(_loadedBarDays);
      notifyListeners();
    } catch (e) {
      logD('[strategy] refresh sessions error: $e');
    }
  }

  /// Trigger manual da sessão (botão direito na bubble do gráfico).
  /// Reenvia a consulta e atualiza sessões/timeline ao concluir.
  Future<String?> triggerStrategyManually(
      String sessionId, BubbleStorageItem bubble) async {
    final status = await _strategyService.manualTrigger(sessionId, bubble);
    if (status != null) await refreshStrategySessions();
    return status;
  }

  void ensureStrategyPolling() {
    if (_strategyPollTimer != null) return;
    _strategyPollTimer = Timer.periodic(
        const Duration(seconds: 10), (_) => refreshStrategySessions());
    refreshStrategySessions();
  }

  void _stopStrategyPolling() {
    _strategyPollTimer?.cancel();
    _strategyPollTimer = null;
  }

  // --- Timeline de estratégias (faixa ⓘ sob o gráfico, sync com X) ---
  // Logs persistidos por dia (`GET api/Strategy/Log`), com cache por
  // símbolo+dia. O vivo (State) vem em refreshStrategySessions; o histórico
  // acompanha os dias carregados no gráfico (botão ← via _prependHistoryRange).
  final Map<String, List<StrategyLogDay>> _strategyLogCache = {};

  String _strategyLogKey(String symbol, DateTime day) =>
      '$symbol|${day.year.toString().padLeft(4, '0')}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';

  /// Itens com At do símbolo atual: histórico (Log/dia) + sessões vivas
  /// (State), sem duplicar (chave At|kind|side|action). Compat: item sem At
  /// (backend antigo) usa dia-base + Time — o bucket do candle só precisa
  /// de precisão de minuto.
  List<StrategyTimelineItem> get strategyTimelineItems {
    final out = <StrategyTimelineItem>[];
    final seen = <String>{};
    void add(StrategyTimelineItem t) {
      final k = '${t.at.toIso8601String()}|${t.kind}|${t.side}|${t.action}';
      if (seen.add(k)) out.add(t);
    }

    DateTime? fallbackAt(DateTime? baseDay, String hhmm) {
      if (baseDay == null) return null;
      final parts = hhmm.split(':');
      if (parts.length < 2) return null;
      final h = int.tryParse(parts[0]);
      final m = int.tryParse(parts[1]);
      if (h == null || m == null) return null;
      // Dia-base em parede BRT + Time como escrito; absoluto p/ b3Wall
      // recuperar em qualquer fuso.
      final w = b3Wall(baseDay);
      return DateTime.utc(w.year, w.month, w.day, h, m)
          .add(const Duration(hours: 3));
    }

    final days = _strategyLogCache.keys
        .where((k) => k.startsWith('$_symbol|'))
        .toList()
      ..sort();
    for (final k in days) {
      for (final log in _strategyLogCache[k]!) {
        if (log.symbol != _symbol) continue;
        for (final d in log.decisions) {
          final at = d.at ?? fallbackAt(log.date, d.time);
          if (at == null) continue;
          add(StrategyTimelineItem.fromDecision(d, at: at));
        }
      }
    }
    for (final s in _strategySessions) {
      if (s.symbol != _symbol && _symbol.isNotEmpty) continue;
      for (final d in s.reportItems) {
        final at = d.at ?? fallbackAt(_displayDate, d.time);
        if (at == null) continue;
        add(StrategyTimelineItem.fromDecision(d, at: at));
      }
    }
    out.sort((a, b) => a.at.compareTo(b.at));
    return out;
  }

  /// Busca os logs dos dias ainda sem cache (fire-and-forget; avisa ao chegar).
  /// O dia atual é SEMPRE recarregado (o backend faz merge a cada persist —
  /// cache fixo escondia restaurações e novas decisões até reiniciar o app);
  /// dias passados são imutáveis e ficam no cache.
  Future<void> ensureStrategyHistoryFor(Set<DateTime> days) async {
    if (_symbol.isEmpty || days.isEmpty) return;
    // Poda de outro símbolo (troca de ativo não recarrega a tela do zero).
    _strategyLogCache.removeWhere((k, _) => !k.startsWith('$_symbol|'));
    final now = DateTime.now();
    final todayKey =
        _strategyLogKey(_symbol, DateTime(now.year, now.month, now.day));
    var fetched = false;
    for (final d in days) {
      final day = DateTime(d.year, d.month, d.day);
      final k = _strategyLogKey(_symbol, day);
      if (k != todayKey && _strategyLogCache.containsKey(k)) continue;
      try {
        _strategyLogCache[k] = await _strategyService.log(_symbol, day);
        fetched = true;
      } catch (e) {
        logD('[strategy] history $k error: $e');
      }
    }
    if (fetched) notifyListeners();
  }

  Set<DateTime> get _loadedBarDays => {
        for (final b in barsTimeFrameFilter)
          DateTime(b.date.year, b.date.month, b.date.day),
      };

  /// Range de datas carregado (para modo multi-day / histórico incremental)
  DateTime? _rangeStartDate;
  DateTime? get rangeStartDate => _rangeStartDate;
  DateTime? _rangeEndDate;
  DateTime? get rangeEndDate => _rangeEndDate;

  /// Histórico incremental (issue #18): botão ← inferior-esquerdo.
  bool _isLoadingHistory = false;
  bool get isLoadingHistory => _isLoadingHistory;
  bool _hasMoreHistory = true;
  bool get hasMoreHistory => _hasMoreHistory;
  String? _historyError;
  String? get historyError => _historyError;

  ExtremeStorageItem? _extremes;
  ExtremeStorageItem? get extremes => _extremes;

  // Análise diária (issue #12): estado isolado do fluxo ao vivo/intraday.
  // Nunca é escrito por SignalR — só pelos loaders diários (lazy, ao abrir
  // o widget). Fonte do perfil: GetDailyProfile (agregado do backend).
  ExtremeStorageItem? _dailyExtremes;
  ExtremeStorageItem? get dailyExtremes => _dailyExtremes;
  bool _isDailyExtremeLoading = false;
  bool get isDailyExtremeLoading => _isDailyExtremeLoading;
  // Coalescência do recálculo 1D: se uma carga já está em voo, o pedido mais
  // recente vence e é reexecutado ao terminar (nunca é descartado).
  int _dailyExtremeConfigVersion = 0;
  bool _dailyExtremeReloadPending = false;
  DateTime? _pendingDailyExtremeFrom;
  DateTime? _pendingDailyExtremeTo;
  DateTime? _dailyExtremeFrom;
  DateTime? get dailyExtremeFrom => _dailyExtremeFrom;
  DateTime? _dailyExtremeTo;
  DateTime? get dailyExtremeTo => _dailyExtremeTo;

  // Pivot Tradicional (issue #14): snapshots estáticos do dia atual/último
  // pregão. Intraday usa fonte D-1, daily usa semana anterior (fiel ao
  // Profit). Isolados do fluxo ao vivo/SignalR, como os extremos diários.
  PivotStorageItem? _pivotIntraday;
  PivotStorageItem? get pivotIntraday => _pivotIntraday;
  bool _isPivotIntradayLoading = false;
  bool get isPivotIntradayLoading => _isPivotIntradayLoading;

  PivotStorageItem? _dailyPivot;
  PivotStorageItem? get dailyPivot => _dailyPivot;
  bool _isDailyPivotLoading = false;
  bool get isDailyPivotLoading => _isDailyPivotLoading;

  /// Histórico de estruturas 1440 (90 dias) — linhas do chart diário.
  /// Lista separada para não poluir a aba Estruturas.
  List<StructureStorageItem> _structures1440History = [];
  List<StructureStorageItem> get structures1440History =>
      List.unmodifiable(_structures1440History);

  /// Viradas de estrutura do 1440 (mais recentes primeiro, máx. 100).
  List<StructureChangeItem> get dailyStructureChanges {
    final daily = _structures1440History
        .where((s) => s.symbol == _symbol && s.timeFrame == 1440)
        .toList()
      ..sort((a, b) => a.date.compareTo(b.date));
    final changes = <StructureChangeItem>[];
    for (var i = 1; i < daily.length; i++) {
      final prev = daily[i - 1];
      final curr = daily[i];
      if (curr.upBorder != prev.upBorder) {
        changes.add(StructureChangeItem(
          date: curr.date,
          isUp: true,
          oldValue: prev.upBorder,
          newValue: curr.upBorder,
        ));
      }
      if (curr.downBorder != prev.downBorder) {
        changes.add(StructureChangeItem(
          date: curr.date,
          isUp: false,
          oldValue: prev.downBorder,
          newValue: curr.downBorder,
        ));
      }
    }
    return changes.reversed.take(100).toList();
  }

  /// Candles diários (TF 1440) do widget — fonte do chart 1D.
  List<BarStorageItem> _dailyBars = [];
  List<BarStorageItem> get dailyBars => List.unmodifiable(_dailyBars);
  bool _isDailyLoading = false;
  bool get isDailyLoading => _isDailyLoading;

  /// Níveis do Volume Profile diário (GetDailyProfile, fonte 100% diária).
  List<VolumeLevel> _dailyProfileLevels = [];
  List<VolumeLevel> get dailyProfileLevels =>
      List.unmodifiable(_dailyProfileLevels);
  bool _isDailyProfileLoading = false;
  bool get isDailyProfileLoading => _isDailyProfileLoading;
  DateTime? _dailyProfileFrom;
  DateTime? get dailyProfileFrom => _dailyProfileFrom;
  DateTime? _dailyProfileTo;
  DateTime? get dailyProfileTo => _dailyProfileTo;

  /// Mantém a barra diária de hoje viva em tempo real: reagrega o OHLCV a
  /// partir do intraday mais fino disponível, para que o last price do
  /// split diário ande junto com o gráfico principal. Não notifica —
  /// todos os chamadores já notificam em seguida.
  void _refreshTodayDailyBar() {
    if (_dailyBars.isEmpty || _symbol.isEmpty) return;
    final now = DateTime.now();
    bool sameDay(DateTime d) =>
        d.year == now.year && d.month == now.month && d.day == now.day;
    final todays = _bars.where((b) => sameDay(b.date)).toList();
    if (todays.isEmpty) return;
    // _bars contém todos os timeframes do dia: usa só o mais fino para
    // não somar o volume múltiplas vezes.
    final tf = todays.map((b) => b.timeFrame).reduce(min);
    final bars = todays.where((b) => b.timeFrame == tf).toList()
      ..sort((a, b) => a.date.compareTo(b.date));
    if (bars.isEmpty) return;
    final live = BarStorageItem(
      date: DateTime(now.year, now.month, now.day),
      symbol: _symbol,
      timeFrame: 1440,
      open: bars.first.open,
      high: bars.map((b) => b.high).reduce(max),
      low: bars.map((b) => b.low).reduce(min),
      close: bars.last.close,
      volume: bars.fold<int>(0, (p, b) => p + b.volume),
    );
    final idx = _dailyBars.indexWhere((b) => sameDay(b.date));
    if (idx >= 0) {
      _dailyBars[idx] = live;
    } else {
      _dailyBars.add(live);
      _dailyBars.sort((a, b) => a.date.compareTo(b.date));
      _maybeExtendDailyManualRange();
    }
  }

  /// Recarrega o histórico 1440 com a distância diária atual.
  Future<void> refreshDailyStructureHistory() async {
    if (_symbol.isEmpty) return;
    await _reconcileDailyStructureMode();
    try {
      final hist = await _apiService.getStructureHistory(
          _symbol, 1440, _currentConfig.daily.structureRangeUpd,
          days: 90);
      hist.sort((a, b) => a.date.compareTo(b.date));
      _structures1440History = hist;
      logD(
          '[dailyStructure] history 1440 count=${hist.length} dist=${_currentConfig.daily.structureRangeUpd}');
    } catch (e) {
      logD('[dailyStructure] history error: $e');
    }
  }

  Timer? _extremeConfigTimer;
  Timer? _extremePeriodTimer;
  DateTime? _lastExtremeFrom;
  DateTime? _lastExtremeTo;

  /// Filtra snapshots que não correspondem ao dia exibido: o broadcast ao vivo
  /// (dia atual do servidor) não pode sobrescrever os extremos de uma data
  /// histórica, e vice-versa.
  void _handleExtreme(ExtremeStorageItem data) {
    if (data.symbol.isNotEmpty && data.symbol != _symbol) {
      logD('[extremes] reject symbol=${data.symbol} != $_symbol');
      return;
    }
    final d = data.date;
    if (d != null) {
      if (_currentConfig.dateRangeMode == DateRangeMode.multiDay) {
        if (_rangeStartDate != null && _rangeEndDate != null) {
          final dateOnly = DateTime(d.year, d.month, d.day);
          final startOnly = DateTime(_rangeStartDate!.year,
              _rangeStartDate!.month, _rangeStartDate!.day);
          final endOnly = DateTime(
              _rangeEndDate!.year, _rangeEndDate!.month, _rangeEndDate!.day);
          if (dateOnly.isBefore(startOnly) || dateOnly.isAfter(endOnly)) {
            logD(
                '[extremes] reject date=$dateOnly outside range $_rangeStartDate to $_rangeEndDate');
            return;
          }
        }
      } else {
        final disp = _displayDate;
        if (disp != null &&
            (d.year != disp.year ||
                d.month != disp.month ||
                d.day != disp.day)) {
          logD(
              '[extremes] reject date=${d.toIso8601String()} != display=${disp.toIso8601String()}');
          return;
        }
      }
    }
    logD(
        '[extremes] apply date=${d?.toIso8601String()} count=${data.extremes.length}');
    _extremes = data;
    notifyListeners();
  }

  (DateTime?, DateTime?) _extremeRangeFromBars() {
    final bars = barsTimeFrameFilter;
    final count = bars.length;
    if (count == 0) return (null, null);
    final start = _dateRangeStart;
    final end = _dateRangeEnd;
    final from = start <= 0 ? null : bars[start - 1].date;
    final endIdx = end.clamp(0, count - 1);
    final to = end >= count ? null : bars[endIdx].date;
    return (from, to);
  }

  void _scheduleExtremeConfigSync() {
    _extremeConfigTimer?.cancel();
    _extremeConfigTimer = Timer(const Duration(milliseconds: 800), () async {
      try {
        final range = _extremeRangeFromBars();
        final data = await _apiService.setExtremeConfig(
          _symbol,
          date: _displayDate,
          from: range.$1,
          to: range.$2,
          noiseSensitivity: _currentConfig.extremeNoiseSensitivity,
          minimumProminence: _currentConfig.extremeMinimumProminence,
        );
        if (data != null) _handleExtreme(data);
      } catch (e) {
        logD('[extremes] config sync error: $e');
      }
    });
  }

  /// Debounce: durante o arrasto acumula o último from/to e envia uma única
  /// requisição ~350ms após a última mudança, garantindo que a posição final
  /// do slider sempre dispare (sem o lag do throttle de 2s anterior).
  void _syncExtremesPeriod({bool immediate = false}) {
    if (_displayDate == null || _symbol.isEmpty) return;

    if (immediate) {
      _extremePeriodTimer?.cancel();
      _doSyncExtremesPeriod(true);
      return;
    }

    _extremePeriodTimer?.cancel();
    _extremePeriodTimer = Timer(
        const Duration(milliseconds: 350), () => _doSyncExtremesPeriod(false));
  }

  void _doSyncExtremesPeriod(bool immediate) async {
    final (from, to) = _extremeRangeFromBars();

    if (_lastExtremeFrom == from && _lastExtremeTo == to) return;
    _lastExtremeFrom = from;
    _lastExtremeTo = to;

    final url = _apiService.setExtremePeriodDebugUrl(_symbol,
        date: _displayDate, from: from, to: to);
    logD(
        '[extremes] syncPeriod from=$from to=$to url=$url display=${_displayDate?.toIso8601String()} immediate=$immediate');
    try {
      final data = await _apiService.setExtremePeriod(_symbol,
          date: _displayDate, from: from, to: to);
      logD(
          '[extremes] syncPeriod response ${data == null ? 'NULL' : 'count=${data.extremes.length}'}');
      if (data != null) _handleExtreme(data);
    } catch (e) {
      logD('[extremes] period sync error: $e');
    }
  }

  /// Aplica o filtro de volume E sincroniza os extremos imediatamente (sem debounce).
  /// Chamado pelo TimeRangeSlider no onChangeEnd (release do arrasto).
  void applyVolumeFilterAndSyncExtremes(int start, int end) {
    if (_guardLocked('applyVolumeFilterAndSyncExtremes')) return;
    _applyVolumeFilter(start, end);
    _syncExtremesPeriod(immediate: true);
  }

  // --- Daily overlay: janela do backend + carga on-demand (issue #10) ---
  /// Janela vigente do widget diário: auto-mode = janela resolvida pelo
  /// backend (última perna do 1440, fonte única); manual = índices do slider
  /// sobre `_dailyBars`. Sem o snapshot do backend (auto ligado), usa os
  /// 60 dias finais como fallback neutro — nunca recalcula a perna no app.
  (DateTime, DateTime) resolveDailyWindow() {
    DateTime dayOnly(DateTime d) => DateTime(d.year, d.month, d.day);
    if (_currentConfig.daily.profileAutoByPriceStructure) {
      final win = _marketWindow;
      if (win != null && win.symbol == _symbol) {
        return (dayOnly(win.daily.from), dayOnly(win.daily.to));
      }
      final now = DateTime.now();
      final to = DateTime(now.year, now.month, now.day);
      return (to.subtract(const Duration(days: 60)), to);
    }
    final bars = List.of(_dailyBars)..sort((a, b) => a.date.compareTo(b.date));
    if (bars.isEmpty) {
      final now = DateTime.now();
      final to = DateTime(now.year, now.month, now.day);
      return (to.subtract(const Duration(days: 60)), to);
    }
    final s = _dailyRangeStart.clamp(0, bars.length - 1);
    final e = _dailyRangeEnd.clamp(s + 1, bars.length);
    return (
      dayOnly(bars[s].date),
      dayOnly(bars[(e - 1).clamp(0, bars.length - 1)].date)
    );
  }

  /// Carga completa do widget diário (lazy, ao abrir o sheet): histórico
  /// 1440 → janela → candles 1440 + perfil agregado + extremos.
  /// Ao final, liga o refresh vivo (perfil + topos juntos a cada 45s)
  /// para que o volume do pregão em andamento entre no 1D.
  Future<void> loadDailyAll() async {
    if (_symbol.isEmpty || _isDailyLoading) return;
    _isDailyLoading = true;
    notifyListeners();
    try {
      await refreshDailyStructureHistory();
      final now = DateTime.now();
      final barsTo = DateTime(now.year, now.month, now.day);
      final barsFrom = barsTo.subtract(const Duration(days: 120));
      try {
        final bars =
            await _apiService.getBarRange(_symbol, barsFrom, barsTo, 1440);
        bars.sort((a, b) => a.date.compareTo(b.date));
        _dailyBars = bars;
        // Se o pregão de hoje já tem intraday carregado, a barra de hoje
        // já nasce viva (last price atual desde a abertura do painel).
        _refreshTodayDailyBar();
        logD('[daily] bars 1440 count=${bars.length}');
      } catch (e) {
        logD('[daily] bars error: $e');
      }
      // Sincroniza os índices da sombra com a janela vigente: auto deriva
      // da última perna do 1440; manual reancora a janela do usuário por
      // data (não reseta para o full histórico ao reabrir o splitter).
      if (_currentConfig.daily.profileAutoByPriceStructure) {
        await _applyDailyStructureAutoFilter();
      } else {
        await _loadDailyManualRange();
      }
      // Pivot Tradicional diário (fonte semana anterior, issue #14):
      // independe da janela do perfil — carga própria, mesmo padrão lazy.
      await loadDailyPivot();
    } finally {
      _isDailyLoading = false;
      notifyListeners();
      _startDailyLiveRefresh();
    }
  }

  /// Refresh vivo do 1D: recarrega perfil + extremos juntos a cada 45s,
  /// só com o painel aberto e hoje dentro da janela carregada. Reusa o
  /// from/to armazenados para não deslocar a sombra do gráfico durante
  /// o pregão. Pula o ciclo se já houver carga/Confirm em voo.
  Timer? _dailyLiveTimer;
  void _startDailyLiveRefresh() {
    _dailyLiveTimer?.cancel();
    if (_symbol.isEmpty || !_currentConfig.daily.panelVisible) return;
    _dailyLiveTimer =
        Timer.periodic(const Duration(seconds: 45), (_) => _onDailyLiveTick());
  }

  void _stopDailyLiveRefresh() {
    _dailyLiveTimer?.cancel();
    _dailyLiveTimer = null;
  }

  void _onDailyLiveTick() {
    if (_symbol.isEmpty) return;
    if (!_currentConfig.daily.panelVisible) return;
    final pf = _dailyProfileFrom;
    final pt = _dailyProfileTo;
    if (pf == null || pt == null) return;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final f = DateTime(pf.year, pf.month, pf.day);
    final t = DateTime(pt.year, pt.month, pt.day);
    // Janela histórica sem hoje: nada muda no vivo, não recarrega.
    if (today.isBefore(f) || today.isAfter(t)) return;
    if (_isDailyLoading ||
        _isDailyProfileLoading ||
        _isDailyExtremeLoading ||
        _isDailyStructureConfirmRunning ||
        _isDailyStructureUpdating) {
      return;
    }
    logD('[dailyLive] tick refresh from=$pf to=$pt');
    // ignore: discarded_futures
    loadDailyProfileAndExtremes(from: pf, to: pt);
  }

  /// Recarrega perfil + extremos diários na janela vigente — auto-mode
  /// (última perna do 1440) ou índices manuais —, com o mesmo from/to para
  /// os dois, garantindo coerência entre barras de volume e linhas.
  /// `from/to` explícitos (slider em onChangeEnd) têm precedência.
  Future<void> loadDailyProfileAndExtremes(
      {DateTime? from, DateTime? to}) async {
    if (_symbol.isEmpty) return;
    final (wFrom, wTo) = resolveDailyWindow();
    final f = from ?? wFrom;
    final t = to ?? wTo;
    await Future.wait([
      loadDailyProfile(from: f, to: t),
      loadDailyExtremes(from: f, to: t),
    ]);
  }

  /// Perfil agregado diário (fonte 100% diária: GetDailyProfile).
  Future<void> loadDailyProfile({DateTime? from, DateTime? to}) async {
    if (_symbol.isEmpty || _isDailyProfileLoading) return;
    _isDailyProfileLoading = true;
    notifyListeners();
    try {
      final (wFrom, wTo) = resolveDailyWindow();
      final f = from ?? wFrom;
      final t = to ?? wTo;
      logD('[dailyProfile] load $_symbol from=$f to=$t');
      final levels = await _apiService.getDailyProfile(_symbol, from: f, to: t);
      levels.sort((a, b) => a.price.compareTo(b.price));
      _dailyProfileLevels = levels;
      _dailyProfileFrom = f;
      _dailyProfileTo = t;
      logD('[dailyProfile] applied levels=${levels.length}');
    } catch (e) {
      logD('[dailyProfile] load error: $e');
    } finally {
      _isDailyProfileLoading = false;
      notifyListeners();
    }
  }

  /// Carga dos topos/vales diários. Recarrega em mudança de estrutura
  /// (auto-mode), no slider manual (onChangeEnd), no debounce de
  /// Noise/Prominence e no refresh vivo de 45s (junto com o perfil,
  /// mesmo from/to). Se já houver carga em voo, o pedido mais recente é
  /// coalescido e reexecutado ao terminar — nunca descartado.
  Future<void> loadDailyExtremes({DateTime? from, DateTime? to}) async {
    if (_symbol.isEmpty) return;
    if (_isDailyExtremeLoading) {
      _dailyExtremeReloadPending = true;
      _pendingDailyExtremeFrom = from;
      _pendingDailyExtremeTo = to;
      return;
    }
    _isDailyExtremeLoading = true;
    final version = _dailyExtremeConfigVersion;
    final symbol = _symbol;
    final noise = _currentConfig.daily.extremeNoiseSensitivity;
    final prominence = _currentConfig.daily.extremeMinimumProminence;
    notifyListeners();
    try {
      final (wFrom, wTo) = resolveDailyWindow();
      final f = from ?? wFrom;
      final t = to ?? wTo;
      logD('[dailyExtremes] load $symbol from=$f to=$t '
          'noise=$noise prom=$prominence');
      final data = await _apiService.getExtremeDaily(
        symbol,
        from: f,
        to: t,
        noiseSensitivity: noise,
        minimumProminence: prominence,
      );
      if (data != null &&
          version == _dailyExtremeConfigVersion &&
          symbol == _symbol) {
        // Isolamento: valida símbolo; ignora filtro de data intraday de propósito
        // (janela multi-dia nunca coincidiria com _displayDate de 1 dia).
        if (data.symbol.isEmpty || data.symbol == symbol) {
          _dailyExtremes = data;
          _dailyExtremeFrom = f;
          _dailyExtremeTo = t;
          logD('[dailyExtremes] applied count=${data.extremes.length}');
        }
      } else if (version != _dailyExtremeConfigVersion) {
        logD('[dailyExtremes] discard stale version=$version '
            'current=$_dailyExtremeConfigVersion');
      }
    } catch (e) {
      logD('[dailyExtremes] load error: $e');
    } finally {
      _isDailyExtremeLoading = false;
      notifyListeners();
      if (_dailyExtremeReloadPending || version != _dailyExtremeConfigVersion) {
        _dailyExtremeReloadPending = false;
        _dailyExtremeConfigTimer?.cancel();
        final pf = _pendingDailyExtremeFrom;
        final pt = _pendingDailyExtremeTo;
        _pendingDailyExtremeFrom = null;
        _pendingDailyExtremeTo = null;
        // ignore: discarded_futures
        loadDailyExtremes(from: pf, to: pt);
      }
    }
  }

  void clearDailyExtremes() {
    _dailyExtremes = null;
    _dailyExtremeFrom = null;
    _dailyExtremeTo = null;
    notifyListeners();
  }

  /// Carga do Pivot Tradicional intraday (fonte D-1). Reativa: carrega no
  /// loadData e recarrega sozinha no debounce do lineCount — sem botão
  /// Atualizar, mudou a config já aparece no gráfico.
  Future<void> loadPivotIntraday() async {
    if (_symbol.isEmpty || _isPivotIntradayLoading) return;
    _isPivotIntradayLoading = true;
    notifyListeners();
    try {
      logD(
          '[pivot] intraday load $_symbol lines=${_currentConfig.pivotLineCount}');
      final data = await _apiService.getPivotIntraday(
        _symbol,
        lineCount: _currentConfig.pivotLineCount,
      );
      if (data != null) {
        if (data.symbol.isEmpty || data.symbol == _symbol) {
          _pivotIntraday = data;
          logD(
              '[pivot] intraday applied levels=${data.levels.length} source=${data.source}');
        }
      }
    } catch (e) {
      logD('[pivot] intraday load error: $e');
    } finally {
      _isPivotIntradayLoading = false;
      notifyListeners();
    }
  }

  void clearPivotIntraday() {
    _pivotIntraday = null;
    notifyListeners();
  }

  /// Carga do Pivot Tradicional diário (fonte semana anterior). Reativa:
  /// carrega no loadDailyAll e recarrega sozinha no debounce do lineCount —
  /// sem botão Atualizar, mudou a config já aparece no gráfico.
  Future<void> loadDailyPivot() async {
    if (_symbol.isEmpty || _isDailyPivotLoading) return;
    _isDailyPivotLoading = true;
    notifyListeners();
    try {
      logD(
          '[pivot] daily load $_symbol lines=${_currentConfig.daily.pivotLineCount}');
      final data = await _apiService.getPivotDaily(
        _symbol,
        lineCount: _currentConfig.daily.pivotLineCount,
      );
      if (data != null) {
        if (data.symbol.isEmpty || data.symbol == _symbol) {
          _dailyPivot = data;
          logD(
              '[pivot] daily applied levels=${data.levels.length} source=${data.source}');
        }
      }
    } catch (e) {
      logD('[pivot] daily load error: $e');
    } finally {
      _isDailyPivotLoading = false;
      notifyListeners();
    }
  }

  void clearDailyPivot() {
    _dailyPivot = null;
    notifyListeners();
  }

  void clearDailyProfile() {
    _dailyProfileLevels = [];
    _dailyProfileFrom = null;
    _dailyProfileTo = null;
    notifyListeners();
  }

  void selectAllAgents() {
    if (_guardLocked('selectAllAgents')) return;
    final all = allBubbleAgents;
    final selected = _currentConfig.selectedAgents.toSet();
    if (selected.length == all.length && all.every(selected.contains)) {
      _currentConfig.selectedAgents = [];
    } else {
      _currentConfig.selectedAgents = all.toList();
      // Marca como "já visto" para um desmarcar posterior não ser desfeito
      // pela auto-seleção da primeira bubble daquele agente.
      for (final agent in all) {
        if (!_currentConfig.knownAgents.contains(agent)) {
          _currentConfig.knownAgents.add(agent);
        }
      }
    }
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void toggleAgent(int agent) {
    if (_guardLocked('toggleAgent')) return;
    if (_currentConfig.selectedAgents.contains(agent)) {
      // removeWhere: listas antigas podiam ter a mesma corretora repetida e
      // `remove` só apagava a 1ª ocorrência (agente continuava "selecionado").
      _currentConfig.selectedAgents.removeWhere((a) => a == agent);
    } else {
      _currentConfig.selectedAgents.add(agent);
      if (!_currentConfig.knownAgents.contains(agent)) {
        _currentConfig.knownAgents.add(agent);
      }
    }
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  void setAgentThreshold(int agent, int? threshold) {
    if (_guardLocked('setAgentThreshold')) return;
    if (threshold != null) {
      _currentConfig.agentThresholds[agent] = threshold;
    } else {
      _currentConfig.agentThresholds.remove(agent);
    }
    notifyListeners();
    _saveConfigForSymbol(_symbol);
  }

  int getThreshold(int? agent) {
    if (agent == null) return 0;
    return _currentConfig.agentThresholds[agent] ??
        _currentConfig.thresholdBubble;
  }

  // --- Per-symbol persistence ---
  SymbolConfig? _legacy;
  final Map<String, Map<String, dynamic>> _lastSavedConfigs = {};
  final Map<String, Future<void>> _configSaveChains = {};
  final Set<String> _configSavesInFlight = {};

  /// Snapshot único (por sessão) das configs globais antigas, para serem
  /// aplicadas como seed a todo símbolo sem config própria.
  SymbolConfig? get _legacyConfig => _legacy ??= _tryMigrateFromOldKeys();

  SymbolConfig _loadConfigForSymbol(String symbol) {
    final json = _preferencesService.getString('Config_$symbol');
    if (json != null) {
      try {
        final config = SymbolConfig.fromJson(jsonDecode(json), symbol: symbol);
        final migrated = _migrateFullContractConfig(symbol, config);
        _lastSavedConfigs[symbol] = Map<String, dynamic>.from(config.toJson());
        if (migrated) {
          // Persiste após o putIfAbsent que está criando a entrada no mapa.
          Future.microtask(() => _saveConfigForSymbol(symbol, force: true));
        }
        logD('[config] load $symbol -> noise=${config.extremeNoiseSensitivity} '
            'prominence=${config.extremeMinimumProminence} '
            'visible=${config.extremeVisible} opacity=${config.extremeOpacity}');
        return config;
      } catch (e) {
        logD('[config] falha ao ler Config_$symbol: $e; '
            'usando config legado/default');
      }
    }

    final legacy = _legacyConfig;
    if (legacy != null) {
      final config = SymbolConfig.seedFromLegacy(symbol, legacy);
      _configs[symbol] = config;
      _lastSavedConfigs[symbol] = Map<String, dynamic>.from(config.toJson());
      _saveConfigForSymbol(symbol, force: true);
      return config;
    }

    final config = SymbolConfig.withDefaults(symbol);
    _lastSavedConfigs[symbol] = Map<String, dynamic>.from(config.toJson());
    return config;
  }

  /// Os contratos cheios (INDFUT/DOLFUT) foram criados depois do config
  /// global legado e herdaram seus valores por quantidade/agente, que não
  /// fazem sentido no lote de 5 e na liquidez menor. Se o valor salvo ainda
  /// for exatamente o global antigo, troca pelo default calibrado do símbolo;
  /// valores escolhidos pelo usuário são preservados.
  ///
  /// A migração é executada UMA vez por símbolo (flag persistida no próprio
  /// `Config_$symbol`). Sem essa trava, a comparação com as chaves globais
  /// legadas (que continuam no SharedPreferences para semear WIN/WDO) rodava a
  /// cada abertura e apagava a seleção do usuário sempre que ela coincidisse
  /// com a lista global antiga.
  bool _migrateFullContractConfig(String symbol, SymbolConfig config) {
    if (symbol != Defaults.symbolIndfut && symbol != Defaults.symbolDolfut) {
      return false;
    }
    if (config.fullContractMigrated) return false;
    config.fullContractMigrated = true;

    var changed = true;

    final legacyThreshold = _preferencesService.getInt('ThresholdBubble');
    final calibrated = Defaults.thresholdBubbleSize(symbol);
    if (legacyThreshold != null &&
        config.thresholdBubble != calibrated &&
        config.thresholdBubble == legacyThreshold) {
      config.thresholdBubble = calibrated;
      logD('[config] $symbol threshold migrado de $legacyThreshold '
          'para $calibrated');
      changed = true;
    }

    final legacySelected = _preferencesService.getIntList('SelectedAgents');
    if (legacySelected != null &&
        legacySelected.isNotEmpty &&
        _sameIntSet(config.selectedAgents, legacySelected)) {
      final inherited = config.selectedAgents.toSet();
      config.selectedAgents.clear();
      config.knownAgents.removeWhere(inherited.contains);
      logD('[config] $symbol agentes herdados do global removidos '
          '(${inherited.length})');
      changed = true;
    }

    final legacyAgentThresholds =
        _preferencesService.getIntIntMap('AgentThresholds');
    if (legacyAgentThresholds != null &&
        legacyAgentThresholds.isNotEmpty &&
        _sameIntMap(config.agentThresholds, legacyAgentThresholds)) {
      config.agentThresholds.clear();
      logD('[config] $symbol thresholds por agente herdados removidos');
      changed = true;
    }

    return changed;
  }

  static bool _sameIntSet(Iterable<int> a, Iterable<int> b) {
    final setA = a.toSet();
    final setB = b.toSet();
    return setA.length == setB.length && setA.containsAll(setB);
  }

  static bool _sameIntMap(Map<int, int> a, Map<int, int> b) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (b[entry.key] != entry.value) return false;
    }
    return true;
  }

  SymbolConfig? _tryMigrateFromOldKeys() {
    final p = _preferencesService;
    if (p.getInt('TimeFrame') == null) return null;

    var legacyTimeFrame = p.getInt('TimeFrame') ?? 2;
    // Migração #12: 1D saiu do seletor principal.
    if (legacyTimeFrame == 1440) legacyTimeFrame = 2;
    final bubbleSizes = SymbolConfig.sanitizeBubbleSizes(
        p.getDouble('BubbleSizeMin') ?? 20,
        p.getDouble('BubbleSizeMax') ?? 100);
    return SymbolConfig(
      timeFrame: legacyTimeFrame,
      dateRangeMode: DateRangeMode.intraday,
      lookbackDays: 5,
      thresholdBubble: p.getInt('ThresholdBubble') ?? 250,
      structureRangeUpd: p.getDouble('StructureRangeUpd') ?? 250,
      structureRangeMode: Defaults.structureRangeModeManual,
      yZoom: 1.0,
      daily: DailyAnalysisConfig.withDefaults(''),
      structureVisible: p.getBool('StructureVisible') ?? true,
      structureAuxVisible: p.getBool('StructureAuxVisible') ?? true,
      structureOpacity: p.getDouble('StructureOpacity') ?? 0.8,
      extremeVisible: true,
      extremeOpacity: 0.7,
      extremeNoiseSensitivity: 3.0,
      extremeMinimumProminence: 0.15,
      extremeTopColor: Defaults.extremeTopColor,
      extremeValleyColor: Defaults.extremeValleyColor,
      extremeIncludeDaily: false,
      pivotVisible: true,
      pivotOpacity: 0.7,
      pivotLineCount: 2,
      vwapVisible: true,
      vwapOpacity: 0.5,
      vwapColor: '#FF8800',
      bubbleOpacity: p.getDouble('BubbleOpacity') ?? 0.7,
      bubbleVisible: p.getBool('BubbleVisible') ?? true,
      bubbleSizeMin: bubbleSizes[0],
      bubbleSizeMax: bubbleSizes[1],
      profileSizeH: p.getDouble('ProfileSizeH') ?? 1.0,
      profileSizeV: p.getDouble('ProfileSizeV') ?? 1.0,
      profileOpacity: p.getDouble('ProfileOpacity') ?? 0.5,
      profileVisible: p.getBool('ProfileVisible') ?? true,
      profileAutoByPriceStructure:
          p.getBool('ProfileAutoByPriceStructure') ?? false,
      colorBuyer: p.getString('ColorBuyer') ?? '#4488ff',
      colorSeller: p.getString('ColorSeller') ?? '#ff4444',
      selectedAgents: p.getIntList('SelectedAgents') ?? [],
      agentThresholds: p.getIntIntMap('AgentThresholds') ?? {},
      knownAgents: [],
      bubbleAmountFilter: p.getBool('BubbleAmountFilter') ?? true,
      bubbleAgentsFilter: p.getBool('BubbleAgentsFilter') ?? true,
      bubbleSoundEnabled: p.getBool('BubbleSoundEnabled') ?? true,
      bubbleSoundVolume: p.getDouble('BubbleSoundVolume') ?? 0.5,
      tradingHistoryVisible: true,
      positionVisible: true,
      openOrdersVisible: true,
      strategyTimelineVisible: true,
      tradingPanelVisible: true,
      tradingConfigExpanded: false,
      tradingAccountExpanded: false,
      tradingOrdersExpanded: false,
      tradingPositionsExpanded: false,
      tradingHistoryExpanded: false,
    );
  }

  Future<void> _saveConfigForSymbol(String symbol, {bool force = false}) {
    if (symbol.isEmpty || !_configs.containsKey(symbol)) {
      return Future<void>.value();
    }
    final config = _configs[symbol]!;
    final current = Map<String, dynamic>.from(config.toJson());
    final base = _lastSavedConfigs[symbol];
    if (!force &&
        base != null &&
        jsonEncode(base) == jsonEncode(current) &&
        !_configSavesInFlight.contains(symbol)) {
      return Future<void>.value();
    }
    _preferencesService.markPendingObject('Config_$symbol', current);
    _configSavesInFlight.add(symbol);
    final previous = _configSaveChains[symbol] ?? Future<void>.value();
    final next = previous
        .catchError((Object _) {})
        .then((_) => _saveConfigNow(symbol, force: force));
    _configSaveChains[symbol] = next;
    return next.whenComplete(() {
      if (identical(_configSaveChains[symbol], next)) {
        _configSaveChains.remove(symbol);
        _configSavesInFlight.remove(symbol);
      }
    });
  }

  Future<void> _saveConfigNow(String symbol, {required bool force}) async {
    if (symbol.isEmpty || !_configs.containsKey(symbol)) return;
    final config = _configs[symbol]!;
    final current = Map<String, dynamic>.from(config.toJson());
    final base = _lastSavedConfigs[symbol];
    if (!force && base != null && jsonEncode(base) == jsonEncode(current)) {
      _preferencesService.clearPendingObject('Config_$symbol');
      return;
    }
    logD('[config] save $symbol -> noise=${config.extremeNoiseSensitivity} '
        'prominence=${config.extremeMinimumProminence} '
        'visible=${config.extremeVisible} opacity=${config.extremeOpacity}');
    try {
      final bool ok;
      if (force || base == null) {
        ok = await _preferencesService.setString(
            'Config_$symbol', jsonEncode(current));
      } else {
        ok = await _preferencesService.mergeObject(
            'Config_$symbol', base, current);
      }
      if (ok) {
        _lastSavedConfigs[symbol] = current;
      } else {
        logD('[config] save $symbol falhou (prefs indisponível)');
      }
    } catch (e) {
      logD('[config] save $symbol erro: $e');
    }
  }

  /// Descarrega todas as configs em memória para o disco. Chamado no ciclo de
  /// vida do app (fechar/minimizar) para não perder a última alteração feita
  /// antes de uma escrita assíncrona terminar.
  Future<void> flushConfigs() async {
    for (final symbol in List<String>.from(_configs.keys)) {
      await _saveConfigForSymbol(symbol);
    }
    await _preferencesService.flush();
  }

  // --- Backup: export/import de todas as configs (issue backup) ---
  // O arquivo contém um [ConfigBackup]: mapa símbolo -> SymbolConfig
  // (payload idêntico ao `Config_$symbol`) + `activeSymbol`.
  // Import usa semântica "substituir tudo": símbolos locais fora do
  // arquivo são removidos do disco.

  /// Símbolos conhecidos: persistidos no disco + em memória.
  List<String> knownConfigSymbols() {
    final set = <String>{
      ..._preferencesService.getConfigSymbols(),
      ..._configs.keys.where((s) => s.isNotEmpty),
    };
    final out = set.toList()..sort();
    return out;
  }

  /// Monta o backup com todas as configs (descarrega a atual primeiro).
  Future<ConfigBackup> exportAllConfigs() async {
    await _saveConfigForSymbol(_symbol);
    for (final s in _preferencesService.getConfigSymbols()) {
      if (!_configs.containsKey(s)) {
        _configs[s] = _loadConfigForSymbol(s);
      }
    }
    final snapshot = <String, SymbolConfig>{
      for (final e in _configs.entries)
        if (e.key.isNotEmpty)
          e.key: SymbolConfig.fromJson(e.value.toJson(), symbol: e.key),
    };
    logD('[backup] export symbols=${snapshot.keys.toList()} '
        'active=$_symbol');
    return ConfigBackup(
      activeSymbol: _symbol,
      symbols: snapshot,
    );
  }

  /// Valida e aplica o backup, persistindo tudo e recarregando o símbolo
  /// ativo (pré-seleciona agentes, thresholds e demais configs nos drawers).
  /// Lança [FormatException] sem alterar nada se o JSON for inválido.
  /// A recarga de dados (`setSymbol`) pode falhar offline — nesse caso as
  /// configs já estão aplicadas/persistidas e o erro é propagado.
  Future<void> importAllConfigs(Map<String, dynamic> json) async {
    final backup = ConfigBackup.fromJson(json);
    final stale = knownConfigSymbols()
        .where((s) => !backup.symbols.containsKey(s))
        .toList();
    for (final s in stale) {
      _configs.remove(s);
      _lastSavedConfigs.remove(s);
      await _preferencesService.remove('Config_$s');
    }
    _configs
      ..clear()
      ..addAll({
        for (final e in backup.symbols.entries)
          e.key: SymbolConfig.fromJson(e.value.toJson(), symbol: e.key),
      });
    _lastSavedConfigs.clear();
    for (final s in _configs.keys) {
      await _saveConfigForSymbol(s, force: true);
    }
    final target = backup.activeSymbol.isNotEmpty &&
            _configs.containsKey(backup.activeSymbol)
        ? backup.activeSymbol
        : _configs.keys.first;
    logD('[backup] import symbols=${_configs.keys.toList()} '
        'active=$target removed=$stale');
    await setSymbol(target);
  }

  // --- Process Loop ---
  Timer? _processTimer;
  Timer? _watchdogTimer;
  DateTime _lastChartUpdate = DateTime.now();
  bool _chartGenInProgress = false;

  static const int maxBubbles = 2000;

  void _init() {
    _tradingVolume = max(1, _preferencesService.getInt('TradingVolume') ?? 1);
    _historyTodayOnly = _preferencesService.getBool('HistoryTodayOnly') ?? true;
    _drawerTabIndex =
        (_preferencesService.getInt('DrawerTabIndex') ?? 0).clamp(0, 7).toInt();
    _dailyDrawerTabIndex =
        (_preferencesService.getInt('DailyDrawerTabIndex') ?? 0)
            .clamp(0, 3)
            .toInt();
    _selectedStrategy = _preferencesService.getString('SelectedStrategy') ?? '';
    _signalRService.onCloseBar = _handleCloseBar;
    _signalRService.onNewBubble = _handleNewBubble;
    _signalRService.onVolumeUpdate = _handleVolumeUpdate;
    _signalRService.onCurrentBar = _handleCurrentBar;
    _signalRService.onDailyBar = _handleDailyBar;
    _signalRService.onNewStructure = _handleNewStructure;
    _signalRService.onMissedBars = _handleMissedBars;
    _signalRService.onMissedBubbles = _handleMissedBubbles;
    _signalRService.onExtreme = _handleExtreme;
    _signalRService.onVwapUpdate = _handleVwapUpdate;
    _signalRService.onVwapHistory = _handleVwapHistory;
    _signalRService.onMarketWindow = _handleMarketWindow;
    _signalRService.onConnectionRestored = _handleSignalRRestored;
    _signalRService.onStateChanged = _handleSignalRStateChanged;
    if (_tradingApiService != null) _startTradingPolling();
  }

  void _handleSignalRStateChanged(SignalRStatus status) {
    if (status == SignalRStatus.reconnecting) {
      logD('[signalr] estado: reconectando');
    }
    notifyListeners();
  }

  /// A conexão foi recriada. Como o backend registra o pedido de janela por
  /// `connectionId`, é preciso reenviá-lo; sem isso o push de
  /// `ReceiveOnMarketWindow` deixa de chegar após uma queda.
  void _handleSignalRRestored() {
    if (_symbol.isEmpty) return;
    logD('[signalr] conexão restaurada: re-registrando janela');
    unawaited(_resubscribeMarketWindow());
  }

  Future<void> _resubscribeMarketWindow() async {
    await _subscribeMarketWindow();
    if (_marketWindow == null) await refreshMarketWindow();
  }

  void _handleVwapUpdate(VwapHistoryPoint point) {
    if (point.symbol.isNotEmpty && point.symbol != _symbol) return;
    final idx = _vwapHistory.indexWhere((p) => p.minute == point.minute);
    if (idx >= 0) {
      _vwapHistory[idx] = point;
    } else {
      _vwapHistory.add(point);
      _vwapHistory.sort((a, b) => a.minute.compareTo(b.minute));
    }
    notifyListeners();
  }

  void _handleVwapHistory(List<VwapHistoryPoint> points) {
    final filtered =
        points.where((p) => p.symbol.isEmpty || p.symbol == _symbol).toList();
    if (filtered.isEmpty) return;
    final map = {for (final p in _vwapHistory) p.minute: p};
    for (final p in filtered) {
      map[p.minute] = p;
    }
    _vwapHistory = map.values.toList()
      ..sort((a, b) => a.minute.compareTo(b.minute));
    notifyListeners();
  }

  // --- Janela do automode por estrutura (fonte única: backend) ---
  // O app não calcula mais a janela: pede ao backend (REST/SignalR) e só
  // consome. Cache local do último snapshot; `_applyStructureAutoFilter` e
  // `_applyDailyStructureAutoFilter` priorizam esta janela quando o automode
  // está ligado. Fallback para o cálculo antigo se o backend não responder.
  MarketWindow? _marketWindow;
  MarketWindow? get marketWindow => _marketWindow;

  void _handleMarketWindow(MarketWindow window) {
    if (window.symbol != _symbol) return;
    if (window.timeFrame != _currentConfig.timeFrame) return;
    final prev = _marketWindow;
    // Só reage quando a janela realmente muda — o backend empurra no
    // fechamento de todo candle de todo TF; reaplicar sempre causaria churn
    // (reload do diário a cada minuto) sem alterar o resultado.
    final intradayChanged = prev == null ||
        prev.intraday.from != window.intraday.from ||
        prev.intraday.to != window.intraday.to;
    final dailyChanged = prev == null ||
        prev.daily.from != window.daily.from ||
        prev.daily.to != window.daily.to;
    _marketWindow = window;
    if (intradayChanged && _currentConfig.profileAutoByPriceStructure) {
      _applyStructureAutoFilter();
    }
    if (dailyChanged &&
        _currentConfig.daily.profileAutoByPriceStructure &&
        !_isDailyStructureUpdating &&
        !_isDailyProfileLoading) {
      // ignore: discarded_futures
      _applyDailyStructureAutoFilter();
    }
    if (intradayChanged || dailyChanged) notifyListeners();
  }

  /// Pede a janela vigente ao backend (REST) e a aplica. Chamado na carga e
  /// ao ligar o automode; o backend também a empurra via SignalR.
  Future<void> refreshMarketWindow() async {
    if (_symbol.isEmpty) return;
    try {
      final window = await _apiService.getMarketWindow(
        symbol: _symbol,
        timeFrame: _currentConfig.timeFrame,
        profileAuto: _currentConfig.profileAutoByPriceStructure,
        rangeFrom: _rangeStartDate ?? _displayDate,
        rangeTo: _rangeEndDate ?? _displayDate,
        dailyAuto: _currentConfig.daily.profileAutoByPriceStructure,
      );
      if (window != null) _handleMarketWindow(window);
    } catch (e) {
      logD('[marketWindow] refresh error: $e');
    }
  }

  /// Registra a conexão para receber a janela por push e aplica o snapshot
  /// inicial devolvido pelo backend.
  Future<void> _subscribeMarketWindow() async {
    if (_symbol.isEmpty) return;
    final window = await _signalRService.subscribeMarketWindow(
      symbol: _symbol,
      timeFrame: _currentConfig.timeFrame,
      profileAuto: _currentConfig.profileAutoByPriceStructure,
      rangeFrom: _rangeStartDate ?? _displayDate,
      rangeTo: _rangeEndDate ?? _displayDate,
      dailyAuto: _currentConfig.daily.profileAutoByPriceStructure,
    );
    if (window != null) _handleMarketWindow(window);
  }

  Future<void> setSymbol(String value) async {
    // Sem guard de propósito (ver comentário em setTimeFrame): trocar de
    // símbolo é navegação e recarrega a tela; não altera filtros salvos.
    _saveConfigForSymbol(_symbol);
    _stopDailyLiveRefresh();
    _symbol = value.toUpperCase();
    _allBubbleAgents.clear();
    _extremes = null;
    _pivotIntraday = null;
    _dailyExtremes = null;
    _dailyExtremeFrom = null;
    _dailyExtremeTo = null;
    _dailyBars = [];
    _dailyRangeStart = 0;
    _dailyRangeEnd = 0;
    _dailyProfileLevels = [];
    _dailyProfileFrom = null;
    _dailyProfileTo = null;
    _dailyPivot = null;
    _structures1440History = [];
    _vwapHistory = [];
    _history = [];
    _marketWindow = null;
    _displayDate = null;
    _lastExtremeFrom = null;
    _lastExtremeTo = null;
    _hasMoreHistory = true;
    _historyError = null;
    _isLoadingHistory = false;
    notifyListeners();
    await loadData();
  }

  Future<void> loadData() async {
    if (_symbol.isEmpty) return;

    // Nova carga (símbolo/TF/dia): a janela do backend é resolvida de novo.
    _marketWindow = null;
    _isLoading = true;
    notifyListeners();

    try {
      // Alinha o modo de estrutura no backend antes de ler a série: se o
      // servidor reiniciou em manual, o fetch inicial leria a série errada.
      await _reconcileStructureMode();
      if (_currentConfig.dateRangeMode == DateRangeMode.intraday) {
        await _loadIntraday();
      } else {
        await _loadMultiDay();
      }
    } finally {
      _isLoading = false;

      await _signalRService.startConnection(_symbol, _currentConfig.timeFrame);
      // Semeia o cursor de bubbles com o último bubble de HOJE já carregado,
      // para uma reconexão não re-solicitar um lote já presente na tela.
      // Só considera hoje: em histórico o feed ao vivo é de outra data e não
      // deve mover o `since` para trás.
      final now = DateTime.now();
      DateTime? latestToday;
      for (final b in _bubbles) {
        if (b.date.year != now.year ||
            b.date.month != now.month ||
            b.date.day != now.day) {
          continue;
        }
        if (latestToday == null || b.date.isAfter(latestToday)) {
          latestToday = b.date;
        }
      }
      _signalRService.seedBubbleCursor(latestToday);
      // For multi-day, refresh structures for the end date (today)
      final refreshDate = _currentConfig.dateRangeMode == DateRangeMode.intraday
          ? _displayDate!
          : _rangeEndDate!;
      await _refreshStructuresAfterConnection(refreshDate);
      await _subscribeMarketWindow();
      if (_marketWindow == null) await refreshMarketWindow();
      _startProcessLoop();
      _startWatchdog();
      _scheduleExtremeConfigSync();
      if (_currentConfig.extremeIncludeDaily && _dailyExtremes == null) {
        // ignore: discarded_futures
        loadDailyExtremes();
      }
      // Análise diária (issue #12) é lazy: só carrega ao abrir o widget
      // (loadDailyAll), sem custo/background no fluxo intraday. Se o painel
      // já estava aberto (troca de símbolo/timeframe), mantém a barra de
      // hoje viva com o intraday recém-carregado.
      _refreshTodayDailyBar();
      notifyListeners();
      unawaited(refreshTradingHistory());
    }
  }

  Future<void> _loadIntraday() async {
    var effectiveDate = DateTime.now();

    try {
      logD('[loadData] Trying today: ${_formatDate(effectiveDate)}');

      var bars = await _apiService.getBars(_symbol, effectiveDate);
      logD('[loadData] Today bars count: ${bars.length}');
      logD(
          '[loadData] Available timeframes: ${bars.map((b) => b.timeFrame).toSet()}');

      if (bars.isEmpty) {
        effectiveDate = await _apiService.findLastDateWithData(_symbol);
        logD('[loadData] Falling back to date: ${_formatDate(effectiveDate)}');
        bars = await _apiService.getBars(_symbol, effectiveDate);
        logD('[loadData] Fallback bars count: ${bars.length}');
      }

      _bars = bars;
      _displayDate = effectiveDate;
      _rangeStartDate = _rangeEndDate = effectiveDate;
      _hasMoreHistory = true;
      _historyError = null;
      _isLoadingHistory = false;
      notifyListeners();

      final filteredCount = barsTimeFrameFilter.length;
      logD(
          '[loadData] _timeFrame=${_currentConfig.timeFrame}, filteredCount=$filteredCount, totalBars=${_bars.length}');

      _dateRangeStart = 0;
      _dateRangeEnd = filteredCount;
      _volumeFilterActive = false;
      _filteredVolumeLevels = null;

      // Load bubbles
      final bubbles = await _apiService.getBubbles(_symbol, effectiveDate);
      _bubbles = bubbles;
      _allBubbleAgents.clear();
      var knownChanged = false;
      for (final b in bubbles) {
        _allBubbleAgents.add(b.agent);
        if (!_currentConfig.knownAgents.contains(b.agent)) {
          _currentConfig.knownAgents.add(b.agent);
          if (!_currentConfig.selectedAgents.contains(b.agent)) {
            _currentConfig.selectedAgents.add(b.agent);
          }
          knownChanged = true;
        }
      }
      if (knownChanged) _saveConfigForSymbol(_symbol);
      // Mantém agentes conhecidos/selecionados visíveis mesmo sem bubble na
      // data carregada, para a seleção não "sumir" ao trocar de dia.
      _allBubbleAgents.addAll(_currentConfig.selectedAgents);
      _allBubbleAgents.addAll(_currentConfig.knownAgents);
      logD('[loadData] Bubbles count: ${bubbles.length}');

      // Load volume
      final volumeData = await _apiService.getVolume(_symbol, effectiveDate);
      if (volumeData != null && volumeData.volumes.isNotEmpty) {
        _volumeLevels = volumeData.volumes;
        logD('[loadData] Volume levels loaded: ${_volumeLevels.length}');
      } else if (_bars.isNotEmpty) {
        final barsWithVol = _bars
            .where((b) => b.volumeLevel != null && b.volumeLevel!.isNotEmpty)
            .toList();
        logD('[loadData] Bars with volumeLevel: ${barsWithVol.length}');
        if (barsWithVol.isNotEmpty) {
          _volumeLevels = barsWithVol
                  .reduce((a, b) => a.date.compareTo(b.date) > 0 ? a : b)
                  .volumeLevel ??
              [];
          logD('[loadData] Volume from last bar: ${_volumeLevels.length}');
        }
      }

      if (_volumeLevels.isNotEmpty) {
        // Range completo no load: perfil cumulativo ao vivo (sem filtro).
        _filteredVolumeLevels = null;
        _volumeFilterActive = false;
      }
      notifyListeners();

      // Load structure
      final structures = await _fetchStructures(effectiveDate);
      _structures = structures;
      _recomputeStructureChanges(structures);
      logD('[loadData] Structures count: ${structures.length}');
      if (_currentConfig.profileAutoByPriceStructure) {
        _applyStructureAutoFilter();
      }
      notifyListeners();

      // Load extreme detection snapshot
      try {
        final range = _extremeRangeFromBars();
        final extreme = await _apiService.getExtreme(
          _symbol,
          effectiveDate,
          from: range.$1,
          to: range.$2,
        );
        if (extreme != null) {
          _extremes = extreme;
          logD(
              '[loadData] Extremes loaded: ${extreme.extremes.length} (from=${range.$1} to=${range.$2})');
        }
      } catch (e) {
        logD('[loadData] Extreme load error: $e');
      }
      // Pivot Tradicional intraday (fonte D-1, issue #14): snapshot estático
      // da sessão, independente dos extremos.
      try {
        await loadPivotIntraday();
      } catch (e) {
        logD('[loadData] Pivot load error: $e');
      }
      // VWAP fonte única do servidor (histórico por minuto do dia).
      try {
        _vwapHistory = await _apiService.getVwapHistory(_symbol, effectiveDate);
        logD('[loadData] Vwap points: ${_vwapHistory.length}');
      } catch (e) {
        logD('[loadData] Vwap load error: $e');
      }
      notifyListeners();
    } catch (e) {
      logD('[loadData] Error: $e');
      logD('[loadData] Stack: ${StackTrace.current}');
    }
  }

  Future<void> _loadMultiDay() async {
    final endDate = DateTime.now();
    final startDate =
        endDate.subtract(Duration(days: _currentConfig.lookbackDays - 1));
    _rangeStartDate = startDate;
    _rangeEndDate = endDate;
    _displayDate = endDate; // for compatibility
    _hasMoreHistory = true;
    _historyError = null;
    _isLoadingHistory = false;

    try {
      logD(
          '[loadData] Multi-day: ${_formatDate(startDate)} to ${_formatDate(endDate)}');

      // Parallel loads (intraday: o range 1440 nunca entra em `_structures`;
      // o 1440 vive em `_structures1440History` com o range diário próprio).
      final bars = await _apiService.getBarRange(
          _symbol, startDate, endDate, _currentConfig.timeFrame);
      final bubbles =
          await _apiService.getBubbleRange(_symbol, startDate, endDate);
      final structures = await _apiService.getStructureRange(
          _symbol, startDate, endDate, _currentConfig.structureRangeUpd);

      _bars = bars..sort((a, b) => a.date.compareTo(b.date));
      _bubbles = bubbles..sort((a, b) => a.date.compareTo(b.date));
      _structures = structures.where((s) => s.timeFrame != 1440).toList();
      _recomputeStructureChanges(_structures);

      // Collect all bubble agents
      _allBubbleAgents.clear();
      var knownChanged = false;
      for (final b in _bubbles) {
        _allBubbleAgents.add(b.agent);
        if (!_currentConfig.knownAgents.contains(b.agent)) {
          _currentConfig.knownAgents.add(b.agent);
          if (!_currentConfig.selectedAgents.contains(b.agent)) {
            _currentConfig.selectedAgents.add(b.agent);
          }
          knownChanged = true;
        }
      }
      if (knownChanged) _saveConfigForSymbol(_symbol);
      _allBubbleAgents.addAll(_currentConfig.selectedAgents);
      _allBubbleAgents.addAll(_currentConfig.knownAgents);

      logD(
          '[loadData] Multi-day bars: ${_bars.length}, bubbles: ${_bubbles.length}, structures: ${_structures.length}');

      // Volume: cumulative from last day or computed from bars
      await _loadCumulativeVolume(startDate, endDate);

      // Extremes: range API
      await _loadExtremesForRange(startDate, endDate);

      // Pivot Tradicional intraday (fonte D-1, issue #14): snapshot estático
      // da sessão atual, independente do range multi-day.
      try {
        await loadPivotIntraday();
      } catch (e) {
        logD('[loadData] Pivot load error: $e');
      }

      // Full range for volume filter
      _dateRangeStart = 0;
      _dateRangeEnd = _bars.length;
      _volumeFilterActive = false;
      _filteredVolumeLevels = null;
      // VWAP fonte única do servidor (range multi-day).
      try {
        _vwapHistory =
            await _apiService.getVwapRange(_symbol, startDate, endDate);
        logD('[loadData] Multi-day vwap points: ${_vwapHistory.length}');
      } catch (e) {
        logD('[loadData] Multi-day vwap load error: $e');
      }
      notifyListeners();
    } catch (e) {
      logD('[loadData] Multi-day error: $e');
      logD('[loadData] Stack: ${StackTrace.current}');
    }
  }

  /// Navegação histórica incremental (issue #18): busca do mesmo timeframe,
  /// do dia anterior ao mais antigo já carregado, com prepend + ordenação.
  ///
  /// Batch inteligente (semana útil / mês): se o range carregado já cobre
  /// uma semana útil completa (seg–sex) e o próximo passo cruzaria de
  /// semana, busca a semana anterior inteira de uma vez (pulando fds).
  /// Análogo para mês completo → mês anterior inteiro. Dias sem pregão
  /// (backend retorna vazio) são pulados automaticamente.
  /// Retorna true quando algo foi prependido.
  Future<bool> loadPreviousHistory() async {
    if (_symbol.isEmpty || _isLoadingHistory || !_hasMoreHistory) return false;
    // Sem _guardLocked aqui de propósito: o prepend só ANEXA barras/bubbles
    // à esquerda e não altera a foto congelada no PLAY (filtros/TF); o ritmo
    // das sessions no backend é por horário (bucket do TF), não por índice.
    // Bloquear aqui fazia o botão ← responder "sem dados" com sessão armada.
    _isLoadingHistory = true;
    _historyError = null;
    notifyListeners();
    try {
      final oldest = _rangeStartDate ?? _displayDate ?? DateTime.now();
      final currentEnd = _rangeEndDate ?? _displayDate ?? DateTime.now();
      final loadedDays = <DateTime>{
        for (final b in barsTimeFrameFilter)
          DateTime(b.date.year, b.date.month, b.date.day),
      };
      if (loadedDays.isEmpty && _bars.isNotEmpty) {
        for (final b in _bars) {
          loadedDays.add(DateTime(b.date.year, b.date.month, b.date.day));
        }
      }
      final oldestDay = DateTime(oldest.year, oldest.month, oldest.day);

      // O backend filtra `b.Date >= start && b.Date <= end` com o DateTime
      // exato: fim à meia-noite excluiria todos os candles do dia. Por isso
      // toda consulta usa fim-de-dia inclusivo (23:59:59); o loop por arquivos
      // diários do backend (`start.Date..end.Date`) não é afetado.
      DateTime endOfDay(DateTime d) =>
          DateTime(d.year, d.month, d.day, 23, 59, 59);

      var batch = computePreviousBatch(loadedDays, oldestDay);
      var batchStart = batch.$1;
      var batchEnd = endOfDay(batch.$2);
      final isMultiDayBatch = batch.$1.day != batch.$2.day ||
          batch.$1.month != batch.$2.month ||
          batch.$1.year != batch.$2.year;
      var candidate = isMultiDayBatch
          ? DateTime(batch.$1.year, batch.$1.month, batch.$1.day)
          : DateTime(batch.$2.year, batch.$2.month, batch.$2.day);
      var attempts = 0;
      while (attempts < 10) {
        final bars = await _apiService.getBarRange(
            _symbol, batchStart, batchEnd, _currentConfig.timeFrame);
        if (bars.isNotEmpty) {
          await _prependHistoryRange(
              DateTime(batchStart.year, batchStart.month, batchStart.day),
              batchEnd,
              bars,
              currentEnd);
          return true;
        }
        // Dia(s) sem pregão: recua dia a dia (sem pular: o batch inteligente
        // só vale para o primeiro passo; no skip cada dia é tentado).
        logD(
            '[history] sem dados ${_formatDate(batchStart)}..${_formatDate(batchEnd)}, pulando');
        candidate = candidate.subtract(const Duration(days: 1));
        // Evita loop infinito no passado distante.
        if (candidate.isBefore(DateTime(2015))) {
          _hasMoreHistory = false;
          notifyListeners();
          return false;
        }
        batchStart = DateTime(candidate.year, candidate.month, candidate.day);
        batchEnd = endOfDay(candidate);
        attempts++;
      }
      _hasMoreHistory = false;
      notifyListeners();
      return false;
    } catch (e) {
      _historyError = '$e';
      logD('[history] erro: $e');
      notifyListeners();
      return false;
    } finally {
      _isLoadingHistory = false;
      notifyListeners();
    }
  }

  /// Calcula o próximo batch a buscar dado o conjunto de dias já
  /// carregados e o dia mais antigo. Puro e testável (sem I/O).
  static (DateTime, DateTime) computePreviousBatch(
      Set<DateTime> loadedDays, DateTime oldestDay) {
    final o = DateTime(oldestDay.year, oldestDay.month, oldestDay.day);
    // Mês completo → mês anterior inteiro (precedência sobre semana).
    if (_coversFullMonth(loadedDays, o)) {
      final firstOfMonth = DateTime(o.year, o.month, 1);
      final prevMonthEnd = firstOfMonth.subtract(const Duration(days: 1));
      final prevMonthStart = DateTime(prevMonthEnd.year, prevMonthEnd.month, 1);
      return (prevMonthStart, prevMonthEnd);
    }
    // Semana útil completa (seg–sex da semana de `o`) e `o` é segunda
    // → semana anterior inteira (seg–sex, pulando fds).
    // seg - 7..seg - 3 = seg–sex anterior.
    if (o.weekday == DateTime.monday && _coversFullWorkWeek(loadedDays, o)) {
      final start = o.subtract(const Duration(days: 7));
      final end = o.subtract(const Duration(days: 3));
      return (
        DateTime(start.year, start.month, start.day),
        DateTime(end.year, end.month, end.day)
      );
    }
    // Caso comum: dia anterior ao mais antigo (weekday mantido; fds e
    // feriados são pulados pelo loop de `loadPreviousHistory` quando o
    // backend retorna vazio).
    final prev = o.subtract(const Duration(days: 1));
    return (prev, prev);
  }

  static bool _coversFullWorkWeek(Set<DateTime> loaded, DateTime oldest) {
    final monday = oldest.subtract(Duration(days: oldest.weekday - 1));
    for (var i = 0; i < 5; i++) {
      final d = DateTime(monday.year, monday.month, monday.day + i);
      // DateTime normaliza overflow de dia automaticamente.
      final day = DateTime(d.year, d.month, d.day);
      if (!loaded.contains(day)) return false;
    }
    return true;
  }

  static bool _coversFullMonth(Set<DateTime> loaded, DateTime oldest) {
    final lastDay = DateTime(oldest.year, oldest.month + 1, 0).day;
    for (var day = oldest.day; day <= lastDay; day++) {
      final d = DateTime(oldest.year, oldest.month, day);
      if (d.weekday == DateTime.saturday || d.weekday == DateTime.sunday) {
        continue;
      }
      if (!loaded.contains(DateTime(d.year, d.month, d.day))) return false;
    }
    // Só considera "mês cheio" se o mais antigo está no início do mês
    // (até o 3º dia útil): evita batch mensal no meio do mês.
    var businessSeen = 0;
    for (var day = 1; day <= oldest.day; day++) {
      final d = DateTime(oldest.year, oldest.month, day);
      if (d.weekday != DateTime.saturday && d.weekday != DateTime.sunday) {
        businessSeen++;
      }
    }
    return businessSeen <= 3;
  }

  Future<void> _prependHistoryRange(DateTime batchStart, DateTime batchEnd,
      List<BarStorageItem> newBars, DateTime currentEnd) async {
    final oldFilteredCount = barsTimeFrameFilter.length;
    final oldKeys = <String>{
      for (final b in _bars) '${b.date.toIso8601String()}|${b.timeFrame}',
    };
    final freshBars = <BarStorageItem>[];
    for (final b in newBars) {
      final k = '${b.date.toIso8601String()}|${b.timeFrame}';
      if (!oldKeys.contains(k)) {
        freshBars.add(b);
        oldKeys.add(k);
      }
    }
    // Paridade com _loadMultiDay: mesmo TF, bubbles + estruturas + extremos.
    final bubbles =
        await _apiService.getBubbleRange(_symbol, batchStart, batchEnd);
    final structures = await _apiService.getStructureRange(
        _symbol, batchStart, batchEnd, _currentConfig.structureRangeUpd);
    final bubbleKeys = <String>{
      for (final b in _bubbles)
        '${b.date.toIso8601String()}|${b.agent}|${b.price}|${b.amount}',
    };
    final freshBubbles = <BubbleStorageItem>[];
    for (final b in bubbles) {
      final k = '${b.date.toIso8601String()}|${b.agent}|${b.price}|${b.amount}';
      if (!bubbleKeys.contains(k)) {
        freshBubbles.add(b);
        bubbleKeys.add(k);
      }
    }
    final structKeys = <String>{
      for (final s in _structures) '${s.timeFrame}|${s.date.toIso8601String()}',
    };
    final freshStructures = <StructureStorageItem>[];
    for (final s in structures) {
      if (s.timeFrame == 1440) continue;
      final k = '${s.timeFrame}|${s.date.toIso8601String()}';
      if (!structKeys.contains(k)) {
        freshStructures.add(s);
        structKeys.add(k);
      }
    }

    _bars = [..._bars, ...freshBars]..sort((a, b) => a.date.compareTo(b.date));
    _bubbles = [..._bubbles, ...freshBubbles]
      ..sort((a, b) => a.date.compareTo(b.date));
    _structures = [..._structures, ...freshStructures];
    // VWAP do range prependido (fonte única do servidor).
    try {
      final vwap =
          await _apiService.getVwapRange(_symbol, batchStart, batchEnd);
      final keys = {for (final p in _vwapHistory) p.minute};
      final fresh = vwap.where((p) => !keys.contains(p.minute)).toList();
      if (fresh.isNotEmpty) {
        _vwapHistory = [..._vwapHistory, ...fresh]
          ..sort((a, b) => a.minute.compareTo(b.minute));
      }
    } catch (e) {
      logD('[history] vwap prepend error: $e');
    }

    var knownChanged = false;
    for (final b in freshBubbles) {
      _allBubbleAgents.add(b.agent);
      if (!_currentConfig.knownAgents.contains(b.agent)) {
        _currentConfig.knownAgents.add(b.agent);
        if (!_currentConfig.selectedAgents.contains(b.agent)) {
          _currentConfig.selectedAgents.add(b.agent);
        }
        knownChanged = true;
      }
    }
    if (knownChanged) _saveConfigForSymbol(_symbol);
    _allBubbleAgents.addAll(_currentConfig.selectedAgents);
    _allBubbleAgents.addAll(_currentConfig.knownAgents);

    _recomputeStructureChanges(_structures);

    final newStart = batchStart.isBefore(_rangeStartDate ?? batchStart)
        ? batchStart
        : (_rangeStartDate ?? batchStart);
    _rangeStartDate = DateTime(newStart.year, newStart.month, newStart.day);
    _rangeEndDate = currentEnd;
    // displayDate segue como o dia mais recente (âncora do VWAP intraday).
    _displayDate = currentEnd;

    logD(
        '[history] prepend ${_formatDate(batchStart)}..${_formatDate(batchEnd)} '
        '+${freshBars.length} bars +${freshBubbles.length} bubbles '
        '+${freshStructures.length} struct range=${_formatDate(_rangeStartDate!)}..${_formatDate(currentEnd)}');

    // Extremos do range estendido (paridade com _loadMultiDay).
    await _loadExtremesForRange(_rangeStartDate!, currentEnd);

    // Mantém filtro de volume consistente: desloca a janela pelo delta
    // prependido (barras do TF vigente antes do range antigo).
    final newFilteredCount = barsTimeFrameFilter.length;
    final delta = newFilteredCount - oldFilteredCount;
    if (_volumeFilterActive && delta > 0) {
      _dateRangeStart += delta;
      _dateRangeEnd += delta;
      _applyVolumeFilter(_dateRangeStart, _dateRangeEnd);
    } else {
      _dateRangeStart = 0;
      _dateRangeEnd = newFilteredCount;
      _volumeFilterActive = false;
      _filteredVolumeLevels = null;
      if (_currentConfig.profileAutoByPriceStructure) {
        _applyStructureAutoFilter();
        // Range carregado mudou: re-registra o pedido de janela no backend.
        // ignore: discarded_futures
        _subscribeMarketWindow();
      }
    }
    // Logs de estratégia dos dias novos (timeline acompanha o ←).
    // ignore: discarded_futures
    ensureStrategyHistoryFor(_loadedBarDays);
    notifyListeners();
  }

  Future<void> _loadCumulativeVolume(DateTime start, DateTime end) async {
    // Try last day's snapshot first
    final lastDayVolume = await _apiService.getVolume(_symbol, end);
    if (lastDayVolume != null && lastDayVolume.volumes.isNotEmpty) {
      _volumeLevels = lastDayVolume.volumes;
      logD('[loadData] Volume from last day: ${_volumeLevels.length}');
    } else if (_bars.isNotEmpty) {
      // Fallback: compute from bars' volumeLevel snapshots
      final barsWithVol = _bars
          .where((b) => b.volumeLevel != null && b.volumeLevel!.isNotEmpty)
          .toList();
      if (barsWithVol.isNotEmpty) {
        _volumeLevels = barsWithVol
                .reduce((a, b) => a.date.compareTo(b.date) > 0 ? a : b)
                .volumeLevel ??
            [];
        logD(
            '[loadData] Volume from last bar with vol: ${_volumeLevels.length}');
      }
    }
    notifyListeners();
  }

  Future<void> _loadExtremesForRange(DateTime start, DateTime end) async {
    try {
      final extreme = await _apiService.getExtreme(
        _symbol,
        end, // use end date as reference
        from: start,
        to: end,
      );
      if (extreme != null) {
        _extremes = extreme;
        logD(
            '[loadData] Extremes loaded: ${extreme.extremes.length} (from=$start to=$end)');
      }
    } catch (e) {
      logD('[loadData] Extreme range load error: $e');
    }
  }

  Future<List<StructureStorageItem>> _fetchStructures(
    DateTime date, {
    bool allowRetry = true,
  }) async {
    // Intraday: descarta eventual 1440 da resposta (o diário tem lista,
    // range e rotas próprios e nunca mora em `_structures`).
    List<StructureStorageItem> sanitize(List<StructureStorageItem> src) =>
        src.where((s) => s.timeFrame != 1440).toList();
    var result = sanitize(await _apiService.getStructure(
        _symbol, date, _currentConfig.structureRangeUpd));
    for (var attempt = 0;
        allowRetry && result.isEmpty && attempt < 4;
        attempt++) {
      logD(
          '[loadData] Structures empty on attempt ${attempt + 1}, retrying...');
      await Future.delayed(const Duration(seconds: 2));
      result = sanitize(await _apiService.getStructure(
          _symbol, date, _currentConfig.structureRangeUpd));
    }
    return result;
  }

  Future<void> _refreshStructuresAfterConnection(DateTime date) async {
    try {
      final fetched = await _fetchStructures(date, allowRetry: false);
      if (fetched.isEmpty) return;

      final keys = <String>{
        for (final s in _structures)
          '${s.timeFrame}|${s.date.toIso8601String()}',
      };
      var merged = false;
      for (final s in fetched) {
        final key = '${s.timeFrame}|${s.date.toIso8601String()}';
        if (!keys.contains(key)) {
          _structures.add(s);
          keys.add(key);
          merged = true;
        }
      }
      if (merged) {
        _recomputeStructureChanges(_structures);
        logD('[loadData] Merged ${fetched.length} structures after connection');
      }
    } catch (e) {
      logD('[loadData] Structure refresh after connection error: $e');
    }
  }

  /// Garante que o backend está no mesmo modo intraday salvo no app. Um
  /// restart do servidor (ou uma escrita concorrente de outro timeframe) pode
  /// deixar o arquivo `{Symbol}_StructureMode.json` em manual enquanto o app
  /// segue com `atr_leg/atr_bar`; sem reconciliar, o load lê a série manual e
  /// a estrutura parece ter "resetado" a cada sessão.
  Future<void> _reconcileStructureMode() async {
    if (_symbol.isEmpty) return;
    final saved =
        Defaults.normalizeStructureRangeMode(_currentConfig.structureRangeMode);
    try {
      final backend = await _apiService.getStructureMode(_symbol);
      if (backend == null) return;
      final current = Defaults.normalizeStructureRangeMode(
          backend['Mode'] as String? ?? backend['mode'] as String?);
      if (current == saved) return;
      logD('[structureMode] backend=$current app=$saved em $_symbol; '
          'reaplicando');
      final structures = await _apiService.setStructureMode(_symbol, saved);
      _structures = structures.where((s) => s.timeFrame != 1440).toList();
      _recomputeStructureChanges(_structures);
    } catch (e) {
      logD('[structureMode] reconcile error: $e');
    }
  }

  /// Mesma reconciliação do modo intraday, mas para o 1440 da análise diária.
  Future<void> _reconcileDailyStructureMode() async {
    if (_symbol.isEmpty) return;
    final saved = Defaults.normalizeStructureRangeMode(
        _currentConfig.daily.structureRangeMode);
    try {
      final backend = await _apiService.getStructureMode(_symbol);
      if (backend == null) return;
      final current = Defaults.normalizeStructureRangeMode(
          backend['DailyMode'] as String? ?? backend['dailyMode'] as String?);
      if (current == saved) return;
      logD('[dailyStructureMode] backend=$current app=$saved em $_symbol; '
          'reaplicando');
      await _apiService.setStructureModeForTimeFrame(_symbol, 1440, saved);
    } catch (e) {
      logD('[dailyStructureMode] reconcile error: $e');
    }
  }

  String _formatDate(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  /// Checks if a date is within the loaded range (for multi-day mode)
  /// In intraday mode, always returns true
  bool _isInLoadedRange(DateTime date) {
    if (_currentConfig.dateRangeMode == DateRangeMode.intraday) return true;
    if (_rangeStartDate == null || _rangeEndDate == null) return false;
    final dateOnly = DateTime(date.year, date.month, date.day);
    final startOnly = DateTime(
        _rangeStartDate!.year, _rangeStartDate!.month, _rangeStartDate!.day);
    final endOnly =
        DateTime(_rangeEndDate!.year, _rangeEndDate!.month, _rangeEndDate!.day);
    // Allow today's live data even if outside range
    final now = DateTime.now();
    final todayOnly = DateTime(now.year, now.month, now.day);
    if (dateOnly == todayOnly) return true;
    return !dateOnly.isBefore(startOnly) && !dateOnly.isAfter(endOnly);
  }

  void _startProcessLoop() {
    _processTimer?.cancel();
    _processLoop();
  }

  void _processLoop() async {
    while (_signalRService.started) {
      final loopStart = DateTime.now();
      try {
        await Future.delayed(Duration(milliseconds: _throttlingDelayMs));

        if (!_chartGenInProgress) {
          _chartGenInProgress = true;
          _onChartUpdate();
          _chartGenInProgress = false;
          _lastChartUpdate = DateTime.now();
        }
      } catch (e) {
        logD('ProcessLoop error: $e');
      }

      final elapsed = DateTime.now().difference(loopStart);
      if (elapsed.inMilliseconds < _throttlingDelayMs) {
        await Future.delayed(Duration(
            milliseconds: _throttlingDelayMs - elapsed.inMilliseconds));
      }
    }
  }

  void _startWatchdog() {
    _watchdogTimer?.cancel();
    _watchdogTimer = Timer.periodic(const Duration(seconds: 5), (_) async {
      final elapsed = DateTime.now().difference(_lastChartUpdate);
      if (elapsed.inSeconds > 10) {
        logD('[WATCHDOG] Chart sem update há ${elapsed.inSeconds}s - recovery');

        if (_signalRService.started && !_signalRService.isConnected) {
          // Idempotente: não interrompe um reconnect em andamento; apenas
          // garante que haja uma tentativa ativa quando o serviço estiver
          // parado em `disconnected`.
          await _signalRService.ensureConnected();
        }
      }
    });
  }

  // --- SignalR Handlers ---

  void _handleCloseBar(BarStorageItem bar) {
    if (bar.date == DateTime(0)) return;
    if (!_isInLoadedRange(bar.date)) return;

    final existingIndex = _bars
        .indexWhere((b) => b.date == bar.date && b.timeFrame == bar.timeFrame);
    if (existingIndex >= 0) {
      final existing = _bars[existingIndex];
      _bars[existingIndex] = _preserveVolumeLevel(bar, existing);
    } else {
      _bars.add(bar);
    }

    final filteredCount = barsTimeFrameFilter.length;
    if (filteredCount > 0 && _dateRangeEnd >= filteredCount - 1) {
      _dateRangeEnd = filteredCount;
      _applyVolumeFilter(_dateRangeStart, _dateRangeEnd);
    }
    _refreshTodayDailyBar();

    notifyListeners();
  }

  void _handleCurrentBar(BarStorageItem bar) {
    if (!_isInLoadedRange(bar.date)) return;
    final existingIndex = _bars
        .indexWhere((b) => b.date == bar.date && b.timeFrame == bar.timeFrame);
    if (existingIndex >= 0) {
      final existing = _bars[existingIndex];
      bar = _preserveVolumeLevel(bar, existing);
      _bars[existingIndex] = bar;
    } else {
      _bars.add(bar);
    }
    _currentBar = bar;

    final filteredCount = barsTimeFrameFilter.length;
    if (filteredCount > 0 && _dateRangeEnd >= filteredCount - 1) {
      _dateRangeEnd = filteredCount;
      _applyVolumeFilter(_dateRangeStart, _dateRangeEnd);
    }
    _refreshTodayDailyBar();

    notifyListeners();
  }

  /// Barra diária ao vivo (snapshot 1440 do throttling, 4x/s): upsert na
  /// lista do split diário, mesmo caminho de atualização do 2min.
  /// Ignora snapshots vazios (serviço recém-iniciado, Date 0001-01-01) e
  /// nada faz com o painel fechado e sem histórico (lazy da issue #12).
  void _handleDailyBar(BarStorageItem bar) {
    if (bar.timeFrame != 1440 || bar.date.year < 2020) return;
    if (_symbol.isEmpty) return;
    if (_dailyBars.isEmpty && !_currentConfig.daily.panelVisible) return;
    final day = DateTime(bar.date.year, bar.date.month, bar.date.day);
    final live = BarStorageItem(
      date: day,
      symbol: _symbol,
      timeFrame: 1440,
      open: bar.open,
      high: bar.high,
      low: bar.low,
      close: bar.close,
      volume: bar.volume,
    );
    final idx = _dailyBars.indexWhere((b) =>
        b.date.year == day.year &&
        b.date.month == day.month &&
        b.date.day == day.day);
    if (idx >= 0) {
      _dailyBars[idx] = live;
    } else {
      _dailyBars.add(live);
      _dailyBars.sort((a, b) => a.date.compareTo(b.date));
      _maybeExtendDailyManualRange();
    }
    notifyListeners();
  }

  BarStorageItem _preserveVolumeLevel(
      BarStorageItem incoming, BarStorageItem existing) {
    if ((incoming.volumeLevel == null || incoming.volumeLevel!.isEmpty) &&
        (existing.volumeLevel != null && existing.volumeLevel!.isNotEmpty)) {
      return incoming.copyWith(volumeLevel: existing.volumeLevel);
    }
    return incoming;
  }

  void _handleNewBubble(BubbleStorageItem data) {
    if (!_isInLoadedRange(data.date)) return;
    // Auto-seleciona apenas na primeira aparição do agente. Se o usuário
    // desmarcar depois, não será reselecionado ao reaparecer em outro dia.
    if (!_currentConfig.knownAgents.contains(data.agent)) {
      _currentConfig.knownAgents.add(data.agent);
      if (!_currentConfig.selectedAgents.contains(data.agent)) {
        _currentConfig.selectedAgents.add(data.agent);
      }
      _saveConfigForSymbol(_symbol);
    }
    _allBubbleAgents.add(data.agent);
    _bubbles.add(data);
    if (_bubbles.length > maxBubbles) {
      _bubbles.removeRange(0, _bubbles.length - maxBubbles);
    }
    if (bubbleSoundEnabled && _bubblePassesFilters(data)) {
      _audioService.playNotification(volume: bubbleSoundVolume);
    }
    notifyListeners();
  }

  bool _bubblePassesFilters(BubbleStorageItem b) {
    if (bubbleAmountFilter) {
      final threshold = getThreshold(b.agent);
      if (b.amount < threshold) return false;
    }
    if (bubbleAgentsFilter) {
      if (!selectedAgents.contains(b.agent)) return false;
    }
    return true;
  }

  void _handleVolumeUpdate(VolumeLevelStorageItem volumes) {
    // Volume updates are for current day - check if today is in range
    final today = DateTime.now();
    final todayOnly = DateTime(today.year, today.month, today.day);
    if (!_isInLoadedRange(todayOnly)) return;
    _volumeLevels = volumes.volumes;

    if (barsTimeFrameFilter.isNotEmpty) {
      _applyVolumeFilter(_dateRangeStart, _dateRangeEnd);
    }

    notifyListeners();
  }

  void _handleNewStructure(StructureStorageItem structure) {
    // Diário (1440) chega via push em eventos discretos (virada do dia ou
    // fim do regen do Confirm): upsert no histórico 1440. O D0 no chart é
    // forward-fill daqui (ver buildDailyChartData) — estático, sem recalcular
    // a cada tick.
    if (structure.timeFrame == 1440) {
      if (structure.symbol != _symbol || structure.date.year < 2020) return;
      final day = DateTime(
          structure.date.year, structure.date.month, structure.date.day);
      final item = StructureStorageItem(
        date: day,
        symbol: structure.symbol,
        timeFrame: 1440,
        upBorder: structure.upBorder,
        downBorder: structure.downBorder,
        upAuxBorder: structure.upAuxBorder,
        downAuxBorder: structure.downAuxBorder,
      );
      final idx = _structures1440History.indexWhere((s) =>
          s.symbol == _symbol &&
          s.timeFrame == 1440 &&
          s.date.year == day.year &&
          s.date.month == day.month &&
          s.date.day == day.day);
      if (idx >= 0) {
        _structures1440History[idx] = item;
      } else {
        _structures1440History.add(item);
        _structures1440History.sort((a, b) => a.date.compareTo(b.date));
      }
      notifyListeners();
      // Push 1440: a janela diária é resolvida pelo backend (fonte única).
      // Pede o snapshot atualizado para reancorar perfil + topos; o push
      // SignalR (`ReceiveOnMarketWindow`) também traz a versão mais recente.
      // Nunca durante um Confirm em voo: o sync terminal do Confirm (com
      // histórico recém-recarregado) é autoritativo.
      if (_currentConfig.daily.profileAutoByPriceStructure &&
          !_isDailyLoading &&
          !_isDailyStructureUpdating &&
          !_isDailyStructureConfirmRunning &&
          !_isDailyProfileLoading &&
          !_isDailyExtremeLoading) {
        // ignore: discarded_futures
        refreshMarketWindow();
      }
      return;
    }
    if (structure.symbol != _symbol ||
        structure.timeFrame != _currentConfig.timeFrame) {
      return;
    }
    if (!_isInLoadedRange(structure.date)) return;
    _structures.add(structure);
    if (_lastUpBorder != null && structure.upBorder != _lastUpBorder) {
      _structureChanges.insert(
          0,
          StructureChangeItem(
            date: structure.date,
            isUp: true,
            oldValue: _lastUpBorder!,
            newValue: structure.upBorder,
          ));
    }
    if (_lastDownBorder != null && structure.downBorder != _lastDownBorder) {
      _structureChanges.insert(
          0,
          StructureChangeItem(
            date: structure.date,
            isUp: false,
            oldValue: _lastDownBorder!,
            newValue: structure.downBorder,
          ));
    }
    _lastUpBorder = structure.upBorder;
    _lastDownBorder = structure.downBorder;
    if (_currentConfig.profileAutoByPriceStructure) {
      _applyStructureAutoFilter();
    }
    notifyListeners();
  }

  void _recomputeStructureChanges(List<StructureStorageItem> structures) {
    _structureChanges.clear();
    final relevant = structures
        .where((s) =>
            s.symbol == _symbol && s.timeFrame == _currentConfig.timeFrame)
        .toList();
    if (relevant.length < 2) {
      if (relevant.isNotEmpty) {
        _lastUpBorder = relevant.last.upBorder;
        _lastDownBorder = relevant.last.downBorder;
      }
      return;
    }
    final sorted = List<StructureStorageItem>.from(relevant)
      ..sort((a, b) => a.date.compareTo(b.date));
    for (int i = 1; i < sorted.length; i++) {
      final prev = sorted[i - 1];
      final curr = sorted[i];
      if (curr.upBorder != prev.upBorder) {
        _structureChanges.add(StructureChangeItem(
          date: curr.date,
          isUp: true,
          oldValue: prev.upBorder,
          newValue: curr.upBorder,
        ));
      }
      if (curr.downBorder != prev.downBorder) {
        _structureChanges.add(StructureChangeItem(
          date: curr.date,
          isUp: false,
          oldValue: prev.downBorder,
          newValue: curr.downBorder,
        ));
      }
    }
    _lastUpBorder = sorted.last.upBorder;
    _lastDownBorder = sorted.last.downBorder;
    final reversed = _structureChanges.reversed.toList();
    _structureChanges
      ..clear()
      ..addAll(reversed);
  }

  void _handleMissedBars(List<BarStorageItem> bars) {
    for (final bar in bars) {
      _handleCloseBar(bar);
    }
  }

  void _handleMissedBubbles(List<BubbleStorageItem> bubbles) {
    for (final b in bubbles) {
      _handleNewBubble(b);
    }
  }

  // --- Volume Filter ---
  int _dateRangeStart = 0;
  int _dateRangeEnd = 0;
  int get dateRangeStart => _dateRangeStart;
  int get dateRangeEnd => _dateRangeEnd;
  int get barsCount => barsTimeFrameFilter.length;

  void applyVolumeFilter(int start, int end) {
    _applyVolumeFilter(start, end);
  }

  /// Aplica a janela do automode intraday resolvida pelo BACKEND (fonte
  /// única): start = índice da barra cujo date == `intraday.from`, end =
  /// total. Sem o snapshot do backend, mantém o range completo (sem filtro)
  /// até o push/subscribe trazer a janela — nunca recalcula a perna aqui.
  void _applyStructureAutoFilter() {
    final bars = barsTimeFrameFilter;
    if (bars.isEmpty) return;
    final end = bars.length;
    final win = _marketWindow;
    if (win == null ||
        win.symbol != _symbol ||
        win.timeFrame != _currentConfig.timeFrame) {
      _applyVolumeFilter(0, end);
      return;
    }
    var start = -1;
    for (int i = 0; i < bars.length; i++) {
      if (!bars[i].date.isBefore(win.intraday.from)) {
        start = i;
        break;
      }
    }
    if (start < 0 || bars[start].date.isAfter(win.intraday.to)) {
      _applyVolumeFilter(0, end);
      return;
    }
    _applyVolumeFilter(start.clamp(0, end - 1), end);
  }

  void _applyVolumeFilter(int start, int end) {
    _dateRangeStart = start;
    _dateRangeEnd = end;

    final count = barsTimeFrameFilter.length;
    if (count == 0) return;

    final filtered = _computeWindowVolume(start, end);
    if (filtered == null) {
      // Range completo: perfil cumulativo ao vivo, sem subtrair snapshot algum.
      _filteredVolumeLevels = null;
      _volumeFilterActive = false;
    } else {
      _filteredVolumeLevels = filtered;
      _volumeFilterActive = true;
    }

    notifyListeners();
    _syncExtremesPeriod();
  }

  /// Calcula o perfil de volume da janela [start, end] (end inclusivo).
  /// Retorna `null` quando a janela cobre o range completo (perfil cumulativo
  /// ao vivo). Nunca retorna o `_volumeLevels` do período inteiro para uma
  /// janela parcial quando a referência de início não tem snapshot — barras ao
  /// vivo chegam sem `VolumeLevel` — evitando mostrar o volume do dia todo.
  List<VolumeLevel>? _computeWindowVolume(int start, int end) {
    final bars = barsTimeFrameFilter;
    final count = bars.length;
    if (count == 0) return null;

    // Range completo (dia inteiro): mostra o perfil cumulativo ao vivo,
    // sem subtrair snapshot algum (paridade com NewMapFlow.razor).
    if (start <= 0 && end >= count) return null;

    final startIdx = start - 1;
    final endIdx = end.clamp(0, count - 1);
    final endBar = bars[endIdx];

    // Referência de fim: snapshot do último candle da janela; se ausente
    // (barra ao vivo sem VolumeLevel), usa o cumulativo ao vivo.
    final endLevels =
        (endBar.volumeLevel != null && endBar.volumeLevel!.isNotEmpty)
            ? endBar.volumeLevel!
            : _volumeLevels;

    // Referência de início: start==0 → sem barra anterior (primeiro candle
    // incluso); senão snapshot da barra anterior, com fallback para a barra
    // anterior mais próxima que tenha snapshot.
    final List<VolumeLevel> startLevels;
    if (startIdx < 0) {
      startLevels = const [];
    } else {
      final startBar = bars[startIdx];
      startLevels =
          (startBar.volumeLevel != null && startBar.volumeLevel!.isNotEmpty)
              ? startBar.volumeLevel!
              : _findPreviousSnapshot(startIdx - 1);
    }

    if (endLevels.isEmpty) return const <VolumeLevel>[];

    final result = startLevels.isEmpty
        ? List<VolumeLevel>.of(endLevels)
        : VolumeLevelStorageItem.operation(endLevels, startLevels, 'Diff');
    result.sort((a, b) => a.price.compareTo(b.price));
    return result;
  }

  List<VolumeLevel> _findPreviousSnapshot(int fromIndex) {
    final bars = barsTimeFrameFilter;
    for (int i = fromIndex; i >= 0; i--) {
      final b = bars[i];
      if (b.volumeLevel != null && b.volumeLevel!.isNotEmpty) {
        return b.volumeLevel!;
      }
    }
    return const <VolumeLevel>[];
  }

  // --- Structure ---

  Future<void> setMinDistanceStructure(double minDistance) async {
    if (_guardLocked('setMinDistanceStructure')) return;
    final structures =
        await _apiService.setStructureDistance(_symbol, minDistance);
    // Defesa: a resposta pode incluir o 1440 (range diário próprio);
    // o intraday nunca o armazena em `_structures`.
    _structures = structures.where((s) => s.timeFrame != 1440).toList();
    _recomputeStructureChanges(_structures);
    notifyListeners();
  }

  // --- Positions & Orders ---

  void _startTradingPolling() {
    _tradingPollTimer?.cancel();
    _tradingHistoryPollTimer?.cancel();
    unawaited(refreshTradingData());
    unawaited(refreshTradingHistory());
    _tradingPollTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(refreshTradingData());
    });
    _tradingHistoryPollTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      unawaited(refreshTradingHistory());
    });
  }

  /// Atualiza posições e ordens em aberto independentemente de o drawer de
  /// trading estar visível. Guarda contra sobreposição de requisições.
  Future<void> refreshTradingData() async {
    final api = _tradingApiService;
    if (api == null || _tradingRefreshInFlight) return;
    _tradingRefreshInFlight = true;
    List<PositionInfo>? freshPositions;
    List<OrderInfo>? freshOrders;
    try {
      await Future.wait([
        () async {
          try {
            freshPositions = await api.getPositions();
          } catch (_) {
            // mantém a lista anterior
          }
        }(),
        () async {
          try {
            freshOrders = await api.getOpenOrders();
          } catch (_) {
            // mantém a lista anterior
          }
        }(),
      ]);

      var changed = false;
      if (freshPositions != null &&
          !_samePositions(_positions, freshPositions!)) {
        _positions = freshPositions!;
        changed = true;
      }
      if (freshOrders != null && !_sameOrders(_orders, freshOrders!)) {
        _orders = freshOrders!;
        changed = true;
      }
      if (changed) notifyListeners();
    } finally {
      _tradingRefreshInFlight = false;
    }
  }

  /// Atualiza o histórico de trades do símbolo atual. O intervalo de 1 min
  /// evita consultas pesadas sem perder a atualização do overlay do gráfico.
  Future<void> refreshTradingHistory() async {
    final api = _tradingApiService;
    if (api == null || _symbol.isEmpty || _tradingHistoryRefreshInFlight) {
      return;
    }
    _tradingHistoryRefreshInFlight = true;
    try {
      final today = DateTime.now();
      final fromDate = _historyTodayOnly
          ? '${today.year}-${today.month.toString().padLeft(2, '0')}-${today.day.toString().padLeft(2, '0')}'
          : '';
      final fresh =
          (await api.getHistory(_symbol, fromDate: fromDate)).reversed.toList();
      if (!_sameHistory(_history, fresh)) {
        _history = fresh;
        notifyListeners();
      }
    } catch (_) {
      // mantém o histórico anterior
    } finally {
      _tradingHistoryRefreshInFlight = false;
    }
  }

  Future<void> setHistoryTodayOnly(bool value) async {
    if (_historyTodayOnly == value) return;
    _historyTodayOnly = value;
    await _preferencesService.setBool('HistoryTodayOnly', value);
    notifyListeners();
    await refreshTradingHistory();
  }

  /// Persiste a aba escolhida no drawer para reabrir na mesma seção.
  void setDrawerTabIndex(int value) {
    final clamped = value.clamp(0, 7).toInt();
    if (_drawerTabIndex == clamped) return;
    _drawerTabIndex = clamped;
    _preferencesService.setInt('DrawerTabIndex', clamped);
  }

  /// Persiste a aba escolhida no drawer do painel diário.
  void setDailyDrawerTabIndex(int value) {
    final clamped = value.clamp(0, 3).toInt();
    if (_dailyDrawerTabIndex == clamped) return;
    _dailyDrawerTabIndex = clamped;
    _preferencesService.setInt('DailyDrawerTabIndex', clamped);
  }

  /// Persiste a strategy escolhida na aba Estratégias.
  void setSelectedStrategy(String? name) {
    final value = name ?? '';
    if (_selectedStrategy == value) return;
    _selectedStrategy = value;
    _preferencesService.setString('SelectedStrategy', value);
  }

  bool _samePositions(List<PositionInfo> a, List<PositionInfo> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i];
      final y = b[i];
      if (x.ticket != y.ticket ||
          x.type != y.type ||
          x.volume != y.volume ||
          x.priceOpen != y.priceOpen ||
          x.priceCurrent != y.priceCurrent ||
          x.profit != y.profit ||
          x.sl != y.sl ||
          x.tp != y.tp) {
        return false;
      }
    }
    return true;
  }

  bool _sameOrders(List<OrderInfo> a, List<OrderInfo> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i];
      final y = b[i];
      if (x.ticket != y.ticket ||
          x.type != y.type ||
          x.volume != y.volume ||
          x.priceOpen != y.priceOpen ||
          x.sl != y.sl ||
          x.tp != y.tp ||
          x.state != y.state) {
        return false;
      }
    }
    return true;
  }

  bool _sameHistory(List<HistoryDeal> a, List<HistoryDeal> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i];
      final y = b[i];
      if (x.ticket != y.ticket ||
          x.type != y.type ||
          x.volume != y.volume ||
          x.price != y.price ||
          x.profit != y.profit ||
          x.time != y.time) {
        return false;
      }
    }
    return true;
  }

  void updatePositions(List<PositionInfo> positions) {
    _positions = positions;
    notifyListeners();
  }

  void updateOrders(List<OrderInfo> orders) {
    _orders = orders;
    notifyListeners();
  }

  void updateHistory(List<HistoryDeal> history) {
    _history = history;
    notifyListeners();
  }

  // --- Chart callback ---

  void _onChartUpdate() {
    notifyListeners();
  }

  // --- Dispose ---

  void reset() {
    _processTimer?.cancel();
    _watchdogTimer?.cancel();
    _tradingPollTimer?.cancel();
    _tradingHistoryPollTimer?.cancel();
    _tradingPollTimer = null;
    _tradingHistoryPollTimer = null;
    _tradingRefreshInFlight = false;
    _tradingHistoryRefreshInFlight = false;
    _dailyExtremeConfigTimer?.cancel();
    _dailyPivotSyncTimer?.cancel();
    _stopDailyLiveRefresh();
    _stopStrategyPolling();
    _signalRService.dispose();
    _audioService.dispose();
    if (_ownsStrategyService) _strategyService.dispose();
  }

  @override
  void dispose() {
    reset();
    super.dispose();
  }
}
