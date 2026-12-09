-- ═══════════════════════════════════════════════════════════════
-- 12_data_quality_checks.sql — Deliverable 6: data quality report on the loaded warehouse
-- Output: check name, rows evaluated, passed, failed, pass rate, status (PASS ≥ 99%).
-- Followed by detail queries that explain every failure.
-- ═══════════════════════════════════════════════════════════════

WITH checks AS (
    -- 1–3: every claim has valid date, member and provider keys
    SELECT 1 AS check_no, 'fact_claim: valid service date_key' AS check_name,
           COUNT(*) AS evaluated,
           COUNT(*) FILTER (WHERE dd.date_key IS NULL) AS failed
    FROM dw.fact_claim fc LEFT JOIN dw.dim_date dd ON dd.date_key = fc.service_date_key
    UNION ALL
    SELECT 2, 'fact_claim: valid member_key',
           COUNT(*), COUNT(*) FILTER (WHERE dm.member_key IS NULL)
    FROM dw.fact_claim fc LEFT JOIN dw.dim_member dm ON dm.member_key = fc.member_key
    UNION ALL
    SELECT 3, 'fact_claim: valid provider_key',
           COUNT(*), COUNT(*) FILTER (WHERE dp.provider_key IS NULL)
    FROM dw.fact_claim fc LEFT JOIN dw.dim_provider dp ON dp.provider_key = fc.provider_key
    UNION ALL
    -- 4: paid must not exceed allowed by more than 5% (rounding tolerance)
    SELECT 4, 'fact_claim: total_paid <= total_allowed * 1.05',
           COUNT(*), COUNT(*) FILTER (WHERE total_paid > total_allowed * 1.05)
    FROM dw.fact_claim
    UNION ALL
    -- 5–6: SCD2 integrity — at most one current version per natural key
    SELECT 5, 'dim_member: at most one is_current row per member',
           COUNT(*), COUNT(*) FILTER (WHERE current_rows > 1)
    FROM (SELECT member_id, COUNT(*) FILTER (WHERE is_current) AS current_rows
          FROM dw.dim_member GROUP BY member_id) m
    UNION ALL
    SELECT 6, 'dim_provider: at most one is_current row per provider',
           COUNT(*), COUNT(*) FILTER (WHERE current_rows > 1)
    FROM (SELECT provider_id, COUNT(*) FILTER (WHERE is_current) AS current_rows
          FROM dw.dim_provider GROUP BY provider_id) p
    UNION ALL
    -- 7: referential integrity line → header (via the degenerate claim_id)
    SELECT 7, 'fact_claim_line: claim_id exists in fact_claim',
           COUNT(*), COUNT(*) FILTER (WHERE fc.claim_id IS NULL)
    FROM dw.fact_claim_line fl LEFT JOIN dw.fact_claim fc ON fc.claim_id = fl.claim_id
    UNION ALL
    -- 8: orphaned procedure codes (code present on the line but not in dim_procedure → key -2)
    SELECT 8, 'fact_claim_line: procedure code exists in dim_procedure',
           COUNT(*), COUNT(*) FILTER (WHERE procedure_key = -2)
    FROM dw.fact_claim_line
    UNION ALL
    -- 9: anachronistic claims — service date before the provider was credentialed
    SELECT 9, 'fact_claim: service_date >= provider network_effective_date',
           COUNT(*), COUNT(*) FILTER (WHERE dd.full_date < dp.network_effective_date)
    FROM dw.fact_claim fc
    JOIN dw.dim_provider dp ON dp.provider_key = fc.provider_key
    JOIN dw.dim_date     dd ON dd.date_key     = fc.service_date_key
    UNION ALL
    -- 10 (extra): ETL completeness — processed source claims that could not be loaded
    SELECT 10, 'ETL: processed claims loaded (not dead-lettered)',
           (SELECT COUNT(*) FROM dw.fact_claim)
         + (SELECT COUNT(DISTINCT source_key) FROM dw.etl_dead_letter WHERE target_table = 'fact_claim'),
           (SELECT COUNT(DISTINCT source_key) FROM dw.etl_dead_letter WHERE target_table = 'fact_claim')
)
SELECT check_no                                             AS "#",
       check_name                                           AS check_name,
       evaluated                                            AS rows_evaluated,
       evaluated - failed                                   AS passed,
       failed,
       ROUND(100.0 * (evaluated - failed) / NULLIF(evaluated, 0), 3) AS pass_rate_pct,
       CASE WHEN 100.0 * (evaluated - failed) / NULLIF(evaluated, 0) >= 99 THEN 'PASS' ELSE 'FAIL' END AS status
FROM checks
ORDER BY check_no;

-- ── Failure details ───────────────────────────────────────────
\echo '--- Detail 4: overpaid claims by paid/allowed ratio'
SELECT ROUND(total_paid / NULLIF(total_allowed, 0), 2) AS paid_to_allowed, COUNT(*) AS claims,
       SUM(total_paid - total_allowed) AS overpaid_amount
FROM dw.fact_claim
WHERE total_paid > total_allowed * 1.05
GROUP BY 1 ORDER BY 1;

\echo '--- Detail 8: orphaned procedure codes (sample of source codes)'
SELECT cl.procedure_code, COUNT(*) AS lines
FROM dw.fact_claim_line fl
JOIN oltp.claim_lines cl ON cl.claim_id = fl.claim_id AND cl.line_number = fl.line_number
WHERE fl.procedure_key = -2
GROUP BY cl.procedure_code
ORDER BY lines DESC, cl.procedure_code
LIMIT 10;

\echo '--- Detail 9: providers with anachronistic claims'
SELECT dp.provider_id, dp.provider_name, dp.network_effective_date,
       MIN(dd.full_date) AS earliest_service_date, COUNT(*) AS anachronistic_claims
FROM dw.fact_claim fc
JOIN dw.dim_provider dp ON dp.provider_key = fc.provider_key
JOIN dw.dim_date     dd ON dd.date_key     = fc.service_date_key
WHERE dd.full_date < dp.network_effective_date
GROUP BY dp.provider_id, dp.provider_name, dp.network_effective_date
ORDER BY anachronistic_claims DESC
LIMIT 10;

\echo '--- Detail 10: dead-letter log by reason'
SELECT reason, COUNT(*) AS claims, MIN(service_date) AS earliest_service_date, MAX(service_date) AS latest_service_date
FROM dw.etl_dead_letter
GROUP BY reason;
