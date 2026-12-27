"""What stands between the driver and a paid model.

Without the ceiling typed by a person in a terminal, the one address that a trial may use is the
stand-in's, on 127.0.0.1.
"""

import getpass
import sys
import urllib.request
import warnings
from dataclasses import dataclass
from decimal import Decimal
from urllib.parse import urlsplit


class Refused(RuntimeError):
    pass


@dataclass(frozen=True)
class Authorisation:
    """A person typed this ceiling in a terminal. Only `ask_ceiling` makes one."""

    ceiling: Decimal


class Terminal:
    def is_real(self) -> bool:
        return sys.stdin.isatty() and sys.stdout.isatty()

    def say(self, text: str) -> None:
        # A write error is not caught: without a terminal nobody watches, so nothing goes on.
        # The driver writes the ledger before it says anything about a trial.
        print(text, flush=True)

    def ask(self, prompt: str) -> str:
        return input(prompt)

    def secret(self, prompt: str) -> str:
        # Without a way to turn the echo off, getpass only warns and reads openly.
        with warnings.catch_warnings():
            warnings.simplefilter("error", getpass.GetPassWarning)
            return getpass.getpass(prompt)


def ask_ceiling(terminal: Terminal, ceiling: Decimal) -> Authorisation:
    if not terminal.is_real():
        raise Refused("a paid gate is started by hand in a terminal; there is none here")
    typed = terminal.ask(f"To start, type the ceiling in dollars ({ceiling}): ").strip()
    if typed != str(ceiling):
        raise Refused("the ceiling was not typed as shown; nothing was started")
    return Authorisation(ceiling)


def confirm_limit(terminal: Terminal) -> None:
    """The one limit that no fault of this tool can pass is the provider's."""
    typed = terminal.ask(
        "Is the key made only for this gate, with a spending limit set at the provider? "
        "Type yes: "
    )
    if typed.strip() != "yes":
        raise Refused("a key with a spending limit at the provider is needed; nothing was started")


def check_address(url: str, standin_port: int | None, authorised: Authorisation | None) -> str:
    if isinstance(authorised, Authorisation):
        return url
    parts = urlsplit(url)
    if (
        parts.scheme != "http"
        or standin_port is None
        or parts.netloc != f"127.0.0.1:{standin_port}"
    ):
        raise Refused(f"only the stand-in on 127.0.0.1 may be called, not {parts.netloc!r}")
    return url


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def standin_opener() -> urllib.request.OpenerDirector:
    """No proxy from the environment and no redirect: both lead to another address."""
    return urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirect)
