-- Migration 575: AA-1305 (S325) — the two limits of a tour rewrite run on Platform › Settings (CIS 407; tech lead
-- S279: a limit is a setting, never a code literal).
--
-- Why. A run was a loop in the browser tab (three workers, a code literal, no size limit). It now lives on the server.
--
-- What:
--   1. One new row in shared.setting_definition (seed block below), app cis, area ops, single approval, enforced:
--        cis.ops.rewrite_run_parallel_tours   int 1-6, default 3 (today's behaviour; 6 = the cap of the job kind)
--   2. The words of cis.spend.rerun_wave_max_tours (label, description, guide): the same size limit now also holds for
--      a run of the Rewrite page. Its value, bounds and approval do not change.
--   3. A post-check of both rows, and register 575.
--
-- The run itself needs no table: it is read from shared.job (payload rewrite_run_id).
-- Behaviour on apply. None: the compiled defaults ship in this PR. No data changes. DM-6.1: no personal data. DM-7.1: no
-- new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table, an
-- UPDATE of one and a DO post-check. A settings seed ships with the code that reads it (the CIS 570 / 571 / 573
-- precedent), so no readiness raise. Applied on Dev by Infra Migration Apply when every job table is idle (ADR 0017a).
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. One INSERT ... ON CONFLICT and one UPDATE of one row. lock_timeout 5s. Idempotent, one transaction,
-- self-registering.
--
-- Rollback (a NEW forward migration, after the readers are reverted): remove the new key's value rows, then the key.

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
{"key": "cis.ops.rewrite_run_parallel_tours", "app": "cis", "area": "ops", "label": "Tour rewrites: tours of one run at once", "description": "How many tours of one rewrite run (started on the Rewrite page) are rewritten at the same time, over all workers. The other tours of the run wait in the queue. Read at every claim, no deploy needed. All rewrites together never pass 6 at once, whatever this says. Rerun waves and Regenerate are not a run and do not use it. Read by shared/jobs/lanes.py.", "value_type": "int", "unit": "tours", "min_value": 1, "max_value": 6, "allowed_values": null, "default_value": 3, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many tours of one rewrite run are rewritten at the same time. The others wait their turn.", "raise": "A run finishes sooner; it makes more AI calls a minute and leaves less room for other people's runs and for waves.", "lower": "A run takes longer and leaves more room for other work. 1 is one tour after another.", "when": "Raise it before a large run when nothing else is going on; lower it when AI calls are slowed down or other jobs wait.", "example": "With 3, a run of 30 tours always has 3 in progress until the last ones."}, "vi": {"what": "Một lượt viết lại xử lý bao nhiêu tour cùng lúc. Các tour còn lại chờ tới lượt.", "raise": "Lượt chạy xong sớm hơn; gọi AI nhiều hơn mỗi phút và còn ít chỗ hơn cho lượt của người khác và cho các đợt chạy lại.", "lower": "Lượt chạy lâu hơn và để nhiều chỗ hơn cho việc khác. 1 là từng tour một.", "when": "Nâng lên trước một lượt lớn khi không có việc gì khác; hạ xuống khi lần gọi AI bị chậm lại hoặc job khác phải chờ.", "example": "Với 3, một lượt 30 tour luôn có 3 tour đang chạy cho tới những tour cuối."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

-- settings-edit:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted block)
CREATE TEMP TABLE IF NOT EXISTS m575_edit (key text PRIMARY KEY, doc jsonb NOT NULL) ON COMMIT DROP;
INSERT INTO m575_edit (key, doc)
SELECT e.doc ->> 'key', e.doc
  FROM jsonb_array_elements($edit$[
{"key": "cis.spend.rerun_wave_max_tours", "label": "Rerun wave or rewrite run: maximum tours", "description": "Tours one rerun wave may list (its expected set), and tours one run started on the Rewrite page may take. The API refuses more. The rerun runbook steps 3 tours, then at most 50, then a country.", "guide": {"en": {"what": "The most tours one rerun wave may list, and the most tours one run on the Rewrite page may take. Both rewrite their tours with paid calls, so this caps the size (and cost) of one start. The rerun runbook still steps up: 3 tours, then up to 50, then a country.", "raise": "Bigger waves and runs are allowed, for example a whole large country at once; one mistake reaches more tours.", "lower": "Waves and runs must stay smaller; a large country is split into several.", "when": "Change it when a planned wave or run is refused for its size (raise it), or to keep them small while a new writer version is being trialled (lower it).", "example": "With the default of 2,000 tours per wave or run."}, "vi": {"what": "Một đợt chạy lại (rerun wave) được liệt kê tối đa bao nhiêu tour, và một lượt chạy ở trang Viết lại được nhận tối đa bao nhiêu tour. Cả hai viết lại tour bằng lần gọi trả phí, nên số này chặn quy mô (và chi phí) một lần bắt đầu. Quy trình rerun vẫn đi từng bậc: 3 tour, rồi tới 50, rồi một nước.", "raise": "Cho phép đợt và lượt lớn hơn, ví dụ cả một nước lớn một lúc; một sai sót sẽ lan tới nhiều tour hơn.", "lower": "Đợt và lượt phải nhỏ hơn; một nước lớn phải chia thành nhiều lần.", "when": "Đổi khi một đợt hoặc một lượt dự định bị từ chối vì quá lớn (nâng lên), hoặc để giữ quy mô nhỏ trong lúc thử một phiên bản người viết mới (hạ xuống).", "example": "Với mặc định 2.000 tour mỗi đợt hoặc mỗi lượt."}}}
]$edit$::jsonb) AS e(doc)
ON CONFLICT (key) DO NOTHING;
-- settings-edit:end

UPDATE shared.setting_definition AS d
   SET label = e.doc ->> 'label', description = e.doc ->> 'description', guide = e.doc -> 'guide'
  FROM m575_edit AS e
 WHERE d.key = e.key
   AND (d.label IS DISTINCT FROM e.doc ->> 'label' OR d.description IS DISTINCT FROM e.doc ->> 'description'
        OR d.guide IS DISTINCT FROM e.doc -> 'guide');

DO $$
BEGIN
    IF (SELECT count(*) FROM shared.setting_definition
         WHERE key IN ('cis.ops.rewrite_run_parallel_tours', 'cis.spend.rerun_wave_max_tours')
           AND app = 'cis' AND enforced AND shared.setting_guide_complete(guide)) <> 2 THEN
        RAISE EXCEPTION 'migration 575: the two rewrite run settings are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('575', now(), 'AA-1305: the parallel limit of a tour rewrite run (cis.ops.rewrite_run_parallel_tours); '
                           'the wave size limit also holds for a run')
ON CONFLICT (version) DO NOTHING;

COMMIT;
