-- ═══════════════════════════════════════════════════════════════
-- 09b_verify_day2_history.sql — run after 09_simulate_day2_changes.sql and the chain 04 → 08
-- Proves: SCD2 history preserved, facts split by the version valid on the service date,
-- incremental HWM picked up only the day-2 claims, upserts did not duplicate.
-- ═══════════════════════════════════════════════════════════════

-- Member 2500 changed plan today: two versions; old claims stay on the old plan
SELECT dm.member_key, dm.plan_id, pl.plan_name, dm.state, dm.zip_code,
       dm.effective_start, dm.effective_end, dm.is_current,
       COUNT(fc.claim_key) AS claims, COALESCE(SUM(fc.total_paid), 0) AS paid
FROM dw.dim_member dm
JOIN dw.dim_plan pl ON pl.plan_id = dm.plan_id
LEFT JOIN dw.fact_claim fc ON fc.member_key = dm.member_key
WHERE dm.member_id = 2500
GROUP BY dm.member_key, dm.plan_id, pl.plan_name, dm.state, dm.zip_code, dm.effective_start, dm.effective_end, dm.is_current
ORDER BY dm.effective_start;

-- Provider 1 (largest hospital) flipped network status today: claims stay on the version valid at service
SELECT dp.provider_key, dp.network_status, dp.specialty, dp.effective_start, dp.effective_end, dp.is_current,
       COUNT(fc.claim_key) AS claims
FROM dw.dim_provider dp
LEFT JOIN dw.fact_claim fc ON fc.provider_key = dp.provider_key
WHERE dp.provider_id = 1
GROUP BY dp.provider_key, dp.network_status, dp.specialty, dp.effective_start, dp.effective_end, dp.is_current
ORDER BY dp.effective_start;

-- Fact rows touched by today's run (new + re-adjudicated + formerly pending)
SELECT fc.claim_status,
       COUNT(*) FILTER (WHERE dd.full_date = CURRENT_DATE)  AS new_claims_served_today,
       COUNT(*) FILTER (WHERE dd.full_date <> CURRENT_DATE) AS older_claims_reprocessed
FROM dw.fact_claim fc
JOIN dw.dim_date dd ON dd.date_key = fc.service_date_key
WHERE fc.processed_date_key = TO_CHAR(CURRENT_DATE, 'YYYYMMDD')::INT
GROUP BY fc.claim_status
ORDER BY fc.claim_status;

-- No duplicates: one fact row per claim and per line
SELECT (SELECT COUNT(*) FROM dw.fact_claim) - (SELECT COUNT(DISTINCT claim_id) FROM dw.fact_claim)                                  AS duplicate_claims,
       (SELECT COUNT(*) FROM dw.fact_claim_line) - (SELECT COUNT(*) FROM (SELECT DISTINCT claim_id, line_number FROM dw.fact_claim_line) x) AS duplicate_lines;

-- Rerun of the fact loads with nothing new: must load nothing (incremental)
SELECT table_name, high_water_mark, last_rows FROM dw.etl_control ORDER BY table_name;
