-- ═══════════════════════════════════════════════════════════════
-- 08_load_fact_claim_line.sql — incremental, idempotent load of dw.fact_claim_line
--
-- Dependency: runs AFTER 07_load_fact_claim.sql. Its window is
--   (fact_claim_line HWM, fact_claim HWM]   on oltp.claims.processed_date
-- so a line is only loaded once its header has been loaded.
-- claim_key is looked up on dw.fact_claim through the degenerate claim_id; member,
-- provider, plan and service-date keys are inherited from the header row.
-- Lines of dead-lettered headers are skipped (reported in the notice).
-- ═══════════════════════════════════════════════════════════════

DO $$
DECLARE
    v_hwm      TIMESTAMP;
    v_upper    TIMESTAMP;
    v_rows     BIGINT;
    v_skipped  BIGINT;
BEGIN
    SELECT high_water_mark INTO v_hwm   FROM dw.etl_control WHERE table_name = 'fact_claim_line';
    SELECT high_water_mark INTO v_upper FROM dw.etl_control WHERE table_name = 'fact_claim';

    RAISE NOTICE 'fact_claim_line: loading lines of claims processed in (%, %]', v_hwm, v_upper;

    IF v_upper <= v_hwm THEN
        RAISE NOTICE 'fact_claim_line: nothing new to load.';
        RETURN;
    END IF;

    INSERT INTO dw.fact_claim_line (
        claim_key, service_date_key, member_key, provider_key, plan_key,
        procedure_key, diagnosis_key,
        claim_id, line_number, line_status,
        units, billed_amount, allowed_amount, paid_amount
    )
    SELECT
        fc.claim_key,                                   -- header lookup via degenerate claim_id
        fc.service_date_key, fc.member_key, fc.provider_key, fc.plan_key,
        COALESCE(dp.procedure_key, CASE WHEN cl.procedure_code IS NULL THEN -1 ELSE -2 END),
        COALESCE(dd.diagnosis_key, CASE WHEN cl.diagnosis_code IS NULL THEN -1 ELSE -2 END),
        cl.claim_id, cl.line_number, cl.line_status,
        cl.units, cl.billed_amount, cl.allowed_amount, cl.paid_amount
    FROM oltp.claims c
    JOIN oltp.claim_lines cl       ON cl.claim_id = c.claim_id
    JOIN dw.fact_claim fc          ON fc.claim_id = c.claim_id
    LEFT JOIN dw.dim_procedure dp  ON dp.procedure_code = cl.procedure_code
    LEFT JOIN dw.dim_diagnosis dd  ON dd.diagnosis_code = cl.diagnosis_code
    WHERE c.processed_date >  v_hwm
      AND c.processed_date <= v_upper
    ON CONFLICT (claim_id, line_number) DO UPDATE SET
        claim_key        = EXCLUDED.claim_key,
        service_date_key = EXCLUDED.service_date_key,
        member_key       = EXCLUDED.member_key,
        provider_key     = EXCLUDED.provider_key,
        plan_key         = EXCLUDED.plan_key,
        procedure_key    = EXCLUDED.procedure_key,
        diagnosis_key    = EXCLUDED.diagnosis_key,
        line_status      = EXCLUDED.line_status,
        units            = EXCLUDED.units,
        billed_amount    = EXCLUDED.billed_amount,
        allowed_amount   = EXCLUDED.allowed_amount,
        paid_amount      = EXCLUDED.paid_amount,
        etl_loaded_at    = CURRENT_TIMESTAMP;
    GET DIAGNOSTICS v_rows = ROW_COUNT;

    -- Lines whose header is not in fact_claim (header was dead-lettered)
    SELECT COUNT(*) INTO v_skipped
    FROM oltp.claims c
    JOIN oltp.claim_lines cl ON cl.claim_id = c.claim_id
    WHERE c.processed_date > v_hwm AND c.processed_date <= v_upper
      AND NOT EXISTS (SELECT 1 FROM dw.fact_claim fc WHERE fc.claim_id = c.claim_id);

    UPDATE dw.etl_control
    SET high_water_mark = v_upper, last_run_at = CURRENT_TIMESTAMP, last_rows = v_rows
    WHERE table_name = 'fact_claim_line';

    RAISE NOTICE 'fact_claim_line: upserted % lines, skipped % lines of dead-lettered headers; high-water mark now %',
                 v_rows, v_skipped, v_upper;
END $$;

ANALYZE dw.fact_claim_line;

-- Reconciliation: header vs lines must agree on line counts and money
SELECT
    (SELECT SUM(line_count)  FROM dw.fact_claim)       AS header_line_count,
    (SELECT COUNT(*)         FROM dw.fact_claim_line)  AS fact_lines,
    (SELECT SUM(total_paid)  FROM dw.fact_claim)       AS header_paid,
    (SELECT SUM(paid_amount) FROM dw.fact_claim_line)  AS line_paid;
