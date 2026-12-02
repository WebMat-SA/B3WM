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

  test('stop no lucro de comprado é classificado como stop', () {
    // Entrada 100, atual 110; preço 105 está abaixo do atual (stop).
    expect(
      exitKindForPrice(
        isBuyPosition: true,
        price: 105,
        referencePrice: 110,
      ),
      'sl',
    );
    expect(
      isValidExitPrice(
        isBuyPosition: true,
        kind: 'sl',
        price: 105,
        referencePrice: 110,
      ),
      isTrue,
    );
  });

  test('gain de comprado acima do preço atual é limit', () {
    expect(
      exitKindForPrice(
        isBuyPosition: true,
        price: 115,
        referencePrice: 110,
      ),
      'tp',
    );
    expect(
      isValidExitPrice(
        isBuyPosition: true,
        kind: 'tp',
        price: 115,
        referencePrice: 110,
      ),
      isTrue,
    );
  });

  test('stop no lucro de vendido é classificado como stop', () {
    // Vendido, atual 90; preço 95 está acima do atual (stop).
    expect(
      exitKindForPrice(
        isBuyPosition: false,
        price: 95,
        referencePrice: 90,
      ),
      'sl',
    );
    expect(
      isValidExitPrice(
        isBuyPosition: false,
        kind: 'sl',
        price: 95,
        referencePrice: 90,
      ),
      isTrue,
    );
  });

  test('gain de vendido abaixo do preço atual é limit', () {
    expect(
      exitKindForPrice(
        isBuyPosition: false,
        price: 85,
        referencePrice: 90,
      ),
      'tp',
    );
    expect(
      isValidExitPrice(
        isBuyPosition: false,
        kind: 'tp',
        price: 85,
        referencePrice: 90,
      ),
      isTrue,
    );
  });

  test('limit do lado errado do preço atual é inválida', () {
    expect(
      isValidExitPrice(
        isBuyPosition: true,
        kind: 'tp',
        price: 105,
        referencePrice: 110,
      ),
      isFalse,
    );
    expect(
      isValidExitPrice(
        isBuyPosition: false,
        kind: 'tp',
        price: 95,
        referencePrice: 90,
      ),
      isFalse,
    );
  });
}
