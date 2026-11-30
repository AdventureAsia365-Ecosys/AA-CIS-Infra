-- Migration 508: AA-1181 (S299, slice b) — the TripPlanner preview link of a hand-made tour: one setting of the content
-- workspace (/admin/content-workspace), read by services/content_workspace/policy.py preview_ttl_minutes().
--
-- Why. Staff open a hand-made tour on TripPlanner before it is published ("Preview on TripPlanner"): CIS signs a
-- short-lived link bound to the tour and to the draft as it is now (services/content_workspace/preview.py), and
-- TripPlanner renders /preview/tours/<token> from the draft. How long such a link works is a policy value (tech lead
-- S279: never a code literal), so it is a key an administrator edits in Platform > Settings.
--
-- What:
--   1. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, impact low, single
--      approval, no evidence, no env override, enforced (services/content_workspace/policy.py names the key):
--        cis.content.manual_tour.preview_ttl_minutes  int minutes, 5-240, default 30
--      Its plain label and EN + VI operator guides ship on the seed row (CIS 416 rule).
--   2. Register 508.
--
-- Behaviour on apply. None for running code: no value row is seeded, and the reader serves the compiled default (30)
-- until an administrator approves another value. No data changes. DM-6.1: no personal data. DM-7.1: no new table (the
-- preview link is a signed token, nothing is stored but the audit row of its issue).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table.
-- Applied on Dev by Infra Migration Apply when the job tables are idle (ADR 0017a). No readiness raise: the reader
-- serves the compiled default while the row is missing, so the code of the same PR may deploy first.
--
-- Number. 508 = CIS main max (507) + 1 on 30/11/2026. If the owner main max + 1 differs at merge, renumber: git grep '508_' and "'508'" (this file,
-- shared/settings/compiled_defaults.json's _generated line, docs/implementation-notes/AA-1181.md,
-- services/content_workspace/policy.py).
--
-- Locks. One INSERT ... ON CONFLICT of one row (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Re-runnable: ON CONFLICT DO NOTHING keeps the row an earlier run wrote. One transaction,
-- self-registering.
--
-- Rollback (a new forward migration, after the code is reverted): DELETE the key's value rows first, then the key.

BEGIN;
SET LOCAL lock_timeout = '5s';

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.content.manual_tour.preview_ttl_minutes", "app": "cis", "area": "content", "label": "Hand-made tour: TripPlanner preview link lifetime", "description": "How long a preview link made with \"Preview on TripPlanner\" in the content workspace (/admin/content-workspace) works. The link shows the hand-made tour on TripPlanner as it is when the link is made, before it is published; anyone holding the link can open it until it expires, and it stops working as soon as the tour's facts or wording change. Read by services/content_workspace/policy.py.", "value_type": "int", "unit": "minutes", "min_value": 5, "max_value": 240, "allowed_values": null, "default_value": 30, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many minutes a TripPlanner preview link of a hand-made tour works after it is made.", "raise": "Longer: a reviewer has more time to open a link someone sent them, but a forwarded link shows the unpublished tour for longer.", "lower": "Shorter: a leaked or forwarded link stops working sooner; staff make a new link more often.", "when": "Raise it if reviewers often find the link expired before they open it; lower it if unpublished tours must stay private.", "example": "With the default of 30: a link made at 10:00 works until 10:30, or until the tour is changed, whichever comes first."}, "vi": {"what": "Đường dẫn xem trước trên TripPlanner của một tour tạo tay dùng được bao nhiêu phút sau khi tạo.", "raise": "Dài hơn: người duyệt có thêm thời gian mở đường dẫn được gửi cho họ, nhưng đường dẫn bị chuyển tiếp sẽ hiện tour chưa xuất bản lâu hơn.", "lower": "Ngắn hơn: đường dẫn bị lộ hoặc bị chuyển tiếp hết hiệu lực sớm hơn; nhân viên phải tạo đường dẫn mới thường hơn.", "when": "Tăng nếu người duyệt hay thấy đường dẫn đã hết hạn trước khi mở; giảm nếu tour chưa xuất bản cần giữ kín.", "example": "Với mặc định 30: đường dẫn tạo lúc 10:00 dùng được tới 10:30, hoặc tới khi tour được sửa, tuỳ điều nào tới trước."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('508', now(), 'AA-1181: TripPlanner preview link lifetime of a hand-made tour (30 minutes)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
