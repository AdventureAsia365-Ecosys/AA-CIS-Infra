-- Migration 546: AA-1415 phase 2 (S313; tech lead 15/12/2026 "the data is there, we have not loaded it into the system
-- yet") — the four policy values of the multi-tab Upload and of the sheet backfill, seeded in the platform settings
-- registry (CIS 407; tech lead S279: every threshold is a setting on Platform › Settings, never a code literal).
--
-- Why. The AA-1415 code PR reads every tab of an uploaded workbook, finds the header row in the first rows of a tab,
-- asks the LLM column mapper only below a share of known column names, and fills the empty source fields of CIS tours
-- from the reconciled supplier sheets (the sheet backfill). How far down a tab the header is searched, the share below
-- which the AI guesses, the match score a backfill pair needs and how many tours one backfill request may carry are
-- limits; each is a setting. They were first seeded in 545; a settings seed ships with the code that reads it (root
-- tools/github/migration_only.py, GRD-18: the Settings Lint reads a seeded key without its reader as a dead setting),
-- so they moved here, next to their readers (the CIS 541 / 542 split).
--
-- What:
--   1. Four rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py
--      into shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, single
--      approval, no evidence, no env override, enforced (services/ingestion/policy.py names the keys, the
--      settings-lint reader check):
--        cis.content.upload.header_scan_rows        int 1-50, default 10 (rows at the top of a tab searched for the
--                                                   header row; before, only rows 1 and 2)
--        cis.content.upload.llm_column_map_min_pct  pct 0-100, default 30 (below this share of a tour tab's columns
--                                                   matching the known names, the column mapper asks the LLM; the
--                                                   0.3 the code had)
--        cis.content.sheet_backfill.min_match_score numeric 0.5-1, default 0.95 (the reconcile score a sheet tour and a
--                                                   CIS tour need before the backfill fills empty fields; the "high"
--                                                   score of tools/content/sheets_reconcile.py)
--        cis.content.sheet_backfill.max_items       int 1-1000, default 200 (the most tours one backfill request may
--                                                   carry; a larger body is refused with 422 before any read or
--                                                   write, so one call never locks the whole catalogue; 473 matched
--                                                   tours in all, at most 125 in one country)
--      Each seed row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the four rows, and register 546.
--
-- Behaviour on apply. None for running code: the readers ship with this file in the AA-1415 code PR and serve the
-- compiled defaults (10, 30, 0.95, 200) until the rows exist; an administrator's value applies once the rows are here.
-- No data changes. DM-6.1: no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table
-- and a DO post-check, which the expand lint of AA-CIS-Infra db/run_migration.py refuses ("writes rows of a table this
-- file does not create (config and routing rows included: contract)"; "DO blocks ... drop the expand header").
-- Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a). Shipped WITH its readers in
-- the AA-1415 code PR (CIS 458 / 539 / 540 / 542 pattern of a settings seed: the readers fall back to the compiled
-- defaults, so no readiness raise to 546; readiness requires 545, the migration-only PR applied first under MIG-4).
--
-- Number. 546 on 15/12/2026: CIS main max is 544 (AA-1413), 545 is the AA-1415 migration-only PR. If the owner main
-- max + 1 differs at merge, renumber with tools/github/mig_number.py: git grep '546_' and "'546'" (this file,
-- compiled_defaults.json's _generated line, services/ingestion/policy.py, docs/implementation-notes/AA-1415.md,
-- tests/integration/test_aa1415_migration_546.py, tests/unit/test_aa1415_upload_policy.py).
--
-- Locks. One INSERT ... ON CONFLICT of four rows (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the readers are reverted): remove the four keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 546: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 546: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.content.upload.header_scan_rows", "app": "cis", "area": "content", "label": "Upload: rows searched for the header", "description": "How many rows at the top of each tab of an uploaded workbook the Upload searches for the header row (the row with the most known column names, such as NAME, ITINERARIES or PRICE). A tab whose header sits lower than this is listed as a tab without a header and imports nothing. Read by services/ingestion/excel_parser.py through services/ingestion/policy.py.", "value_type": "int", "unit": "rows", "min_value": 1, "max_value": 50, "allowed_values": null, "default_value": 10, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How far down each tab the Upload looks for the row of column names.", "raise": "Tabs with a title block, notes or an empty band above the column names are still read.", "lower": "The Upload only accepts tabs whose column names are near the top; a lower header row makes the tab show as having no header.", "when": "Raise it when the Upload preview lists a tour tab as having no header because its column names sit lower down.", "example": "With the default of 10, a tab with a two-line title and the column names on row 3 is read normally."}, "vi": {"what": "Upload dò xuống bao nhiêu dòng đầu của mỗi tab để tìm dòng tên cột.", "raise": "Tab có khối tiêu đề, ghi chú hay dải trống phía trên dòng tên cột vẫn được đọc.", "lower": "Upload chỉ nhận tab có dòng tên cột ở gần đầu; tab có dòng tên cột thấp hơn hiện là không có tiêu đề.", "when": "Tăng khi bản xem trước của Upload báo một tab tour không có tiêu đề vì dòng tên cột nằm thấp hơn.", "example": "Với mặc định 10, một tab có tiêu đề hai dòng và tên cột ở dòng 3 được đọc bình thường."}}},
{"key": "cis.content.upload.llm_column_map_min_pct", "app": "cis", "area": "content", "label": "Upload: known columns before the AI guesses", "description": "The share of a tour tab's columns that must match the known column names (NAME, SUMMARY, ITINERARIES, PRICE and their spellings) for the Upload to map the columns itself. Below it, the column mapper asks the AI model to guess the columns (a paid call on the a0_column_map stage, logged in the LLM call log). Only tabs read as tours, or a file with one tab, can reach the AI: supplier, price and reference tabs never do. Read by shared/llm_client/column_mapper.py through services/ingestion/policy.py.", "value_type": "pct", "unit": "%", "min_value": 0, "max_value": 100, "allowed_values": null, "default_value": 30, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many of a tab's column names the Upload must recognise before it stops asking the AI to guess them.", "raise": "The AI is asked more often, for tabs with many unusual column names; each guess is a small paid call.", "lower": "The AI is asked less often; columns the Upload does not know are listed as not imported instead.", "when": "Lower it to 0 to never call the AI; raise it if supplier files with unusual headings keep losing columns.", "example": "With the default of 30, a tab of 10 columns where 2 names are known (20%) asks the AI, and one with 4 known names does not."}, "vi": {"what": "Upload phải nhận ra bao nhiêu phần tên cột của một tab thì mới thôi nhờ AI đoán cột.", "raise": "AI được hỏi nhiều hơn, cho tab có nhiều tên cột lạ; mỗi lần đoán là một lượt gọi nhỏ có trả phí.", "lower": "AI được hỏi ít hơn; cột Upload không biết được liệt kê là không nhập.", "when": "Giảm về 0 để không bao giờ gọi AI; tăng nếu file nhà cung cấp có tiêu đề lạ cứ bị mất cột.", "example": "Với mặc định 30, một tab 10 cột có 2 tên quen (20%) sẽ hỏi AI, còn tab có 4 tên quen thì không."}}},
{"key": "cis.content.sheet_backfill.min_match_score", "app": "cis", "area": "content", "label": "Sheet backfill: match score needed", "description": "The lowest reconcile score (0.5 to 1) a supplier sheet tour and a CIS tour need before the sheet backfill fills the CIS tour's empty source fields (summary, highlights, inclusions, exclusions, price text, group size, best time to go, activities, links, SKU, duration) from the sheet. Pairs below it are listed as low confidence for the content staff and nothing is written. A field CIS already holds is never overwritten. The score comes with the backfill request (the reconcile file's) and is not recomputed, so this setting keeps the file's low-confidence pairs out; each written tour's audit row records the score and this value. Read by services/ingestion/sheet_backfill.py through services/ingestion/policy.py.", "value_type": "numeric", "unit": "score", "min_value": 0.5, "max_value": 1, "allowed_values": null, "default_value": 0.95, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How sure the match between a sheet tour and a CIS tour must be before empty CIS fields are filled from the sheet.", "raise": "Only near-identical pairs are filled; more pairs are left for the content staff to check by hand.", "lower": "Pairs with a looser match (a shortened title, a different day count) are filled too; a wrong pair would get another tour's text in its empty fields.", "when": "Keep the default unless the backfill dry run lists many correct pairs as low confidence.", "example": "With the default of 0.95, a pair whose titles match exactly is filled, while a pair matched only on the first words of the title is listed for review."}, "vi": {"what": "Cặp tour sheet và tour CIS phải khớp chắc chắn đến mức nào thì trường trống của CIS mới được điền từ sheet.", "raise": "Chỉ cặp gần như giống hệt mới được điền; nhiều cặp hơn để nhân viên content kiểm tay.", "lower": "Cặp khớp lỏng hơn (tên bị cắt, số ngày khác) cũng được điền; cặp sai sẽ nhận chữ của tour khác vào trường trống.", "when": "Giữ mặc định, trừ khi bản chạy thử của backfill liệt kê nhiều cặp đúng là tin cậy thấp.", "example": "Với mặc định 0,95, cặp có tên khớp hệt được điền, còn cặp chỉ khớp mấy chữ đầu của tên được đưa ra để xem lại."}}},
{"key": "cis.content.sheet_backfill.max_items", "app": "cis", "area": "content", "label": "Sheet backfill: tours per request", "description": "The most tours one sheet backfill request may carry (dry run or apply). A larger request is refused before anything is read or written, so one call cannot lock and rewrite the whole catalogue or run past the request time limit; the content staff send one request per country or split the file. Read by api/routers/admin_pipeline/sheet_backfill.py through services/ingestion/policy.py.", "value_type": "int", "unit": "tours", "min_value": 1, "max_value": 1000, "allowed_values": null, "default_value": 200, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many tours one sheet backfill request may fill or check at a time.", "raise": "Bigger files go through in one request; each request locks and writes more tours and takes longer, and a very long one can time out partway.", "lower": "Each request is short and touches few tours; a big reconcile file has to be sent in more pieces.", "when": "Keep the default unless a single country's file has more tours than this and splitting it is a burden.", "example": "With the default of 200, a request with the 125 matched tours of one country is accepted, and a request with every country's 473 tours is refused until it is split."}, "vi": {"what": "Một lượt gửi sheet backfill được điền hoặc kiểm tối đa bao nhiêu tour.", "raise": "File lớn hơn đi qua trong một lượt; mỗi lượt khoá và ghi nhiều tour hơn, chạy lâu hơn, và lượt quá dài có thể hết thời gian giữa chừng.", "lower": "Mỗi lượt ngắn và đụng ít tour; file đối chiếu lớn phải gửi thành nhiều phần hơn.", "when": "Giữ mặc định, trừ khi file của một nước có nhiều tour hơn mức này và việc chia nhỏ gây phiền.", "example": "Với mặc định 200, lượt gửi 125 tour đã khớp của một nước được nhận, còn lượt gửi cả 473 tour của mọi nước bị từ chối tới khi chia nhỏ."}}}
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
         WHERE key IN ('cis.content.upload.header_scan_rows', 'cis.content.upload.llm_column_map_min_pct',
                       'cis.content.sheet_backfill.min_match_score', 'cis.content.sheet_backfill.max_items')
           AND app = 'cis' AND area = 'content' AND approval = 'single' AND enforced
           AND shared.setting_guide_complete(guide)) <> 4 THEN
        RAISE EXCEPTION 'migration 546: the four Upload / sheet backfill settings are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('546', now(), 'AA-1415: Upload header rows, AI column guess share, sheet backfill match score and tours per '
                      'request settings (cis.content.upload.*, cis.content.sheet_backfill.*)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
