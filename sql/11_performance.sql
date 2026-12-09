-- ═══════════════════════════════════════════════════════════════
-- 11_performance.sql — Deliverable 5 evidence
--   1. Baseline EXPLAIN ANALYZE of Q1 and Q6 with only the FK indexes from the DDL
--   2. Covering index on fact_claim(service_date_key) INCLUDE (…) + VACUUM ANALYZE
--   3. EXPLAIN ANALYZE of Q1 and Q6 again
--   4. Materialized view for the monthly claims summary (Q6): before/after plans
-- Rerunnable: restores the DDL baseline first. Results: docs/05_performance_optimization_report.md
-- ═══════════════════════════════════════════════════════════════

\timing on

-- ── 0. Restore the DDL baseline (so reruns measure the same starting point) ──
DROP MATERIALIZED VIEW IF EXISTS dw.mv_monthly_claims_summary;
DROP INDEX IF EXISTS dw.idx_fc_service_date_covering;
CREATE INDEX IF NOT EXISTS idx_fc_service_date ON dw.fact_claim(service_date_key);
ANALYZE dw.fact_claim;

\echo '=== BASELINE: Q1 (top providers YoY) ==='
EXPLAIN (ANALYZE, BUFFERS)
WITH yearly AS (
    SELECT dp.provider_id, dd.year_number, COUNT(*) AS claims, SUM(fc.total_paid) AS paid
    FROM dw.fact_claim fc
    JOIN dw.dim_provider dp ON dp.provider_key = fc.provider_key
    JOIN dw.dim_date     dd ON dd.date_key     = fc.service_date_key
    WHERE fc.service_date_key BETWEEN 20240101 AND 20251231
    GROUP BY dp.provider_id, dd.year_number
),
yoy AS (
    SELECT provider_id, year_number, claims, paid,
           LAG(paid) OVER (PARTITION BY provider_id ORDER BY year_number) AS prior_year_paid
    FROM yearly
),
ranked AS (
    SELECT yoy.*, RANK() OVER (ORDER BY paid DESC) AS paid_rank FROM yoy WHERE year_number = 2025
)
SELECT r.paid_rank, cur.provider_name, cur.provider_type, cur.specialty, r.claims, r.paid, r.prior_year_paid,
       ROUND(100.0 * (r.paid - r.prior_year_paid) / NULLIF(r.prior_year_paid, 0), 1) AS yoy_change_pct
FROM ranked r
JOIN dw.dim_provider cur ON cur.provider_id = r.provider_id AND cur.is_current
WHERE r.paid_rank <= 20
ORDER BY r.paid_rank;

\echo '=== BASELINE: Q6 (monthly trend, base tables) ==='
EXPLAIN (ANALYZE, BUFFERS)
WITH monthly AS (
    SELECT dd.year_month, COUNT(*) AS claims, SUM(fc.total_paid) AS total_paid, SUM(fc.is_denied) AS denied_claims
    FROM dw.fact_claim fc
    JOIN dw.dim_date dd ON dd.date_key = fc.service_date_key
    WHERE fc.service_date_key BETWEEN 20230101 AND 20251231
    GROUP BY dd.year_month
)
SELECT year_month, claims,
       ROUND(AVG(claims) OVER (ORDER BY year_month ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 0)     AS claims_3m_moving_avg,
       total_paid,
       ROUND(AVG(total_paid) OVER (ORDER BY year_month ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 2) AS paid_3m_moving_avg,
       ROUND(100.0 * denied_claims / claims, 2) AS denial_rate_pct
FROM monthly
ORDER BY year_month;

-- ── 2. Covering index ─────────────────────────────────────────
-- Leading column service_date_key serves the date-range filter of Q1, Q3, Q4, Q6, Q8 (and still
-- indexes the FK); INCLUDE carries the columns those queries read, enabling Index Only Scans.
-- It supersedes the plain FK index idx_fc_service_date (same leading column), which is dropped
-- so inserts maintain one index instead of two.
CREATE INDEX idx_fc_service_date_covering
    ON dw.fact_claim(service_date_key)
    INCLUDE (provider_key, member_key, plan_key, total_paid, is_denied);
DROP INDEX dw.idx_fc_service_date;
VACUUM (ANALYZE) dw.fact_claim;          -- sets the visibility map: Index Only Scan without heap fetches

\echo '=== WITH COVERING INDEX: Q1 ==='
EXPLAIN (ANALYZE, BUFFERS)
WITH yearly AS (
    SELECT dp.provider_id, dd.year_number, COUNT(*) AS claims, SUM(fc.total_paid) AS paid
    FROM dw.fact_claim fc
    JOIN dw.dim_provider dp ON dp.provider_key = fc.provider_key
    JOIN dw.dim_date     dd ON dd.date_key     = fc.service_date_key
    WHERE fc.service_date_key BETWEEN 20240101 AND 20251231
    GROUP BY dp.provider_id, dd.year_number
),
yoy AS (
    SELECT provider_id, year_number, claims, paid,
           LAG(paid) OVER (PARTITION BY provider_id ORDER BY year_number) AS prior_year_paid
    FROM yearly
),
ranked AS (
    SELECT yoy.*, RANK() OVER (ORDER BY paid DESC) AS paid_rank FROM yoy WHERE year_number = 2025
)
SELECT r.paid_rank, cur.provider_name, cur.provider_type, cur.specialty, r.claims, r.paid, r.prior_year_paid,
       ROUND(100.0 * (r.paid - r.prior_year_paid) / NULLIF(r.prior_year_paid, 0), 1) AS yoy_change_pct
FROM ranked r
JOIN dw.dim_provider cur ON cur.provider_id = r.provider_id AND cur.is_current
WHERE r.paid_rank <= 20
ORDER BY r.paid_rank;

\echo '=== WITH COVERING INDEX: Q6 (base tables) ==='
EXPLAIN (ANALYZE, BUFFERS)
WITH monthly AS (
    SELECT dd.year_month, COUNT(*) AS claims, SUM(fc.total_paid) AS total_paid, SUM(fc.is_denied) AS denied_claims
    FROM dw.fact_claim fc
    JOIN dw.dim_date dd ON dd.date_key = fc.service_date_key
    WHERE fc.service_date_key BETWEEN 20230101 AND 20251231
    GROUP BY dd.year_month
)
SELECT year_month, claims,
       ROUND(AVG(claims) OVER (ORDER BY year_month ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 0)     AS claims_3m_moving_avg,
       total_paid,
       ROUND(AVG(total_paid) OVER (ORDER BY year_month ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 2) AS paid_3m_moving_avg,
       ROUND(100.0 * denied_claims / claims, 2) AS denial_rate_pct
FROM monthly
ORDER BY year_month;

-- ── 3b. Where the covering index pays off: a SELECTIVE date range ──
-- Q1 and Q6 read 75–100% of fact_claim, so the planner rightly keeps a Seq Scan for them.
-- A dashboard filter on one quarter (~11% of claims) — top providers by paid in Q4 2025 —
-- is answered from the index alone. Compared with the same query with index scans disabled.
\echo '=== SELECTIVE RANGE (Q4 2025 top providers) — covering index ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT fc.provider_key, SUM(fc.total_paid) AS paid
FROM dw.fact_claim fc
WHERE fc.service_date_key BETWEEN 20251001 AND 20251231
GROUP BY fc.provider_key ORDER BY paid DESC LIMIT 20;

\echo '=== SELECTIVE RANGE (Q4 2025 top providers) — same query forced to Seq Scan ==='
SET enable_indexonlyscan = off; SET enable_indexscan = off; SET enable_bitmapscan = off;
EXPLAIN (ANALYZE, BUFFERS)
SELECT fc.provider_key, SUM(fc.total_paid) AS paid
FROM dw.fact_claim fc
WHERE fc.service_date_key BETWEEN 20251001 AND 20251231
GROUP BY fc.provider_key ORDER BY paid DESC LIMIT 20;
RESET enable_indexonlyscan; RESET enable_indexscan; RESET enable_bitmapscan;

-- ── 4. Materialized view: monthly claims summary ─────────────
-- Grain: month × claim_type × plan_type × network_status. Only ADDITIVE measures are stored
-- (counts and sums), so any roll-up of these columns (e.g. Q6's month total) stays correct.
CREATE MATERIALIZED VIEW dw.mv_monthly_claims_summary AS
SELECT
    dd.month_start_date,
    dd.year_month,
    dd.year_number,
    dd.month_number,
    fc.claim_type,
    pl.plan_type,
    dp.network_status,
    COUNT(*)                      AS claims,
    SUM(fc.is_denied)             AS denied_claims,
    SUM(fc.line_count)            AS claim_lines,
    SUM(fc.total_billed)          AS total_billed,
    SUM(fc.total_allowed)         AS total_allowed,
    SUM(fc.total_paid)            AS total_paid,
    SUM(fc.member_responsibility) AS member_responsibility
FROM dw.fact_claim fc
JOIN dw.dim_date     dd ON dd.date_key     = fc.service_date_key
JOIN dw.dim_plan     pl ON pl.plan_key     = fc.plan_key
JOIN dw.dim_provider dp ON dp.provider_key = fc.provider_key
GROUP BY dd.month_start_date, dd.year_month, dd.year_number, dd.month_number,
         fc.claim_type, pl.plan_type, dp.network_status;

-- Unique index = required for REFRESH … CONCURRENTLY (dashboards keep reading during refresh)
CREATE UNIQUE INDEX uq_mv_monthly_claims_summary
    ON dw.mv_monthly_claims_summary(year_month, claim_type, plan_type, network_status);

REFRESH MATERIALIZED VIEW CONCURRENTLY dw.mv_monthly_claims_summary;
ANALYZE dw.mv_monthly_claims_summary;

SELECT COUNT(*) AS mv_rows FROM dw.mv_monthly_claims_summary;

\echo '=== AFTER: Q6 served from the materialized view ==='
EXPLAIN (ANALYZE, BUFFERS)
WITH monthly AS (
    SELECT year_month, SUM(claims) AS claims, SUM(total_paid) AS total_paid, SUM(denied_claims) AS denied_claims
    FROM dw.mv_monthly_claims_summary
    WHERE year_month BETWEEN '2023-01' AND '2025-12'
    GROUP BY year_month
)
SELECT year_month, claims,
       ROUND(AVG(claims) OVER (ORDER BY year_month ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 0)     AS claims_3m_moving_avg,
       total_paid,
       ROUND(AVG(total_paid) OVER (ORDER BY year_month ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 2) AS paid_3m_moving_avg,
       ROUND(100.0 * denied_claims / claims, 2) AS denial_rate_pct
FROM monthly
ORDER BY year_month;

-- The MV must return exactly the same answer as the base tables (expected: 0 and 0)
WITH base AS (
    SELECT dd.year_month, COUNT(*) AS claims, SUM(fc.total_paid) AS total_paid, SUM(fc.is_denied) AS denied
    FROM dw.fact_claim fc JOIN dw.dim_date dd ON dd.date_key = fc.service_date_key
    WHERE fc.service_date_key BETWEEN 20230101 AND 20251231
    GROUP BY dd.year_month
),
mv AS (
    SELECT year_month, SUM(claims) AS claims, SUM(total_paid) AS total_paid, SUM(denied_claims) AS denied
    FROM dw.mv_monthly_claims_summary
    WHERE year_month BETWEEN '2023-01' AND '2025-12'
    GROUP BY year_month
)
SELECT (SELECT COUNT(*) FROM (SELECT * FROM base EXCEPT SELECT * FROM mv) a) AS rows_only_in_base,
       (SELECT COUNT(*) FROM (SELECT * FROM mv EXCEPT SELECT * FROM base) b) AS rows_only_in_mv;

-- ── Index inventory on both fact tables ──────────────────────
SELECT tablename, indexname, pg_size_pretty(pg_relation_size(format('dw.%I', indexname)::regclass)) AS size, indexdef
FROM pg_indexes
WHERE schemaname = 'dw' AND tablename IN ('fact_claim', 'fact_claim_line')
ORDER BY tablename, indexname;
