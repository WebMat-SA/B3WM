import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'chart_data.dart';
import 'chart_painter.dart';
import 'chart_fixed_painter.dart';
import 'chart_price_scale.dart';
import 'measure_ruler.dart';
import 'strategy_timeline_lane.dart';
import '../../../models/defaults.dart';
import '../../../models/trade_models.dart';
import '../../../services/trading_service.dart';
import '../../../services/state_service.dart';
import '../../../services/strategy_service.dart';

class MapFlowChart extends StatefulWidget {
  final ChartData data;

  /// Exibe a faixa timeline ⓘ das estratégias. Desligado no gráfico diário.
  final bool showStrategyTimeline;

  /// Botão ← de histórico incremental (issue #18). Ligado só no intraday;
  /// o gráfico diário passa false (default) e não muda.
  final bool showHistoryButton;
  final bool isHistoryLoading;
  final bool hasMoreHistory;
  final Future<void> Function()? onLoadHistory;

  /// Identifica a instância diária (1D) vs intraday: o zoom Y é persistido
  /// por símbolo e separado (`StateService.preview/commitYZoom` com
  /// `isDaily`), então cada gráfico espelha só o seu campo.
  final bool isDaily;
  const MapFlowChart(
      {super.key,
      required this.data,
      this.showStrategyTimeline = true,
      this.showHistoryButton = false,
      this.isHistoryLoading = false,
      this.hasMoreHistory = true,
      this.onLoadHistory,
      this.isDaily = false});

  @override
  // ignore: library_private_types_in_public_api
  _MapFlowChartState createState() => _MapFlowChartState();
}

class _MapFlowChartState extends State<MapFlowChart>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  /// Altura da faixa timeline ⓘ (sobre a base da área de candles).
  static const double _strategyLaneHeight = 26.0;
  final TransformationController _controller = TransformationController();
  final FocusNode _focusNode = FocusNode();
  double _yZoom = 1.0;

  /// Debounce do commit do viewport: o scroll do mouse não tem evento de fim,
  /// então a persistência acontece ~800ms após o último tick (paridade com
  /// `_schedulePivotIntradaySync` do `StateService`).
  Timer? _viewportCommitTimer;

  /// Há captura de viewport ainda não gravada no disco (flush no `dispose`
  /// para não perder o estado ao fechar o programa durante o debounce).
  bool _viewportDirty = false;
  double? _hoverY;
  int? _hoverCandleIndex;
  int? _timelineHoverIndex;
  BubblePoint? _hoveredBubble;
  HistoryDealPoint? _hoveredHistory;
  Offset? _hoverPos;
  bool _initialFitDone = false;
  double _lastCandleAreaWidth = 0;
  double _lastVirtualCandleWidth = 0;
  double _lastFitAreaWidth = 0;
  double _lastFitAreaHeight = 0;
  double _lastCandleAreaHeight = 0;
  Matrix4? _gestureStartMatrix;
  final double _gestureStartScale = 1;
  final Offset _gestureAccumDelta = Offset.zero;
  double _minAllowedScale = 0.7;
  bool _isClamping = false;
  final Set<int> _closingTickets = {};
  final Set<int> _cancellingTickets = {};
  late final AnimationController _loadingCtrl;

  /// Escala preço↔Y do range de candles visíveis. Recalculada quando o
  /// viewport X muda (zoom/pan), o Y-zoom muda, o dado troca ou a área muda.
  /// Mantém `ytop`/`ybottom` fixos no zoom X porque os extremos visíveis
  /// caem sempre em coordenadas constantes do child.
  ChartPriceScale _yScale = const ChartPriceScale(min: 0, max: 0);
  ChartData? _yScaleData;
  int _yScaleCandleCount = -1;
  double _yScaleScaleX = double.nan;
  double _yScaleTx = double.nan;
  double _yScaleYZoom = double.nan;
  double _yScaleAreaWidth = double.nan;
  double _yScaleAreaHeight = double.nan;

  // Régua de medição (issue #20): toggle 📏 + Ctrl+drag medem, drag puro dá pan.
  // O InteractiveViewer aceita todos os botões por padrão, então enquanto
  // mede (`_isMeasuring`) o pan é suprimido via `_panEnabled = false` + o
  // bloqueio de translação em `_onTransformChanged`. Fora da medição o pan
  // esquerdo/direito e o touch seguem livres.
  bool _panEnabled = true;
  bool _isMeasuring = false;
  bool _rulerMode = false;
  int? _measureIdx1;
  int? _measureIdx2;
  double? _measurePrice1;
  double? _measurePrice2;
  Offset? _measureCursorLocal;
  Offset? _measureDownLocal;
  Matrix4? _measureBlockMatrix;
  Offset? _pendingTapDownLocal;
  // Ordem limite (issue #48): Shift+clique = compra, Alt+clique = venda.
  // O botão C/V e a funcionalidade são regidos pelo mesmo flag do painel de
  // trading (`Mostrar Ordens em Aberto`), persistido por símbolo.
  String? _pendingOrderModifier;
  bool _placingLimitOrder = false;
  OrderInfo? _draggingOrder;
  double? _dragOrderPrice;
  Offset? _dragOrderStartLocal;
  bool _dragOrderMoved = false;
  // Arrasto de gain/loss da posição (RF1/RF2). A partir da linha de entrada
  // o tipo (tp/sl) é deduzido pelo lado do preço; a partir de uma linha de
  // saída existente o tipo já vem definido.
  PositionInfo? _draggingExitPosition;
  String? _draggingExitKind;
  double? _draggingExitPrice;
  Offset? _draggingExitStartLocal;
  bool _draggingExitMoved = false;
  bool _draggingExitFromEntry = false;
  final Set<int> _modifyingTickets = {};
  int? _hoveredClosePositionTicket;
  int? _hoveredCloseOrderTicket;
  ({int ticket, String kind})? _hoveredCloseExit;
  final Set<String> _cancellingExitKeys = {};
  // Modificadores rastreados localmente. O HardwareKeyboard pode ficar
  // "preso" com Alt pressionado após Alt+Tab (o key-up vai para outra janela),
  // então zeramos este conjunto ao perder o foco do app.
  final Set<LogicalKeyboardKey> _modifierKeysDown = <LogicalKeyboardKey>{};
  // Botão direito: clique sem arrasto sobre uma bubble abre o trigger manual
  // (arrasto continua sendo pan). Guardado no down p/ decidir no up.
  Offset? _rightDownLocal;
  BubblePoint? _rightDownBubble;
  bool _manualTriggerBusy = false;

  @override
  void initState() {
    super.initState();
    _yZoom = widget.data.yZoom;
    _yScale = ChartPriceScale(
      min: widget.data.minPrice,
      max: widget.data.maxPrice,
      yZoom: _yZoom,
    );
    _controller.addListener(_onTransformChanged);
    HardwareKeyboard.instance.addHandler(_handleLimitOrderPreviewKey);
    WidgetsBinding.instance.addObserver(this);
    _loadingCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 800),
    )..addListener(() {
        if (mounted) setState(() {});
      });
  }

  /// Primeiro/último índice de candle que intersecta o viewport X (em
  /// coordenadas do child, largura `viewerW`). Mesmo `stepX`/recorte do
  /// `ChartFixedPainter._drawXAxis`. Retorna `null` se nada está visível.
  (int, int)? _visibleIndexRange(double viewerW, int count) {
    if (count <= 0 || !viewerW.isFinite || viewerW <= 0) return null;
    final m = _controller.value;
    final sx = m[0];
    final tx = m.getTranslation().x;
    if (!sx.isFinite || sx <= 0) return null;
    const step = 8.0;
    final startChildX = -tx / sx;
    final endChildX = (viewerW - tx) / sx;
    final first = ((startChildX - step / 2) / step).floor();
    final last = ((endChildX - step / 2) / step).ceil();
    if (first > count - 1 || last < 0) return null;
    return (first.clamp(0, count - 1), last.clamp(0, count - 1));
  }

  /// Recalcula [_yScale] a partir dos candles visíveis (high/low). Usa cache
  /// por (dado, contagem, escala X, tx, yZoom, área) para não varrer os
  /// visíveis a cada rebuild de hover.
  void _ensureYScale() {
    final n = widget.data.candles.length;
    final m = _controller.value;
    final sx = m[0];
    final tx = m.getTranslation().x;
    final areaW = _lastCandleAreaWidth;
    final areaH = _lastCandleAreaHeight;

    if (identical(widget.data, _yScaleData) &&
        _yScaleCandleCount == n &&
        _yScaleScaleX == sx &&
        _yScaleTx == tx &&
        _yScaleYZoom == _yZoom &&
        _yScaleAreaWidth == areaW &&
        _yScaleAreaHeight == areaH) {
      return;
    }

    ChartPriceScale next;
    final viewerW = areaW - ChartFixedPainter.rightReserved;
    final range = _visibleIndexRange(viewerW, n);
    if (range == null) {
      next = ChartPriceScale.fallback(widget.data, yZoom: _yZoom);
    } else {
      final candles = widget.data.candles;
      var lo = double.infinity;
      var hi = double.negativeInfinity;
      for (var i = range.$1; i <= range.$2; i++) {
        final c = candles[i];
        if (c.low < lo) lo = c.low;
        if (c.high > hi) hi = c.high;
      }
      next = (lo.isFinite && hi.isFinite && hi > lo)
          ? ChartPriceScale(min: lo, max: hi, yZoom: _yZoom)
          : ChartPriceScale.fallback(widget.data, yZoom: _yZoom);
    }

    _yScale = next;
    _yScaleData = widget.data;
    _yScaleCandleCount = n;
    _yScaleScaleX = sx;
    _yScaleTx = tx;
    _yScaleYZoom = _yZoom;
    _yScaleAreaWidth = areaW;
    _yScaleAreaHeight = areaH;
  }

  void _onTransformChanged() {
    if (_isMeasuring && _measureBlockMatrix != null) {
      // Bloqueia o pan do botão esquerdo durante a medição.
      final cur = _controller.value;
      final blocked = _measureBlockMatrix!;
      final ctx = cur.getTranslation().x;
      final cty = cur.getTranslation().y;
      final btx = blocked.getTranslation().x;
      final bty = blocked.getTranslation().y;
      if (ctx != btx || cty != bty) {
        if (!_isClamping) {
          _isClamping = true;
          final m = cur.clone();
          m.setTranslationRaw(btx, bty, cur.getTranslation().z);
          _controller.value = m;
          _isClamping = false;
          return;
        }
      }
    }
    if (!_isClamping) _clampPan();
    if (mounted) setState(() {});
  }

  void _clampPan() {
    _ensureYScale();
    final m = _controller.value;
    final s = m.getMaxScaleOnAxis();
    final tx = m.getTranslation().x;
    final ty = m.getTranslation().y;

    final childW = _lastVirtualCandleWidth;
    final childH = _lastCandleAreaHeight;
    final viewerW = _lastCandleAreaWidth - ChartFixedPainter.rightReserved;
    final viewerH = _lastCandleAreaHeight;

    if (childW <= 0 || childH <= 0 || viewerW <= 0 || viewerH <= 0) return;
    if (!s.isFinite || s <= 0) return;
    // X usa a escala X (m[0]): o zoom X por roda e o zoom Y por label são
    // independentes, então as escalas podem divergir.
    final sx = m[0].isFinite && m[0] > 0 ? m[0].toDouble() : s;

    // Mínimo sempre visível (em vez de margem além do sumiço): garante que
    // os candles nunca saiam 100% da tela. Em pixels de tela.
    // X: max(20% viewerW, 10 candles * stepX * scale), com piso/teto e
    // fallback para não inverter o intervalo quando há poucos candles.
    const stepX = 8.0; // 6.0 width + 2.0 spacing (igual ao build)
    const minCandles = 10;
    final rawMinX = (viewerW * 0.20).clamp(80.0, 400.0).toDouble();
    final needX = minCandles * stepX * sx;
    final minVisibleX =
        min(min(max(rawMinX, needX), childW * sx), viewerW).toDouble();
    // Y: âncora na banda de preço (min..max) em vez do filho cheio — o filho
    // tem a mesma altura do viewer, então overlap de filho não garante preço
    // visível. Com zoom-in a banda fica maior que a tela: nesse caso ela tem
    // que COBRIR o viewport (sem vazio acima do max nem abaixo do min). Com
    // zoom-out (banda menor), ela fica CONTIDA com respiro proporcional.
    final minX = minVisibleX - childW * sx;
    final maxX = viewerW - minVisibleX;
    double minY;
    double maxY;
    final range = _yScale.priceRange;
    final areaH = _lastCandleAreaHeight;
    final sy = m[5].isFinite && m[5] > 0 ? m[5].toDouble() : s;
    if (range > 0 && areaH > 0) {
      final yTop = _toChildY(_yScale.max, areaH);
      final yBot = _toChildY(_yScale.min, areaH);
      final bandH = (yBot - yTop) * sy;
      if (bandH > 0 && bandH.isFinite) {
        if (bandH >= viewerH) {
          // Cobertura: topo da banda no máximo `tol` abaixo do topo e base no
          // mínimo `tol` acima da base — nenhum vazio aparece.
          const tol = 8.0;
          minY = tol - yBot * sy;
          maxY = viewerH - tol - yTop * sy;
        } else {
          // Contenção: banda menor que a tela fica dentro, com respiro que
          // converge para `tol` na fronteira (bandH == viewerH) para não dar
          // salto no `ty` ao atravessar o zoom 1x nos dois sentidos.
          const tol = 8.0;
          final mOut = (viewerH * 0.15).clamp(48.0, 300.0).toDouble();
          final t = ((viewerH - bandH) / viewerH).clamp(0.0, 1.0).toDouble();
          final margin = (tol + (mOut - tol) * t).toDouble();
          minY = -margin - yTop * sy;
          maxY = viewerH + margin - yBot * sy;
        }
        if (minY > maxY) {
          // Não deveria acontecer, mas por segurança volta para margem
          // simples em vez de travar o eixo.
          final marginY = (viewerH * 0.15).clamp(48.0, 300.0).toDouble();
          minY = -marginY - childH * sy;
          maxY = viewerH + marginY;
        }
      } else {
        final marginY = (viewerH * 0.15).clamp(48.0, 300.0).toDouble();
        minY = -marginY - childH * sy;
        maxY = viewerH + marginY;
      }
    } else {
      final marginY = (viewerH * 0.15).clamp(48.0, 300.0).toDouble();
      minY = -marginY - childH * sy;
      maxY = viewerH + marginY;
    }

    final clampedX = tx.clamp(minX, maxX);
    final clampedY = ty.clamp(minY, maxY);

    if (clampedX != tx || clampedY != ty) {
      _isClamping = true;
      m.setTranslationRaw(clampedX, clampedY, 0.0);
      _controller.value = m;
      _isClamping = false;
    }
  }

  @override
  void didUpdateWidget(MapFlowChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.data.yZoom != oldWidget.data.yZoom &&
        _yZoom != widget.data.yZoom) {
      _yZoom = widget.data.yZoom;
    }
    if (widget.data.symbol != oldWidget.data.symbol ||
        widget.data.timeFrame != oldWidget.data.timeFrame) {
      _isMeasuring = false;
      _panEnabled = true;
      _pendingOrderModifier = null;
      _clearMeasure();
      _timelineHoverIndex = null;
    }
    if (!widget.showStrategyTimeline && _timelineHoverIndex != null) {
      _timelineHoverIndex = null;
    }
    // NOTA: sem re-clamp automático quando min/max mudam com o dado ao vivo:
    // mover o `ty` por conta de tick novo desfazia o zoom/pan que o usuário
    // setou (label/scroll). O clamp do Y segue valendo em todo gesto
    // (pan/zoom/pinch) via `_onTransformChanged`, então continua impossível
    // perder o preço arrastando.
    if (widget.data.candles.length > oldWidget.data.candles.length &&
        _initialFitDone) {
      final areaW = _lastCandleAreaWidth;
      if (areaW > 0) {
        final viewerW = areaW - ChartFixedPainter.rightReserved;
        if (viewerW <= 0) return;
        const stepX = 6.0 + 2.0;
        final vw = max(200.0, widget.data.candles.length * stepX);
        final oldVw = max(200.0, oldWidget.data.candles.length * stepX);
        _lastVirtualCandleWidth = vw;
        _minAllowedScale = _fitScale(areaW, vw);
        final currentMatrix = _controller.value;
        final t = currentMatrix.getTranslation();
        final tx = t.x;
        final ty = t.y;
        final sx = currentMatrix[0];
        // Prepend (histórico ←): os candles antigos deslocam `delta` para a
        // direita no child; recua o tx pelo mesmo valor para manter na tela
        // exatamente o que já estava visível ("sem perder o que já está").
        if (widget.data.candles.isNotEmpty &&
            oldWidget.data.candles.isNotEmpty &&
            widget.data.candles.first.date
                .isBefore(oldWidget.data.candles.first.date)) {
          final firstExistingCandle = widget.data.candles.indexWhere(
              (candle) => candle.date == oldWidget.data.candles.first.date);
          final delta = firstExistingCandle > 0
              ? firstExistingCandle * stepX
              : vw - oldVw;
          final m = currentMatrix.clone();
          m.setTranslationRaw(delta > 0 ? tx - delta * sx : tx, ty, 0.0);
          _controller.value = m;
          // Mantém o viewport salvo em sync com o deslocamento.
          _captureAndScheduleViewportCommit();
          return;
        }
        // Append ao vivo: só acompanha a borda direita (follow) se o usuário
        // já estava nela; se ele navegou para a esquerda (histórico com zoom
        // in), preserva o tx para o candle direito não "colar" e puxar a
        // navegação de volta.
        final oldRightOffset = viewerW - (tx + oldVw * sx);
        const defaultRightMargin = 0.15;
        final minRightMargin = viewerW * defaultRightMargin;
        const followTolerance = 8.0;
        if (oldRightOffset > minRightMargin + followTolerance) return;
        final rightOffset = viewerW - (tx + vw * sx);
        if (rightOffset < minRightMargin) {
          final newTx = viewerW - minRightMargin - vw * sx;
          final m = _controller.value.clone();
          m.setTranslationRaw(newTx, ty, 0.0);
          _controller.value = m;
          // O follow deslocou a vista: mantém o viewport salvo em sync.
          _captureAndScheduleViewportCommit();
        }
      }
    }
  }

  @override
  void dispose() {
    _viewportCommitTimer?.cancel();
    if (_viewportDirty && mounted) {
      // Flush best-effort: não perde o viewport se o app fechar durante
      // o debounce do scroll.
      try {
        // ignore: discarded_futures
        context.read<StateService>().commitXZoom();
      } catch (_) {}
    }
    _dismissTooltip();
    HardwareKeyboard.instance.removeHandler(_handleLimitOrderPreviewKey);
    WidgetsBinding.instance.removeObserver(this);
    _controller.removeListener(_onTransformChanged);
    _controller.dispose();
    _focusNode.dispose();
    _loadingCtrl.dispose();
    super.dispose();
  }

  /// Rastreia Shift/Alt localmente e força o rebuild da linha de entrada
  /// quando o modificador muda (o hover só é recalculado em `onHover`).
  bool _handleLimitOrderPreviewKey(KeyEvent event) {
    final key = event.logicalKey;
    final isModifier = key == LogicalKeyboardKey.shiftLeft ||
        key == LogicalKeyboardKey.shiftRight ||
        key == LogicalKeyboardKey.altLeft ||
        key == LogicalKeyboardKey.altRight;
    if (!isModifier) return false;
    if (event is KeyDownEvent) {
      _modifierKeysDown.add(key);
    } else if (event is KeyUpEvent) {
      _modifierKeysDown.remove(key);
    } else {
      return false;
    }
    if (_limitOrdersEnabled && _hoverY != null && mounted) {
      setState(() {});
    }
    return false;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.resumed) {
      if (_modifierKeysDown.isNotEmpty) {
        _modifierKeysDown.clear();
        if (mounted) setState(() {});
      }
    }
  }

  void _dismissTooltip() {
    _hoveredBubble = null;
    _hoveredHistory = null;
    _hoverPos = null;
    _hoverY = null;
  }

  double _fitScale(double areaWidth, double virtualWidth) {
    final viewerW = areaWidth - ChartFixedPainter.rightReserved;
    if (viewerW <= 0 || virtualWidth <= 0) return _minAllowedScale;
    final leftMargin = viewerW * 0.10;
    final rightMargin = viewerW * 0.15;
    final fitWidth = viewerW - leftMargin - rightMargin;
    return max(StateService.minXZoom, min(1.0, fitWidth / virtualWidth));
  }

  void _fitChart(double areaWidth, double virtualWidth) {
    final viewerW = areaWidth - ChartFixedPainter.rightReserved;
    if (viewerW <= 0) return;
    final fitScale = _fitScale(areaWidth, virtualWidth);
    _minAllowedScale = fitScale;

    final m = Matrix4.identity();
    final tx = (viewerW - virtualWidth * fitScale) / 2;
    // Candle density determines the horizontal fit, not the vertical scale.
    // Y has its own price-based zoom and must keep the full chart height.
    m.setTranslationRaw(tx, 0.0, 0.0);
    m[0] = fitScale;
    m[5] = 1.0;
    _controller.value = m;
  }

  void _resetChart() {
    // Reset persiste (`StateService.resetChartView`): Y volta a 1.0 e o
    // viewport X/pan volta ao auto-fit no disco, então reabrir o programa
    // mantém o gráfico resetado.
    _viewportCommitTimer?.cancel();
    _viewportDirty = false;
    setState(() {
      _yZoom = 1.0;
    });
    if (mounted) {
      try {
        context.read<StateService>().resetChartView(isDaily: widget.isDaily);
      } catch (_) {}
    }
    _fitChart(_lastCandleAreaWidth, _lastVirtualCandleWidth);
  }

  void _onInteractionEnd() {
    // Fim de gesto do InteractiveViewer (pinch/pan): persiste o viewport
    // (escala + posição) se mudou. O scroll do mouse não passa por aqui (é
    // via `onPointerSignal` → `_applyXZoomAt`), por isso ele salva com
    // debounce em [_captureAndScheduleViewportCommit].
    if (_captureViewport()) {
      _viewportCommitTimer?.cancel();
      _viewportDirty = false;
      try {
        // ignore: discarded_futures
        context.read<StateService>().commitXZoom();
      } catch (_) {}
    }
  }

  /// Lê escala + posição vigentes do controller e espelha na config em
  /// memória (`StateService.previewViewport`). Retorna `true` se algo mudou.
  bool _captureViewport() {
    if (!mounted) return false;
    try {
      final m = _controller.value;
      final t = m.getTranslation();
      return context.read<StateService>().previewViewport(
            isDaily: widget.isDaily,
            scale: m[0],
            tx: t.x,
            ty: t.y,
          );
    } catch (_) {
      return false;
    }
  }

  /// Captura o viewport e agenda o commit com debounce (o scroll não tem
  /// evento de fim para salvar de uma vez). Marca [_viewportDirty] para o
  /// flush no `dispose`.
  void _captureAndScheduleViewportCommit() {
    if (!_captureViewport()) return;
    _viewportDirty = true;
    _viewportCommitTimer?.cancel();
    _viewportCommitTimer = Timer(const Duration(milliseconds: 800), () {
      if (!mounted) return;
      _viewportDirty = false;
      try {
        // ignore: discarded_futures
        context.read<StateService>().commitXZoom();
      } catch (_) {}
    });
  }

  /// Restaura o viewport salvo após o fit (abrir o programa, trocar de
  /// símbolo) ou após refit por redimensionamento: escala + posição exatas,
  /// validadas pelo `_clampPan` para a geometria vigente (degradação graciosa
  /// se janela/dados mudaram). Sem valor salvo (`null` = auto-fit) não faz
  /// nada; escala salva sem posição (saves antigos) ancora na borda direita.
  void _restoreSavedViewport(
      double candleAreaWidth, double virtualCandleWidth) {
    double? scale, tx, ty;
    try {
      final st = context.read<StateService>();
      if (widget.isDaily) {
        scale = st.dailyXZoom;
        tx = st.dailyPanX;
        ty = st.dailyPanY;
      } else {
        scale = st.xZoom;
        tx = st.panX;
        ty = st.panY;
      }
    } catch (_) {
      return;
    }
    if (scale == null || !scale.isFinite || scale <= 0) return;
    final viewerW = candleAreaWidth - ChartFixedPainter.rightReserved;
    if (viewerW <= 0 || virtualCandleWidth <= 0) return;
    final s = scale.clamp(_minAllowedScale, 5.0).toDouble();
    final m = Matrix4.copy(_controller.value);
    m[0] = s;
    if (tx != null && ty != null && tx.isFinite && ty.isFinite) {
      m.setTranslationRaw(tx, ty, m.getTranslation().z);
    } else if (s > _minAllowedScale) {
      // Fallback (saves só com escala): borda direita, mesma margem de 15%
      // do follow ao vivo.
      const rightMarginRatio = 0.15;
      m.setTranslationRaw(
          viewerW - viewerW * rightMarginRatio - virtualCandleWidth * s,
          m.getTranslation().y,
          m.getTranslation().z);
    }
    _controller.value = m;
    _clampPan();
  }

  /// Caminho único do zoom Y (só via arrasto na coluna de labels Y): usa
  /// matemática ancorada, com clamp unificado `StateService.min/maxYZoom`.
  /// Mantém `_yZoom` local e espelha em `StateService.previewYZoom` (memória,
  /// sem disco/notify) para não contaminar a outra instância (1D <> intraday
  /// usam campos separados via `widget.isDaily`). Só toca `ty` do controller;
  /// `tx`, `_clampPan` e o follow da borda direita seguem intactos. A roda do
  /// mouse NÃO mexe no Y (dá zoom no X via `_applyXZoomAt`).
  void _applyYZoomAt(double factor, double localDy) {
    // Durante a medição o zoom por roda/botão é ignorado para não deslocar a
    // referência (o bloqueio de translação em `_onTransformChanged`
    // reverteria o ajuste de `ty` do zoom).
    if (_isMeasuring) return;
    _ensureYScale();
    final areaH = _lastCandleAreaHeight;
    final range = _yScale.priceRange;
    if (areaH <= 0 || range <= 0) return;

    final m = _controller.value;
    final scaleY = (m[5].isFinite && m[5] > 0) ? m[5] : 1.0;
    final ty = m.getTranslation().y.isFinite ? m.getTranslation().y : 0.0;

    final childY = (localDy - ty) / scaleY;
    final price = _yToPrice(childY, areaH);

    final newZoom =
        (_yZoom * factor).clamp(StateService.minYZoom, StateService.maxYZoom);
    if (newZoom == _yZoom) return;

    final newChildY = _toChildY(price, areaH, newZoom);
    final newTy = ty + (childY - newChildY) * scaleY;

    setState(() {
      _yZoom = newZoom;
    });

    final mm = Matrix4.copy(_controller.value);
    mm.setTranslationRaw(mm.getTranslation().x, newTy, mm.getTranslation().z);
    _controller.value = mm;
  }

  /// Roda do mouse = zoom no eixo X (tempo), ancorado no cursor: o candle sob
  /// o cursor fica parado na tela. Único caminho da roda: o `InteractiveViewer`
  /// está com `scaleEnabled: false`, então só `m[0]` e `tx` mudam — `m[5]`,
  /// `ty` e `_yZoom` ficam intactos e as margens `ytop`/`ybottom` não se
  /// deslocam. Piso `fitScale` (mostra todos os candles), teto `5.0`.
  void _applyXZoomAt(double factor, double localDx) {
    if (_isMeasuring) return;
    if (_lastVirtualCandleWidth <= 0) return;

    final m = _controller.value;
    final scaleX = (m[0].isFinite && m[0] > 0) ? m[0].toDouble() : 1.0;
    final tx = m.getTranslation().x.isFinite ? m.getTranslation().x : 0.0;

    final childX = (localDx - tx) / scaleX;
    final newScale = (scaleX * factor).clamp(_minAllowedScale, 5.0).toDouble();
    if (newScale == scaleX) return;

    final newTx = localDx - childX * newScale;

    final mm = Matrix4.copy(_controller.value);
    mm[0] = newScale;
    mm.setTranslationRaw(newTx, mm.getTranslation().y, mm.getTranslation().z);
    _controller.value = mm;
    _captureAndScheduleViewportCommit();
  }

  void _handleScroll(PointerScrollEvent event) {
    _applyXZoomAt(
        event.scrollDelta.dy < 0 ? 1.25 : 1 / 1.25, event.localPosition.dx);
  }

  /// Arrasto vertical exclusivo na coluna dos labels Y (`rightLabelMargin` 64px):
  /// para cima (dy negativo) = zoom in (+), para baixo = zoom out (−).
  /// Único caminho de zoom Y (a roda do mouse dá zoom no X). Suave e
  /// contínuo: cada evento aplica `exp(-dy * k)` ancorado no centro,
  /// reusando `_applyYZoomAt` (mesmo clamp `0.3..10.0` e ajuste `ty`).
  /// `k=0.005` ≈ 140px para dobrar/metade — fino o bastante para ajuste preciso.
  void _onYLabelDragUpdate(DragUpdateDetails d) {
    _applyYZoomAt(exp(-d.delta.dy * 0.005), _lastCandleAreaHeight / 2);
    // Espelha o zoom local na config em memória (sem disco/notify por evento).
    // O arrasto-Y também desloca `ty`, então captura o viewport junto.
    if (mounted) {
      try {
        context.read<StateService>().previewYZoom(
              _yZoom,
              isDaily: widget.isDaily,
            );
      } catch (_) {}
      if (_captureViewport()) _viewportDirty = true;
    }
  }

  void _onYLabelDragEnd() {
    // Persiste o zoom + viewport ao fim do gesto (um write por gesto,
    // como panelFraction — o commit salva o `Config_$symbol` inteiro).
    _viewportCommitTimer?.cancel();
    _viewportDirty = false;
    if (mounted) {
      try {
        // ignore: discarded_futures
        context.read<StateService>().commitYZoom();
      } catch (_) {}
    }
  }

  void _centerLastCandleY() {
    _ensureYScale();
    final areaH = _lastCandleAreaHeight;
    if (areaH <= 0) return;
    if (_yScale.priceRange <= 0) return;

    final lastPrice = widget.data.lastPrice;
    final yLast = _toChildY(lastPrice, areaH);

    final m = Matrix4.copy(_controller.value);
    final s = m.getMaxScaleOnAxis();
    final tx = m.getTranslation().x;
    final ty = areaH / 2 - yLast * s;
    m.setTranslationRaw(tx, ty, m.getTranslation().z);
    _controller.value = m;
  }

  void _handleHover(PointerEvent event, double candleAreaWidth,
      double candleAreaHeight, double stepX) {
    if (!_initialFitDone) return;
    // Esconde o hover (linha horizontal + bubble) enquanto a régua ou uma
    // ordem está sendo arrastada para não poluir o feedback visual.
    if (_isMeasuring ||
        _draggingOrder != null ||
        _draggingExitPosition != null) {
      return;
    }

    final localX = event.localPosition.dx;
    final localY = event.localPosition.dy;

    final m = _controller.value;
    final scaleX = m[0];
    final scaleY = m[5];
    final tx = m.getTranslation().x;
    final ty = m.getTranslation().y;

    final childX = (localX - tx) / scaleX;
    final childY = (localY - ty) / scaleY;

    final data = widget.data;

    final hit = _bubbleAtChildPoint(
        childX, childY, stepX, candleAreaHeight, scaleX, scaleY);

    HistoryDealPoint? hitHistory;
    if (hit == null && data.historyPoints.isNotEmpty) {
      const hitRadius = 11.0;
      for (final hp in data.historyPoints) {
        final hx = hp.candleIndex.clamp(0, data.candles.length - 1) * stepX +
            stepX / 2;
        final hy = _toChildY(hp.price, candleAreaHeight);
        final dx = childX - hx;
        final dy = childY - hy;
        if (dx * dx + dy * dy <= hitRadius * hitRadius) {
          hitHistory = hp;
          break;
        }
      }
    }

    final candleIndex =
        (childX / stepX).round().clamp(0, data.candles.length - 1);

    final closePos =
        _positionCloseTicketAtLocal(event.localPosition, candleAreaHeight);
    final closeOrder =
        _orderCloseTicketAtLocal(event.localPosition, candleAreaHeight);
    final closeExit =
        closePos == null && closeOrder == null && _limitOrdersEnabled
            ? _exitCloseAtLocal(event.localPosition, candleAreaHeight)
            : null;

    setState(() {
      _hoverY = localY;
      _hoverCandleIndex = candleIndex;
      _hoveredBubble = hit;
      _hoveredHistory = hitHistory;
      _hoverPos = (hit ?? hitHistory) != null ? event.localPosition : null;
      _hoveredClosePositionTicket = closePos;
      _hoveredCloseOrderTicket = closeOrder;
      _hoveredCloseExit = closeExit;
    });
  }

  /// Hit-test de bubble em coordenadas do child (já sem o transform do pan/zoom).
  /// Usa a mesma elipse do ChartPainter.
  BubblePoint? _bubbleAtChildPoint(double childX, double childY, double stepX,
      double candleAreaHeight, double scaleX, double scaleY) {
    final data = widget.data;
    final aspect =
        (scaleX.isFinite && scaleX > 0 && scaleY.isFinite && scaleY > 0)
            ? (scaleY / scaleX)
            : 1.0;
    BubblePoint? hit;

    void checkBubbles(List<BubblePoint> bubbles) {
      for (final b in bubbles) {
        final bx =
            b.candleIndex.clamp(0, data.candles.length - 1) * stepX + stepX / 2;
        final by = _toChildY(b.price, candleAreaHeight);
        final r = data.bubbleRadius(b.amount);
        if (r < 2) continue;
        final dx = childX - bx;
        final dy = childY - by;
        final rx = r * aspect;
        final ex = dx / rx;
        final ey = dy / r;
        if (ex * ex + ey * ey <= 1.0) {
          hit = b;
          return;
        }
      }
    }

    checkBubbles(data.blueBubbles);
    if (hit == null) checkBubbles(data.redBubbles);
    return hit;
  }

  /// Hit-test de bubble a partir da posição local da viewport (hover/clique).
  BubblePoint? _bubbleAtLocal(
      Offset local, double stepX, double candleAreaHeight) {
    if (!_initialFitDone) return null;
    final m = _controller.value;
    final scaleX = m[0];
    final scaleY = m[5];
    if (!scaleX.isFinite || scaleX <= 0 || !scaleY.isFinite || scaleY <= 0) {
      return null;
    }
    final childX = (local.dx - m.getTranslation().x) / scaleX;
    final childY = (local.dy - m.getTranslation().y) / scaleY;
    return _bubbleAtChildPoint(
        childX, childY, stepX, candleAreaHeight, scaleX, scaleY);
  }

  String _bubbleTimeLabel(BubblePoint bubble) {
    final w = b3Wall(bubble.date);
    return '${w.day.toString().padLeft(2, '0')}/${w.month.toString().padLeft(2, '0')} '
        '${w.hour.toString().padLeft(2, '0')}:${w.minute.toString().padLeft(2, '0')}';
  }

  Future<StrategySession?> _pickStrategySession(
      List<StrategySession> sessions) {
    return showDialog<StrategySession>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('Trigger manual da estratégia'),
        children: sessions
            .map((s) => SimpleDialogOption(
                  onPressed: () => Navigator.pop(ctx, s),
                  child: Text('${s.strategy}  ·  sessão ${s.sessionId}'),
                ))
            .toList(),
      ),
    );
  }

  Future<bool?> _confirmManualTrigger(
      StrategySession session, BubblePoint bubble) {
    final price = bubble.price.toStringAsFixed(1);
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Trigger manual da estratégia'),
        content: Text(
          'Reenviar a consulta da estratégia "${session.strategy}" para a '
          'bubble de ${bubble.agentName} em $price às ${_bubbleTimeLabel(bubble)}?\n\n'
          'A consulta ignora os filtros de gatilho e será registrada no log '
          'como trigger manual, seguindo o fluxo normal da estratégia.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Reenviar'),
          ),
        ],
      ),
    );
  }

  /// Fluxo do botão direito sobre uma bubble: só age se houver sessão ativa
  /// (não pausada) do símbolo atual. Com várias, pede qual disparar.
  Future<void> _maybeManualTrigger(BubblePoint bubble) async {
    if (_manualTriggerBusy || !mounted) return;
    final state = context.read<StateService>();
    final active = state.strategySessions
        .where((s) => s.symbol == widget.data.symbol && !s.paused)
        .toList();
    if (active.isEmpty) return;

    final session =
        active.length == 1 ? active.first : await _pickStrategySession(active);
    if (session == null || !mounted) return;

    final confirmed = await _confirmManualTrigger(session, bubble);
    if (confirmed != true || !mounted) return;

    setState(() => _manualTriggerBusy = true);
    final navigator = Navigator.of(context, rootNavigator: true);
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const AlertDialog(
        content: Row(
          children: [
            CircularProgressIndicator(),
            SizedBox(width: 16),
            Expanded(child: Text('Reenviando consulta da estratégia...')),
          ],
        ),
      ),
    );

    String? status;
    try {
      status =
          await state.triggerStrategyManually(session.sessionId, bubble.source);
    } finally {
      navigator.pop();
      if (mounted) setState(() => _manualTriggerBusy = false);
    }
    if (!mounted) return;

    final message = status == null
        ? 'Falha ao disparar a estratégia manualmente.'
        : status == 'no_decision'
            ? 'Consulta manual concluída, mas a estratégia não retornou decisão.'
            : 'Trigger manual enviado. Log e timeline atualizados.';
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(message),
      backgroundColor: status == null ? Colors.red : Colors.green,
    ));
  }

  /// Linha de entrada que acompanha o mouse enquanto Shift (compra) ou Alt
  /// (venda) está pressionado, no mesmo espírito do Profit: abaixo do último
  /// preço vira limite; do lado oposto vira stop. Mostra o preço já arredondado
  /// no tick.
  _LimitOrderPreview? _limitOrderPreview(double candleAreaHeight) {
    if (!_limitOrdersEnabled || _isMeasuring) return null;
    final hoverY = _hoverY;
    if (hoverY == null) return null;
    bool? isBuy;
    if (_isShiftPressed) {
      isBuy = true;
    } else if (_isAltPressed) {
      isBuy = false;
    }
    if (isBuy == null) return null;

    final symbol = widget.data.symbol;
    final tick = Defaults.tickSize(symbol);
    if (tick <= 0) return null;
    final raw = _localToPrice(hoverY, candleAreaHeight);
    if (!raw.isFinite) return null;
    final price = (raw / tick).roundToDouble() * tick;
    if (price <= 0) return null;

    final m = _controller.value;
    final scaleY = m[5].isFinite && m[5] > 0 ? m[5] : 1.0;
    final y =
        _toChildY(price, candleAreaHeight) * scaleY + m.getTranslation().y;
    final lastPrice = widget.data.lastPrice;
    final isLimit =
        lastPrice > 0 && (isBuy ? price < lastPrice : price > lastPrice);
    return _LimitOrderPreview(
      price: price,
      y: y,
      isBuy: isBuy,
      isStop: !isLimit,
      volume: context.read<StateService>().tradingVolume.toDouble(),
      distance: lastPrice > 0 ? (price - lastPrice).abs() : null,
    );
  }

  void _showTradeSnack(String message, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(message),
      backgroundColor: error ? Colors.red : Colors.green,
    ));
  }

  /// Shift+clique (compra) / Alt+clique (venda) quando a funcionalidade está
  /// ativa. Nunca envia ordem a mercado: no lado correto envia limite; no lado
  /// oposto envia stop, igual ao Profit. O preço é arredondado para o tick.
  Future<void> _placeLimitOrderAt(
      String type, Offset local, double candleAreaHeight) async {
    if (_placingLimitOrder) return;
    final isBuy = type == 'buy';
    final symbol = widget.data.symbol;
    final tick = Defaults.tickSize(symbol);
    var price = _localToPrice(local.dy, candleAreaHeight);
    if (!price.isFinite || tick <= 0) {
      _showTradeSnack('Preço inválido para a ordem.', error: true);
      return;
    }
    price = (price / tick).roundToDouble() * tick;
    if (price <= 0) {
      _showTradeSnack('Preço inválido para a ordem.', error: true);
      return;
    }

    final lastPrice = widget.data.lastPrice;
    if (lastPrice <= 0) {
      _showTradeSnack('Último preço indisponível para definir a ordem.',
          error: true);
      return;
    }
    final isLimit = isBuy ? price < lastPrice : price > lastPrice;
    final kind = isLimit ? 'limit' : 'stop';

    setState(() => _placingLimitOrder = true);
    try {
      final api = context.read<TradingApiService>();
      final state = context.read<StateService>();
      final result = await api.placeLimitOrder(LimitOrderRequest(
        symbol: state.symbol,
        volume: state.tradingVolume.toDouble(),
        type: type,
        price: price,
        kind: kind,
      ));
      if (!mounted) return;
      if (result == null) {
        _showTradeSnack('Falha ao enviar a ordem.', error: true);
        return;
      }
      if (!result.success) {
        final reason = result.message.isNotEmpty
            ? result.message
            : (result.retcodeName.isNotEmpty
                ? result.retcodeName
                : 'erro desconhecido');
        _showTradeSnack('Ordem rejeitada: $reason', error: true);
        return;
      }

      await state.refreshTradingData();
    } catch (e) {
      _showTradeSnack('Erro ao enviar ordem: $e', error: true);
    } finally {
      if (mounted) setState(() => _placingLimitOrder = false);
    }
  }

  void _handleTap(
      PointerEvent event, double candleAreaWidth, double candleAreaHeight) {
    final m = _controller.value;
    final scaleY = m[5];
    final ty = m.getTranslation().y;

    const btnSize = ChartFixedPainter.tradeChipCloseHitSize;
    final closeX = ChartFixedPainter.tradeChipCloseCenterLocalX;
    Offset closeCenter(double lineY) {
      final top = (lineY - ChartFixedPainter.tradeChipHeight / 2)
          .clamp(1.0, candleAreaHeight - ChartFixedPainter.tradeChipHeight - 1)
          .toDouble();
      return Offset(closeX, top + ChartFixedPainter.tradeChipHeight / 2);
    }

    for (final pos in widget.data.positions) {
      if (_closingTickets.contains(pos.ticket) ||
          _modifyingTickets.contains(pos.ticket)) {
        continue;
      }
      final y = _toChildY(pos.priceOpen, candleAreaHeight);
      final screenPosY = y * scaleY + ty;
      final hit = Rect.fromCenter(
        center: closeCenter(screenPosY),
        width: btnSize,
        height: btnSize,
      );
      if (hit
          .contains(Offset(event.localPosition.dx, event.localPosition.dy))) {
        _closePosition(pos.ticket);
        return;
      }
    }

    for (final order in widget.data.orders) {
      if (_cancellingTickets.contains(order.ticket)) continue;
      final y = _toChildY(order.priceOpen, candleAreaHeight);
      final screenPosY = y * scaleY + ty;
      final hit = Rect.fromCenter(
        center: closeCenter(screenPosY),
        width: btnSize,
        height: btnSize,
      );
      if (hit
          .contains(Offset(event.localPosition.dx, event.localPosition.dy))) {
        _cancelOrder(order.ticket);
        return;
      }
    }

    if (_limitOrdersEnabled) {
      final exitHit = _exitCloseAtLocal(event.localPosition, candleAreaHeight);
      if (exitHit != null) {
        for (final pos in widget.data.positions) {
          if (pos.ticket == exitHit.ticket) {
            // ignore: discarded_futures
            _cancelExit(pos, exitHit.kind);
            return;
          }
        }
      }
    }
  }

  Offset _closeCenterLocal(double lineY, double candleAreaHeight) {
    final top = (lineY - ChartFixedPainter.tradeChipHeight / 2)
        .clamp(1.0, candleAreaHeight - ChartFixedPainter.tradeChipHeight - 1)
        .toDouble();
    return Offset(
      ChartFixedPainter.tradeChipCloseCenterLocalX,
      top + ChartFixedPainter.tradeChipHeight / 2,
    );
  }

  int? _orderCloseTicketAtLocal(Offset local, double candleAreaHeight) {
    final m = _controller.value;
    final scaleY = m[5].isFinite && m[5] > 0 ? m[5] : 1.0;
    final ty = m.getTranslation().y;
    const size = ChartFixedPainter.tradeChipCloseHitSize;
    for (final order in widget.data.orders) {
      if (_cancellingTickets.contains(order.ticket)) continue;
      final lineY = _toChildY(order.priceOpen, candleAreaHeight) * scaleY + ty;
      final hit = Rect.fromCenter(
        center: _closeCenterLocal(lineY, candleAreaHeight),
        width: size,
        height: size,
      );
      if (hit.contains(local)) return order.ticket;
    }
    return null;
  }

  ({int ticket, String kind})? _exitCloseAtLocal(
      Offset local, double candleAreaHeight) {
    final m = _controller.value;
    final scaleY = m[5].isFinite && m[5] > 0 ? m[5] : 1.0;
    final ty = m.getTranslation().y;
    const size = ChartFixedPainter.tradeChipCloseHitSize;
    for (final pos in widget.data.positions) {
      if (_closingTickets.contains(pos.ticket) ||
          _modifyingTickets.contains(pos.ticket)) {
        continue;
      }
      ({int ticket, String kind})? check(String kind, double price) {
        if (price <= 0) return null;
        if (_cancellingExitKeys.contains('${pos.ticket}:$kind')) return null;
        final lineY = _toChildY(price, candleAreaHeight) * scaleY + ty;
        final hit = Rect.fromCenter(
          center: _closeCenterLocal(lineY, candleAreaHeight),
          width: size,
          height: size,
        );
        return hit.contains(local) ? (ticket: pos.ticket, kind: kind) : null;
      }

      final tp = check('tp', pos.tp);
      if (tp != null) return tp;
      final sl = check('sl', pos.sl);
      if (sl != null) return sl;
    }
    return null;
  }

  int? _positionCloseTicketAtLocal(Offset local, double candleAreaHeight) {
    final m = _controller.value;
    final scaleY = m[5].isFinite && m[5] > 0 ? m[5] : 1.0;
    final ty = m.getTranslation().y;
    const size = ChartFixedPainter.tradeChipCloseHitSize;
    for (final pos in widget.data.positions) {
      if (_closingTickets.contains(pos.ticket) ||
          _modifyingTickets.contains(pos.ticket)) {
        continue;
      }
      final lineY = _toChildY(pos.priceOpen, candleAreaHeight) * scaleY + ty;
      final hit = Rect.fromCenter(
        center: _closeCenterLocal(lineY, candleAreaHeight),
        width: size,
        height: size,
      );
      if (hit.contains(local)) return pos.ticket;
    }
    return null;
  }

  PositionInfo? _positionEntryAtLocal(Offset local, double candleAreaHeight) {
    final m = _controller.value;
    final scaleY = m[5].isFinite && m[5] > 0 ? m[5] : 1.0;
    final ty = m.getTranslation().y;
    PositionInfo? best;
    var bestDistance = 8.0;
    for (final pos in widget.data.positions) {
      if (_closingTickets.contains(pos.ticket) ||
          _modifyingTickets.contains(pos.ticket)) {
        continue;
      }
      final lineY = _toChildY(pos.priceOpen, candleAreaHeight) * scaleY + ty;
      final distance = (local.dy - lineY).abs();
      if (distance <= bestDistance) {
        best = pos;
        bestDistance = distance;
      }
    }
    return best;
  }

  ({PositionInfo position, String kind, double price})? _positionExitAtLocal(
      Offset local, double candleAreaHeight) {
    final m = _controller.value;
    final scaleY = m[5].isFinite && m[5] > 0 ? m[5] : 1.0;
    final ty = m.getTranslation().y;
    ({PositionInfo position, String kind, double price})? best;
    var bestDistance = 8.0;
    for (final pos in widget.data.positions) {
      if (_closingTickets.contains(pos.ticket) ||
          _modifyingTickets.contains(pos.ticket)) {
        continue;
      }
      void check(String kind, double price) {
        if (price <= 0) return;
        final lineY = _toChildY(price, candleAreaHeight) * scaleY + ty;
        final distance = (local.dy - lineY).abs();
        if (distance <= bestDistance) {
          best = (position: pos, kind: kind, price: price);
          bestDistance = distance;
        }
      }

      check('tp', pos.tp);
      check('sl', pos.sl);
    }
    return best;
  }

  /// Resolve a prioridade do arrasto no gráfico: "X" continua sendo tap,
  /// depois linhas de SL/TP, depois ordens pendentes e por fim a linha de
  /// entrada da posição (que inicia gain/loss).
  bool _beginTradeLineDrag(Offset local, double candleAreaHeight) {
    if (!_limitOrdersEnabled) return false;
    if (_positionCloseTicketAtLocal(local, candleAreaHeight) != null ||
        _orderCloseTicketAtLocal(local, candleAreaHeight) != null ||
        _exitCloseAtLocal(local, candleAreaHeight) != null) {
      return false;
    }

    final exitHit = _positionExitAtLocal(local, candleAreaHeight);
    if (exitHit != null) {
      return _beginExitDrag(
        local,
        exitHit.position,
        exitHit.kind,
        exitHit.price,
        fromEntry: false,
      );
    }

    if (_beginOrderDrag(local, candleAreaHeight)) return true;

    final entry = _positionEntryAtLocal(local, candleAreaHeight);
    if (entry == null) return false;
    return _beginExitDrag(
      local,
      entry,
      null,
      entry.priceOpen,
      fromEntry: true,
    );
  }

  bool _beginExitDrag(
    Offset local,
    PositionInfo pos,
    String? kind,
    double? price, {
    required bool fromEntry,
  }) {
    _draggingExitPosition = pos;
    _draggingExitKind = kind;
    _draggingExitPrice = price;
    _draggingExitStartLocal = local;
    _draggingExitMoved = false;
    _draggingExitFromEntry = fromEntry;
    _panEnabled = false;
    _pendingTapDownLocal = null;
    _pendingOrderModifier = null;
    _dismissTooltip();
    return true;
  }

  void _clearExitDrag() {
    _draggingExitPosition = null;
    _draggingExitKind = null;
    _draggingExitPrice = null;
    _draggingExitStartLocal = null;
    _draggingExitMoved = false;
    _draggingExitFromEntry = false;
  }

  void _updateExitDrag(Offset local, double candleAreaHeight) {
    final start = _draggingExitStartLocal;
    if (!_draggingExitMoved && start != null && (local - start).distance >= 3) {
      _draggingExitMoved = true;
    }
    if (!_draggingExitMoved) return;

    final pos = _draggingExitPosition;
    if (pos == null) return;
    final tick = Defaults.tickSize(widget.data.symbol);
    final raw = _localToPrice(local.dy, candleAreaHeight);
    if (tick <= 0 || !raw.isFinite) return;
    final price = (raw / tick).roundToDouble() * tick;
    if (price <= 0) return;

    var kind = _draggingExitKind;
    if (kind == null || _draggingExitFromEntry) {
      final last = widget.data.lastPrice;
      final reference = last > 0 ? last : pos.priceOpen;
      if (price == reference) return;
      kind = exitKindForPrice(
        isBuyPosition: pos.type == 'buy',
        price: price,
        referencePrice: reference,
      );
    }
    if (mounted) {
      setState(() {
        _draggingExitKind = kind;
        _draggingExitPrice = price;
      });
    }
  }

  _LimitOrderPreview? _draggedExitPreview(double candleAreaHeight) {
    final pos = _draggingExitPosition;
    final price = _draggingExitPrice;
    final kind = _draggingExitKind;
    if (!_draggingExitMoved || pos == null || price == null || kind == null) {
      return null;
    }
    final m = _controller.value;
    final scaleY = m[5].isFinite && m[5] > 0 ? m[5] : 1.0;
    final y =
        _toChildY(price, candleAreaHeight) * scaleY + m.getTranslation().y;
    return _LimitOrderPreview(
      price: price,
      y: y,
      // A saída é sempre contrária à entrada: compra fecha com venda e
      // venda fecha com compra. A cor segue o lado da ordem de saída.
      isBuy: pos.type == 'sell',
      isStop: kind == 'sl',
      volume: pos.volume,
      distance: (price - pos.priceOpen).abs(),
    );
  }

  /// Valida o lado do gain/stop em relação ao preço atual.
  /// `kind` é 'tp' (gain) ou 'sl' (stop), como no arrasto do gráfico.
  bool _validateExitPrice(PositionInfo pos, String kind, double price) {
    final entry = pos.priceOpen;
    if (entry <= 0) {
      _showTradeSnack('Preço de entrada indisponível para ajustar a ordem.',
          error: true);
      return false;
    }

    final last = widget.data.lastPrice;
    final reference = last > 0 ? last : entry;
    final valid = isValidExitPrice(
      isBuyPosition: pos.type == 'buy',
      kind: kind,
      price: price,
      referencePrice: reference,
    );
    if (!valid) {
      _showTradeSnack(
        kind == 'tp'
            ? 'Alvo inválido: ajuste para o lado correto do preço.'
            : 'Stop inválido: ajuste para o lado correto do preço.',
        error: true,
      );
    }
    return valid;
  }

  int? _exitTicketOf(OrderInfo order) {
    final tagged = exitOrderPositionTicket(order);
    if (tagged != null) return tagged;
    if (order.magic > 0 &&
        widget.data.positions.any((p) => p.ticket == order.magic)) {
      return order.magic;
    }
    return null;
  }

  PositionInfo? _positionForExitTicket(int? ticket) {
    if (ticket == null) return null;
    for (final pos in widget.data.positions) {
      if (pos.ticket == ticket) return pos;
    }
    return null;
  }

  String _exitKindOf(OrderInfo order) {
    final kind = exitOrderKind(order);
    if (kind == 'gain' || kind == 'stop') return kind!;
    return order.type.contains('limit') ? 'gain' : 'stop';
  }

  /// Saídas agora são ordens pendentes: gain = limit, stop = stop, lado
  /// contrário, volume fixo da posição. Nunca altera TP/SL da posição.
  Future<void> _placeOrModifyExitOrder(
    PositionInfo pos,
    String kind,
    double price, {
    OrderInfo? draggedOrder,
  }) async {
    final exitKind = kind == 'tp' ? 'gain' : 'stop';
    final orderKind = kind == 'tp' ? 'limit' : 'stop';
    final exitType = pos.type == 'buy' ? 'sell' : 'buy';

    OrderInfo? same;
    for (final order in widget.data.orders) {
      if (_exitTicketOf(order) != pos.ticket) continue;
      if (_exitKindOf(order) == exitKind) {
        same = order;
      }
    }

    // Arrastando uma saída existente. Se ela já é do tipo desejado, só move.
    if (draggedOrder != null) {
      final draggedKind = _exitKindOf(draggedOrder);
      final draggedTypeMatches = draggedOrder.type.contains(orderKind);
      if (draggedKind == exitKind && draggedTypeMatches) {
        if ((draggedOrder.priceOpen - price).abs() < 0.0000001) return;
        await _modifyPendingOrder(draggedOrder, price);
        // Remove eventual duplicata do mesmo tipo (não deve ocorrer).
        if (same != null && same.ticket != draggedOrder.ticket) {
          if (!mounted) return;
          final api = context.read<TradingApiService>();
          final state = context.read<StateService>();
          await api.cancelOrder(same.ticket);
          await state.refreshTradingData();
        }
        return;
      }
    } else if (same != null && same.type.contains(orderKind)) {
      // Arrasto da linha de entrada: atualiza a saída já existente do tipo.
      if ((same.priceOpen - price).abs() < 0.0000001) return;
      await _modifyPendingOrder(same, price);
      return;
    }

    if (!_modifyingTickets.add(pos.ticket)) return;
    _startLoadingAnimation();
    if (mounted) setState(() {});
    final api = context.read<TradingApiService>();
    final state = context.read<StateService>();
    try {
      final result = await api.placeLimitOrder(LimitOrderRequest(
        symbol: pos.symbol,
        volume: pos.volume,
        type: exitType,
        price: price,
        kind: orderKind,
        magic: pos.ticket,
        comment: exitOrderComment(pos.ticket, exitKind),
      ));
      if (!mounted) return;
      if (result == null || !result.success) {
        final reason = result?.message.isNotEmpty == true
            ? result!.message
            : (result?.retcodeName.isNotEmpty == true
                ? result!.retcodeName
                : 'erro desconhecido');
        _showTradeSnack('Saída rejeitada: $reason', error: true);
        return;
      }

      // Ao converter uma saída existente para o outro lado, remove as demais
      // saídas antigas da posição para não deixar duplicadas/órfãs.
      final toCancel = <int>{};
      if (draggedOrder != null) {
        for (final order in widget.data.orders) {
          if (_exitTicketOf(order) == pos.ticket) {
            toCancel.add(order.ticket);
          }
        }
      } else if (same != null) {
        toCancel.add(same.ticket);
      }

      for (final ticket in toCancel) {
        final cancel = await api.cancelOrder(ticket);
        if (!mounted) return;
        if (cancel == null || !cancel.success) {
          _showTradeSnack(
            'Nova saída criada, mas falhou cancelar a antiga $ticket.',
            error: true,
          );
        }
      }
      await state.refreshTradingData();
    } catch (e) {
      if (mounted) {
        _showTradeSnack('Erro ao enviar a saída: $e', error: true);
      }
    } finally {
      _modifyingTickets.remove(pos.ticket);
      _stopLoadingAnimationIfNeeded();
      if (mounted) setState(() {});
    }
  }

  Future<void> _dropExit(PositionInfo pos, String kind, double price) async {
    if (!_validateExitPrice(pos, kind, price)) return;
    await _placeOrModifyExitOrder(pos, kind, price);
  }

  Future<void> _cancelExit(PositionInfo pos, String kind) async {
    final key = '${pos.ticket}:$kind';
    if (!_modifyingTickets.add(pos.ticket)) return;
    if (!_cancellingExitKeys.add(key)) {
      _modifyingTickets.remove(pos.ticket);
      return;
    }
    _startLoadingAnimation();
    if (mounted) {
      setState(() => _hoveredCloseExit = null);
    }
    final api = context.read<TradingApiService>();
    final state = context.read<StateService>();
    try {
      final result = await api.modifyPosition(ModifyPositionRequest(
        positionTicket: pos.ticket,
        sl: kind == 'sl' ? 0.0 : null,
        tp: kind == 'tp' ? 0.0 : null,
      ));
      if (!mounted) return;
      if (result == null || !result.success) {
        final reason = result?.message.isNotEmpty == true
            ? result!.message
            : (result?.retcodeName.isNotEmpty == true
                ? result!.retcodeName
                : 'erro desconhecido');
        _showTradeSnack(
          'Falha ao remover ${kind == 'tp' ? 'o alvo' : 'o stop'} '
          'da posição ${pos.ticket}: $reason',
          error: true,
        );
        return;
      }
      await state.refreshTradingData();
    } catch (e) {
      if (mounted) {
        _showTradeSnack('Erro ao remover a saída da posição: $e', error: true);
      }
    } finally {
      _modifyingTickets.remove(pos.ticket);
      _cancellingExitKeys.remove(key);
      _stopLoadingAnimationIfNeeded();
      if (mounted) setState(() {});
    }
  }

  bool _beginOrderDrag(Offset local, double candleAreaHeight) {
    if (!_limitOrdersEnabled ||
        _orderCloseTicketAtLocal(local, candleAreaHeight) != null) {
      return false;
    }
    final order = _orderAtLocal(local, candleAreaHeight);
    if (order == null) return false;
    _draggingOrder = order;
    _dragOrderStartLocal = local;
    _dragOrderPrice = order.priceOpen;
    _dragOrderMoved = false;
    _panEnabled = false;
    _pendingTapDownLocal = null;
    _pendingOrderModifier = null;
    _dismissTooltip();
    return true;
  }

  void _clearOrderDrag() {
    _draggingOrder = null;
    _dragOrderPrice = null;
    _dragOrderStartLocal = null;
    _dragOrderMoved = false;
  }

  OrderInfo? _orderAtLocal(Offset local, double candleAreaHeight) {
    final m = _controller.value;
    final scaleY = m[5].isFinite && m[5] > 0 ? m[5] : 1.0;
    final ty = m.getTranslation().y;
    OrderInfo? best;
    var bestDistance = 8.0;
    for (final order in widget.data.orders) {
      if (_cancellingTickets.contains(order.ticket)) continue;
      final lineY = _toChildY(order.priceOpen, candleAreaHeight) * scaleY + ty;
      final distance = (local.dy - lineY).abs();
      if (distance <= bestDistance) {
        best = order;
        bestDistance = distance;
      }
    }
    return best;
  }

  _LimitOrderPreview? _draggedOrderPreview(double candleAreaHeight) {
    final order = _draggingOrder;
    final price = _dragOrderPrice;
    if (!_dragOrderMoved || order == null || price == null) return null;
    final m = _controller.value;
    final scaleY = m[5].isFinite && m[5] > 0 ? m[5] : 1.0;
    final y =
        _toChildY(price, candleAreaHeight) * scaleY + m.getTranslation().y;

    final exitPos = _positionForExitTicket(_exitTicketOf(order));
    if (exitPos != null) {
      return _LimitOrderPreview(
        price: price,
        y: y,
        isBuy: order.type.startsWith('buy'),
        isStop: order.type.contains('stop'),
        volume: order.volume,
        distance: (price - exitPos.priceOpen).abs(),
      );
    }

    final last = widget.data.lastPrice;
    return _LimitOrderPreview(
      price: price,
      y: y,
      isBuy: order.type.startsWith('buy'),
      isStop: order.type.contains('stop'),
      volume: order.volume,
      distance: last > 0 ? (price - last).abs() : null,
    );
  }

  Future<void> _dropOrder(OrderInfo order, double price) async {
    final last = widget.data.lastPrice;
    if (last <= 0) {
      _showTradeSnack('Último preço indisponível para mover a ordem.',
          error: true);
      return;
    }
    if ((price - order.priceOpen).abs() < 0.0000001) return;

    final exitTicket = _exitTicketOf(order);
    if (exitTicket != null) {
      final pos = _positionForExitTicket(exitTicket);
      if (pos == null) {
        _showTradeSnack(
          'Posição da saída não encontrada; a ordem será removida pelo '
          'monitor.',
          error: true,
        );
        return;
      }
      final action = exitDragAction(
        isBuy: order.type.startsWith('buy'),
        isStop: order.type.contains('stop'),
        price: price,
        lastPrice: last,
      );
      switch (action) {
        case ExitDragAction.reject:
          _showTradeSnack(
            'Ordem stop não pode ser movida para além do preço atual.',
            error: true,
          );
          return;
        case ExitDragAction.executeMarket:
          final success = await _cancelAndExecuteMarket(order);
          if (success) {
            await _cancelSiblingExits(pos);
          }
          return;
        case ExitDragAction.modify:
          await _modifyPendingOrder(order, price);
          return;
      }
    }

    final isBuy = order.type.startsWith('buy');
    final isStop = order.type.contains('stop');
    if (isStop) {
      final crossedToWrongSide = isBuy ? price < last : price > last;
      if (crossedToWrongSide) {
        _showTradeSnack(
          'Ordem stop não pode ser movida para além do preço atual.',
          error: true,
        );
        return;
      }
      await _modifyPendingOrder(order, price);
      return;
    }

    final executeMarket = isBuy ? price > last : price < last;
    if (executeMarket) {
      await _cancelAndExecuteMarket(order);
    } else {
      await _modifyPendingOrder(order, price);
    }
  }

  Future<void> _modifyPendingOrder(OrderInfo order, double price) async {
    if (!_cancellingTickets.add(order.ticket)) return;
    _startLoadingAnimation();
    if (mounted) setState(() {});
    final api = context.read<TradingApiService>();
    final state = context.read<StateService>();
    try {
      final result = await api.modifyPendingOrder(
        ModifyPendingOrderRequest(orderTicket: order.ticket, price: price),
      );
      if (!mounted) return;
      if (result == null || !result.success) {
        final reason = result?.message.isNotEmpty == true
            ? result!.message
            : (result?.retcodeName.isNotEmpty == true
                ? result!.retcodeName
                : 'erro desconhecido');
        _showTradeSnack(
          'Falha ao mover ordem ${order.ticket}: $reason',
          error: true,
        );
        return;
      }
      await state.refreshTradingData();
    } catch (e) {
      if (mounted) {
        _showTradeSnack('Erro ao mover ordem: $e', error: true);
      }
    } finally {
      _cancellingTickets.remove(order.ticket);
      _stopLoadingAnimationIfNeeded();
      if (mounted) setState(() {});
    }
  }

  Future<bool> _cancelAndExecuteMarket(OrderInfo order) async {
    if (!_cancellingTickets.add(order.ticket)) return false;
    _startLoadingAnimation();
    if (mounted) setState(() {});
    final api = context.read<TradingApiService>();
    final state = context.read<StateService>();
    final isBuy = order.type.startsWith('buy');
    try {
      final cancel = await api.cancelOrder(order.ticket);
      if (!mounted) return false;
      if (cancel == null || !cancel.success) {
        final reason = cancel?.message.isNotEmpty == true
            ? cancel!.message
            : (cancel?.retcodeName.isNotEmpty == true
                ? cancel!.retcodeName
                : 'erro desconhecido');
        _showTradeSnack(
          'Cancelamento da ordem ${order.ticket} falhou ($reason). '
          'Nada foi enviado a mercado.',
          error: true,
        );
        return false;
      }

      final result = await api.placeMarketOrder(MarketOrderRequest(
        symbol: state.symbol,
        volume: order.volume,
        type: isBuy ? 'buy' : 'sell',
      ));
      await state.refreshTradingData();
      if (!mounted) return false;
      if (result == null || !result.success) {
        final reason = result?.message.isNotEmpty == true
            ? result!.message
            : (result?.retcodeName.isNotEmpty == true
                ? result!.retcodeName
                : 'erro desconhecido');
        _showTradeSnack(
          'Ordem ${order.ticket} cancelada, mas a ordem a mercado '
          'falhou ($reason).',
          error: true,
        );
        return false;
      }
      return true;
    } catch (e) {
      if (mounted) {
        _showTradeSnack('Erro ao executar ordem a mercado: $e', error: true);
      }
      return false;
    } finally {
      _cancellingTickets.remove(order.ticket);
      _stopLoadingAnimationIfNeeded();
      if (mounted) setState(() {});
    }
  }

  /// Depois de fechar a posição por uma saída a mercado, remove as demais
  /// saídas daquela posição imediatamente. Em fechamento parcial (posição
  /// ainda existe) não mexe nas irmãs.
  Future<void> _cancelSiblingExits(PositionInfo pos) async {
    if (!mounted) return;
    final api = context.read<TradingApiService>();
    final state = context.read<StateService>();
    await state.refreshTradingData();
    if (!mounted) return;
    if (state.positions.any((p) => p.ticket == pos.ticket)) return;

    final siblings = state.orders
        .where((order) => _exitTicketOf(order) == pos.ticket)
        .toList();
    if (siblings.isEmpty) return;

    for (final sibling in siblings) {
      final result = await api.cancelOrder(sibling.ticket);
      if (!mounted) return;
      if (result == null || !result.success) {
        _showTradeSnack(
          'Falha ao cancelar a saída irmã ${sibling.ticket}.',
          error: true,
        );
      }
    }
    await state.refreshTradingData();
  }

  bool _isLeftMouseDown(PointerDownEvent event) {
    return event.kind == PointerDeviceKind.mouse &&
        (event.buttons & kPrimaryButton) != 0;
  }

  bool _isRightMouseDown(PointerDownEvent event) {
    return event.kind == PointerDeviceKind.mouse &&
        (event.buttons & kSecondaryButton) != 0;
  }

  bool get _isCtrlPressed => HardwareKeyboard.instance.isControlPressed;
  bool get _isShiftPressed =>
      _modifierKeysDown.contains(LogicalKeyboardKey.shiftLeft) ||
      _modifierKeysDown.contains(LogicalKeyboardKey.shiftRight);
  bool get _isAltPressed =>
      _modifierKeysDown.contains(LogicalKeyboardKey.altLeft) ||
      _modifierKeysDown.contains(LogicalKeyboardKey.altRight);

  /// Mesmo flag de `Mostrar Ordens em Aberto` no `TradingDrawer`: o C/V só
  /// fica ativo quando as ordens em aberto estão visíveis, e desligar o botão
  /// também desliga esse item (intradiário apenas).
  bool get _limitOrdersEnabled =>
      !widget.isDaily && context.read<StateService>().openOrdersVisible;

  void _toggleRulerMode() {
    setState(() {
      _rulerMode = !_rulerMode;
      // Ao sair do modo régua, limpa medição em andamento/finalizada para
      // não deixar régua órfã sem contexto de modo.
      if (!_rulerMode) {
        _isMeasuring = false;
        _panEnabled = true;
        _clearMeasure();
      }
    });
  }

  /// Liga/desliga a funcionalidade junto com `Mostrar Ordens em Aberto`.
  void _toggleLimitOrders() {
    _pendingOrderModifier = null;
    final state = context.read<StateService>();
    state.setOpenOrdersVisible(!state.openOrdersVisible);
  }

  Widget _buildLimitOrderButton() {
    final active = _limitOrdersEnabled;
    return Tooltip(
      message: active
          ? 'Ordens ativas — Shift compra / Alt venda; arraste a posição '
              'ou as linhas para ajustar gain/loss; X remove a saída '
              '(Esc desativa)'
          : 'Ativar ordens no gráfico — Shift compra / Alt venda; '
              'arraste a posição/linhas para gain/loss',
      preferBelow: false,
      child: GestureDetector(
        onTap: _toggleLimitOrders,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color:
                active ? Colors.blue.withValues(alpha: 0.85) : Colors.black54,
            borderRadius: BorderRadius.circular(4),
            border: active ? Border.all(color: Colors.white70, width: 1) : null,
          ),
          child: Text(
            'C/V',
            style: TextStyle(
              color: active ? Colors.white : Colors.white70,
              fontSize: 11,
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
      ),
    );
  }

  /// Razão `scaleY/scaleX` atual (1.0 = uniforme ou inválida). Vai para o
  /// ChartPainter compensar o esticamento do zoom X nos bubbles/marcadores.
  double _chartAspect() {
    final m = _controller.value;
    final sx = m[0];
    final sy = m[5];
    if (!sx.isFinite || !sy.isFinite || sx <= 0 || sy <= 0) return 1.0;
    final a = sy / sx;
    return a.isFinite && a > 0 ? a : 1.0;
  }

  /// Hover efetivo do candle: ⓘ da timeline tem prioridade sobre o hover do
  /// gráfico; sempre validado contra o tamanho atual dos candles.
  int? _effectiveHoverIndex() {
    final n = widget.data.candles.length;
    if (n <= 0) return null;
    final t = _timelineHoverIndex;
    if (widget.showStrategyTimeline && t != null && t >= 0 && t < n) {
      return t;
    }
    final h = _hoverCandleIndex;
    if (h != null && h >= 0 && h < n) return h;
    return null;
  }

  int _localToCandleIndex(double localX, double stepX) {
    final m = _controller.value;
    final scaleX = m[0];
    final tx = m.getTranslation().x;
    final childX = (localX - tx) / scaleX;
    return (childX / stepX).round().clamp(0, widget.data.candles.length - 1);
  }

  double _localToPrice(double localY, double candleAreaHeight) {
    final m = _controller.value;
    final scaleY = m[5];
    final ty = m.getTranslation().y;
    final childY = (localY - ty) / scaleY;
    return _yToPrice(childY, candleAreaHeight);
  }

  Offset _dataToLocal(
      int index, double price, double stepX, double candleAreaHeight) {
    final m = _controller.value;
    final scaleX = m[0];
    final scaleY = m[5];
    final tx = m.getTranslation().x;
    final ty = m.getTranslation().y;
    final childX = index * stepX + stepX / 2;
    final childY = _toChildY(price, candleAreaHeight);
    return Offset(childX * scaleX + tx, childY * scaleY + ty);
  }

  bool _hasMeasure() {
    return _measureIdx1 != null &&
        _measureIdx2 != null &&
        _measurePrice1 != null &&
        _measurePrice2 != null;
  }

  void _clearMeasure() {
    _measureIdx1 = null;
    _measureIdx2 = null;
    _measurePrice1 = null;
    _measurePrice2 = null;
    _measureCursorLocal = null;
    _measureDownLocal = null;
    _measureBlockMatrix = null;
  }

  MeasureResult? _currentMeasure() {
    if (!_hasMeasure()) return null;
    return computeMeasureFromCandles(
      candles: widget.data.candles,
      idx1: _measureIdx1!,
      idx2: _measureIdx2!,
      price1: _measurePrice1!,
      price2: _measurePrice2!,
      timeFrame: widget.data.timeFrame,
    );
  }

  void _onMeasureDown(
      PointerDownEvent event, double stepX, double candleAreaHeight) {
    final idx = _localToCandleIndex(event.localPosition.dx, stepX);
    final price = _localToPrice(event.localPosition.dy, candleAreaHeight);
    setState(() {
      _measureIdx1 = idx;
      _measureIdx2 = idx;
      _measurePrice1 = price;
      _measurePrice2 = price;
      _measureCursorLocal = event.localPosition;
      _measureDownLocal = event.localPosition;
      _isMeasuring = true;
      _panEnabled = false;
      _measureBlockMatrix = _controller.value.clone();
      // Esconde hover/bubbles para não competir com a régua.
      _hoverY = null;
      _hoverCandleIndex = null;
      _hoveredBubble = null;
      _hoveredHistory = null;
      _hoverPos = null;
    });
  }

  void _onMeasureMove(
      PointerEvent event, double stepX, double candleAreaHeight) {
    if (!_isMeasuring) return;
    final idx = _localToCandleIndex(event.localPosition.dx, stepX);
    final price = _localToPrice(event.localPosition.dy, candleAreaHeight);
    setState(() {
      _measureIdx2 = idx;
      _measurePrice2 = price;
      _measureCursorLocal = event.localPosition;
    });
  }

  void _onMeasureUp(PointerUpEvent event, double candleAreaHeight) {
    if (!_isMeasuring) return;
    final down = _measureDownLocal;
    final dist =
        down == null ? double.infinity : (event.localPosition - down).distance;
    const clickThreshold = 4.0;
    if (dist < clickThreshold) {
      // Clique simples: limpa a régua e repassa como tap (fechar
      // posição/cancelar ordem) para preservar `_handleTap`.
      setState(() {
        _isMeasuring = false;
        _panEnabled = true;
        _clearMeasure();
      });
      _handleTap(event, 0, candleAreaHeight);
    } else {
      // Soltou após arrastar: a régua some junto (só visível durante o drag).
      setState(() {
        _isMeasuring = false;
        _panEnabled = true;
        _clearMeasure();
      });
    }
  }

  void _onMeasureCancel() {
    if (!_isMeasuring) return;
    setState(() {
      _isMeasuring = false;
      _panEnabled = true;
      _clearMeasure();
    });
  }

  void _cleanupStaleTickets() {
    bool changed = false;
    final posTickets = widget.data.positions.map((p) => p.ticket).toSet();
    _closingTickets.removeWhere((t) {
      if (!posTickets.contains(t)) {
        changed = true;
        return true;
      }
      return false;
    });
    final ordTickets = widget.data.orders.map((o) => o.ticket).toSet();
    _cancellingTickets.removeWhere((t) {
      if (!ordTickets.contains(t)) {
        changed = true;
        return true;
      }
      return false;
    });
    _modifyingTickets.removeWhere((t) {
      if (!posTickets.contains(t)) {
        changed = true;
        return true;
      }
      return false;
    });
    _cancellingExitKeys.removeWhere((key) {
      final ticket = int.tryParse(key.split(':').first);
      if (ticket == null || !posTickets.contains(ticket)) {
        changed = true;
        return true;
      }
      return false;
    });
    if (changed) {
      _stopLoadingAnimationIfNeeded();
    }
  }

  Future<void> _closePosition(int ticket) async {
    if (!_closingTickets.add(ticket)) return;
    _startLoadingAnimation();
    setState(() {});
    bool success = false;
    try {
      final api = context.read<TradingApiService>();
      // RF4: ao fechar pelo gráfico, remove as ordens em aberto do símbolo
      // antes para evitar que uma pendente seja executada durante a operação.
      await _cancelOpenOrdersForSymbol(api);
      final result = await api.closePosition(ticket);
      if (result != null && mounted) {
        if (!result.success) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Failed to close: ${result.message}'),
              backgroundColor: Colors.red,
            ),
          );
        }
        success = result.success;
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
        );
      }
    }
    if (!success && mounted) {
      _closingTickets.remove(ticket);
      _stopLoadingAnimationIfNeeded();
      setState(() {});
    } else if (success && mounted) {
      await context.read<StateService>().refreshTradingData();
    }
  }

  /// Cancela as ordens pendentes do símbolo atual (RF4). Usa a lista já
  /// visível no gráfico; se as ordens não estiverem visíveis, busca na API
  /// para garantir a remoção. Falhas são avisadas mas não bloqueiam o
  /// fechamento da posição.
  Future<void> _cancelOpenOrdersForSymbol(TradingApiService api) async {
    final symbol = widget.data.symbol;
    var orders = widget.data.orders;
    if (!widget.data.openOrdersVisible) {
      try {
        orders = await api.getOpenOrders();
      } catch (_) {
        return;
      }
    }
    final pending = orders
        .where((o) =>
            normalizeTradeSymbol(o.symbol) == symbol &&
            !_cancellingTickets.contains(o.ticket))
        .toList();
    if (pending.isEmpty) return;

    final failures = <int>[];
    for (final order in pending) {
      if (!_cancellingTickets.add(order.ticket)) continue;
      try {
        final result = await api.cancelOrder(order.ticket);
        if (result == null || !result.success) {
          failures.add(order.ticket);
        }
      } catch (_) {
        failures.add(order.ticket);
      } finally {
        _cancellingTickets.remove(order.ticket);
      }
    }
    if (!mounted) return;
    if (failures.isNotEmpty) {
      _showTradeSnack(
        'Falha ao cancelar ordens em aberto: ${failures.join(', ')}. '
        'A posição será fechada mesmo assim.',
        error: true,
      );
    }
    setState(() {});
  }

  Future<void> _cancelOrder(int ticket) async {
    if (!_cancellingTickets.add(ticket)) return;
    _startLoadingAnimation();
    setState(() {});
    bool success = false;
    try {
      final api = context.read<TradingApiService>();
      final result = await api.cancelOrder(ticket);
      if (result != null && mounted) {
        if (!result.success) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Failed to cancel: ${result.message}'),
              backgroundColor: Colors.red,
            ),
          );
        }
        success = result.success;
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
        );
      }
    }
    if (!success && mounted) {
      _cancellingTickets.remove(ticket);
      _stopLoadingAnimationIfNeeded();
      setState(() {});
    } else if (success && mounted) {
      await context.read<StateService>().refreshTradingData();
    }
  }

  void _startLoadingAnimation() {
    if (!_loadingCtrl.isAnimating) _loadingCtrl.repeat();
  }

  void _stopLoadingAnimationIfNeeded() {
    if (_closingTickets.isEmpty &&
        _cancellingTickets.isEmpty &&
        _modifyingTickets.isEmpty &&
        _cancellingExitKeys.isEmpty) {
      _loadingCtrl.stop();
    }
  }

  double _yToPrice(double y, double chartHeight, [double? zoom]) {
    final scale = zoom == null ? _yScale : _yScale.rezoom(zoom);
    return scale.priceAtChildY(y, chartHeight);
  }

  double _toChildY(double price, double chartHeight, [double? zoom]) {
    final scale = zoom == null ? _yScale : _yScale.rezoom(zoom);
    return scale.childY(price, chartHeight);
  }

  ChartFixedPainter _buildFixedPainter({
    required double candleAreaWidth,
    required double candleAreaHeight,
    required bool chipsOnly,
    double? hoverY,
    int? hoverCandleIndex,
  }) {
    return ChartFixedPainter(
      data: widget.data,
      candleAreaWidth: candleAreaWidth,
      candleAreaHeight: candleAreaHeight,
      yZoom: _yZoom,
      priceScale: _yScale,
      controller: _controller,
      hoverY: hoverY,
      hoverCandleIndex: hoverCandleIndex,
      closingTickets: _closingTickets,
      cancellingTickets: _cancellingTickets,
      hiddenOrderTickets: _dragOrderMoved && _draggingOrder != null
          ? {_draggingOrder!.ticket}
          : const {},
      hiddenExitPositionTicket:
          _draggingExitMoved && _draggingExitPosition != null
              ? _draggingExitPosition!.ticket
              : null,
      hiddenExitKind: _draggingExitMoved ? _draggingExitKind : null,
      hoveredClosePositionTicket: _hoveredClosePositionTicket,
      hoveredCloseOrderTicket: _hoveredCloseOrderTicket,
      hoveredCloseExitTicket: _hoveredCloseExit?.ticket,
      hoveredCloseExitKind: _hoveredCloseExit?.kind,
      cancellingExitKeys: _cancellingExitKeys,
      loadingAnimation: _loadingCtrl.value,
      chipsOnly: chipsOnly,
    );
  }

  @override
  Widget build(BuildContext context) {
    _cleanupStaleTickets();
    final data = widget.data;
    if (data.candles.isEmpty) {
      return const SizedBox();
    }

    const candleWidth = 6.0;
    const candleSpacing = 2.0;
    const stepX = candleWidth + candleSpacing;
    final virtualCandleWidth = max(200.0, data.candles.length * stepX);

    return LayoutBuilder(
      builder: (context, constraints) {
        final fullWidth = constraints.maxWidth;
        final fullHeight = constraints.maxHeight;
        final candleAreaWidth = fullWidth -
            ChartFixedPainter.marginLeft -
            ChartFixedPainter.marginRight;
        final candleAreaHeight = fullHeight -
            ChartFixedPainter.marginTop -
            ChartFixedPainter.marginBottom;

        if (candleAreaWidth <= 0 || candleAreaHeight <= 0) {
          return const SizedBox();
        }

        _lastCandleAreaWidth = candleAreaWidth;
        _lastVirtualCandleWidth = virtualCandleWidth;
        _lastCandleAreaHeight = candleAreaHeight;
        _ensureYScale();

        if (!_initialFitDone && data.candles.isNotEmpty) {
          _initialFitDone = true;
          _lastFitAreaWidth = candleAreaWidth;
          _lastFitAreaHeight = candleAreaHeight;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            _fitChart(candleAreaWidth, virtualCandleWidth);
            _restoreSavedViewport(candleAreaWidth, virtualCandleWidth);
          });
        } else if (_initialFitDone && candleAreaWidth != _lastFitAreaWidth) {
          _lastFitAreaWidth = candleAreaWidth;
          _lastFitAreaHeight = candleAreaHeight;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            _fitChart(candleAreaWidth, virtualCandleWidth);
            _restoreSavedViewport(candleAreaWidth, virtualCandleWidth);
          });
        } else if (_initialFitDone && candleAreaHeight != _lastFitAreaHeight) {
          _lastFitAreaHeight = candleAreaHeight;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            _clampPan();
          });
        }

        final measure = _currentMeasure();
        final preview = _limitOrderPreview(candleAreaHeight);
        final dragPreview = _draggedOrderPreview(candleAreaHeight);
        final exitDragPreview = _draggedExitPreview(candleAreaHeight);
        Offset? rulerStart;
        Offset? rulerEnd;
        if (measure != null && _hasMeasure()) {
          rulerStart = _dataToLocal(
              _measureIdx1!, _measurePrice1!, stepX, candleAreaHeight);
          rulerEnd = _dataToLocal(
              _measureIdx2!, _measurePrice2!, stepX, candleAreaHeight);
        }

        return Stack(
          fit: StackFit.expand,
          children: [
            Positioned.fill(
              child: CustomPaint(
                painter: _buildFixedPainter(
                  candleAreaWidth: candleAreaWidth,
                  candleAreaHeight: candleAreaHeight,
                  chipsOnly: false,
                  hoverY: preview == null ? _hoverY : null,
                  hoverCandleIndex: _effectiveHoverIndex(),
                ),
              ),
            ),
            Positioned(
              left: ChartFixedPainter.marginLeft,
              top: ChartFixedPainter.marginTop,
              width:
                  max(0.0, candleAreaWidth - ChartFixedPainter.rightReserved),
              height: candleAreaHeight,
              child: ClipRect(
                child: Focus(
                  focusNode: _focusNode,
                  autofocus: true,
                  onKeyEvent: (node, event) {
                    // Alt é o atalho de venda. No Windows ele também pode
                    // ativar o menu do sistema e tirar o foco do gráfico;
                    // marcá-lo como consumido evita esse desvio.
                    if (_limitOrdersEnabled &&
                        (event.logicalKey == LogicalKeyboardKey.altLeft ||
                            event.logicalKey == LogicalKeyboardKey.altRight)) {
                      return KeyEventResult.handled;
                    }
                    if (event is KeyDownEvent &&
                        event.logicalKey == LogicalKeyboardKey.space) {
                      _resetChart();
                      return KeyEventResult.handled;
                    }
                    if (event is KeyDownEvent &&
                        event.logicalKey == LogicalKeyboardKey.escape) {
                      if (_hasMeasure() || _isMeasuring) {
                        setState(() {
                          _isMeasuring = false;
                          _panEnabled = true;
                          _clearMeasure();
                        });
                        return KeyEventResult.handled;
                      }
                      if (_rulerMode) {
                        setState(() {
                          _rulerMode = false;
                        });
                        return KeyEventResult.handled;
                      }
                      if (_limitOrdersEnabled) {
                        _pendingOrderModifier = null;
                        context
                            .read<StateService>()
                            .setOpenOrdersVisible(false);
                        return KeyEventResult.handled;
                      }
                    }
                    return KeyEventResult.ignored;
                  },
                  child: Listener(
                    onPointerDown: (event) {
                      _focusNode.requestFocus();
                      if (_isLeftMouseDown(event)) {
                        // Com a funcionalidade ativa, Shift/Alt têm prioridade
                        // e o clique cria ordem limite (compra/venda). Ctrl ou
                        // modo régua medem; drag puro mantém pan esquerdo
                        // original + tap para fechar/cancelar.
                        final hasOrderModifier = _limitOrdersEnabled &&
                            (_isShiftPressed || _isAltPressed);
                        if (!hasOrderModifier &&
                            (_rulerMode || _isCtrlPressed)) {
                          _pendingTapDownLocal = null;
                          _pendingOrderModifier = null;
                          _onMeasureDown(event, stepX, candleAreaHeight);
                        } else if (!hasOrderModifier &&
                            _beginTradeLineDrag(
                                event.localPosition, candleAreaHeight)) {
                          setState(() {});
                        } else {
                          // Próximo clique limpa régua anterior (paridade com
                          // "manter visível até o próximo clique/Esc").
                          if (_hasMeasure()) {
                            setState(() {
                              _clearMeasure();
                            });
                          }
                          _pendingTapDownLocal = event.localPosition;
                          _pendingOrderModifier = hasOrderModifier
                              ? (_isShiftPressed ? 'buy' : 'sell')
                              : null;
                        }
                      } else if (_isRightMouseDown(event)) {
                        // Botão direito: arrasto continua pan via InteractiveViewer.
                        // Guarda a posição/bubble p/ o clique (sem arrasto) virar
                        // trigger manual no up.
                        _pendingTapDownLocal = null;
                        _pendingOrderModifier = null;
                        _rightDownLocal = event.localPosition;
                        _rightDownBubble = _bubbleAtLocal(
                            event.localPosition, stepX, candleAreaHeight);
                      } else {
                        // Touch/stylus: em modo régua o arrasto mede (acesso
                        // mobile ao recurso); fora dele mantém pan + tap para
                        // fechar/cancelar. Ordens limite usam Shift/Alt no mouse.
                        if (_rulerMode) {
                          _pendingTapDownLocal = null;
                          _pendingOrderModifier = null;
                          _onMeasureDown(event, stepX, candleAreaHeight);
                        } else {
                          if (_hasMeasure()) {
                            setState(() {
                              _clearMeasure();
                            });
                          }
                          _pendingTapDownLocal = event.localPosition;
                          _pendingOrderModifier = null;
                        }
                      }
                    },
                    onPointerMove: (event) {
                      if (_isMeasuring) {
                        _onMeasureMove(event, stepX, candleAreaHeight);
                      } else if (_draggingExitPosition != null) {
                        _updateExitDrag(event.localPosition, candleAreaHeight);
                      } else if (_draggingOrder != null) {
                        final start = _dragOrderStartLocal;
                        if (!_dragOrderMoved &&
                            start != null &&
                            (event.localPosition - start).distance >= 3) {
                          _dragOrderMoved = true;
                        }
                        if (_dragOrderMoved) {
                          final tick = Defaults.tickSize(widget.data.symbol);
                          final raw = _localToPrice(
                              event.localPosition.dy, candleAreaHeight);
                          if (tick > 0 && raw.isFinite) {
                            final price = (raw / tick).roundToDouble() * tick;
                            if (price > 0 && mounted) {
                              setState(() => _dragOrderPrice = price);
                            }
                          }
                        }
                      }
                    },
                    onPointerUp: (event) {
                      if (_isMeasuring) {
                        _onMeasureUp(event, candleAreaHeight);
                      } else if (_draggingExitPosition != null) {
                        final pos = _draggingExitPosition!;
                        final kind = _draggingExitKind;
                        final moved = _draggingExitMoved;
                        final tick = Defaults.tickSize(widget.data.symbol);
                        final raw = _localToPrice(
                            event.localPosition.dy, candleAreaHeight);
                        final price = tick > 0 && raw.isFinite
                            ? (raw / tick).roundToDouble() * tick
                            : _draggingExitPrice;
                        _clearExitDrag();
                        _panEnabled = true;
                        if (mounted) setState(() {});
                        if (moved &&
                            kind != null &&
                            price != null &&
                            price > 0) {
                          // ignore: discarded_futures
                          _dropExit(pos, kind, price);
                        }
                      } else if (_draggingOrder != null) {
                        final order = _draggingOrder!;
                        final moved = _dragOrderMoved;
                        final tick = Defaults.tickSize(widget.data.symbol);
                        final raw = _localToPrice(
                            event.localPosition.dy, candleAreaHeight);
                        final price = tick > 0 && raw.isFinite
                            ? (raw / tick).roundToDouble() * tick
                            : _dragOrderPrice;
                        _clearOrderDrag();
                        _panEnabled = true;
                        if (mounted) setState(() {});
                        if (moved && price != null && price > 0) {
                          // ignore: discarded_futures
                          _dropOrder(order, price);
                        }
                      } else if (_pendingTapDownLocal != null) {
                        final dist =
                            (event.localPosition - _pendingTapDownLocal!)
                                .distance;
                        final modifier = _pendingOrderModifier;
                        _pendingTapDownLocal = null;
                        _pendingOrderModifier = null;
                        if (dist < 6.0) {
                          if (modifier != null) {
                            // ignore: discarded_futures
                            _placeLimitOrderAt(modifier, event.localPosition,
                                candleAreaHeight);
                          } else {
                            _handleTap(
                                event, candleAreaWidth, candleAreaHeight);
                          }
                        }
                        if (mounted) setState(() {});
                      } else if (_rightDownLocal != null &&
                          event.kind == PointerDeviceKind.mouse) {
                        // Clique (sem arrasto) com botão direito sobre bubble:
                        // oferece trigger manual da estratégia em execução.
                        final local = _rightDownLocal!;
                        final bubble = _rightDownBubble;
                        _rightDownLocal = null;
                        _rightDownBubble = null;
                        if ((event.localPosition - local).distance < 6.0 &&
                            bubble != null) {
                          _maybeManualTrigger(bubble);
                        }
                      } else if (event.kind == PointerDeviceKind.mouse &&
                          (event.buttons & kSecondaryButton) == 0) {
                        // Soltou o botão esquerdo sem ter medido (ex: clique que
                        // começou fora e terminou dentro): garante pan religado.
                        if (!_panEnabled && mounted) {
                          setState(() {
                            _panEnabled = true;
                            _measureBlockMatrix = null;
                          });
                        }
                      }
                    },
                    onPointerCancel: (_) {
                      _rightDownLocal = null;
                      _rightDownBubble = null;
                      _pendingOrderModifier = null;
                      if (_draggingExitPosition != null) {
                        _clearExitDrag();
                        _panEnabled = true;
                        if (mounted) setState(() {});
                      }
                      if (_draggingOrder != null) {
                        _clearOrderDrag();
                        _panEnabled = true;
                        if (mounted) setState(() {});
                      }
                      _onMeasureCancel();
                    },
                    onPointerSignal: (event) {
                      if (event is PointerScrollEvent) {
                        _handleScroll(event);
                      }
                    },
                    child: MouseRegion(
                      cursor: (_hoveredClosePositionTicket != null ||
                              _hoveredCloseOrderTicket != null ||
                              _hoveredCloseExit != null)
                          ? SystemMouseCursors.click
                          : MouseCursor.defer,
                      onHover: (e) => _handleHover(
                          e, candleAreaWidth, candleAreaHeight, stepX),
                      onExit: (e) {
                        if (_hoverY != null ||
                            _hoveredBubble != null ||
                            _hoveredHistory != null ||
                            _hoveredClosePositionTicket != null ||
                            _hoveredCloseOrderTicket != null ||
                            _hoveredCloseExit != null) {
                          setState(() {
                            _hoverY = null;
                            _hoverCandleIndex = null;
                            _hoveredBubble = null;
                            _hoveredHistory = null;
                            _hoverPos = null;
                            _hoveredClosePositionTicket = null;
                            _hoveredCloseOrderTicket = null;
                            _hoveredCloseExit = null;
                          });
                        }
                      },
                      child: InteractiveViewer(
                        transformationController: _controller,
                        constrained: false,
                        boundaryMargin: const EdgeInsets.all(double.infinity),
                        minScale: _minAllowedScale,
                        maxScale: 5.0,
                        // A roda do mouse é tratada SÓ por `_handleScroll`
                        // (`_applyXZoomAt`). O InteractiveViewer, por padrão,
                        // também responde ao scroll aplicando scale UNIFORME
                        // (`m[0]` e `m[5]`) em torno do cursor — isso mudava
                        // `ty`/`m[5]` e deslocava `ytop`/`ybottom`. Pinch por
                        // toque também fica desligado; o Y tem zoom próprio na
                        // coluna de preços.
                        scaleEnabled: false,
                        // Sem isso, o scroll de trackpad cairia no ramo de
                        // pan do InteractiveViewer e brigaria com o zoom X.
                        trackpadScrollCausesScale: true,
                        panEnabled: _panEnabled,
                        onInteractionEnd: (_) => _onInteractionEnd(),

                        child: CustomPaint(
                          size: Size(virtualCandleWidth, candleAreaHeight),
                          painter: ChartPainter(
                            data: data,
                            priceScale: _yScale,
                            candleWidth: candleWidth,
                            candleSpacing: candleSpacing,
                            yZoom: _yZoom,
                            xyAspect: _chartAspect(),
                            hoverCandleIndex: _effectiveHoverIndex(),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            // Chips de ordem/posição desenhados acima dos candles; as linhas
            // continuam na camada de fundo (ChartFixedPainter padrão).
            Positioned.fill(
              child: IgnorePointer(
                child: CustomPaint(
                  painter: _buildFixedPainter(
                    candleAreaWidth: candleAreaWidth,
                    candleAreaHeight: candleAreaHeight,
                    chipsOnly: true,
                  ),
                ),
              ),
            ),
            // Zoom Y por arrasto exclusivo na coluna dos labels Y (`rightLabelMargin`).
            // Fora do InteractiveViewer e fora do Volume Profile: não compete
            // com pan/pinch/régua/hover dos candles nem cobre o perfil.
            // Cima = +, baixo = − (suave, via `_applyYZoomAt`).
            Positioned(
              left: ChartFixedPainter.marginLeft +
                  max(0.0,
                      candleAreaWidth - ChartFixedPainter.rightLabelMargin),
              top: ChartFixedPainter.marginTop,
              width: ChartFixedPainter.rightLabelMargin,
              height: candleAreaHeight,
              child: MouseRegion(
                cursor: SystemMouseCursors.resizeUpDown,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onVerticalDragUpdate: _onYLabelDragUpdate,
                  onVerticalDragEnd: (_) => _onYLabelDragEnd(),
                  onVerticalDragCancel: _onYLabelDragEnd,
                  child: const SizedBox.expand(),
                ),
              ),
            ),
            if (measure != null && rulerStart != null && rulerEnd != null)
              Positioned(
                left: ChartFixedPainter.marginLeft,
                top: ChartFixedPainter.marginTop,
                width:
                    max(0.0, candleAreaWidth - ChartFixedPainter.rightReserved),
                height: candleAreaHeight,
                child: IgnorePointer(
                  child: CustomPaint(
                    painter: _RulerPainter(
                      start: rulerStart,
                      end: rulerEnd,
                      color: measure.isUp ? Colors.green : Colors.red,
                    ),
                  ),
                ),
              ),
            if (preview != null)
              Positioned(
                left: ChartFixedPainter.marginLeft,
                top: ChartFixedPainter.marginTop,
                width: candleAreaWidth,
                height: candleAreaHeight,
                child: IgnorePointer(
                  child: CustomPaint(
                    painter: _LimitOrderPreviewPainter(
                      y: preview.y,
                      price: preview.price,
                      symbol: data.symbol,
                      isBuy: preview.isBuy,
                      isStop: preview.isStop,
                      volume: preview.volume,
                      distance: preview.distance,
                    ),
                  ),
                ),
              ),
            if (dragPreview != null)
              Positioned(
                left: ChartFixedPainter.marginLeft,
                top: ChartFixedPainter.marginTop,
                width: candleAreaWidth,
                height: candleAreaHeight,
                child: IgnorePointer(
                  child: CustomPaint(
                    painter: _LimitOrderPreviewPainter(
                      y: dragPreview.y,
                      price: dragPreview.price,
                      symbol: data.symbol,
                      isBuy: dragPreview.isBuy,
                      isStop: dragPreview.isStop,
                      volume: dragPreview.volume,
                      distance: dragPreview.distance,
                    ),
                  ),
                ),
              ),
            if (exitDragPreview != null)
              Positioned(
                left: ChartFixedPainter.marginLeft,
                top: ChartFixedPainter.marginTop,
                width: candleAreaWidth,
                height: candleAreaHeight,
                child: IgnorePointer(
                  child: CustomPaint(
                    painter: _LimitOrderPreviewPainter(
                      y: exitDragPreview.y,
                      price: exitDragPreview.price,
                      symbol: data.symbol,
                      isBuy: exitDragPreview.isBuy,
                      isStop: exitDragPreview.isStop,
                      volume: exitDragPreview.volume,
                      distance: exitDragPreview.distance,
                    ),
                  ),
                ),
              ),
            Positioned(
              right: 4.0,
              top: 4.0,
              width: ChartFixedPainter.rightLabelMargin,
              child: Wrap(
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.end,
                spacing: 4,
                runSpacing: 4,
                children: [
                  if (!widget.isDaily) _buildLimitOrderButton(),
                  Tooltip(
                    message: _rulerMode
                        ? 'Régua ativa — arraste para medir (Esc sai)'
                        : 'Régua de medição (Ctrl+arrastar)',
                    preferBelow: false,
                    child: GestureDetector(
                      onTap: _toggleRulerMode,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: _rulerMode
                              ? Colors.blue.withValues(alpha: 0.85)
                              : Colors.black54,
                          borderRadius: BorderRadius.circular(4),
                          border: _rulerMode
                              ? Border.all(color: Colors.white70, width: 1)
                              : null,
                        ),
                        child: Text(
                          '📏',
                          style: TextStyle(
                            color: _rulerMode ? Colors.white : Colors.white70,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ),
                  ),
                  Tooltip(
                    message: 'Reset chart (Espaço)',
                    preferBelow: false,
                    child: GestureDetector(
                      onTap: _resetChart,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: Colors.black54,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: const Text(
                          '⟲',
                          style: TextStyle(color: Colors.white70, fontSize: 12),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            // Histórico incremental (issue #18): canto inferior esquerdo,
            // só no intraday (`showHistoryButton`). Diário passa false.
            if (widget.showHistoryButton)
              Positioned(
                left: 8.0,
                bottom: 8.0,
                child: Tooltip(
                  message: widget.hasMoreHistory
                      ? 'Carregar dia anterior'
                      : 'Sem mais dados históricos',
                  preferBelow: false,
                  child: GestureDetector(
                    onTap: (widget.isHistoryLoading ||
                            !widget.hasMoreHistory ||
                            widget.onLoadHistory == null)
                        ? null
                        : () {
                            // ignore: discarded_futures
                            widget.onLoadHistory!();
                          },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: widget.hasMoreHistory
                            ? Colors.black54
                            : Colors.black26,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: widget.isHistoryLoading
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                  strokeWidth: 2, color: Colors.white70),
                            )
                          : Icon(
                              Icons.chevron_left,
                              color: widget.hasMoreHistory
                                  ? Colors.white70
                                  : Colors.white24,
                              size: 16,
                            ),
                    ),
                  ),
                ),
              ),
            // Faixa timeline ⓘ das estratégias (sincronizada com o X,
            // sobre a faixa inferior da área de candles).
            if (widget.showStrategyTimeline)
              Positioned(
                left: ChartFixedPainter.marginLeft,
                top: ChartFixedPainter.marginTop +
                    candleAreaHeight -
                    _strategyLaneHeight,
                width:
                    max(0.0, candleAreaWidth - ChartFixedPainter.rightReserved),
                height: _strategyLaneHeight,
                child: StrategyTimelineLane(
                  points: data.strategyPoints,
                  controller: _controller,
                  width: max(
                      0.0, candleAreaWidth - ChartFixedPainter.rightReserved),
                  stepX: stepX,
                  onHoverCandle: (idx) {
                    if (_timelineHoverIndex != idx && mounted) {
                      setState(() {
                        _timelineHoverIndex = idx;
                      });
                    }
                  },
                ),
              ),
            if (_hoveredBubble != null && _hoverPos != null)
              Positioned(
                left: ChartFixedPainter.marginLeft + _hoverPos!.dx + 12,
                top: ChartFixedPainter.marginTop + _hoverPos!.dy - 20,
                child: _buildBubbleTooltip(_hoveredBubble!),
              ),
            if (_hoveredHistory != null && _hoverPos != null)
              Positioned(
                left: ChartFixedPainter.marginLeft + _hoverPos!.dx + 12,
                top: ChartFixedPainter.marginTop + _hoverPos!.dy - 20,
                child: _buildHistoryTooltip(_hoveredHistory!),
              ),
            if (measure != null && _measureCursorLocal != null)
              Positioned(
                left: _measureTooltipLeft(
                    candleAreaWidth, _measureCursorLocal!.dx),
                top: _measureTooltipTop(
                    candleAreaHeight, _measureCursorLocal!.dy),
                child: IgnorePointer(
                  child: _buildMeasureTooltip(measure),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildBubbleTooltip(BubblePoint bubble) {
    final color =
        bubble.isBuy ? widget.data.colorBuyer : widget.data.colorSeller;
    final dt = bubble.date;
    final timeStr =
        '${dt.day.toString().padLeft(2, '0')}/${dt.month.toString().padLeft(2, '0')} '
        '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}:${dt.second.toString().padLeft(2, '0')}';
    return _buildTooltip(
      bubble.agentName,
      [
        _TooltipRow('Qtd', bubble.originalAmount.toStringAsFixed(0)),
        _TooltipRow('Preço', bubble.price.toStringAsFixed(1)),
        _TooltipRow('Hora', timeStr),
      ],
      titleColor: color,
    );
  }

  double _measureTooltipLeft(double candleAreaWidth, double cursorDx) {
    // Tooltip à direita do cursor, com clamp para não vazar da área.
    const tooltipWidth = 210.0;
    final viewerW = max(0.0, candleAreaWidth - ChartFixedPainter.rightReserved);
    var left = ChartFixedPainter.marginLeft + cursorDx + 12;
    if (left + tooltipWidth > ChartFixedPainter.marginLeft + viewerW) {
      left = ChartFixedPainter.marginLeft + cursorDx - tooltipWidth - 12;
    }
    return max(ChartFixedPainter.marginLeft, left);
  }

  double _measureTooltipTop(double candleAreaHeight, double cursorDy) {
    const tooltipHeight = 130.0;
    var top = ChartFixedPainter.marginTop + cursorDy - 20;
    if (top + tooltipHeight > ChartFixedPainter.marginTop + candleAreaHeight) {
      top = ChartFixedPainter.marginTop + candleAreaHeight - tooltipHeight - 4;
    }
    return max(ChartFixedPainter.marginTop, top);
  }

  Widget _buildMeasureTooltip(MeasureResult m) {
    final color = m.isUp ? Colors.green : Colors.red;
    final symbol = widget.data.symbol;
    return _buildTooltip(
      '${formatPts(m.pts)} ${formatPct(m.pct)}',
      [
        _TooltipRow('Diferença', formatDiferenca(m.diferenca)),
        _TooltipRow('Ponto 1', formatRulerPrice(m.p1, symbol)),
        _TooltipRow('Ponto 2', formatRulerPrice(m.p2, symbol)),
        _TooltipRow('Intervalo', m.intervaloLabel),
        _TooltipRow('Candles', '${m.candles}'),
      ],
      titleColor: color,
    );
  }

  Widget _buildHistoryTooltip(HistoryDealPoint hp) {
    final deal = hp.deal;
    final color = hp.isBuy ? Colors.green : Colors.red;
    return _buildTooltip(
      hp.isBuy ? 'Buy' : 'Sell',
      [
        _TooltipRow('Preço', deal.price.toStringAsFixed(2)),
        _TooltipRow('Hora', deal.time),
        _TooltipRow('Volume', deal.volume.toStringAsFixed(2)),
        _TooltipRow('P/L',
            '${deal.profit >= 0 ? '+' : ''}${deal.profit.toStringAsFixed(2)}'),
      ],
      titleColor: color,
    );
  }

  Widget _buildTooltip(String title, List<_TooltipRow> rows,
      {Color? titleColor}) {
    return Container(
      constraints: const BoxConstraints(maxWidth: 210),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: const Color(0xDD2d2d2d),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: Colors.white24, width: 0.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(
              title,
              style: TextStyle(
                  color: titleColor ?? Colors.white,
                  fontSize: 11,
                  fontWeight: FontWeight.bold),
            ),
          ),
          for (final row in rows)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 1),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('${row.label}: ',
                      style: const TextStyle(color: Colors.grey, fontSize: 10)),
                  Flexible(
                    child: Text(
                      row.value,
                      style:
                          const TextStyle(color: Colors.white70, fontSize: 10),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _TooltipRow {
  final String label;
  final String value;
  const _TooltipRow(this.label, this.value);
}

class _LimitOrderPreview {
  final double price;
  final double y;
  final bool isBuy;
  final bool isStop;
  final double volume;
  final double? distance;

  const _LimitOrderPreview({
    required this.price,
    required this.y,
    required this.isBuy,
    required this.isStop,
    required this.volume,
    required this.distance,
  });
}

class _LimitOrderPreviewPainter extends CustomPainter {
  final double y;
  final double price;
  final String symbol;
  final bool isBuy;
  final bool isStop;
  final double volume;
  final double? distance;

  const _LimitOrderPreviewPainter({
    required this.y,
    required this.price,
    required this.symbol,
    required this.isBuy,
    required this.isStop,
    required this.volume,
    required this.distance,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final color = isBuy
        ? ChartFixedPainter.tradeBuyColor
        : ChartFixedPainter.tradeSellColor;
    final linePaint = Paint()
      ..color = color.withValues(alpha: 0.95)
      ..strokeWidth = 1.5;

    final lineEnd = size.width;
    canvas.drawLine(Offset(0, y), Offset(lineEnd, y), linePaint);

    final priceLabel = formatRulerPrice(price, symbol);
    final priceTp = TextPainter(
      text: TextSpan(
        text: priceLabel,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 10,
          fontWeight: FontWeight.bold,
          fontFamily: 'Roboto',
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final priceRect = Rect.fromLTWH(
      size.width - priceTp.width - 8,
      y - priceTp.height / 2 - 2,
      priceTp.width + 8,
      priceTp.height + 4,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(priceRect, const Radius.circular(3)),
      Paint()..color = color,
    );
    priceTp.paint(
      canvas,
      Offset(priceRect.left + 4, y - priceTp.height / 2),
    );

    final spans = <InlineSpan>[
      TextSpan(
        text: volume.toStringAsFixed(2),
        style: const TextStyle(
          color: Colors.white,
          fontSize: 9.5,
          fontWeight: FontWeight.w700,
          fontFamily: 'Roboto',
        ),
      ),
    ];
    if (distance != null) {
      spans.add(const TextSpan(
        text: '  ',
        style: TextStyle(fontSize: 9.5, fontFamily: 'Roboto'),
      ));
      spans.add(TextSpan(
        text: formatTradePoints(distance!, symbol),
        style: const TextStyle(
          color: Color(0xFFD0D0D0),
          fontSize: 9.5,
          fontWeight: FontWeight.w600,
          fontFamily: 'Roboto',
        ),
      ));
    }
    final tp = TextPainter(
      text: TextSpan(children: spans),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();

    const left = ChartFixedPainter.tradeChipLeft;
    const textLeft = left +
        ChartFixedPainter.tradeChipAccentWidth +
        ChartFixedPainter.tradeChipPaddingLeft;
    const widthPad = ChartFixedPainter.tradeChipRightPad;
    final width = (textLeft - left) + tp.width + widthPad;
    final top = (y - ChartFixedPainter.tradeChipHeight / 2)
        .clamp(1.0, size.height - ChartFixedPainter.tradeChipHeight - 1)
        .toDouble();
    final rect =
        Rect.fromLTWH(left, top, width, ChartFixedPainter.tradeChipHeight);
    final rrect = RRect.fromRectAndRadius(
        rect, const Radius.circular(ChartFixedPainter.tradeChipRadius));

    canvas.drawRRect(
      rrect.shift(const Offset(0, 1.5)),
      Paint()..color = Colors.black.withValues(alpha: 0.35),
    );
    canvas.drawRRect(
      rrect,
      Paint()..color = const Color(0xFF171717).withValues(alpha: 0.94),
    );
    canvas.drawRRect(
      rrect,
      Paint()..color = color.withValues(alpha: 0.10),
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(
          left + 1,
          top + 3,
          ChartFixedPainter.tradeChipAccentWidth,
          ChartFixedPainter.tradeChipHeight - 6,
        ),
        const Radius.circular(2),
      ),
      Paint()..color = color.withValues(alpha: 0.7),
    );
    canvas.drawRRect(
      rrect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = color.withValues(alpha: 0.55),
    );
    tp.paint(
      canvas,
      Offset(
          textLeft, top + (ChartFixedPainter.tradeChipHeight - tp.height) / 2),
    );
  }

  @override
  bool shouldRepaint(covariant _LimitOrderPreviewPainter oldDelegate) {
    return oldDelegate.y != y ||
        oldDelegate.price != price ||
        oldDelegate.symbol != symbol ||
        oldDelegate.isBuy != isBuy ||
        oldDelegate.isStop != isStop ||
        oldDelegate.volume != volume ||
        oldDelegate.distance != distance;
  }
}

class _RulerPainter extends CustomPainter {
  final Offset start;
  final Offset end;
  final Color color;

  const _RulerPainter({
    required this.start,
    required this.end,
    required this.color,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final linePaint = Paint()
      ..color = color
      ..strokeWidth = 1.5
      ..style = PaintingStyle.stroke;
    canvas.drawLine(start, end, linePaint);

    final dotFill = Paint()..color = color;
    final dotBorder = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;
    const r = 4.0;
    canvas.drawCircle(start, r, dotFill);
    canvas.drawCircle(start, r, dotBorder);
    canvas.drawCircle(end, r, dotFill);
    canvas.drawCircle(end, r, dotBorder);
  }

  @override
  bool shouldRepaint(covariant _RulerPainter oldDelegate) {
    return oldDelegate.start != start ||
        oldDelegate.end != end ||
        oldDelegate.color != color;
  }
}
