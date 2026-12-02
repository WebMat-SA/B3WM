class MarketOrderRequest {
  final String symbol;
  final double volume;
  final String type;
  final double? sl;
  final double? tp;
  final String comment;
  final int magic;
  final int deviation;

  MarketOrderRequest({
    required this.symbol,
    required this.volume,
    required this.type,
    this.sl,
    this.tp,
    this.comment = '',
    this.magic = 0,
    this.deviation = 10,
  });

  Map<String, dynamic> toJson() => {
        'symbol': symbol,
        'volume': volume,
        'type': type,
        'sl': sl,
        'tp': tp,
        'comment': comment,
        'magic': magic,
        'deviation': deviation,
      };
}

class LimitOrderRequest {
  final String symbol;
  final double volume;
  final String type;
  final double price;

  /// `limit` ou `stop`: compra/venda abaixo do preço vira limite; do lado
  /// oposto vira stop (paridade com o Profit).
  final String kind;
  final double? sl;
  final double? tp;
  final String comment;
  final int magic;

  LimitOrderRequest({
    required this.symbol,
    required this.volume,
    required this.type,
    required this.price,
    this.kind = 'limit',
    this.sl,
    this.tp,
    this.comment = '',
    this.magic = 0,
  });

  Map<String, dynamic> toJson() => {
        'symbol': symbol,
        'volume': volume,
        'type': type,
        'price': price,
        'kind': kind,
        'sl': sl,
        'tp': tp,
        'comment': comment,
        'magic': magic,
      };
}

class ModifyPendingOrderRequest {
  final int orderTicket;
  final double price;
  final double? sl;
  final double? tp;

  ModifyPendingOrderRequest({
    required this.orderTicket,
    required this.price,
    this.sl,
    this.tp,
  });

  Map<String, dynamic> toJson() => {
        'order_ticket': orderTicket,
        'price': price,
        'sl': sl,
        'tp': tp,
      };
}

class ModifyPositionRequest {
  final int positionTicket;
  final double? sl;
  final double? tp;

  ModifyPositionRequest({
    required this.positionTicket,
    this.sl,
    this.tp,
  });

  Map<String, dynamic> toJson() => {
        'position_ticket': positionTicket,
        'sl': sl,
        'tp': tp,
      };
}

class OrderResult {
  final bool success;
  final int retcode;
  final String retcodeName;
  final int orderTicket;
  final double price;
  final double volume;
  final String message;

  OrderResult({
    required this.success,
    this.retcode = 0,
    this.retcodeName = '',
    this.orderTicket = 0,
    this.price = 0,
    this.volume = 0,
    this.message = '',
  });

  factory OrderResult.fromJson(Map<String, dynamic> json) => OrderResult(
        success: json['success'] as bool? ?? false,
        retcode: json['retcode'] as int? ?? 0,
        retcodeName: json['retcode_name'] as String? ?? '',
        orderTicket: json['order_ticket'] as int? ?? 0,
        price: (json['price'] as num?)?.toDouble() ?? 0,
        volume: (json['volume'] as num?)?.toDouble() ?? 0,
        message: json['message'] as String? ?? '',
      );
}

class OrderInfo {
  final int ticket;
  final String symbol;
  final String type;
  final double volume;
  final double priceOpen;
  final double sl;
  final double tp;
  final String timeSetup;
  final String timeExpiration;
  final String state;
  final String comment;
  final int magic;

  OrderInfo({
    required this.ticket,
    required this.symbol,
    required this.type,
    required this.volume,
    required this.priceOpen,
    this.sl = 0,
    this.tp = 0,
    this.timeSetup = '',
    this.timeExpiration = '',
    this.state = '',
    this.comment = '',
    this.magic = 0,
  });

  factory OrderInfo.fromJson(Map<String, dynamic> json) => OrderInfo(
        ticket: json['ticket'] as int? ?? 0,
        symbol: json['symbol'] as String? ?? '',
        type: json['type'] as String? ?? '',
        volume: (json['volume'] as num?)?.toDouble() ?? 0,
        priceOpen: (json['price_open'] as num?)?.toDouble() ?? 0,
        sl: (json['sl'] as num?)?.toDouble() ?? 0,
        tp: (json['tp'] as num?)?.toDouble() ?? 0,
        timeSetup: json['time_setup'] as String? ?? '',
        timeExpiration: json['time_expiration'] as String? ?? '',
        state: json['state'] as String? ?? '',
        comment: json['comment'] as String? ?? '',
        magic: json['magic'] as int? ?? 0,
      );
}

class AccountInfo {
  final int login;
  final double balance;
  final double equity;
  final double profit;
  final double margin;
  final double marginFree;
  final double marginLevel;
  final int leverage;
  final String currency;
  final String server;
  final bool tradeAllowed;
  final String name;

  AccountInfo({
    required this.login,
    required this.balance,
    required this.equity,
    required this.profit,
    required this.margin,
    required this.marginFree,
    required this.marginLevel,
    required this.leverage,
    required this.currency,
    required this.server,
    required this.tradeAllowed,
    required this.name,
  });

  factory AccountInfo.fromJson(Map<String, dynamic> json) => AccountInfo(
        login: json['login'] as int? ?? 0,
        balance: (json['balance'] as num?)?.toDouble() ?? 0,
        equity: (json['equity'] as num?)?.toDouble() ?? 0,
        profit: (json['profit'] as num?)?.toDouble() ?? 0,
        margin: (json['margin'] as num?)?.toDouble() ?? 0,
        marginFree: (json['margin_free'] as num?)?.toDouble() ?? 0,
        marginLevel: (json['margin_level'] as num?)?.toDouble() ?? 0,
        leverage: json['leverage'] as int? ?? 0,
        currency: json['currency'] as String? ?? '',
        server: json['server'] as String? ?? '',
        tradeAllowed: json['trade_allowed'] as bool? ?? false,
        name: json['name'] as String? ?? '',
      );
}

class PositionInfo {
  final int ticket;
  final String symbol;
  final String type;
  final double volume;
  final double priceOpen;
  final double sl;
  final double tp;
  final double priceCurrent;
  final double profit;
  final double swap;
  final double commission;
  final int magic;
  final String comment;
  final String time;

  PositionInfo({
    required this.ticket,
    required this.symbol,
    required this.type,
    required this.volume,
    required this.priceOpen,
    this.sl = 0,
    this.tp = 0,
    this.priceCurrent = 0,
    this.profit = 0,
    this.swap = 0,
    this.commission = 0,
    this.magic = 0,
    this.comment = '',
    this.time = '',
  });

  factory PositionInfo.fromJson(Map<String, dynamic> json) => PositionInfo(
        ticket: json['ticket'] as int? ?? 0,
        symbol: json['symbol'] as String? ?? '',
        type: json['type'] as String? ?? '',
        volume: (json['volume'] as num?)?.toDouble() ?? 0,
        priceOpen: (json['price_open'] as num?)?.toDouble() ?? 0,
        sl: (json['sl'] as num?)?.toDouble() ?? 0,
        tp: (json['tp'] as num?)?.toDouble() ?? 0,
        priceCurrent: (json['price_current'] as num?)?.toDouble() ?? 0,
        profit: (json['profit'] as num?)?.toDouble() ?? 0,
        swap: (json['swap'] as num?)?.toDouble() ?? 0,
        commission: (json['commission'] as num?)?.toDouble() ?? 0,
        magic: json['magic'] as int? ?? 0,
        comment: json['comment'] as String? ?? '',
        time: json['time'] as String? ?? '',
      );
}

class HistoryDeal {
  final int ticket;
  final String symbol;
  final String type;
  final double volume;
  final double price;
  final double profit;
  final String time;
  final String comment;
  final int magic;

  HistoryDeal({
    required this.ticket,
    required this.symbol,
    required this.type,
    required this.volume,
    required this.price,
    required this.profit,
    required this.time,
    this.comment = '',
    this.magic = 0,
  });

  factory HistoryDeal.fromJson(Map<String, dynamic> json) => HistoryDeal(
        ticket: json['ticket'] as int? ?? 0,
        symbol: json['symbol'] as String? ?? '',
        type: json['type'] as String? ?? '',
        volume: (json['volume'] as num?)?.toDouble() ?? 0,
        price: (json['price'] as num?)?.toDouble() ?? 0,
        profit: (json['profit'] as num?)?.toDouble() ?? 0,
        time: json['time'] as String? ?? '',
        comment: json['comment'] as String? ?? '',
        magic: json['magic'] as int? ?? 0,
      );

  Map<String, dynamic> toJson() => {
        'ticket': ticket,
        'symbol': symbol,
        'type': type,
        'volume': volume,
        'price': price,
        'profit': profit,
        'time': time,
        'comment': comment,
        'magic': magic,
      };
}

class SymbolInfo {
  final String symbol;
  final double bid;
  final double ask;
  final int spread;
  final int digits;

  SymbolInfo({
    required this.symbol,
    required this.bid,
    required this.ask,
    required this.spread,
    this.digits = 0,
  });

  factory SymbolInfo.fromJson(Map<String, dynamic> json) => SymbolInfo(
        symbol: json['symbol'] as String? ?? '',
        bid: (json['bid'] as num?)?.toDouble() ?? 0,
        ask: (json['ask'] as num?)?.toDouble() ?? 0,
        spread: json['spread'] as int? ?? 0,
        digits: json['digits'] as int? ?? 0,
      );
}

/// Convenção das ordens de saída (gain/stop) criadas pelo gráfico.
///
/// O MT5 não tem OCO nativo entre pendentes, então a saída é identificada pelo
/// comentário `EXIT#<position_ticket>:<gain|stop>` e pelo `magic` = ticket da
/// posição (fallback quando o comentário é perdido).
const String exitOrderCommentPrefix = 'EXIT#';

String exitOrderComment(int positionTicket, String kind) =>
    '$exitOrderCommentPrefix$positionTicket:$kind';

int? exitOrderPositionTicket(OrderInfo order) {
  final comment = order.comment;
  if (!comment.startsWith(exitOrderCommentPrefix)) return null;
  final body = comment.substring(exitOrderCommentPrefix.length);
  final sep = body.indexOf(':');
  if (sep <= 0) return null;
  return int.tryParse(body.substring(0, sep));
}

String? exitOrderKind(OrderInfo order) {
  final comment = order.comment;
  if (!comment.startsWith(exitOrderCommentPrefix)) return null;
  final body = comment.substring(exitOrderCommentPrefix.length);
  final sep = body.indexOf(':');
  if (sep <= 0 || sep == body.length - 1) return null;
  return body.substring(sep + 1);
}

bool isExitOrderTag(OrderInfo order) =>
    exitOrderPositionTicket(order) != null;

/// Classifica a saída em relação ao preço de referência **atual**.
///
/// Retorna 'tp' (gain/limit) quando o preço está do lado do lucro em relação
/// ao mercado atual e 'sl' (stop) quando está do lado oposto. A entrada da
/// posição não define o tipo: um stop pode ficar no lucro (trailing), desde
/// que esteja abaixo do preço atual numa compra (ou acima, numa venda).
String exitKindForPrice({
  required bool isBuyPosition,
  required double price,
  required double referencePrice,
}) {
  final isGain =
      isBuyPosition ? price > referencePrice : price < referencePrice;
  return isGain ? 'tp' : 'sl';
}

/// Valida se [price] é um nível válido para o tipo [kind] ('tp' ou 'sl')
/// contra o preço de referência atual.
bool isValidExitPrice({
  required bool isBuyPosition,
  required String kind,
  required double price,
  required double referencePrice,
}) {
  if (referencePrice <= 0 || price <= 0) return false;
  if (kind == 'tp') {
    return isBuyPosition ? price > referencePrice : price < referencePrice;
  }
  return isBuyPosition ? price < referencePrice : price > referencePrice;
}

/// Ação ao arrastar uma ordem de saída já existente.
enum ExitDragAction { modify, executeMarket, reject }

/// Reproduz a regra das pendentes normais: limit cruzada executa a mercado,
/// stop no lado errado é rejeitado, caso contrário apenas move.
ExitDragAction exitDragAction({
  required bool isBuy,
  required bool isStop,
  required double price,
  required double lastPrice,
}) {
  if (lastPrice <= 0 || price <= 0) return ExitDragAction.reject;
  if (isStop) {
    final wrongSide = isBuy ? price < lastPrice : price > lastPrice;
    return wrongSide ? ExitDragAction.reject : ExitDragAction.modify;
  }
  final crossed = isBuy ? price > lastPrice : price < lastPrice;
  return crossed ? ExitDragAction.executeMarket : ExitDragAction.modify;
}

extension PositionPoints on PositionInfo {
  /// Pontos da posição em relação ao último preço: positivo quando a posição
  /// está no lucro, negativo no prejuízo. Compra e venda têm sinais opostos.
  double pointsAt(double lastPrice) {
    if (lastPrice <= 0 || priceOpen <= 0) return 0;
    return type == 'buy' ? lastPrice - priceOpen : priceOpen - lastPrice;
  }
}

extension OrderPoints on OrderInfo {
  /// Distância absoluta, em pontos, entre a ordem e o último preço.
  double distancePointsAt(double lastPrice) {
    if (lastPrice <= 0 || priceOpen <= 0) return 0;
    return (priceOpen - lastPrice).abs();
  }
}
