"""PARTNER pool trigger (agency people). AA-1399, root ADR 0006b amendment A2.

``post_confirmation``: the audit record of a completed "Forgot your password?". Managed login v2 records the code
request in CloudTrail (``forgotPassword_POST``, without the person) but no event at all for the confirm step, where
the new password is set (checked on Dev, S310). Cognito runs the post-confirmation trigger for that step
(``PostConfirmation_ConfirmForgotPassword``; it also runs for a confirmed sign-up, which the admin-create-only pool
never has). The trigger writes one JSON line to its own log group (365 days, identity.tf):

    {"event": "password_reset_completed", "sub": ..., "client": ..., "source": "PostConfirmation_ConfirmForgotPassword"}

Any other trigger source logs ``partner_post_confirmation`` with the same fields. Never the e-mail address, never a
code. The trigger only logs: no Cognito call, no configuration. It fails OPEN (unlike the sign-in triggers): the
password is already set when it runs, so an error here must never turn a finished reset into an error page; an
unexpected event shape is logged as ``partner_post_confirmation_unreadable``. The name deliberately does not end in
``_error``: the shared ``*_error`` metric filter feeds the paging alarm for fail-closed triggers, and this one fails open.
"""

from __future__ import annotations

from typing import Any

from common import log

RESET_SOURCE = "PostConfirmation_ConfirmForgotPassword"


def _text(value: Any) -> str | None:
    return value if isinstance(value, str) and value else None


def post_confirmation(event: dict, context: Any = None) -> dict:
    try:
        source = _text(event.get("triggerSource"))
        attrs = (event.get("request") or {}).get("userAttributes") or {}
        caller = event.get("callerContext") or {}
        name = "password_reset_completed" if source == RESET_SOURCE else "partner_post_confirmation"
        log(name, sub=_text(attrs.get("sub")), client=_text(caller.get("clientId")), source=source)
    except Exception as exc:  # noqa: BLE001 — fail open: the password is already set
        log("partner_post_confirmation_unreadable", error=type(exc).__name__)
    return event
