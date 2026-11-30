import os
import sys
from datetime import datetime, timedelta, timezone
from typing import Optional

import MetaTrader5 as mt5

from models.order import (
    AccountInfo,
    HistoryDeal,
    LimitOrderRequest,
    MarketOrderRequest,
    OrderInfo,
    OrderResult,
    PositionInfo,
    SymbolInfo,
)
from services.contract_utils import (
    get_symbol_prefix,
    resolve_broker_symbol,
    resolve_symbol,
)
from services.exit_orders import (
    EXIT_KIND_GAIN,
    EXIT_KIND_STOP,
    exit_comment,
    parse_exit_tag,
)


class MT5OrderExecutor:
    def __init__(self):
        self._connected = False

    def connect(self, path: str = "", login: int = 0, password: str = "", server: str = "") -> bool:
        if self._connected:
            return True

        kwargs = {}
        if path:
            kwargs["path"] = path
        if login:
            kwargs["login"] = login
            kwargs["password"] = password
            kwargs["server"] = server

        initialized = mt5.initialize(**kwargs) if kwargs else mt5.initialize()
        if not initialized:
            return False

        self._connected = True
        return True

    def shutdown(self) -> None:
        if self._connected:
            mt5.shutdown()
            self._connected = False

    @property
    def is_connected(self) -> bool:
        return self._connected

    def ensure_connected(self) -> bool:
        if not self._connected:
            return self.connect()

        probe = mt5.account_info()
        if probe is not None:
            return True

        error_code, error_desc = mt5.last_error()
        if error_code == -10004:
            print(f"[MT5] IPC lost ({error_code} {error_desc}). Reconnecting...", file=sys.stderr)
            mt5.shutdown()
            self._connected = False
            return self.connect()

        return True

    def _resolve_sym(self, symbol: str) -> str:
        # Mapeia o nome canônico (INDFUT) no contrato ativo e aplica o
        # prefixo/sufixo opcional do broker (issue #47). O MT5 não conhece
        # os nomes contínuos, então nunca enviamos o canônico para a corretora.
        resolved = resolve_broker_symbol(
            symbol,
            prefix=os.getenv("MT5_SYMBOL_PREFIX", ""),
            suffix=os.getenv("MT5_SYMBOL_SUFFIX", ""),
            exists=lambda s: mt5.symbol_info(s) is not None,
        )
        if self._ensure_symbol(resolved):
            return resolved

        # O contrato pode existir com outro prefixo/sufixo do broker. Procura
        # pelo nome do contrato (ex.: WDOF27) na lista de símbolos do MT5.
        contract = resolve_symbol(symbol)
        for candidate in self._find_symbols(contract):
            if self._ensure_symbol(candidate):
                print(
                    f"[MT5] {symbol} -> {candidate} (descoberto por busca)",
                    file=sys.stderr,
                )
                return candidate

        return resolved

    @staticmethod
    def _ensure_symbol(symbol: str) -> bool:
        if not symbol:
            return False
        try:
            select = getattr(mt5, "symbol_select", None)
            if select is not None:
                select(symbol, True)
            return mt5.symbol_info(symbol) is not None
        except Exception:
            return False

    @staticmethod
    def _find_symbols(contract: str) -> list[str]:
        if not contract:
            return []
        try:
            symbols = mt5.symbols_get() or []
        except Exception:
            return []
        contract = contract.upper()
        return [
            s.name
            for s in symbols
            if contract in (s.name or "").upper()
        ]

    def market_order(self, request: MarketOrderRequest) -> OrderResult:
        if not self.ensure_connected():
            return OrderResult(message="MT5 not connected")

        symbol = self._resolve_sym(request.symbol)
        mt5_type = mt5.ORDER_TYPE_BUY if request.type.lower() == "buy" else mt5.ORDER_TYPE_SELL

        tick = mt5.symbol_info_tick(symbol)
        if tick is None:
            return OrderResult(
                message=(
                    f"Símbolo {symbol} não encontrado no MT5 "
                    f"(solicitado: {request.symbol})."
                )
            )
        info = mt5.symbol_info(symbol)

        price = tick.ask if mt5_type == mt5.ORDER_TYPE_BUY else tick.bid

        mt5_request = {
            "action": mt5.TRADE_ACTION_DEAL,
            "symbol": symbol,
            "volume": request.volume,
            "type": mt5_type,
            "price": price,
            "deviation": request.deviation,
            "magic": request.magic,
            "comment": request.comment,
            "type_time": mt5.ORDER_TIME_GTC,
            "type_filling": self._filling_mode(info),
        }

        if request.sl is not None:
            mt5_request["sl"] = request.sl
        if request.tp is not None:
            mt5_request["tp"] = request.tp

        result = mt5.order_send(mt5_request)
        if result is None:
            return OrderResult(message="order_send returned None")

        retcode_name = self._retcode_name(result.retcode)
        return OrderResult(
            success=self._is_success(result.retcode),
            retcode=int(result.retcode or 0),
            retcode_name=retcode_name,
            order_ticket=int(result.order or 0),
            price=float(result.price or 0),
            volume=float(result.volume or 0),
            message=str(result.comment or retcode_name),
        )

    def limit_order(self, request: LimitOrderRequest) -> OrderResult:
        if not self.ensure_connected():
            return OrderResult(message="MT5 not connected")

        symbol = self._resolve_sym(request.symbol)
        order_type = request.type.lower()
        if order_type not in ("buy", "sell"):
            return OrderResult(
                success=False,
                retcode=mt5.TRADE_RETCODE_INVALID,
                retcode_name="invalid",
                message="Tipo de ordem inválido (use buy ou sell).",
            )
        is_buy = order_type == "buy"
        order_kind = (request.kind or "limit").lower()
        if order_kind not in ("limit", "stop"):
            return OrderResult(
                success=False,
                retcode=mt5.TRADE_RETCODE_INVALID,
                retcode_name="invalid",
                message="Tipo de pendente inválido (use limit ou stop).",
            )

        tick = mt5.symbol_info_tick(symbol)
        info = mt5.symbol_info(symbol)
        if tick is None or info is None:
            return OrderResult(
                message=(
                    f"Símbolo {symbol} não encontrado no MT5 "
                    f"(solicitado: {request.symbol})."
                )
            )

        volume_min = getattr(info, "volume_min", 0.0) or 0.0
        if request.volume <= 0 or request.volume < volume_min:
            return OrderResult(
                success=False,
                retcode=mt5.TRADE_RETCODE_INVALID_VOLUME,
                retcode_name="invalid_volume",
                message=(
                    f"Volume inválido para a ordem limite (mínimo "
                    f"{volume_min:g})."
                ),
            )

        if tick.ask <= 0 or tick.bid <= 0:
            return OrderResult(
                success=False,
                retcode=mt5.TRADE_RETCODE_MARKET_CLOSED,
                retcode_name="market_closed",
                message="Sem cotação disponível (mercado fechado).",
            )

        digits = info.digits
        price = round(request.price, digits)
        if price <= 0:
            return OrderResult(
                success=False,
                retcode=mt5.TRADE_RETCODE_INVALID_PRICE,
                retcode_name="invalid_price",
                message="Preço inválido para a ordem limite.",
            )

        stops_level = (getattr(info, "trade_stops_level", 0) or 0) * (
            getattr(info, "point", 0.0) or 0.0
        )
        if is_buy:
            if order_kind == "limit":
                mt5_type = mt5.ORDER_TYPE_BUY_LIMIT
                limit_price = tick.ask - stops_level
                if price >= limit_price:
                    return OrderResult(
                        success=False,
                        retcode=mt5.TRADE_RETCODE_INVALID_PRICE,
                        retcode_name="invalid_price",
                        message=(
                            "Ordem de compra limite rejeitada: o preço "
                            f"{price:.{digits}f} deve ficar abaixo do preço atual "
                            f"{tick.ask:.{digits}f}."
                        ),
                    )
            else:
                mt5_type = mt5.ORDER_TYPE_BUY_STOP
                stop_price = tick.ask + stops_level
                if price <= stop_price:
                    return OrderResult(
                        success=False,
                        retcode=mt5.TRADE_RETCODE_INVALID_PRICE,
                        retcode_name="invalid_price",
                        message=(
                            "Ordem de compra stop rejeitada: o preço "
                            f"{price:.{digits}f} deve ficar acima do preço atual "
                            f"{tick.ask:.{digits}f}."
                        ),
                    )
        else:
            if order_kind == "limit":
                mt5_type = mt5.ORDER_TYPE_SELL_LIMIT
                limit_price = tick.bid + stops_level
                if price <= limit_price:
                    return OrderResult(
                        success=False,
                        retcode=mt5.TRADE_RETCODE_INVALID_PRICE,
                        retcode_name="invalid_price",
                        message=(
                            "Ordem de venda limite rejeitada: o preço "
                            f"{price:.{digits}f} deve ficar acima do preço atual "
                            f"{tick.bid:.{digits}f}."
                        ),
                    )
            else:
                mt5_type = mt5.ORDER_TYPE_SELL_STOP
                stop_price = tick.bid - stops_level
                if price >= stop_price:
                    return OrderResult(
                        success=False,
                        retcode=mt5.TRADE_RETCODE_INVALID_PRICE,
                        retcode_name="invalid_price",
                        message=(
                            "Ordem de venda stop rejeitada: o preço "
                            f"{price:.{digits}f} deve ficar abaixo do preço atual "
                            f"{tick.bid:.{digits}f}."
                        ),
                    )

        type_time, expiration = self._pending_expiration(info, tick.time)
        mt5_request = {
            "action": mt5.TRADE_ACTION_PENDING,
            "symbol": symbol,
            "volume": request.volume,
            "type": mt5_type,
            "price": price,
            "magic": request.magic,
            "comment": request.comment,
            "type_time": type_time,
            "type_filling": self._pending_filling_mode(),
        }
        if expiration:
            mt5_request["expiration"] = expiration

        if request.sl is not None:
            mt5_request["sl"] = request.sl
        if request.tp is not None:
            mt5_request["tp"] = request.tp

        result = self._send_pending_order(mt5_request, info)
        if result is None:
            return OrderResult(message="order_send returned None")

        retcode_name = self._retcode_name(result.retcode)
        return OrderResult(
            success=self._is_success(result.retcode),
            retcode=int(result.retcode or 0),
            retcode_name=retcode_name,
            order_ticket=int(result.order or 0),
            price=float(result.price or 0),
            volume=float(result.volume or 0),
            message=str(result.comment or retcode_name),
        )

    def modify_pending_order(
        self,
        order_ticket: int,
        price: float,
        sl: Optional[float] = None,
        tp: Optional[float] = None,
    ) -> OrderResult:
        if not self.ensure_connected():
            return OrderResult(message="MT5 not connected")

        orders = mt5.orders_get(ticket=order_ticket)
        if orders is None or len(orders) == 0:
            return OrderResult(message=f"Order {order_ticket} not found")

        order = orders[0]
        pending_types = (
            mt5.ORDER_TYPE_BUY_LIMIT,
            mt5.ORDER_TYPE_SELL_LIMIT,
            mt5.ORDER_TYPE_BUY_STOP,
            mt5.ORDER_TYPE_SELL_STOP,
            mt5.ORDER_TYPE_BUY_STOP_LIMIT,
            mt5.ORDER_TYPE_SELL_STOP_LIMIT,
        )
        if order.type not in pending_types:
            return OrderResult(
                success=False,
                retcode=mt5.TRADE_RETCODE_INVALID,
                retcode_name="invalid",
                message="A ordem informada não é uma ordem pendente.",
            )

        info = mt5.symbol_info(order.symbol)
        digits = info.digits if info is not None else 2
        new_price = round(price, digits)
        if new_price <= 0:
            return OrderResult(
                success=False,
                retcode=mt5.TRADE_RETCODE_INVALID_PRICE,
                retcode_name="invalid_price",
                message="Preço inválido para modificar a ordem.",
            )

        specified_modes = (
            getattr(mt5, "ORDER_TIME_SPECIFIED", 2),
            getattr(mt5, "ORDER_TIME_SPECIFIED_DAY", 3),
        )
        type_time = order.type_time
        expiration = int(getattr(order, "time_expiration", 0) or 0)
        if type_time in specified_modes:
            tick = mt5.symbol_info_tick(order.symbol)
            server_now = tick.time if tick is not None else 0
            if expiration <= 0:
                type_time, expiration = self._pending_expiration(
                    info, server_now
                )
        else:
            expiration = 0

        modify_request = {
            "action": mt5.TRADE_ACTION_MODIFY,
            "order": order_ticket,
            "symbol": order.symbol,
            "volume": order.volume_current,
            "type": order.type,
            "price": new_price,
            "sl": sl if sl is not None else order.sl,
            "tp": tp if tp is not None else order.tp,
            "magic": order.magic,
            # Preserva o comentário original: as saídas do gráfico usam
            # "EXIT#<ticket>:<gain|stop>" para serem reconhecidas.
            "comment": order.comment or "modify pending by python",
            "type_time": type_time,
            "type_filling": self._pending_filling_mode(),
        }
        if expiration:
            modify_request["expiration"] = expiration

        result = self._send_pending_order(modify_request, info)
        if result is None:
            return OrderResult(message="order_send returned None")

        retcode_name = self._retcode_name(result.retcode)
        return OrderResult(
            success=self._is_success(result.retcode),
            retcode=int(result.retcode or 0),
            retcode_name=retcode_name,
            order_ticket=int(result.order or order_ticket),
            price=float(result.price or new_price),
            volume=float(result.volume or order.volume_current),
            message=str(result.comment or retcode_name),
        )

    def _remove_order(self, order_ticket: int):
        return mt5.order_send(
            {
                "action": mt5.TRADE_ACTION_REMOVE,
                "order": order_ticket,
            }
        )

    def cancel_orders_for_symbol(self, symbol: str) -> list[int]:
        """Cancela todas as ordens pendentes do símbolo.

        Retorna os tickets que falharam, para log/aviso. Usado ao fechar a
        posição (todas as pendentes do símbolo) e pelo monitor de saídas.
        """
        orders = mt5.orders_get()
        if orders is None:
            return []

        failures: list[int] = []
        for order in orders:
            if order.symbol != symbol:
                continue
            result = self._remove_order(order.ticket)
            if result is None or not self._is_success(result.retcode):
                failures.append(order.ticket)
        return failures

    def migrate_legacy_exits(self) -> None:
        """Converte TP/SL de posição em pendentes de saída (gain/stop).

        A regra nova é não usar TP/SL de posição: toda saída é uma pendente.
        Se alguma posição ainda tiver TP/SL (legado/externo), cria a pendente
        equivalente e só então zera o nível migrado. Se a criação falhar, o
        TP/SL correspondente é mantido.
        """
        if not self.ensure_connected():
            return

        positions = mt5.positions_get()
        if positions is None:
            return

        orders = mt5.orders_get() or []
        limit_types = (
            mt5.ORDER_TYPE_BUY_LIMIT,
            mt5.ORDER_TYPE_SELL_LIMIT,
        )
        stop_types = (
            mt5.ORDER_TYPE_BUY_STOP,
            mt5.ORDER_TYPE_SELL_STOP,
        )
        existing: set[tuple[int, str]] = set()
        for order in orders:
            tag = parse_exit_tag(
                getattr(order, "comment", "") or "",
                int(getattr(order, "magic", 0) or 0),
            )
            if tag is None:
                continue
            ticket, kind = tag
            if not kind:
                # Comentário perdido: infere o tipo pelo tipo da pendente.
                if getattr(order, "type", None) in limit_types:
                    kind = EXIT_KIND_GAIN
                elif getattr(order, "type", None) in stop_types:
                    kind = EXIT_KIND_STOP
            existing.add((ticket, kind))

        for position in positions:
            if not position.sl and not position.tp:
                continue

            is_long = position.type == mt5.ORDER_TYPE_BUY
            exit_type = "sell" if is_long else "buy"
            tp_migrated = True
            sl_migrated = True

            if position.tp and position.tp > 0:
                if (position.ticket, EXIT_KIND_GAIN) not in existing:
                    tp_migrated = self._migrate_exit_level(
                        position, exit_type, EXIT_KIND_GAIN, position.tp
                    )

            if position.sl and position.sl > 0:
                if (position.ticket, EXIT_KIND_STOP) not in existing:
                    sl_migrated = self._migrate_exit_level(
                        position, exit_type, EXIT_KIND_STOP, position.sl
                    )

            if not tp_migrated and not sl_migrated:
                continue

            keep_sl = 0.0 if sl_migrated else position.sl
            keep_tp = 0.0 if tp_migrated else position.tp
            if keep_sl == position.sl and keep_tp == position.tp:
                continue

            result = self.modify_position(
                position.ticket, sl=keep_sl, tp=keep_tp
            )
            if result.success:
                print(
                    f"[MT5] TP/SL legado da posição {position.ticket} migrado "
                    f"para pendentes (sl={position.sl} tp={position.tp})",
                    file=sys.stderr,
                )

    def _migrate_exit_level(
        self, position, exit_type: str, kind: str, price: float
    ) -> bool:
        result = self.limit_order(
            LimitOrderRequest(
                symbol=position.symbol,
                volume=position.volume,
                type=exit_type,
                price=price,
                kind="limit" if kind == EXIT_KIND_GAIN else "stop",
                magic=int(position.ticket),
                comment=exit_comment(position.ticket, kind),
            )
        )
        if not result.success:
            print(
                f"[MT5] falha ao migrar {kind} {price} da posição "
                f"{position.ticket}: {result.message}",
                file=sys.stderr,
            )
        return result.success

    def close_position(self, position_ticket: int) -> OrderResult:
        if not self.ensure_connected():
            return OrderResult(message="MT5 not connected")

        position = mt5.positions_get(ticket=position_ticket)
        if position is None or len(position) == 0:
            return OrderResult(message=f"Position {position_ticket} not found")

        position = position[0]
        # Ao fechar, cancelar todas as pendentes do símbolo antes do deal para
        # evitar que uma saída/entrada dispare durante a operação.
        cancel_failures = self.cancel_orders_for_symbol(position.symbol)
        if cancel_failures:
            print(
                f"[MT5] falha ao cancelar ordens {cancel_failures} de "
                f"{position.symbol} antes de fechar {position_ticket}",
                file=sys.stderr,
            )

        mt5_type = mt5.ORDER_TYPE_SELL if position.type == mt5.ORDER_TYPE_BUY else mt5.ORDER_TYPE_BUY

        tick = mt5.symbol_info_tick(position.symbol)
        if tick is None:
            return OrderResult(message=f"Symbol {position.symbol} not found")
        info = mt5.symbol_info(position.symbol)

        price = tick.bid if mt5_type == mt5.ORDER_TYPE_SELL else tick.ask

        close_request = {
            "action": mt5.TRADE_ACTION_DEAL,
            "symbol": position.symbol,
            "volume": position.volume,
            "type": mt5_type,
            "position": position_ticket,
            "price": price,
            "deviation": 10,
            "magic": position.magic,
            "comment": "close by python",
            "type_time": mt5.ORDER_TIME_GTC,
            "type_filling": self._filling_mode(info),
        }

        result = mt5.order_send(close_request)
        if result is None:
            return OrderResult(message="order_send returned None")

        retcode_name = self._retcode_name(result.retcode)
        message = str(result.comment or retcode_name)
        if cancel_failures:
            message += f" (ordens não canceladas: {cancel_failures})"
        return OrderResult(
            success=self._is_success(result.retcode),
            retcode=int(result.retcode or 0),
            retcode_name=retcode_name,
            order_ticket=int(result.order or 0),
            price=float(result.price or 0),
            volume=float(result.volume or 0),
            message=message,
        )

    def cancel_order(self, order_ticket: int) -> OrderResult:
        if not self.ensure_connected():
            return OrderResult(message="MT5 not connected")

        result = self._remove_order(order_ticket)
        if result is None:
            return OrderResult(message="order_send returned None")

        retcode_name = self._retcode_name(result.retcode)
        return OrderResult(
            success=self._is_success(result.retcode),
            retcode=int(result.retcode or 0),
            retcode_name=retcode_name,
            message=retcode_name,
        )

    def modify_position(self, position_ticket: int, sl: Optional[float] = None, tp: Optional[float] = None) -> OrderResult:
        if not self.ensure_connected():
            return OrderResult(message="MT5 not connected")

        position = mt5.positions_get(ticket=position_ticket)
        if position is None or len(position) == 0:
            return OrderResult(message=f"Position {position_ticket} not found")

        position = position[0]
        new_sl = sl if sl is not None else position.sl
        new_tp = tp if tp is not None else position.tp

        modify_request = {
            "action": mt5.TRADE_ACTION_SLTP,
            "symbol": position.symbol,
            "position": position_ticket,
            "sl": new_sl,
            "tp": new_tp,
            "magic": position.magic,
            "comment": "modify by python",
        }

        result = mt5.order_send(modify_request)
        if result is None:
            return OrderResult(message="order_send returned None")

        retcode_name = self._retcode_name(result.retcode)
        return OrderResult(
            success=self._is_success(result.retcode),
            retcode=int(result.retcode or 0),
            retcode_name=retcode_name,
            message=retcode_name,
        )

    def get_account_info(self) -> Optional[AccountInfo]:
        if not self.ensure_connected():
            return None

        info = mt5.account_info()
        if info is None:
            error_code, error_desc = mt5.last_error()
            print(f"[MT5] account_info() returned None. last_error: ({error_code}) {error_desc}", file=sys.stderr)
            return None

        return AccountInfo(
            login=info.login,
            balance=info.balance,
            equity=info.equity,
            profit=info.profit,
            margin=info.margin,
            margin_free=info.margin_free,
            margin_level=info.margin_level,
            leverage=info.leverage,
            currency=info.currency,
            server=info.server,
            trade_allowed=info.trade_allowed,
            name=info.name,
        )

    def get_positions(self, symbol: str = "") -> list[PositionInfo]:
        if not self.ensure_connected():
            return []

        if symbol:
            symbol = self._resolve_sym(symbol)
            positions = mt5.positions_get(symbol=symbol)
        else:
            positions = mt5.positions_get()

        if positions is None:
            return []

        result = []
        for p in positions:
            result.append(PositionInfo(
                ticket=p.ticket,
                symbol=p.symbol,
                type="buy" if p.type == mt5.ORDER_TYPE_BUY else "sell",
                volume=p.volume,
                price_open=p.price_open,
                sl=p.sl,
                tp=p.tp,
                price_current=p.price_current,
                profit=p.profit,
                swap=p.swap,
                commission=getattr(p, 'commission', 0.0),
                magic=p.magic,
                comment=p.comment,
                time=str(p.time),
            ))
        return result

    def get_orders(self) -> list[OrderInfo]:
        if not self.ensure_connected():
            return []

        orders = mt5.orders_get()
        if orders is None:
            return []

        type_map = {
            mt5.ORDER_TYPE_BUY_LIMIT: "buy_limit",
            mt5.ORDER_TYPE_SELL_LIMIT: "sell_limit",
            mt5.ORDER_TYPE_BUY_STOP: "buy_stop",
            mt5.ORDER_TYPE_SELL_STOP: "sell_stop",
            mt5.ORDER_TYPE_BUY_STOP_LIMIT: "buy_stop_limit",
            mt5.ORDER_TYPE_SELL_STOP_LIMIT: "sell_stop_limit",
        }
        state_map = {
            mt5.ORDER_STATE_STARTED: "started",
            mt5.ORDER_STATE_PLACED: "placed",
            mt5.ORDER_STATE_CANCELED: "canceled",
            mt5.ORDER_STATE_PARTIAL: "partial",
            mt5.ORDER_STATE_FILLED: "filled",
            mt5.ORDER_STATE_REJECTED: "rejected",
            mt5.ORDER_STATE_EXPIRED: "expired",
            mt5.ORDER_STATE_REQUEST_ADD: "request_add",
            mt5.ORDER_STATE_REQUEST_MODIFY: "request_modify",
            mt5.ORDER_STATE_REQUEST_CANCEL: "request_cancel",
        }

        result = []
        for o in orders:
            result.append(OrderInfo(
                ticket=o.ticket,
                symbol=o.symbol,
                type=type_map.get(o.type, f"unknown_{o.type}"),
                volume=o.volume_current,
                price_open=o.price_open,
                sl=o.sl,
                tp=o.tp,
                time_setup=str(o.time_setup),
                time_expiration=str(o.time_expiration),
                state=state_map.get(o.state, f"unknown_{o.state}"),
                comment=o.comment,
                magic=o.magic,
            ))
        return result

    def get_symbol_info(self, symbol: str) -> Optional[SymbolInfo]:
        if not self.ensure_connected():
            return None

        try:
            symbol = self._resolve_sym(symbol)
            tick = mt5.symbol_info_tick(symbol)
            info = mt5.symbol_info(symbol)
        except Exception as e:
            print(f"[MT5] exception in symbol_info for {symbol}: {e}", file=sys.stderr)
            return None

        if info is None:
            return None

        trade_mode_map = {
            mt5.SYMBOL_TRADE_MODE_DISABLED: "disabled",
            mt5.SYMBOL_TRADE_MODE_LONGONLY: "long_only",
            mt5.SYMBOL_TRADE_MODE_SHORTONLY: "short_only",
            mt5.SYMBOL_TRADE_MODE_CLOSEONLY: "close_only",
            mt5.SYMBOL_TRADE_MODE_FULL: "full",
        }

        try:
            return SymbolInfo(
                symbol=symbol,
                bid=tick.bid if tick else 0.0,
                ask=tick.ask if tick else 0.0,
                spread=info.spread,
                digits=info.digits,
                trade_mode=trade_mode_map.get(info.trade_mode, "unknown"),
                volume_min=getattr(info, "volume_min", 0.0),
                volume_max=getattr(info, "volume_max", 0.0),
                volume_step=getattr(info, "volume_step", 0.0),
                point=info.point,
                tick_value=getattr(info, "trade_tick_value", 0.0),
                contract_size=getattr(info, "contract_size", 0),
                description=getattr(info, "description", ""),
            )
        except Exception as e:
            print(f"[MT5] error building SymbolInfo for {symbol}: {e}", file=sys.stderr)
            return None

    def get_history_deals(self, symbol: str = "", from_date: str = "", to_date: str = "") -> list[HistoryDeal]:
        if not self.ensure_connected():
            return []

        try:
            from_dt = datetime.fromisoformat(from_date) if from_date else datetime.now() - timedelta(days=30)
            to_dt = datetime.fromisoformat(to_date) if to_date else datetime.now()
        except Exception:
            return []

        prefix = get_symbol_prefix(symbol) if symbol else ""
        group_filter = f"*{prefix}*" if prefix else ""
        deals = mt5.history_deals_get(from_dt, to_dt, group=group_filter)
        if deals is None:
            return []

        result = []
        for d in deals:
            result.append(HistoryDeal(
                ticket=d.ticket,
                symbol=d.symbol,
                type="buy" if d.type == mt5.DEAL_TYPE_BUY else "sell",
                volume=d.volume,
                price=d.price,
                profit=d.profit,
                time=datetime.fromtimestamp(d.time, tz=timezone.utc).strftime("%Y-%m-%d %H:%M:%S") if d.time else "",
                comment=d.comment,
                magic=d.magic,
            ))
        return result

    @staticmethod
    def _pending_expiration(info, server_now: int = 0) -> tuple[int, int]:
        """Escolhe type_time/expiration aceitos pelo símbolo.

        Cada instrumento expõe em SYMBOL_EXPIRATION_MODE quais modos aceita.
        Futuros da B3 normalmente não permitem ORDER_TIME_GTC, e enviar GTC
        resulta em TRADE_RETCODE_INVALID_EXPIRATION (10022). Lemos a máscara
        do símbolo e usamos o modo permitido (GTC, dia ou data especificada),
        com a data calculada a partir do relógio do servidor.
        """
        modes = int(getattr(info, "expiration_mode", 0) or 0)
        bit_gtc = getattr(mt5, "SYMBOL_EXPIRATION_GTC", 1)
        bit_day = getattr(mt5, "SYMBOL_EXPIRATION_DAY", 2)
        bit_specified = getattr(mt5, "SYMBOL_EXPIRATION_SPECIFIED", 4)
        bit_specified_day = getattr(
            mt5, "SYMBOL_EXPIRATION_SPECIFIED_DAY", 8
        )
        order_gtc = getattr(mt5, "ORDER_TIME_GTC", 0)
        order_day = getattr(mt5, "ORDER_TIME_DAY", 1)
        order_specified = getattr(mt5, "ORDER_TIME_SPECIFIED", 2)
        order_specified_day = getattr(
            mt5, "ORDER_TIME_SPECIFIED_DAY", 3
        )

        # GTC é o padrão do MT5 e mantém o comportamento anterior; quando o
        # símbolo não o aceita (caso típico dos futuros da B3), usa "dia" e só
        # então expiração por data/hora.
        if modes & bit_gtc:
            return order_gtc, 0
        if modes & bit_day:
            return order_day, 0

        now = int(server_now or 0)
        if now <= 0:
            now = int(datetime.now(timezone.utc).timestamp())

        if modes & bit_specified_day:
            end = datetime.fromtimestamp(now, tz=timezone.utc).replace(
                hour=23, minute=59, second=59, microsecond=0
            )
            if end.timestamp() <= now + 60:
                end += timedelta(days=1)
            return order_specified_day, int(end.timestamp())

        if modes & bit_specified:
            return order_specified, now + 86400

        # Sem máscara confiável, mantém o comportamento anterior (GTC).
        return order_gtc, 0

    @staticmethod
    def _pending_filling_mode() -> int:
        # Pendentes na B3/exchange: FOK/IOC são aceitos no envio, mas o
        # servidor cancela a ordem logo em seguida. RETURN mantém a ordem
        # ativa no book (validado no BTG). Se outra corretora recusar RETURN
        # com TRADE_RETCODE_INVALID_FILL, _send_pending_order reenvia com o
        # filling de mercado (FOK/IOC).
        return getattr(mt5, "ORDER_FILLING_RETURN", 2)

    def _send_pending_order(self, request: dict, info):
        result = mt5.order_send(request)
        invalid_fill = getattr(mt5, "TRADE_RETCODE_INVALID_FILL", 10030)
        if result is not None and result.retcode == invalid_fill:
            retry = dict(request)
            retry["type_filling"] = self._filling_mode(info)
            result = mt5.order_send(retry)
        return result

    @staticmethod
    def _filling_mode(info) -> int:
        # Ordens a mercado na B3/exchange: o símbolo só aceita FOK ou IOC;
        # usar RETURN cai em TRADE_RETCODE_INVALID_FILL (10030). Lê as flags
        # de filling_mode. Para pendentes use _pending_filling_mode.
        flags = int(getattr(info, "filling_mode", 0) or 0) if info else 0
        if flags & 1:
            return mt5.ORDER_FILLING_FOK
        if flags & 2:
            return mt5.ORDER_FILLING_IOC
        return mt5.ORDER_FILLING_RETURN

    @staticmethod
    def _is_success(retcode: int) -> bool:
        # Pending orders (limit/stop) retornam TRADE_RETCODE_PLACED (10008),
        # não DONE (10009). Sem incluir PLACED, a ordem é criada mas o app
        # reporta rejeição.
        names = (
            "TRADE_RETCODE_DONE",
            "TRADE_RETCODE_PLACED",
            "TRADE_RETCODE_DONE_PARTIAL",
        )
        codes = {getattr(mt5, name) for name in names if hasattr(mt5, name)}
        return retcode in codes

    @staticmethod
    def _retcode_name(retcode: int) -> str:
        # Monta o mapa só com as constantes existentes na versão instalada do
        # MetaTrader5. Sem isso, um retcode novo/ausente vira AttributeError e
        # derruba a resposta da ordem com HTTP 500.
        names = {
            "TRADE_RETCODE_REQUOTE": "requote",
            "TRADE_RETCODE_REJECT": "reject",
            "TRADE_RETCODE_CANCEL": "cancel",
            "TRADE_RETCODE_PLACED": "placed",
            "TRADE_RETCODE_DONE": "done",
            "TRADE_RETCODE_DONE_PARTIAL": "done_partial",
            "TRADE_RETCODE_ERROR": "error",
            "TRADE_RETCODE_TIMEOUT": "timeout",
            "TRADE_RETCODE_INVALID": "invalid",
            "TRADE_RETCODE_INVALID_VOLUME": "invalid_volume",
            "TRADE_RETCODE_INVALID_PRICE": "invalid_price",
            "TRADE_RETCODE_INVALID_STOPS": "invalid_stops",
            "TRADE_RETCODE_TRADE_DISABLED": "trade_disabled",
            "TRADE_RETCODE_MARKET_CLOSED": "market_closed",
            "TRADE_RETCODE_NO_MONEY": "no_money",
            "TRADE_RETCODE_PRICE_CHANGED": "price_changed",
            "TRADE_RETCODE_PRICE_OFF": "price_off",
            "TRADE_RETCODE_INVALID_EXPIRATION": "invalid_expiration",
            "TRADE_RETCODE_ORDER_CHANGED": "order_changed",
            "TRADE_RETCODE_TOO_MANY_REQUESTS": "too_many_requests",
            "TRADE_RETCODE_NO_CHANGES": "no_changes",
            "TRADE_RETCODE_SERVER_DISABLES_AT": "server_disables_at",
            "TRADE_RETCODE_CLIENT_DISABLES_AT": "client_disables_at",
            "TRADE_RETCODE_LOCKED": "locked",
            "TRADE_RETCODE_FROZEN": "frozen",
            "TRADE_RETCODE_INVALID_FILL": "invalid_fill",
            "TRADE_RETCODE_CONNECTION": "connection",
            "TRADE_RETCODE_ONLY_REAL": "only_real",
            "TRADE_RETCODE_LIMIT_ORDERS": "limit_orders",
            "TRADE_RETCODE_LIMIT_VOLUME": "limit_volume",
            "TRADE_RETCODE_INVALID_ORDER": "invalid_order",
            "TRADE_RETCODE_POSITION_CLOSED": "position_closed",
            "TRADE_RETCODE_INVALID_CLOSE_VOLUME": "invalid_close_volume",
            "TRADE_RETCODE_CLOSE_ORDER_EXIST": "close_order_exist",
            "TRADE_RETCODE_LIMIT_POSITIONS": "limit_positions",
            "TRADE_RETCODE_REINITIALIZE": "reinitialize",
            "TRADE_RETCODE_HEDGE_PROHIBITED": "hedge_prohibited",
        }
        mapping = {
            getattr(mt5, name): label
            for name, label in names.items()
            if hasattr(mt5, name)
        }
        return mapping.get(retcode, f"unknown_{retcode}")
