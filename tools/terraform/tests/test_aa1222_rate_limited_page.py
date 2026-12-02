"""AA-1222 (S300 UI audit P0-12): the 429 page CloudFrontViewerRateLimit answers on the CloudFront path of the CRM hosts.

Before, a person whose network met the limit got the bare line {"error":"rate_limited"}, pages and static chunks alike.
What these tests hold:
  1. the rule's block answers body key rate_limited_page (TEXT_HTML, rendered from modules/waf/rate_limited_page.*),
     only while the rule exists; the TripPlanner rules keep their JSON body;
  2. the page's headers are the security_response_headers names with one change, a CSP that allows only the page's
     own inline style by its sha256 (same names = the ACL's custom header count does not change: the quota);
  3. the rendered page: small (AWS custom response body limit), ASCII, English, noindex, reloads itself after a
     minute, no script, no external resource, no issue ID; its colours read at 4.5:1 or more in light and dark.

Offline: reads the files; no Terraform, no AWS. Run from the repo root:
    python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_aa1222_rate_limited_page.py
"""
from __future__ import annotations

import base64
import hashlib
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
WAF_DIR = ROOT / "modules" / "waf"
WAF = (WAF_DIR / "main.tf").read_text(encoding="utf-8")
CSS = (WAF_DIR / "rate_limited_page.css").read_text(encoding="utf-8")
TPL = (WAF_DIR / "rate_limited_page.html.tftpl").read_text(encoding="utf-8")
BODY_LIMIT = 4096  # AWS WAF: a custom response body is at most 4 KB


def _block_after(text: str, start: int) -> str:
    i = text.index("{", start)
    depth = 0
    for j in range(i, len(text)):
        if text[j] == "{":
            depth += 1
        elif text[j] == "}":
            depth -= 1
            if depth == 0:
                return text[i : j + 1]
    raise AssertionError("unbalanced braces")


def _code(text: str) -> str:
    return "\n".join(line.split("#", 1)[0].rstrip() for line in text.splitlines())


def _style() -> str:
    return CSS.strip()  # Terraform trimspace()


def _page() -> str:
    # templatefile() with one variable; the template has no other interpolation or directive.
    return TPL.replace("${style}", _style())


# --- 1. the body and the rule ---------------------------------------------------------------------------------------


def test_page_body_is_html_rendered_from_the_template_while_the_rule_exists():
    code = _code(WAF)
    assert 'cfv_page_style = trimspace(file("${path.module}/rate_limited_page.css"))' in code
    assert (
        'cfv_page_html  = templatefile("${path.module}/rate_limited_page.html.tftpl", { style = local.cfv_page_style })'
        in code
    )
    i = code.index('key          = "rate_limited_page"')
    body = _block_after(code, code.rindex('dynamic "custom_response_body"', 0, i))
    assert "for_each = local.cfv_on ? [1] : []" in body
    assert "content      = local.cfv_page_html" in body
    assert 'content_type = "TEXT_HTML"' in body


def test_only_the_viewer_rule_answers_the_page_and_tripplanner_keeps_its_json():
    code = _code(WAF)
    assert code.count('custom_response_body_key = "rate_limited_page"') == 1
    rule_at = code.index('name     = "CloudFrontViewerRateLimit"')
    page_at = code.index('custom_response_body_key = "rate_limited_page"')
    assert rule_at < page_at < code.index("statement {", rule_at)
    assert code.count('custom_response_body_key = "rate_limited"') == 2  # TripPlannerRateLimitPerIp + ModelPaths


# --- 2. the headers -------------------------------------------------------------------------------------------------


def test_page_headers_are_the_security_names_with_a_hashed_style_csp():
    code = _code(WAF)
    block = _block_after(code, code.index("cfv_page_response_headers = merge(local.security_response_headers, {"))
    pairs = re.findall(r'"([A-Za-z-]+)"\s*=\s*"([^"]*)"', block)
    assert [k for k, _ in pairs] == ["Content-Security-Policy"], "only the CSP changes: same header names, same count"
    csp = pairs[0][1]
    directives = dict(d.strip().split(" ", 1) for d in csp.split(";"))
    assert directives == {
        "default-src": "'none'",
        "style-src": "'sha256-${base64sha256(local.cfv_page_style)}'",
        "base-uri": "'none'",
        "form-action": "'none'",
        "frame-ancestors": "'none'",
    }


def test_hashed_style_is_exactly_the_inline_style_of_the_page():
    page = _page()
    inline = re.findall(r"<style>(.*?)</style>", page, re.S)
    assert inline == [_style()], "one <style>, the trimmed file, nothing around it"
    # The value Terraform's base64sha256(local.cfv_page_style) produces, as the browser hashes the element's text.
    digest = base64.b64encode(hashlib.sha256(inline[0].encode()).digest()).decode()
    assert len(digest) == 44
    assert 'style="' not in page, "an inline style attribute would need 'unsafe-inline'"


# --- 3. the page ----------------------------------------------------------------------------------------------------


def test_template_has_one_interpolation_and_no_directive():
    assert re.findall(r"\$\{[^}]*\}", TPL) == ["${style}"]
    assert "%{" not in TPL and "${" not in CSS and "%{" not in CSS


def test_page_is_small_ascii_english_and_self_contained():
    page = _page()
    assert len(page.encode()) <= BODY_LIMIT
    assert page.isascii()
    assert page.startswith("<!doctype html>")
    assert '<html lang="en">' in page
    assert '<meta charset="utf-8">' in page
    assert '<meta name="robots" content="noindex">' in page
    assert '<meta http-equiv="refresh" content="60">' in page
    assert '<meta name="viewport" content="width=device-width, initial-scale=1">' in page
    assert "<title>Please wait a moment</title>" in page and "<h1>Please wait a moment</h1>" in page
    assert "<main>" in page and page.count("<main>") == 1
    assert "<script" not in page.lower()
    assert not re.search(r"https?://|//[a-z]", page), "no external resource or link"
    assert not re.search(r"AA-\d+", page), "no issue ID in user-visible text"


def test_page_says_what_happened_and_what_to_do():
    text = re.sub(r"<[^>]+>", " ", _page().split("<body>", 1)[1])
    text = re.sub(r"\s+", " ", text)
    assert "Too many requests" in text
    assert "tries again by itself in one minute" in text
    assert "reload it now" in text and '<a href="">reload it now</a>' in _page()
    assert "within a few minutes" in text


def _luminance(hex_colour: str) -> float:
    rgb = [int(hex_colour[i : i + 2], 16) / 255 for i in (1, 3, 5)]
    lin = [c / 12.92 if c <= 0.03928 else ((c + 0.055) / 1.055) ** 2.4 for c in rgb]
    return 0.2126 * lin[0] + 0.7152 * lin[1] + 0.0722 * lin[2]


def _ratio(a: str, b: str) -> float:
    la, lb = sorted((_luminance(a), _luminance(b)), reverse=True)
    return (la + 0.05) / (lb + 0.05)


def _theme(css: str) -> dict[str, str]:
    return dict(re.findall(r"--([a-z]+):(#[0-9A-Fa-f]{6})", css))


def test_text_colours_read_at_4_5_to_1_in_light_and_dark():
    light_css, dark_css = CSS.split("@media (prefers-color-scheme:dark)", 1)
    for theme in (_theme(light_css), _theme(dark_css)):
        assert set(theme) >= {"bg", "card", "ink", "muted", "line", "accent", "deep"}
        for fg in ("ink", "muted", "deep"):
            assert _ratio(theme[fg], theme["card"]) >= 4.5, (fg, theme)
        assert _ratio(theme["ink"], theme["bg"]) >= 4.5
