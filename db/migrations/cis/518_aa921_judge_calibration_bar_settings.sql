-- Migration 518: AA-921 (S302) — the writing-memory judge-calibration bar becomes three settings an administrator
-- edits in Platform > Settings, read by services/writing_memory/config.py (kappa_bar) for every R2 run and for the new
-- writing-memory R1 record (r2.py --run-kind r1 --calibrate-only; root ADR 0020 Note S302).
--
-- Why. The tech lead approved on 02/12/2026 (S302) that a writing-memory R1 record is a judge-only calibration run of
-- the pinned R2 eval judge that passes when the judge agrees with the writer's golden labels: kappa >= 0.6 on >= 10
-- labelled items with >= 3 pass and >= 3 fail labels. Those three numbers were module constants of config.py
-- (MIN_KAPPA, MIN_KAPPA_PAIRS, MIN_KAPPA_PER_LABEL, in the S279 settings-lint baseline). Tech lead S279: every
-- threshold is a value an administrator edits, never a code literal. The R1 verdict and the R2 judge_counts read the
-- same bar, so the three constants become these settings (the baseline entries go).
--
-- What:
--   1. Three rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py
--      into shared/settings/compiled_defaults.json in this PR), app cis, area quality, scope platform, no evidence,
--      no env override, enforced, impact high with maker_checker approval (they decide whether release evidence and
--      the R1 record count):
--        cis.writing_memory.judge_min_kappa            numeric kappa, 0.6-0.95, default 0.6
--        cis.writing_memory.judge_min_kappa_pairs      int items, 10-200, default 10
--        cis.writing_memory.judge_min_kappa_per_label  int items, 3-50, default 3
--      The floors are the old constants: an administrator can only make the bar stricter. The kappa floor 0.6 also
--      keeps the CIS 284 CHECK true (judge_counts IS NOT TRUE OR judge_kappa >= 0.6). Plain labels and EN + VI
--      operator guides ship on the seed rows (CIS 416 rule).
--   2. Register 518.
--
-- Behaviour on apply. None for running code: no value row is seeded, and the reader serves the compiled defaults
-- (0.6, 10, 3: the values of the old constants) until an administrator approves another value. No data changes.
-- DM-6.1: no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table.
-- Applied on Dev by Infra Migration Apply when the job tables are idle (ADR 0017a). No readiness raise: the reader
-- serves the compiled defaults while the rows are missing, so the code of the same PR may deploy first (the CIS 510
-- pattern: the settings lint refuses compiled keys without a reader, so a CIS seed ships with its reader).
--
-- Number. 518 (S302: 517 is another lane's, which ships first). If the owner main max + 1 differs at merge, renumber:
-- git grep '518_' and "'518'" (this file, shared/settings/compiled_defaults.json's _generated line,
-- docs/implementation-notes/AA-921.md, services/writing_memory/config.py).
--
-- Locks. One INSERT ... ON CONFLICT of three rows (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Re-runnable: ON CONFLICT DO NOTHING keeps the rows an earlier run wrote. One transaction,
-- self-registering.
--
-- Rollback (a new forward migration, after the code is reverted): DELETE the keys' value rows first, then the keys.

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
{"key": "cis.writing_memory.judge_min_kappa", "app": "cis", "area": "quality", "label": "Writing memory: judge agreement needed (kappa)", "description": "How closely the writing-memory eval judge must agree with the human golden labels of a writer (Cohen's kappa) before its verdicts count: an evaluation run of a release only stops on or passes with a judge that counts, and the writer's calibration record that unfreezes learning (rule mining, voice summaries, the first activation of a release with content) passes only at this agreement. 0.6 is the floor. Read by services/writing_memory/config.py.", "value_type": "numeric", "unit": "kappa", "min_value": 0.6, "max_value": 0.95, "allowed_values": null, "default_value": 0.6, "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "The agreement (Cohen's kappa) between the evaluation judge and the human labels of a writer's golden items that the judge must reach before its verdicts count. A writer's calibration record passes only at this agreement, and only then can learning change what that writer produces.", "raise": "Stricter: only a judge that agrees more closely with people counts. Fewer calibration records pass, so learning for a writer stays frozen longer and more evaluation runs end as information only.", "lower": "Not under 0.6 (the floor). Lower values would let a judge that often disagrees with people approve or stop releases.", "when": "Raise it when releases that passed evaluation are later found wrong by reviewers, or when the judge's misses show up in the per-group agreement report.", "example": "With the default of 0.6: a judge measured at 0.58 on a writer's labelled items does not count and that writer stays frozen; at 0.64 it counts."}, "vi": {"what": "Mức đồng thuận (Cohen's kappa) giữa giám khảo đánh giá và nhãn của người trên các mẫu golden của một writer mà giám khảo phải đạt thì phán quyết mới được tính. Bản ghi hiệu chuẩn của writer chỉ đạt ở mức này, và chỉ khi đó việc học mới được thay đổi đầu ra của writer.", "raise": "Chặt hơn: chỉ giám khảo đồng ý sát với người mới được tính. Ít bản ghi hiệu chuẩn đạt hơn, việc học của writer bị đóng băng lâu hơn và nhiều lượt đánh giá chỉ mang tính tham khảo.", "lower": "Không dưới 0,6 (mức sàn). Giá trị thấp hơn sẽ để một giám khảo hay bất đồng với người duyệt hoặc chặn bản phát hành.", "when": "Tăng khi bản phát hành đã qua đánh giá về sau bị người duyệt thấy sai, hoặc khi báo cáo đồng thuận theo nhóm cho thấy giám khảo bỏ sót.", "example": "Với mặc định 0,6: giám khảo đo được 0,58 trên các mẫu có nhãn của writer thì không được tính và writer vẫn bị đóng băng; đo được 0,64 thì được tính."}}},
{"key": "cis.writing_memory.judge_min_kappa_pairs", "app": "cis", "area": "quality", "label": "Writing memory: labelled items to measure the judge on", "description": "On how many of a writer's human-labelled golden items the eval judge's agreement must be measured before it can count; with fewer, an evaluation run is information only and a calibration record cannot pass (it is refused before any spend). 10 is the floor. Read by services/writing_memory/config.py.", "value_type": "int", "unit": "items", "min_value": 10, "max_value": 200, "allowed_values": null, "default_value": 10, "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "The number of labelled golden items of a writer the judge is scored on when its agreement with people is measured. The agreement only counts when it was measured on at least this many items.", "raise": "The agreement is measured on more items, so one item moves it less. A writer needs more labelled items in the golden set; until it has them its runs are refused before any spend.", "lower": "Not under 10 (the floor). Fewer items let one or two disagreements decide whether the judge counts.", "when": "Raise it once the golden set holds well over this many labelled items per writer and calibration results swing between runs.", "example": "With the default of 10: a writer with 9 labelled items cannot get a calibration record; with 12 it can."}, "vi": {"what": "Số mẫu golden có nhãn của một writer dùng để chấm giám khảo khi đo mức đồng thuận với người. Mức đồng thuận chỉ được tính khi đo trên ít nhất chừng này mẫu.", "raise": "Đo trên nhiều mẫu hơn nên một mẫu ít làm lệch kết quả hơn. Writer cần nhiều mẫu có nhãn hơn trong bộ golden; khi chưa đủ, lượt chạy bị từ chối trước khi tốn tiền.", "lower": "Không dưới 10 (mức sàn). Ít mẫu hơn thì một hai lần bất đồng đã quyết định giám khảo có được tính hay không.", "when": "Tăng khi bộ golden đã có nhiều hơn hẳn chừng này mẫu có nhãn cho mỗi writer và kết quả hiệu chuẩn dao động giữa các lượt.", "example": "Với mặc định 10: writer có 9 mẫu có nhãn thì chưa có bản ghi hiệu chuẩn được; có 12 mẫu thì được."}}},
{"key": "cis.writing_memory.judge_min_kappa_per_label", "app": "cis", "area": "quality", "label": "Writing memory: pass and fail labels needed among them", "description": "How many pass labels AND how many fail labels the labelled items must hold when the eval judge's agreement is measured. Without a few fail labels the judge was never shown to find a failure (a judge that passes everything agrees perfectly with an all-pass set). 3 is the floor. Read by services/writing_memory/config.py.", "value_type": "int", "unit": "items", "min_value": 3, "max_value": 50, "allowed_values": null, "default_value": 3, "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "The smallest number of pass labels and of fail labels among the labelled items the judge is measured on. Both kinds are needed: agreement on texts people passed says nothing about whether the judge catches texts people failed.", "raise": "The judge must prove itself on more failing and more passing texts; a writer needs more labelled items of each kind before its calibration can pass.", "lower": "Not under 3 (the floor). With one or two fail labels a single item decides whether the judge counts.", "when": "Raise it when the golden set holds plenty of both kinds per writer and the judge's catch rate on failing texts varies between runs.", "example": "With the default of 3: 12 labelled items with 10 pass and 2 fail labels cannot calibrate the judge; 9 pass and 3 fail can."}, "vi": {"what": "Số nhãn đạt và số nhãn không đạt tối thiểu trong các mẫu có nhãn dùng để đo giám khảo. Cần cả hai loại: đồng thuận trên các bài người cho đạt không nói được giám khảo có bắt được bài người đánh trượt hay không.", "raise": "Giám khảo phải chứng minh trên nhiều bài trượt và nhiều bài đạt hơn; writer cần nhiều mẫu có nhãn mỗi loại hơn trước khi hiệu chuẩn có thể đạt.", "lower": "Không dưới 3 (mức sàn). Chỉ một hai nhãn không đạt thì một mẫu duy nhất quyết định giám khảo có được tính hay không.", "when": "Tăng khi bộ golden đã có nhiều mẫu cả hai loại cho mỗi writer và tỷ lệ bắt bài trượt của giám khảo dao động giữa các lượt.", "example": "Với mặc định 3: 12 mẫu có nhãn gồm 10 đạt và 2 không đạt thì chưa hiệu chuẩn được; 9 đạt và 3 không đạt thì được."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('518', now(), 'AA-921: writing-memory judge-calibration bar (kappa, pairs, labels) as settings')
ON CONFLICT (version) DO NOTHING;

COMMIT;
