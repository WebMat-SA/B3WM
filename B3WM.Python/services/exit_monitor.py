"""Monitor de saídas pendentes (OCO) para o bridge MT5.

O MT5 não tem OCO nativo entre ordens pendentes: se o gain (limit) dispara e
fecha a posição, o stop (stop) continuaria vivo e poderia abrir uma posição
contrária. Este monitor observa as posições/ordens periodicamente e cancela
as saídas órfãs. Quando uma posição conhecida desaparece sem outra posição no
símbolo, também cancela as pendentes conhecidas do símbolo (regra do app:
fechou posição -> cancela pendentes do símbolo).
"""

import asyncio
import sys
import traceback
from dataclasses import dataclass, field
from typing import Optional

import MetaTrader5 as mt5

from services.exit_orders import parse_exit_tag


@dataclass
class ExitMonitorState:
    # ticket da posição -> símbolo
    known_positions: dict[int, str] = field(default_factory=dict)
    # símbolo -> tickets de ordens vistas enquanto a posição existia
    known_symbol_orders: dict[str, set[int]] = field(default_factory=dict)
    # tickets com cancelamento pendente (retenta se o MT5 falhar)
    pending_cancel: set[int] = field(default_factory=set)


def plan_exit_cancellations(
    current_positions,
    current_orders,
    state: ExitMonitorState,
) -> list[int]:
    """Decide quais tickets cancelar neste tick e atualiza o estado."""
    positions_by_ticket = {p.ticket: p for p in current_positions}
    current_symbols = {p.symbol for p in current_positions}
    orders_by_ticket = {o.ticket: o for o in current_orders}
    to_cancel: set[int] = set()

    # Órfãs: saída taggeada cujo ticket de posição não existe mais. Cobre
    # fechamento por disparo, fechamento manual e reinício do bridge.
    for order in current_orders:
        tag = parse_exit_tag(
            getattr(order, "comment", "") or "",
            int(getattr(order, "magic", 0) or 0),
        )
        if tag is not None and tag[0] not in positions_by_ticket:
            to_cancel.add(order.ticket)

    # Posições que existiam no tick anterior e sumiram.
    for ticket, symbol in list(state.known_positions.items()):
        if ticket in positions_by_ticket:
            continue
        if symbol not in current_symbols:
            # Somente ordens conhecidas do tick anterior: evita cancelar uma
            # entrada nova criada depois do fechamento.
            for order_ticket in state.known_symbol_orders.get(symbol, set()):
                if order_ticket in orders_by_ticket:
                    to_cancel.add(order_ticket)

    # Retenta cancelamentos que falharam enquanto a ordem ainda existir.
    state.pending_cancel.intersection_update(orders_by_ticket.keys())
    state.pending_cancel.update(to_cancel)

    # Estado para o próximo tick.
    state.known_positions = {p.ticket: p.symbol for p in current_positions}
    known_orders: dict[str, set[int]] = {}
    for order in current_orders:
        known_orders.setdefault(order.symbol, set()).add(order.ticket)
    state.known_symbol_orders = known_orders

    return sorted(state.pending_cancel)


class ExitMonitor:
    def __init__(self, executor, interval: float = 1.0):
        self._executor = executor
        self._interval = interval
        self._state = ExitMonitorState()
        self._task: Optional[asyncio.Task] = None
        self._stopped = False

    async def start(self) -> None:
        if self._task is not None:
            return
        self._stopped = False
        self._task = asyncio.create_task(self._run())

    async def stop(self) -> None:
        self._stopped = True
        task = self._task
        self._task = None
        if task is None:
            return
        task.cancel()
        try:
            await task
        except asyncio.CancelledError:
            pass

    async def _run(self) -> None:
        while not self._stopped:
            try:
                # Chamada síncrona de propósito: o MetaTrader5 não é
                # thread-safe. Rodar no event loop serializa com os endpoints
                # (que também chamam o executor de forma síncrona).
                self._tick()
            except asyncio.CancelledError:
                raise
            except Exception:
                traceback.print_exc()
            await asyncio.sleep(self._interval)

    def _tick(self) -> None:
        if not self._executor.ensure_connected():
            return

        positions = mt5.positions_get()
        orders = mt5.orders_get()
        # Em erro transitório do MT5, não tratar como "sem posições": isso
        # cancelaria as saídas por engano.
        if positions is None or orders is None:
            return

        to_cancel = plan_exit_cancellations(positions, orders, self._state)
        for ticket in to_cancel:
            result = self._executor.cancel_order(ticket)
            if result is not None and result.success:
                print(
                    f"[MT5] monitor OCO cancelou ordem {ticket}",
                    file=sys.stderr,
                )
