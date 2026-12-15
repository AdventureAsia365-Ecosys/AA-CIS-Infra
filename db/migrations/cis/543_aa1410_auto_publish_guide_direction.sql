-- Migration 543: AA-1410 (S313 live finding of the S312 check) — the operator's guide of the automatic publishing switch
-- of a custom staff role's rewrites (cis.content.s1.custom_role_auto_publish) reads the right way round.
--
-- Why. For a choice (enum) setting Platform > Settings shows the guide's ``raise`` part under "The stricter choice" and
-- its ``lower`` part under "The looser choice" (frontend app/admin/platform/settings/messages.ts; rule in
-- docs/context/data-places-settings.md: "a choice: the stricter / the looser choice, and the text agrees with that
-- heading"). CIS 538 wrote the switch's guide the other way: "Moving toward on lets clean rewrites go live ..." sat
-- under "The stricter choice" and "Off keeps every rewrite waiting ..." under "The looser choice", so an administrator
-- read the risky direction as the strict one (S312 live check, docs/audits/2026-12-12-S312-session/aa-1410/ of the root
-- repo, settings-switch-dialog-en-desktop.png).
--
-- What:
--   1. The block between "settings-edit:begin" and "settings-edit:end" (read by scripts/settings/gen_compiled_defaults.py
--      into shared/settings/compiled_defaults.json, regenerated in this PR; the seed-parity test keeps them equal):
--      the EN and VI guide of the one key, ``raise`` = off (the stricter choice), ``lower`` = on (the looser choice),
--      and the example worded "With the default of ..." (rule above). Label, description, value type, allowed values,
--      default, approval and enforcement stay.
--   2. A post-check (the row holds the new guide, complete), and register 543.
--
-- Behaviour on apply. None for running code: the reader and the admin page serve the compiled defaults (regenerated
-- from this block in the same PR); the table row follows. No value row changes.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): an UPDATE of an existing config row and DO
-- blocks. No readiness raise. MIG-4 deviation, the CIS 424 / 427 / 460 / 468 / 499 precedent: this file ships in ONE
-- PR with the regenerated compiled_defaults.json, because the seed-parity test binds this block, the generator and
-- compiled_defaults.json together (either half alone is red); no code reads the guide text. On Dev, Infra Migration
-- Apply once every job table is idle (root ADR 0017a). DM-6.1: no personal data (definition text). DM-7.1: no new
-- table.
--
-- Number. 542 (AA-1413 photo sync settings) is the newest CIS migration on main (15/12/2026); this file was 542 until
-- that one merged first. If the owner main max + 1 differs at merge, renumber: git grep '543_' and "'543'" (this file,
-- compiled_defaults.json's _generated line, docs/implementation-notes/AA-1410.md,
-- tests/integration/test_aa1410_migration_543.py).
--
-- Locks. One UPDATE of one row of shared.setting_definition, a small table read by no hot path; the definition guard
-- trigger (CIS 407) allows the file's role, cis_owner. lock_timeout 5s. Re-runnable (the Integration Tests replay
-- every file): the UPDATE skips an equal row.
--
-- Rollback (a new forward migration): the previous guide is in 538; nothing reads the text but the admin pages.

BEGIN;
SET LOCAL lock_timeout = '5s';

-- settings-edit:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted block)
CREATE TEMP TABLE IF NOT EXISTS m543_edit (key text PRIMARY KEY, doc jsonb NOT NULL) ON COMMIT DROP;
INSERT INTO m543_edit (key, doc)
SELECT e.doc ->> 'key', e.doc
  FROM jsonb_array_elements($edit$[
{"key": "cis.content.s1.custom_role_auto_publish", "guide": {"en": {"what": "Whether a tour rewrite started by a custom staff role, such as the content writer, may go live without an approver when it passed every check. With the default (shadow) it always waits for an approver; shadow only marks the rewrites that would have gone live.", "raise": "Off, the stricter choice, keeps every rewrite waiting for an approver and stops marking the ones that would have gone live. Moving toward off takes effect on your own approval.", "lower": "On, the looser choice, lets clean rewrites go live without waiting, but nobody reads them first. On stays locked until the business owner signs it off and the checks behind it are done; moving toward on needs a second administrator.", "when": "Keep shadow while the business owner approves tour content; use the marks to see how often the checks agree with the approvers before anyone proposes on.", "example": "With the default of shadow, a clean rewrite waits in the Review Queue marked as would have published; with off, it waits with no mark."}, "vi": {"what": "Một lượt viết lại tour do vai trò nhân viên tuỳ chỉnh (ví dụ người viết nội dung) bắt đầu có được lên bán mà không cần người duyệt khi đã qua mọi kiểm tra hay không. Với mặc định (shadow) nó luôn chờ người duyệt; shadow chỉ đánh dấu những lượt lẽ ra đã lên bán.", "raise": "Off, lựa chọn chặt hơn, giữ mọi lượt viết lại chờ người duyệt và không đánh dấu những lượt lẽ ra đã lên bán nữa. Chuyển về phía off có hiệu lực khi chính bạn duyệt.", "lower": "On, lựa chọn nới hơn, cho phép lượt viết lại sạch lên bán không phải chờ, nhưng không ai đọc trước. On bị khoá tới khi chủ doanh nghiệp ký duyệt và các kiểm tra đi kèm đã xong; chuyển về phía on cần một quản trị viên thứ hai.", "when": "Giữ shadow trong khi chủ doanh nghiệp còn duyệt nội dung tour; dùng các dấu để xem kiểm tra tự động đồng ý với người duyệt thường xuyên tới đâu trước khi ai đó đề xuất on.", "example": "Với mặc định shadow, một lượt viết lại sạch chờ trong Review Queue kèm dấu lẽ ra đã lên bán; với off, nó chờ mà không có dấu."}}}
]$edit$::jsonb) AS e(doc)
ON CONFLICT (key) DO NOTHING;
-- settings-edit:end

UPDATE shared.setting_definition AS d
   SET guide = e.doc -> 'guide'
  FROM m543_edit AS e
 WHERE d.key = e.key
   AND d.guide IS DISTINCT FROM e.doc -> 'guide';

-- Post-check: the switch holds the new guide, complete in both languages.
DO $check$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM shared.setting_definition AS d JOIN m543_edit AS e ON e.key = d.key
                    WHERE d.guide = e.doc -> 'guide' AND shared.setting_guide_complete(d.guide)) THEN
        RAISE EXCEPTION 'CIS 543: cis.content.s1.custom_role_auto_publish does not hold the new guide (apply 538 first)';
    END IF;
END
$check$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('543', now(), 'AA-1410: the automatic publishing switch guide reads off as the stricter choice')
ON CONFLICT (version) DO NOTHING;

COMMIT;
