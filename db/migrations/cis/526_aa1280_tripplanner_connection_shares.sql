-- Migration 526: AA-1280 (S306; ecosystem audit S300 §7.1 item X1) -- TripPlanner gets its own share of each LLM
-- connection budget it calls, and its connection-share stop is on by default.
--
-- Why. TripPlanner spent inside the CIS remainder of every connection (CIS 456: no tripplanner row) and only logged a
-- reached share (setting tripplanner.spend.connection_share_enforce, default false, "log only first"). The audit
-- (R28, N-AI-6) found TripPlanner was the one app with no connection cap that stops it, while AA-1280 gives it a second
-- Bedrock account (acc1, beside acc3). Issue scope: "enforce connection caps fail closed with a TripPlanner cap row".
--
-- What.
--   1. One shared.llm_connection_budget row (app 'tripplanner', version 1) per connection TripPlanner can call that has
--      a total and no tripplanner row yet: kind bedrock AND (auth_mode task_role, or assume_role with account_id_env
--      BEDROCK_ACCT_PRIMARY (acc3) or BEDROCK_ACCT_PAYER (acc1)) -- the connections AA-TripPlanner-Web's gateway holds
--      credentials for (backend/shared/bedrock_satellite.py TARGETS). Read at apply time, no connection key written.
--      Share = SEED_USD (5 USD a month, the CRM's acc1 share of S285 for the same kind of low-volume app), an admin
--      value from then on (AI gateway > Budgets, audited, versioned; a later edit is a new version). A connection is
--      skipped (NOTICE) when the CIS remainder after the share would fall below what CIS has already spent on it this
--      UTC month (shared.llm_call_log, account = the connection, NULL / 'cis' app): the seed never stops CIS. One
--      INSERT statement: CIS 455's apply trigger checks the shares against each total and writes the lower CIS remainder
--      to llm_provider_connection.monthly_budget_usd (the CIS gateway's number) in the same transaction.
--   2. The block between "settings-edit:begin" and "settings-edit:end" (read by scripts/settings/gen_compiled_defaults.py
--      into shared/settings/compiled_defaults.json, regenerated in this PR; the seed-parity test keeps them equal):
--        tripplanner.spend.connection_share_enforce  default_value false -> true; description and guide (EN + VI)
--        say on by default and that an unreadable share stops TripPlanner (fail closed, AA-TripPlanner-Web
--        connection_share.py). Bounds, approval (maker-checker), impact, scope do not change. An approved platform
--        value row of the key, if an admin wrote one, still wins over the default (NOTICE below; the live step checks).
--   3. Post-checks: the edit holds; every seeded row is in force; no connection's shares exceed its total (the trigger's
--      rule, checked again so a later change to the trigger cannot pass this file silently).
--   4. Register 526.
--
-- Behaviour on apply. TripPlanner reads its rows through catalog.v_llm_connection_cap_v2 (CIS 456, cached 20 s) and the
-- setting through catalog.v_app_settings_v1 (cached 25 s): from then on its spend on each seeded connection counts
-- against its own 5 USD (in_cis_pool false) and, under the dev spend rules, a reached share leaves the connection out
-- of its route. TripPlanner's Dev spend is a few cents a month, so nothing stops today. CIS loses 5 USD of remainder on
-- each seeded connection (the guard above keeps it above CIS's month-to-date spend). The CRM is not touched (its share
-- and copy over crm.ops.v1 stay as they are).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table
-- (its trigger UPDATEs shared.llm_provider_connection) and UPDATEs of an existing definition row. No readiness raise.
-- MIG-4 deviation, the CIS 424 / 427 / 460 precedent: this file ships in ONE PR with the regenerated
-- compiled_defaults.json and the tests (the seed-parity test binds the block, the generator and the JSON together).
-- No CIS code reads the change; the AA-TripPlanner-Web PR of AA-1280 ships after this file is applied. On Dev, Infra
-- Migration Apply once every job table is idle (root ADR 0017a). DM-6.1: no personal data. DM-7.1: no new table.
--
-- Number. 525 is taken by this wave's other CIS migration (AA-1281), so this is 526 (one migration-only batch, cis
-- 525-526). If the owner main max + 1 differs at merge, renumber: git grep '526_' and '526' in this file,
-- tests/integration/test_aa1280_migration_526.py, compiled_defaults.json's _generated line and
-- docs/implementation-notes/AA-1280.md.
--
-- Locks. One INSERT into shared.llm_connection_budget (a handful of rows), the trigger's row UPDATEs of
-- shared.llm_provider_connection (row locks, at most one per seeded connection), one UPDATE of a definition row.
-- lock_timeout 5s, statement_timeout 1min. Re-runnable (the Integration Tests replay every file): a connection that
-- already has a tripplanner row is skipped, the UPDATE skips an equal row.
--
-- Preflight (read-only, as cis_app; expected: one row per Bedrock connection TripPlanner calls, tp_rows 0):
--   SELECT c.connection_key, c.auth_mode, c.account_id_env, c.monthly_budget_usd,
--          (SELECT budget_usd FROM shared.llm_connection_budget_current b
--            WHERE b.connection_key = c.connection_key AND b.app IS NULL) AS total_usd,
--          (SELECT count(*) FROM shared.llm_connection_budget_current b
--            WHERE b.connection_key = c.connection_key AND b.app = 'tripplanner') AS tp_rows
--     FROM shared.llm_provider_connection c WHERE c.kind = 'bedrock' ORDER BY 1;
--
-- Rollback (a new forward migration): INSERT a new version of each tripplanner row with budget_usd NULL (no share:
-- TripPlanner back in the CIS pool; the trigger restores the CIS remainder), and a settings-edit back to false.

BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $pre$
BEGIN
    -- The objects, not the registration of 456: the conftest replay runs only 456's settings block, unregistered.
    IF to_regclass('shared.llm_connection_budget_current') IS NULL THEN
        RAISE EXCEPTION 'migration 526: apply 455 (the connection budget rows) first';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.setting_definition WHERE key = 'tripplanner.spend.connection_share_enforce') THEN
        RAISE EXCEPTION 'migration 526: setting tripplanner.spend.connection_share_enforce missing (CIS 456)';
    END IF;
END
$pre$;

-- ── 1. TripPlanner's share per connection it calls ──────────────────────────────────────────────────────────────
-- IF NOT EXISTS + ON CONFLICT DO NOTHING: a second run in one transaction (the re-run test) keeps the first run's rows
-- and the guarded INSERT below adds nothing (no DROP: the runner lint reads any DROP TABLE as destructive).
CREATE TEMP TABLE IF NOT EXISTS m526_share (
    connection_key text PRIMARY KEY,
    total_usd      numeric,
    shares_usd     numeric NOT NULL,
    cis_spent_usd  numeric NOT NULL,
    share_usd      numeric NOT NULL,
    seeded         boolean NOT NULL
) ON COMMIT DROP;
INSERT INTO m526_share (connection_key, total_usd, shares_usd, cis_spent_usd, share_usd, seeded)
WITH seed AS (
    SELECT 5.00::numeric AS usd           -- SEED_USD: the first value of an admin-edited row (AI gateway > Budgets)
), conn AS (
    SELECT c.connection_key,
           (SELECT b.budget_usd FROM shared.llm_connection_budget_current b
             WHERE b.connection_key = c.connection_key AND b.app IS NULL) AS total_usd,
           (SELECT coalesce(sum(b.budget_usd), 0) FROM shared.llm_connection_budget_current b
             WHERE b.connection_key = c.connection_key AND b.app IS NOT NULL) AS shares_usd,
           (SELECT coalesce(sum(l.cost_usd), 0) FROM shared.llm_call_log l
             WHERE l.account = c.connection_key AND coalesce(l.app, 'cis') = 'cis'
               AND l.created_at >= date_trunc('month', now() AT TIME ZONE 'utc') AT TIME ZONE 'utc') AS cis_spent_usd
      FROM shared.llm_provider_connection c
     WHERE c.kind = 'bedrock'
       AND (c.auth_mode = 'task_role'
            OR (c.auth_mode = 'assume_role' AND c.account_id_env IN ('BEDROCK_ACCT_PRIMARY', 'BEDROCK_ACCT_PAYER')))
       AND NOT EXISTS (SELECT 1 FROM shared.llm_connection_budget b
                        WHERE b.connection_key = c.connection_key AND b.app = 'tripplanner')
)
SELECT conn.connection_key, conn.total_usd, conn.shares_usd, conn.cis_spent_usd, seed.usd AS share_usd,
       coalesce(conn.total_usd IS NOT NULL
                AND conn.total_usd - conn.shares_usd - seed.usd >= conn.cis_spent_usd, false) AS seeded
  FROM conn CROSS JOIN seed
ON CONFLICT (connection_key) DO NOTHING;

DO $notice$
DECLARE
    r record;
BEGIN
    FOR r IN SELECT * FROM m526_share ORDER BY connection_key LOOP
        IF r.seeded THEN
            RAISE NOTICE 'migration 526: %: tripplanner share % USD; CIS remainder % -> % USD (CIS spent % USD this month)',
                r.connection_key, r.share_usd, r.total_usd - r.shares_usd, r.total_usd - r.shares_usd - r.share_usd,
                round(r.cis_spent_usd, 2);
        ELSIF r.total_usd IS NULL THEN
            RAISE NOTICE 'migration 526: %: no total on AI gateway > Budgets, no share seeded', r.connection_key;
        ELSE
            RAISE NOTICE 'migration 526: %: skipped, the CIS remainder % USD minus % USD would be below its spend % USD',
                r.connection_key, r.total_usd - r.shares_usd, r.share_usd, round(r.cis_spent_usd, 2);
        END IF;
    END LOOP;
END
$notice$;

INSERT INTO shared.llm_connection_budget (connection_key, app, budget_usd, version, reason, actor)
SELECT s.connection_key, 'tripplanner', s.share_usd, 1,
       'AA-1280: TripPlanner gets its own share of the connection budget (seed, edit on AI gateway > Budgets)',
       'migration-526-aa1280'
  FROM m526_share s
 WHERE s.seeded
   AND NOT EXISTS (SELECT 1 FROM shared.llm_connection_budget b
                    WHERE b.connection_key = s.connection_key AND b.app = 'tripplanner')
 ORDER BY s.connection_key;

-- ── 2. The stop is on by default ────────────────────────────────────────────────────────────────────────────────
-- settings-edit:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted block)
CREATE TEMP TABLE IF NOT EXISTS m526_edit (key text PRIMARY KEY, doc jsonb NOT NULL) ON COMMIT DROP;
INSERT INTO m526_edit (key, doc)
SELECT e.doc ->> 'key', e.doc
  FROM jsonb_array_elements($edit$[
{"key": "tripplanner.spend.connection_share_enforce", "default_value": true, "description": "Whether TripPlanner stops using a model connection once its own monthly share of that connection's budget is used up (AI gateway > Budgets; when TripPlanner has no share there, the CIS remainder it is counted in). true (the default) = under tripplanner.spend.environment dev the connection is left out of the route and the next one answers, and when TripPlanner cannot read its shares every connection is left out (fail closed: no AI answer until the read works again); under prod a reached share only alerts. false = log only: TripPlanner writes a log line and goes on. Read by AA-TripPlanner-Web backend/shared/connection_share.py through catalog.v_app_settings_v1 and catalog.v_llm_connection_cap_v2.", "guide": {"en": {"what": "Whether TripPlanner stops calling a model connection when its own monthly share of that connection's budget is used up. On (the default), it moves to the next connection of the route, and if it cannot read its shares at all it makes no AI call; off, TripPlanner only logs it.", "raise": "On (the default, the stricter choice): TripPlanner can never spend past its share, so the connection's total holds for every app; a planner may get a slower or simpler model, or none, near the month end or while the shares cannot be read.", "lower": "Off (log only): TripPlanner keeps calling past its share and the connection's total can be exceeded by what TripPlanner spends above it.", "when": "Keep it on. Switch it off only for a short time when a share was set too low and the planner must answer before the share is raised on AI gateway > Budgets.", "example": "TripPlanner has 5 USD of acc3 and spent 5 USD this month. With the default on: the next planner request goes to the next connection of the route. Switched off: it still goes to acc3 and a log line says the share is used up."}, "vi": {"what": "TripPlanner có ngừng gọi một kết nối model khi đã dùng hết phần ngân sách tháng của mình trên kết nối đó hay không. Bật (mặc định) thì chuyển sang kết nối kế tiếp của route, và nếu không đọc được phần ngân sách thì không gọi AI; tắt thì TripPlanner chỉ ghi log.", "raise": "Bật (mặc định, lựa chọn chặt hơn): TripPlanner không bao giờ tiêu vượt phần của mình, nên tổng của kết nối giữ được cho mọi app; gần cuối tháng hoặc khi không đọc được phần ngân sách, trang lập kế hoạch có thể dùng model chậm hơn, đơn giản hơn, hoặc không có AI.", "lower": "Tắt (chỉ ghi log): TripPlanner vẫn gọi tiếp khi vượt phần của mình và tổng của kết nối có thể bị vượt đúng bằng phần TripPlanner tiêu thêm.", "when": "Giữ bật. Chỉ tắt trong thời gian ngắn khi một phần ngân sách đặt quá thấp và trang lập kế hoạch cần trả lời trước khi phần đó được nâng ở AI gateway > Budgets.", "example": "TripPlanner có 5 USD trên acc3 và tháng này đã tiêu 5 USD. Với mặc định bật: yêu cầu lập kế hoạch tiếp theo đi sang kết nối kế tiếp của route. Khi tắt: yêu cầu vẫn đi acc3 và log ghi phần đã hết."}}}
]$edit$::jsonb) AS e (doc)
ON CONFLICT (key) DO UPDATE SET doc = EXCLUDED.doc;
-- settings-edit:end

UPDATE shared.setting_definition AS d
   SET default_value = CASE WHEN e.doc ? 'default_value' THEN e.doc -> 'default_value' ELSE d.default_value END,
       description   = CASE WHEN e.doc ? 'description' THEN e.doc ->> 'description' ELSE d.description END,
       guide         = CASE WHEN e.doc ? 'guide' THEN e.doc -> 'guide' ELSE d.guide END
  FROM m526_edit AS e
 WHERE d.key = e.key
   AND (d.default_value IS DISTINCT FROM CASE WHEN e.doc ? 'default_value' THEN e.doc -> 'default_value'
                                              ELSE d.default_value END
        OR d.description IS DISTINCT FROM CASE WHEN e.doc ? 'description' THEN e.doc ->> 'description'
                                               ELSE d.description END
        OR d.guide IS DISTINCT FROM CASE WHEN e.doc ? 'guide' THEN e.doc -> 'guide' ELSE d.guide END);

-- ── 3. Post-checks ──────────────────────────────────────────────────────────────────────────────────────────────
DO $check$
DECLARE
    missing text;
    over    text;
    pinned  text;
BEGIN
    SELECT string_agg(e.key, ', ' ORDER BY e.key) INTO missing
      FROM m526_edit AS e
     WHERE NOT EXISTS (
           SELECT 1 FROM shared.setting_definition AS d
            WHERE d.key = e.key AND d.default_value = e.doc -> 'default_value' AND d.guide = e.doc -> 'guide'
              AND d.description = e.doc ->> 'description');
    IF missing IS NOT NULL THEN
        RAISE EXCEPTION 'migration 526: no definition or not edited: %', missing;
    END IF;
    SELECT string_agg(s.connection_key, ', ' ORDER BY s.connection_key) INTO missing
      FROM m526_share s
     WHERE s.seeded
       AND NOT EXISTS (SELECT 1 FROM shared.llm_connection_budget_current b
                        WHERE b.connection_key = s.connection_key AND b.app = 'tripplanner'
                          AND b.budget_usd = s.share_usd);
    IF missing IS NOT NULL THEN
        RAISE EXCEPTION 'migration 526: tripplanner share not in force on: %', missing;
    END IF;
    SELECT string_agg(t.connection_key, ', ' ORDER BY t.connection_key) INTO over
      FROM shared.llm_connection_budget_current t
     WHERE t.app IS NULL
       AND (SELECT coalesce(sum(a.budget_usd), 0) FROM shared.llm_connection_budget_current a
             WHERE a.connection_key = t.connection_key AND a.app IS NOT NULL) > t.budget_usd;
    IF over IS NOT NULL THEN
        RAISE EXCEPTION 'migration 526: app shares above the total on: %', over;
    END IF;
    SELECT string_agg(v.value::text, ', ') INTO pinned
      FROM shared.setting_value v
     WHERE v.key = 'tripplanner.spend.connection_share_enforce' AND v.tenant_id IS NULL AND v.status = 'approved';
    IF pinned IS NOT NULL THEN
        RAISE NOTICE 'migration 526: an approved platform value of tripplanner.spend.connection_share_enforce exists '
                     '(%), it wins over the new default', pinned;
    END IF;
END
$check$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('526', now(), 'AA-1280: TripPlanner connection budget shares (seed 5 USD) + connection_share_enforce default on')
ON CONFLICT (version) DO NOTHING;

COMMIT;
