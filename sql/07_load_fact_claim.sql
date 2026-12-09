-- ═══════════════════════════════════════════════════════════════
-- 07_load_fact_claim.sql — incremental, idempotent load of dw.fact_claim (header grain)
--
-- * High-water mark on oltp.claims.processed_date (stored in dw.etl_control).
--   The upper bound is frozen BEFORE loading so claims processed during the run
--   are picked up next time. Pending claims (processed_date NULL) are never loaded.
-- * SCD-aware lookups: member and provider VERSION valid on the service date
--   (natural key + service_date BETWEEN effective_start AND effective_end).
-- * Claims whose member or provider version cannot be found go to
--   dw.etl_dead_letter — the pipeline does NOT fail.
-- * ON CONFLICT (claim_id) DO UPDATE: re-adjudicated claims are updated, never duplicated.
-- The DO block is one transaction: dead-letter + load + HWM advance are atomic.
-- Run AFTER the dimension loads (03–06).
-- ═══════════════════════════════════════════════════════════════

DO $$
DECLARE
    v_hwm      TIMESTAMP;
    v_new_hwm  TIMESTAMP;
    v_staged   BIGINT;
    v_dead     BIGINT;
    v_rows     BIGINT;
BEGIN
    SELECT high_water_mark INTO v_hwm FROM dw.etl_control WHERE table_name = 'fact_claim';

    SELECT MAX(processed_date) INTO v_new_hwm
    FROM oltp.claims
    WHERE processed_date > v_hwm;

    RAISE NOTICE 'fact_claim: loading processed_date in (%, %]', v_hwm, v_new_hwm;

    IF v_new_hwm IS NULL THEN
        RAISE NOTICE 'fact_claim: nothing new to load.';
        RETURN;
    END IF;

    -- Stage the window with the SCD-aware dimension lookups (LEFT JOIN: keep misses)
    DROP TABLE IF EXISTS stg_claim;
    CREATE TEMP TABLE stg_claim ON COMMIT DROP AS
    SELECT
        c.*,
        dm.member_key,
        dm.plan_id                 AS member_plan_id,     -- plan in force on the service date
        dp.provider_key,
        lc.line_count
    FROM oltp.claims c
    LEFT JOIN dw.dim_member dm
           ON dm.member_id = c.member_id
          AND c.service_date BETWEEN dm.effective_start AND dm.effective_end
    LEFT JOIN dw.dim_provider dp
           ON dp.provider_id = c.provider_id
          AND c.service_date BETWEEN dp.effective_start AND dp.effective_end
    CROSS JOIN LATERAL (SELECT COUNT(*)::SMALLINT AS line_count
                        FROM oltp.claim_lines cl WHERE cl.claim_id = c.claim_id) lc
    WHERE c.processed_date >  v_hwm
      AND c.processed_date <= v_new_hwm;
    GET DIAGNOSTICS v_staged = ROW_COUNT;

    -- Dead-letter: unresolved member or provider version → log, do not fail
    INSERT INTO dw.etl_dead_letter (target_table, source_key, reason, member_id, provider_id, service_date, payload)
    SELECT
        'fact_claim',
        s.claim_id::TEXT,
        CASE WHEN s.member_key IS NULL AND s.provider_key IS NULL
                  THEN 'Member and provider version not found for service date'
             WHEN s.member_key IS NULL
                  THEN 'Member version not found for service date (no coverage)'
             ELSE 'Provider version not found for service date' END,
        s.member_id, s.provider_id, s.service_date,
        to_jsonb(s) - 'member_key' - 'provider_key' - 'member_plan_id' - 'line_count'
    FROM stg_claim s
    WHERE s.member_key IS NULL OR s.provider_key IS NULL
    ON CONFLICT (target_table, source_key, reason)
    DO UPDATE SET last_seen_at = CURRENT_TIMESTAMP, payload = EXCLUDED.payload;
    GET DIAGNOSTICS v_dead = ROW_COUNT;

    -- Load resolved claims
    INSERT INTO dw.fact_claim (
        service_date_key, processed_date_key, member_key, provider_key, plan_key, primary_diagnosis_key,
        claim_id, claim_type, claim_status, denial_reason,
        line_count, total_billed, total_allowed, total_paid, member_responsibility,
        is_denied, days_to_process
    )
    SELECT
        TO_CHAR(s.service_date,   'YYYYMMDD')::INT,
        TO_CHAR(s.processed_date, 'YYYYMMDD')::INT,
        s.member_key,
        s.provider_key,
        pl.plan_key,
        COALESCE(dd.diagnosis_key,
                 CASE WHEN s.primary_diagnosis_code IS NULL THEN -1   -- Not Applicable
                      ELSE -2 END),                                    -- Unknown code
        s.claim_id, s.claim_type, s.claim_status, s.denial_reason,
        s.line_count, s.total_billed, s.total_allowed, s.total_paid, s.member_responsibility,
        CASE WHEN s.claim_status = 'Denied' THEN 1 ELSE 0 END,
        (s.processed_date::DATE - s.received_date)
    FROM stg_claim s
    JOIN dw.dim_plan pl            ON pl.plan_id        = s.member_plan_id
    LEFT JOIN dw.dim_diagnosis dd  ON dd.diagnosis_code = s.primary_diagnosis_code
    WHERE s.member_key IS NOT NULL
      AND s.provider_key IS NOT NULL
    ON CONFLICT (claim_id) DO UPDATE SET
        service_date_key      = EXCLUDED.service_date_key,
        processed_date_key    = EXCLUDED.processed_date_key,
        member_key            = EXCLUDED.member_key,
        provider_key          = EXCLUDED.provider_key,
        plan_key              = EXCLUDED.plan_key,
        primary_diagnosis_key = EXCLUDED.primary_diagnosis_key,
        claim_type            = EXCLUDED.claim_type,
        claim_status          = EXCLUDED.claim_status,
        denial_reason         = EXCLUDED.denial_reason,
        line_count            = EXCLUDED.line_count,
        total_billed          = EXCLUDED.total_billed,
        total_allowed         = EXCLUDED.total_allowed,
        total_paid            = EXCLUDED.total_paid,
        member_responsibility = EXCLUDED.member_responsibility,
        is_denied             = EXCLUDED.is_denied,
        days_to_process       = EXCLUDED.days_to_process,
        etl_loaded_at         = CURRENT_TIMESTAMP;
    GET DIAGNOSTICS v_rows = ROW_COUNT;

    UPDATE dw.etl_control
    SET high_water_mark = v_new_hwm, last_run_at = CURRENT_TIMESTAMP, last_rows = v_rows
    WHERE table_name = 'fact_claim';

    RAISE NOTICE 'fact_claim: staged %, upserted %, dead-lettered %; high-water mark now %',
                 v_staged, v_rows, v_dead, v_new_hwm;
END $$;

ANALYZE dw.fact_claim;

-- Reconciliation: every processed source claim is either in the fact or in the dead-letter log,
-- and the paid money adds up the same way.
WITH hwm AS (SELECT high_water_mark FROM dw.etl_control WHERE table_name = 'fact_claim'),
src AS (SELECT COUNT(*) AS claims, SUM(total_paid) AS paid
        FROM oltp.claims WHERE processed_date <= (SELECT high_water_mark FROM hwm)),
dl  AS (SELECT COUNT(*) AS claims, COALESCE(SUM((payload->>'total_paid')::NUMERIC), 0) AS paid
        FROM (SELECT DISTINCT ON (source_key) payload FROM dw.etl_dead_letter
              WHERE target_table = 'fact_claim' ORDER BY source_key) d),
f   AS (SELECT COUNT(*) AS claims, SUM(total_paid) AS paid FROM dw.fact_claim)
SELECT src.claims                          AS source_processed_claims,
       f.claims                            AS fact_claims,
       dl.claims                           AS dead_letter_claims,
       src.claims = f.claims + dl.claims   AS counts_reconcile,
       src.paid                            AS source_paid,
       f.paid + dl.paid                    AS fact_plus_dead_letter_paid,
       src.paid = f.paid + dl.paid         AS money_reconciles
FROM src, dl, f;

SELECT reason, COUNT(*) AS claims FROM dw.etl_dead_letter GROUP BY reason ORDER BY reason;
