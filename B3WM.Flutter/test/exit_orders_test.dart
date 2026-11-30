import 'package:flutter_test/flutter_test.dart';

import 'package:b3wm_flutter/models/trade_models.dart';

void main() {
  test('exit order comment carrega ticket e tipo', () {
    final order = OrderInfo(
      ticket: 1,
      symbol: 'WINZ26',
      type: 'sell_limit',
      volume: 3,
      priceOpen: 180000,
      magic: 50,
      comment: exitOrderComment(50, 'gain'),
    );

    expect(isExitOrderTag(order), isTrue);
    expect(exitOrderPositionTicket(order), 50);
    expect(exitOrderKind(order), 'gain');
  });

  test('ordem normal não é confundida com saída', () {
    final order = OrderInfo(
      ticket: 2,
      symbol: 'WINZ26',
      type: 'buy_limit',
      volume: 1,
      priceOpen: 179000,
    );

    expect(isExitOrderTag(order), isFalse);
    expect(exitOrderPositionTicket(order), isNull);
    expect(exitOrderKind(order), isNull);
  });
}
