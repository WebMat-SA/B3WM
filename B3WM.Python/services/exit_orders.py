"""Convenções das ordens de saída (gain/stop) usadas pelo gráfico.

No MT5 netting não existe OCO nativo entre pendentes. Para identificar as
saídas de cada posição usamos o ``magic`` = ticket da posição e um comentário
``EXIT#<ticket>:<gain|stop>``. O comentário é a fonte principal (permite saber
o tipo); o magic serve de fallback quando o comentário é perdido/alterado.
"""

from typing import Optional

EXIT_COMMENT_PREFIX = "EXIT#"
EXIT_KIND_GAIN = "gain"
EXIT_KIND_STOP = "stop"


def exit_comment(position_ticket: int, kind: str) -> str:
    return f"{EXIT_COMMENT_PREFIX}{int(position_ticket)}:{kind}"


def parse_exit_comment(comment: str) -> Optional[tuple[int, str]]:
    if not comment or not comment.startswith(EXIT_COMMENT_PREFIX):
        return None
    body = comment[len(EXIT_COMMENT_PREFIX):]
    ticket_str, sep, kind = body.partition(":")
    if not sep or not ticket_str or not kind:
        return None
    try:
        ticket = int(ticket_str)
    except (TypeError, ValueError):
        return None
    return ticket, kind


def parse_exit_tag(comment: str = "", magic: int = 0) -> Optional[tuple[int, str]]:
    parsed = parse_exit_comment(comment)
    if parsed is not None:
        return parsed
    if magic and magic > 0:
        return int(magic), ""
    return None


def is_exit_order(comment: str = "", magic: int = 0) -> bool:
    return parse_exit_tag(comment, magic) is not None
