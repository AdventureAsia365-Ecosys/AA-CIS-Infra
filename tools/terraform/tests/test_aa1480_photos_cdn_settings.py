"""AA-1480 slice 1: the photos CDN settings are Terraform variables, not literals.

1. The photos cache policy reads its min / default / max TTL from variables; the defaults keep the AA-844 values
   (1 day / 1 year / 1 year), so the plan shows no change for the cache policy.
2. The TTL variables refuse a default outside [min, max], a max below the min and a fraction of a second.
3. The distribution's price class comes from var.photos_cdn_price_class, default PriceClass_200 (tech lead S321:
   viewers are mostly in Asia; AA-844 had PriceClass_100), and the validation still lists the three classes.
4. The inventory output exposes the CDN host (photos_cdn.host) and the price class.

Offline: reads files; no Terraform, no AWS. Run from the repo root:
    python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_aa1480_photos_cdn_settings.py
"""
from __future__ import annotations

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
AA365 = ROOT / "accounts" / "aa365"
CDN = (AA365 / "photos_cdn.tf").read_text(encoding="utf-8")
OUTPUTS = (AA365 / "outputs_inventory.tf").read_text(encoding="utf-8")


def _block(text: str, header: str) -> str:
    """Return the HCL block that starts with `header` (top-level, closed by a `}` at column 0)."""
    start = text.index(header)
    end = text.index("\n}\n", start)
    return text[start : end + 3]


def _variable(name: str) -> str:
    return _block(CDN, f'variable "{name}" {{')


def _default(name: str) -> str:
    match = re.search(r"^\s*default\s*=\s*(\S+)\s*$", _variable(name), re.M)
    assert match, f"{name} has no default"
    return match.group(1)


TTL_DEFAULTS = {
    "photos_cdn_min_ttl_seconds": "86400",
    "photos_cdn_default_ttl_seconds": "31536000",
    "photos_cdn_max_ttl_seconds": "31536000",
}


def test_cache_policy_ttls_come_from_variables() -> None:
    policy = _block(CDN, 'resource "aws_cloudfront_cache_policy" "photos_cdn" {')
    assert re.search(r"^\s*min_ttl\s*=\s*var\.photos_cdn_min_ttl_seconds\s*$", policy, re.M)
    assert re.search(r"^\s*default_ttl\s*=\s*var\.photos_cdn_default_ttl_seconds\s*$", policy, re.M)
    assert re.search(r"^\s*max_ttl\s*=\s*var\.photos_cdn_max_ttl_seconds\s*$", policy, re.M)
    assert not re.search(r"_ttl\s*=\s*\d", policy), "a TTL literal is back in the photos cache policy"


def test_ttl_defaults_keep_the_aa844_values() -> None:
    for name, value in TTL_DEFAULTS.items():
        assert _default(name) == value, name
        assert re.search(r"^\s*type\s*=\s*number\s*$", _variable(name), re.M), name


def test_ttl_variables_validate_their_range() -> None:
    default_ttl = _variable("photos_cdn_default_ttl_seconds")
    assert "var.photos_cdn_default_ttl_seconds >= var.photos_cdn_min_ttl_seconds" in default_ttl
    assert "var.photos_cdn_default_ttl_seconds <= var.photos_cdn_max_ttl_seconds" in default_ttl
    max_ttl = _variable("photos_cdn_max_ttl_seconds")
    assert "var.photos_cdn_max_ttl_seconds >= var.photos_cdn_min_ttl_seconds" in max_ttl
    for name in ("photos_cdn_min_ttl_seconds", "photos_cdn_max_ttl_seconds"):
        assert f"floor(var.{name}) == var.{name}" in _variable(name), name
    assert "var.photos_cdn_min_ttl_seconds >= 0" in _variable("photos_cdn_min_ttl_seconds")


def test_price_class_is_a_variable_defaulting_to_200() -> None:
    assert _default("photos_cdn_price_class") == '"PriceClass_200"'
    validation = _variable("photos_cdn_price_class")
    for price_class in ("PriceClass_100", "PriceClass_200", "PriceClass_All"):
        assert f'"{price_class}"' in validation, price_class
    distribution = _block(CDN, 'resource "aws_cloudfront_distribution" "photos_cdn" {')
    assert re.search(r"^\s*price_class\s*=\s*var\.photos_cdn_price_class\s*$", distribution, re.M)


def test_inventory_output_exposes_host_and_price_class() -> None:
    output = _block(OUTPUTS, 'output "photos_cdn" {')
    assert re.search(r"^\s*host\s*=\s*local\.photos_cdn_host\s*$", output, re.M)
    assert re.search(r"^\s*price_class\s*=\s*aws_cloudfront_distribution\.photos_cdn\[0\]\.price_class\s*$", output, re.M)
