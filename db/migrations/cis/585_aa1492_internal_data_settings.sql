-- Migration 585: AA-1492 (S328) — the two settings of the internal data check (CIS 407; tech lead S279: a threshold or
-- a switch is a setting on Platform › Settings, never a code literal or an env var alone).
--
-- Why. A tour page, and the source cells the catalogue serves as written, must never show the supplier's name, contacts
-- or net price wording. The check that stops it ships counting only, so the tours already live are counted before
-- anything is held; the switch to hold is a setting, not a deploy.
--
-- What:
--   1. Two rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, single approval, no
--      evidence, no env override, enforced (services/quality/internal_data_policy.py names the keys):
--        cis.content.internal_data.publish_check_mode              enum off | count | hold, default count
--        cis.content.internal_data.supplier_short_name_min_chars   int 3-20, default 5
--      Each row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the two rows, and register 585.
--
-- Behaviour on apply. None for running code: the compiled defaults ship in this PR. No data changes. DM-6.1: no personal
-- data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table and a
-- DO post-check. A settings seed ships with the code that reads it (the CIS 568 / 570 precedent), so no readiness raise.
-- Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a).
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. One INSERT ... ON CONFLICT of two rows. lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the readers are reverted): remove the two keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 585: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 585: shared.setting_definition.guide missing (apply 416 first)';
    END IF;
END $$;

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.content.internal_data.publish_check_mode", "app": "cis", "area": "content", "label": "Publish check for supplier data and net prices", "description": "What a publish does when the finished page, or a source cell the catalogue shows as written (includes, excludes, activities, group size, best time to go, duration), holds the supplier's name, an e-mail address, a phone number, a web link, contact wording, net price wording or a table of rates. off: no check. count: the finding is logged and the tour is published. hold: the tour is not published and waits in the Review Queue with each cell named; a new finding in a public source cell of a live tour is refused when the cell is saved. Read by services/quality/internal_data_gate.py through services/quality/internal_data_policy.py.", "value_type": "enum", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["off", "count", "hold"], "default_value": "count", "scope_kind": "platform", "impact": "high", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Whether a tour that shows the supplier's name, contacts or net price wording can be published.", "raise": "hold keeps every such tour in the Review Queue until a person cleans the cell or approves it as a false alarm.", "lower": "count only writes the finding to the log and publishes the tour; off does not look at all.", "when": "Switch to hold after the live tours were counted and the real findings were cleaned; go back to count if ordinary tours are held.", "example": "With the default of count, a tour whose includes list the supplier's phone number is published and logged; with hold it is not published, and its review names the cell Includes."}, "vi": {"what": "Tour để lộ tên nhà cung cấp, thông tin liên hệ hoặc chữ báo giá net có được đăng hay không.", "raise": "hold giữ mọi tour như vậy ở Hàng chờ duyệt cho tới khi có người làm sạch ô đó hoặc duyệt vì báo nhầm.", "lower": "count chỉ ghi lại trong log rồi vẫn đăng tour; off thì không kiểm tra.", "when": "Chuyển sang hold sau khi đã đếm các tour đang bán và làm sạch những lỗi thật; quay lại count nếu tour bình thường bị giữ.", "example": "Với mặc định count, tour có số điện thoại nhà cung cấp trong phần bao gồm vẫn được đăng và ghi log; với hold thì không được đăng, và phiếu duyệt nêu rõ ô Includes."}}},
{"key": "cis.content.internal_data.supplier_short_name_min_chars", "app": "cis", "area": "content", "label": "Supplier short name: fewest letters", "description": "The number of letters a one-word short name of a supplier needs before the writer is told not to use it and the publish check looks for it. The full name in the Provider cell is always looked for. Read by services/quality/internal_data_policy.py.", "value_type": "int", "unit": "letters", "min_value": 3, "max_value": 20, "allowed_values": null, "default_value": 5, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How long a one-word short name of a supplier must be before it is treated as the supplier's name.", "raise": "Fewer short names are looked for; a short brand name can stay on a page.", "lower": "More short names are looked for; an ordinary short word can be mistaken for a supplier.", "when": "Raise it when tours are held for a common word; lower it when a short brand name reached a page.", "example": "With the default of 5, the short name Mossfen is looked for and a four-letter one is not."}, "vi": {"what": "Tên gọi tắt một chữ của nhà cung cấp phải dài bao nhiêu chữ cái thì mới được coi là tên nhà cung cấp.", "raise": "Ít tên tắt được tìm hơn; một tên thương hiệu ngắn có thể còn lại trên trang.", "lower": "Nhiều tên tắt được tìm hơn; một chữ ngắn thông thường có thể bị nhầm là nhà cung cấp.", "when": "Tăng khi tour bị giữ vì một chữ phổ biến; giảm khi một tên thương hiệu ngắn đã lọt lên trang.", "example": "Với mặc định 5, tên tắt Mossfen được tìm còn tên bốn chữ cái thì không."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

DO $$
BEGIN
    IF (SELECT count(*) FROM shared.setting_definition
         WHERE key IN ('cis.content.internal_data.publish_check_mode',
                       'cis.content.internal_data.supplier_short_name_min_chars')
           AND app = 'cis' AND approval = 'single' AND enforced
           AND shared.setting_guide_complete(guide)) <> 2 THEN
        RAISE EXCEPTION 'migration 585: the two internal data settings are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('585', now(), 'AA-1492: two settings of the internal data check (cis.content.internal_data.publish_check_'
                           'mode, supplier_short_name_min_chars)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
