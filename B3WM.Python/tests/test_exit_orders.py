import importlib.machinery
import os
import sys
import types
import unittest
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

# Ambiente de teste sem pydantic/MetaTrader5. Os modelos não são instanciados
# diretamente nestes testes (LimitOrderRequest/OrderResult são substituídos),
# mas precisam existir para o import do executor.
if "pydantic" not in sys.modules:
    _fake_pydantic = types.ModuleType("pydantic")
    _fake_pydantic.__spec__ = importlib.machinery.ModuleSpec(
        "pydantic", None
    )
    _fake_pydantic.BaseModel = type("BaseModel", (), {})
    sys.modules["pydantic"] = _fake_pydantic

_mt5 = sys.modules.get("MetaTrader5")
if _mt5 is None:
    _mt5 = types.ModuleType("MetaTrader5")
    sys.modules["MetaTrader5"] = _mt5


def _set(name, value):
    if not hasattr(_mt5, name):
        setattr(_mt5, name, value)


_set("ORDER_TYPE_BUY", 0)
_set("ORDER_TYPE_SELL", 1)
_set("ORDER_TYPE_BUY_LIMIT", 2)
_set("ORDER_TYPE_SELL_LIMIT", 3)
_set("ORDER_TYPE_BUY_STOP", 4)
_set("ORDER_TYPE_SELL_STOP", 5)
_set("ORDER_TYPE_BUY_STOP_LIMIT", 6)
_set("ORDER_TYPE_SELL_STOP_LIMIT", 7)
_set("TRADE_ACTION_DEAL", 1)
_set("TRADE_ACTION_PENDING", 5)
_set("TRADE_ACTION_SLTP", 6)
_set("TRADE_ACTION_MODIFY", 7)
_set("TRADE_ACTION_REMOVE", 8)
_set("ORDER_TIME_GTC", 0)
_set("ORDER_TIME_DAY", 1)
_set("ORDER_TIME_SPECIFIED", 2)
_set("ORDER_TIME_SPECIFIED_DAY", 3)
_set("ORDER_FILLING_FOK", 0)
_set("ORDER_FILLING_IOC", 1)
_set("ORDER_FILLING_RETURN", 2)
_set("TRADE_RETCODE_DONE", 10009)
_set("TRADE_RETCODE_PLACED", 10008)
_set("TRADE_RETCODE_DONE_PARTIAL", 10010)
_set("TRADE_RETCODE_INVALID_STOPS", 10016)
_set("TRADE_RETCODE_INVALID_FILL", 10030)
_set("SYMBOL_EXPIRATION_GTC", 1)
_set("SYMBOL_EXPIRATION_DAY", 2)
_set("SYMBOL_EXPIRATION_SPECIFIED", 4)
_set("SYMBOL_EXPIRATION_SPECIFIED_DAY", 8)

# Placeholders para patch.object em ambiente sem o pacote real.
for _fn in (
    "account_info",
    "positions_get",
    "orders_get",
    "order_send",
    "symbol_info",
    "symbol_info_tick",
    "initialize",
    "shutdown",
    "last_error",
):
    if not hasattr(_mt5, _fn):
        setattr(_mt5, _fn, lambda *args, **kwargs: None)

import MetaTrader5 as mt5  # noqa: E402

from services.exit_monitor import (  # noqa: E402
    ExitMonitorState,
    plan_exit_cancellations,
)
from services.exit_orders import exit_comment, parse_exit_tag  # noqa: E402
from services.order_executor import MT5OrderExecutor  # noqa: E402


class FakeRequest:
    def __init__(self, **kwargs):
        self.__dict__.update(kwargs)


class FakeOrderResult:
    def __init__(self, **kwargs):
        self.__dict__.update(kwargs)


def _fake_result(retcode, **kwargs):
    base = {
        "retcode": retcode,
        "order": kwargs.pop("order", 0),
        "price": kwargs.pop("price", 0.0),
        "volume": kwargs.pop("volume", 0.0),
        "comment": kwargs.pop("comment", "done"),
    }
    base.update(kwargs)
    return SimpleNamespace(**base)


class ExitOrdersTagTests(unittest.TestCase):
    def test_comment_roundtrip(self):
        self.assertEqual(exit_comment(50, "gain"), "EXIT#50:gain")
        self.assertEqual(parse_exit_tag("EXIT#50:stop"), (50, "stop"))

    def test_magic_fallback(self):
        self.assertEqual(parse_exit_tag("", 50), (50, ""))

    def test_non_exit_comment(self):
        self.assertIsNone(parse_exit_tag("modify pending by python"))


class ModifyPendingOrderTests(unittest.TestCase):
    def test_preserves_exit_tag(self):
        executor = MT5OrderExecutor()
        executor._connected = True
        order = SimpleNamespace(
            ticket=10,
            symbol="WINZ26",
            type=mt5.ORDER_TYPE_SELL_LIMIT,
            volume_current=3.0,
            price_open=180000.0,
            sl=0.0,
            tp=0.0,
            magic=325525431,
            comment="EXIT#325525431:gain",
            type_time=mt5.ORDER_TIME_GTC,
            time_expiration=0,
        )
        info = SimpleNamespace(
            digits=1, point=1.0, trade_stops_level=0, filling_mode=2
        )
        tick = SimpleNamespace(time=1_700_000_000)
        captured = {}

        def fake_send(request, _info):
            captured.update(request)
            return _fake_result(
                mt5.TRADE_RETCODE_DONE,
                order=10,
                price=request["price"],
                volume=request["volume"],
                comment="done",
            )

        with patch.object(
            mt5, "account_info", return_value=SimpleNamespace()
        ), patch.object(mt5, "orders_get", return_value=[order]), patch.object(
            mt5, "symbol_info", return_value=info
        ), patch.object(
            mt5, "symbol_info_tick", return_value=tick
        ), patch.object(
            executor, "_send_pending_order", side_effect=fake_send
        ), patch(
            "services.order_executor.OrderResult", FakeOrderResult
        ):
            result = executor.modify_pending_order(10, 181000.0)

        self.assertTrue(result.success)
        self.assertEqual(captured["comment"], "EXIT#325525431:gain")
        self.assertEqual(captured["magic"], 325525431)


class ClosePositionTests(unittest.TestCase):
    def test_cancels_symbol_orders_before_close(self):
        executor = MT5OrderExecutor()
        executor._connected = True
        position = SimpleNamespace(
            ticket=50,
            symbol="WINZ26",
            type=mt5.ORDER_TYPE_BUY,
            volume=3.0,
            magic=0,
        )
        orders = [
            SimpleNamespace(ticket=1, symbol="WINZ26"),
            SimpleNamespace(ticket=2, symbol="WINZ26"),
            SimpleNamespace(ticket=3, symbol="WDOFUT"),
        ]
        info = SimpleNamespace(
            digits=1, point=1.0, trade_stops_level=0, filling_mode=2
        )
        tick = SimpleNamespace(bid=180000.0, ask=180001.0)
        calls = []

        def fake_send(request):
            calls.append(request)
            if request["action"] == mt5.TRADE_ACTION_REMOVE:
                return _fake_result(
                    mt5.TRADE_RETCODE_DONE, order=request["order"]
                )
            return _fake_result(
                mt5.TRADE_RETCODE_DONE,
                order=99,
                price=180000.0,
                volume=3.0,
            )

        with patch.object(
            mt5, "account_info", return_value=SimpleNamespace()
        ), patch.object(
            mt5, "positions_get", return_value=[position]
        ), patch.object(
            mt5, "orders_get", return_value=orders
        ), patch.object(
            mt5, "symbol_info", return_value=info
        ), patch.object(
            mt5, "symbol_info_tick", return_value=tick
        ), patch.object(
            mt5, "order_send", side_effect=fake_send
        ), patch(
            "services.order_executor.OrderResult", FakeOrderResult
        ):
            result = executor.close_position(50)

        self.assertTrue(result.success)
        removes = [
            c for c in calls if c["action"] == mt5.TRADE_ACTION_REMOVE
        ]
        self.assertEqual([c["order"] for c in removes], [1, 2])
        self.assertEqual(calls[-1]["action"], mt5.TRADE_ACTION_DEAL)


class MigrateLegacyExitsTests(unittest.TestCase):
    def test_creates_pending_gain_stop_and_clears_position(self):
        executor = MT5OrderExecutor()
        executor._connected = True
        position = SimpleNamespace(
            ticket=50,
            symbol="WINZ26",
            type=mt5.ORDER_TYPE_BUY,
            volume=3.0,
            sl=179000.0,
            tp=181000.0,
        )
        requests = []
        modified = []

        def fake_limit_order(request):
            requests.append(request)
            return SimpleNamespace(success=True, message="")

        def fake_modify(ticket, sl=None, tp=None):
            modified.append((ticket, sl, tp))
            return SimpleNamespace(success=True, message="")

        with patch.object(
            mt5, "account_info", return_value=SimpleNamespace()
        ), patch.object(
            mt5, "positions_get", return_value=[position]
        ), patch.object(
            mt5, "orders_get", return_value=[]
        ), patch.object(
            executor, "limit_order", side_effect=fake_limit_order
        ), patch.object(
            executor, "modify_position", side_effect=fake_modify
        ), patch(
            "services.order_executor.LimitOrderRequest", FakeRequest
        ):
            executor.migrate_legacy_exits()

        self.assertEqual(len(requests), 2)
        gain = next(r for r in requests if r.kind == "limit")
        stop = next(r for r in requests if r.kind == "stop")
        self.assertEqual(gain.type, "sell")
        self.assertEqual(gain.price, 181000.0)
        self.assertEqual(gain.magic, 50)
        self.assertEqual(gain.comment, "EXIT#50:gain")
        self.assertEqual(stop.type, "sell")
        self.assertEqual(stop.price, 179000.0)
        self.assertEqual(stop.comment, "EXIT#50:stop")
        self.assertEqual(modified, [(50, 0.0, 0.0)])

    def test_keeps_level_when_migration_fails(self):
        executor = MT5OrderExecutor()
        executor._connected = True
        position = SimpleNamespace(
            ticket=50,
            symbol="WINZ26",
            type=mt5.ORDER_TYPE_BUY,
            volume=3.0,
            sl=179000.0,
            tp=181000.0,
        )
        modified = []

        def fake_limit_order(request):
            ok = request.kind == "stop"
            return SimpleNamespace(success=ok, message="" if ok else "erro")

        def fake_modify(ticket, sl=None, tp=None):
            modified.append((ticket, sl, tp))
            return SimpleNamespace(success=True, message="")

        with patch.object(
            mt5, "account_info", return_value=SimpleNamespace()
        ), patch.object(
            mt5, "positions_get", return_value=[position]
        ), patch.object(
            mt5, "orders_get", return_value=[]
        ), patch.object(
            executor, "limit_order", side_effect=fake_limit_order
        ), patch.object(
            executor, "modify_position", side_effect=fake_modify
        ), patch(
            "services.order_executor.LimitOrderRequest", FakeRequest
        ):
            executor.migrate_legacy_exits()

        # TP falhou: mantém o TP original e zera só o SL migrado.
        self.assertEqual(modified, [(50, 0.0, 181000.0)])


def _pos(ticket, symbol):
    return SimpleNamespace(ticket=ticket, symbol=symbol)


def _order(ticket, symbol, comment="", magic=0):
    return SimpleNamespace(
        ticket=ticket, symbol=symbol, comment=comment, magic=magic
    )


class ExitMonitorPlanTests(unittest.TestCase):
    def test_no_cancel_while_position_exists(self):
        state = ExitMonitorState()
        positions = [_pos(50, "WINZ26")]
        orders = [
            _order(1, "WINZ26", "EXIT#50:gain", 50),
            _order(2, "WINZ26", "EXIT#50:stop", 50),
        ]
        self.assertEqual(
            plan_exit_cancellations(positions, orders, state), []
        )
        self.assertEqual(state.known_positions, {50: "WINZ26"})

    def test_cancels_exit_orders_when_position_disappears(self):
        state = ExitMonitorState()
        positions = [_pos(50, "WINZ26")]
        orders = [
            _order(1, "WINZ26", "EXIT#50:gain", 50),
            _order(2, "WINZ26", "EXIT#50:stop", 50),
        ]
        plan_exit_cancellations(positions, orders, state)
        self.assertEqual(
            plan_exit_cancellations([], orders, state), [1, 2]
        )

    def test_startup_orphan_exit_is_cancelled(self):
        state = ExitMonitorState()
        orders = [_order(1, "WINZ26", "EXIT#50:gain", 50)]
        self.assertEqual(
            plan_exit_cancellations([], orders, state), [1]
        )

    def test_new_position_keeps_other_orders(self):
        state = ExitMonitorState()
        positions = [_pos(50, "WINZ26")]
        orders = [
            _order(1, "WINZ26", "EXIT#50:gain", 50),
            _order(2, "WINZ26", "EXIT#50:stop", 50),
            _order(3, "WINZ26", "entrada manual", 0),
        ]
        plan_exit_cancellations(positions, orders, state)

        new_positions = [_pos(60, "WINZ26")]
        new_orders = [
            _order(1, "WINZ26", "EXIT#50:gain", 50),
            _order(2, "WINZ26", "EXIT#50:stop", 50),
            _order(3, "WINZ26", "entrada manual", 0),
        ]
        self.assertEqual(
            plan_exit_cancellations(new_positions, new_orders, state),
            [1, 2],
        )

    def test_cancels_known_symbol_orders_when_symbol_goes_flat(self):
        state = ExitMonitorState()
        positions = [_pos(50, "WINZ26")]
        orders = [
            _order(1, "WINZ26", "EXIT#50:gain", 50),
            _order(3, "WINZ26", "entrada manual", 0),
        ]
        plan_exit_cancellations(positions, orders, state)

        # Nova entrada manual criada depois do fechamento não é conhecida.
        new_orders = [
            _order(1, "WINZ26", "EXIT#50:gain", 50),
            _order(3, "WINZ26", "entrada manual", 0),
            _order(4, "WINZ26", "entrada nova", 0),
        ]
        self.assertEqual(
            plan_exit_cancellations([], new_orders, state), [1, 3]
        )

    def test_flat_with_manual_entry_does_not_cancel_on_startup(self):
        state = ExitMonitorState()
        orders = [_order(3, "WINZ26", "entrada manual", 0)]
        self.assertEqual(plan_exit_cancellations([], orders, state), [])


if __name__ == "__main__":
    unittest.main()
