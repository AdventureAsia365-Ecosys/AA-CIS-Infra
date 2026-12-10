"""AA-1399: the partner pool's post-confirmation trigger, the audit record of a completed forgot-password reset."""

from __future__ import annotations

import json

import partner

SUB = "11111111-aaaa-bbbb-cccc-000000000042"


def event(source="PostConfirmation_ConfirmForgotPassword", attrs=None, client_id="client-partner-web"):
    return {
        "version": "1",
        "region": "us-west-1",
        "userPoolId": "us-west-1_TESTPOOL",
        "userName": SUB,
        "triggerSource": source,
        "callerContext": {"awsSdkVersion": "x", "clientId": client_id},
        "request": {"userAttributes": {"sub": SUB, "email": "lan@agency.example"} if attrs is None else attrs},
        "response": {},
    }


def lines(capsys):
    return [json.loads(line) for line in capsys.readouterr().out.splitlines() if line.strip()]


def test_a_confirmed_password_reset_is_logged_with_the_sub_and_never_the_address(capsys):
    ev = event()
    assert partner.post_confirmation(ev) is ev  # the event goes back unchanged
    out = capsys.readouterr().out
    assert json.loads(out) == {
        "event": "password_reset_completed",
        "sub": SUB,
        "client": "client-partner-web",
        "source": "PostConfirmation_ConfirmForgotPassword",
    }
    assert "lan@agency.example" not in out


def test_another_source_is_logged_under_its_own_name(capsys):
    partner.post_confirmation(event(source="PostConfirmation_ConfirmSignUp"))
    assert [line["event"] for line in lines(capsys)] == ["partner_post_confirmation"]


def test_an_odd_event_never_fails_the_reset(capsys):
    odd = {"triggerSource": 7, "request": {"userAttributes": "nope"}, "callerContext": None}
    assert partner.post_confirmation(odd) is odd
    assert [line["event"] for line in lines(capsys)] == ["partner_post_confirmation_unreadable"]
    empty = {}
    assert partner.post_confirmation(empty) is empty
    assert lines(capsys) == [{"event": "partner_post_confirmation", "sub": None, "client": None, "source": None}]


def test_fail_open_event_does_not_match_the_paging_error_filter():
    """The shared metric filter pages on events named *_error (fail-closed triggers); this trigger fails open."""
    import inspect
    mod = partner
    src = inspect.getsource(mod)
    assert "_error\"" not in src and "_error'" not in src
