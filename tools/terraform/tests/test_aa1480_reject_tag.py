"""AA-1480 slice 5b: a rejected photo is unreadable through the photos CDN, everything else stays readable.

1. The bronze bucket policy denies GetObject on photos/* to CloudFront for this distribution only, and only for an
   object that carries the reject tag (StringEquals, not a negated or IfExists form, which would hit untagged files).
2. The CIS task role may read, set and remove object tags on photos/* only.
3. The api and the worker both get PHOTO_CDN_DISTRIBUTION_ID.

Offline: reads files; no Terraform, no AWS. Run from the repo root:
    python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_aa1480_reject_tag.py
"""
from __future__ import annotations

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
S3 = (ROOT / "modules/s3/main.tf").read_text(encoding="utf-8")
ECS = (ROOT / "modules/ecs/main.tf").read_text(encoding="utf-8")
CDN = (ROOT / "accounts/aa365/photos_cdn.tf").read_text(encoding="utf-8")
MAIN = (ROOT / "accounts/aa365/main.tf").read_text(encoding="utf-8")


def test_the_deny_hits_only_tagged_objects_of_this_distribution() -> None:
    start = S3.index('Sid       = "DenyPhotosCdnReadRejected"')
    stmt = S3[start : S3.index("])", start)]
    assert re.search(r'Effect\s*=\s*"Deny"', stmt)
    assert re.search(r'Principal\s*=\s*\{ Service = "cloudfront.amazonaws.com" \}', stmt)
    assert re.search(r'Action\s*=\s*"s3:GetObject"', stmt)
    assert "${var.bronze_cloudfront_read.prefix}/*" in stmt
    condition = stmt[stmt.index("Condition") :]
    assert re.findall(r"(\w+)\s*=\s*\{\n", condition) == ["Condition", "StringEquals"]
    assert "s3:ExistingObjectTag/${var.bronze_cloudfront_read.deny_tag.key}" in condition
    assert '"AWS:SourceArn"' in condition


def test_the_tag_is_the_one_cis_writes() -> None:
    assert 'photos_cdn_reject_tag = { key = "aa-photo-access", value = "rejected" }' in CDN
    assert re.search(r"deny_tag\s*=\s*local\.photos_cdn_reject_tag", MAIN)


def test_the_task_role_tags_photo_files_only() -> None:
    start = ECS.index('sid       = "TagRejectedPhotos"')
    stmt = ECS[start : ECS.index("}\n", ECS.index("resources", start))]
    assert set(re.findall(r'"(s3:\w+)"', stmt)) == {
        "s3:GetObjectTagging", "s3:PutObjectTagging", "s3:DeleteObjectTagging"}
    assert re.findall(r'resources = \[(.*)\]', stmt) == ['"arn:aws:s3:::${var.bronze_bucket_name}/photos/*"']


def test_api_and_worker_get_the_distribution_id() -> None:
    assert ECS.count("      local.photos_cdn_env,\n") == 2
    for task in ("api", "worker"):
        start = ECS.index(f'resource "aws_ecs_task_definition" "{task}"')
        assert "local.photos_cdn_env," in ECS[start : ECS.index("\n}\n", start)]
