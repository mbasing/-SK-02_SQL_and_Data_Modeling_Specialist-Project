-- ═══════════════════════════════════════════════════════════════
-- 10_analytical_queries.sql — Deliverable 4: eight analytical queries
-- All queries run on the warehouse schema dw (never on oltp).
-- Analysis window: service dates 2023-01-01 .. 2025-12-31 (3 full years).
-- Date filters are written on fact.service_date_key (integer YYYYMMDD) so the
-- fact indexes can be used; dim_date then supplies year/month labels.
-- ═══════════════════════════════════════════════════════════════

\echo '=== Q1. Top 20 providers by total paid amount (2025) with year-over-year comparison ==='
-- Business question: which providers drive the most spend this year, and how did their
-- paid amount change versus last year? (Provider Performance Report — monthly contract reviews.)
-- Why the warehouse makes it possible: total_paid is pre-summed per claim in fact_claim; a provider's
-- SCD2 versions roll up through the natural key provider_id, and the current version supplies today's
-- name/specialty. In OLTP this needs claims → claim_lines aggregation plus history joins (6 hours).
WITH yearly AS (
    SELECT dp.provider_id,
           dd.year_number,
           COUNT(*)            AS claims,
           SUM(fc.total_paid)  AS paid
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
    SELECT yoy.*, RANK() OVER (ORDER BY paid DESC) AS paid_rank
    FROM yoy
    WHERE year_number = 2025
)
SELECT r.paid_rank,
       r.provider_id,
       cur.provider_name,
       cur.provider_type,
       cur.specialty,
       r.claims                                                              AS claims_2025,
       r.paid                                                                AS paid_2025,
       r.prior_year_paid                                                     AS paid_2024,
       ROUND(100.0 * (r.paid - r.prior_year_paid) / NULLIF(r.prior_year_paid, 0), 1) AS yoy_change_pct
FROM ranked r
JOIN dw.dim_provider cur ON cur.provider_id = r.provider_id AND cur.is_current
WHERE r.paid_rank <= 20
ORDER BY r.paid_rank;

\echo '=== Q2. Claims paid by ICD-10 diagnosis category, ranked by spend (last quarter: Q4 2025) ==='
-- Business question: "What did we pay per diagnosis category last quarter?" (Finance; 3 days manual today).
-- Why the warehouse makes it possible: dim_diagnosis carries the ICD-10 chapter (category) on every code,
-- so the question is one join from the fact; claims without a diagnosis are kept under the
-- "Not Applicable" placeholder instead of disappearing from the total.
SELECT RANK() OVER (ORDER BY SUM(fc.total_paid) DESC)                         AS spend_rank,
       dg.category_code,
       dg.category_name,
       COUNT(*)                                                               AS claims,
       SUM(fc.total_paid)                                                     AS total_paid,
       ROUND(SUM(fc.total_paid) / COUNT(*), 2)                                AS paid_per_claim,
       ROUND(100.0 * SUM(fc.total_paid) / SUM(SUM(fc.total_paid)) OVER (), 2) AS pct_of_total_paid
FROM dw.fact_claim fc
JOIN dw.dim_diagnosis dg ON dg.diagnosis_key = fc.primary_diagnosis_key
WHERE fc.service_date_key BETWEEN 20251001 AND 20251231
GROUP BY dg.category_code, dg.category_name
ORDER BY spend_rank;

\echo '=== Q3. Member utilization: claims per 1,000 members by plan type and month ==='
-- Business question: how intensively do members on each plan type use care, month by month?
-- (Member Utilization Dashboard.)
-- Why the warehouse makes it possible: dim_member is SCD Type 2, so the denominator counts each member
-- under the plan in force in that month (version active on the 1st of the month), and fact_claim.plan_key
-- attributes every claim to the plan in force on its service date. OLTP only knows today's plan.
-- Window functions: SUM(COUNT(*)) OVER (PARTITION BY month) gives the all-plan totals per month.
WITH months AS (
    SELECT DISTINCT month_start_date, year_month
    FROM dw.dim_date
    WHERE full_date BETWEEN DATE '2023-01-01' AND DATE '2025-12-31'
),
exposure AS (                         -- members enrolled on the 1st of each month, by plan type
    SELECT m.month_start_date, m.year_month, pl.plan_type,
           COUNT(*)                                                        AS members,
           SUM(COUNT(*)) OVER (PARTITION BY m.month_start_date)            AS members_all_plans
    FROM months m
    JOIN dw.dim_member dm ON m.month_start_date BETWEEN dm.effective_start AND dm.effective_end
    JOIN dw.dim_plan   pl ON pl.plan_id = dm.plan_id
    GROUP BY m.month_start_date, m.year_month, pl.plan_type
),
claims AS (
    SELECT dd.month_start_date, pl.plan_type,
           COUNT(*)                                                        AS claims,
           SUM(COUNT(*)) OVER (PARTITION BY dd.month_start_date)           AS claims_all_plans
    FROM dw.fact_claim fc
    JOIN dw.dim_date dd ON dd.date_key = fc.service_date_key
    JOIN dw.dim_plan pl ON pl.plan_key = fc.plan_key
    WHERE fc.service_date_key BETWEEN 20230101 AND 20251231
    GROUP BY dd.month_start_date, pl.plan_type
)
SELECT e.year_month,
       e.plan_type,
       e.members,
       COALESCE(c.claims, 0)                                               AS claims,
       ROUND(1000.0 * COALESCE(c.claims, 0) / e.members, 1)                AS claims_per_1000_members,
       ROUND(1000.0 * c.claims_all_plans / e.members_all_plans, 1)         AS all_plans_per_1000_members
FROM exposure e
LEFT JOIN claims c ON c.month_start_date = e.month_start_date AND c.plan_type = e.plan_type
ORDER BY e.year_month, e.plan_type;

\echo '=== Q4. Denied claims analysis: denial rate by provider specialty and claim type ==='
-- Business question: where are claims being denied — which specialties and claim types — so that
-- provider education and prior-authorization rules can be targeted?
-- Why the warehouse makes it possible: is_denied is an additive 0/1 measure (SUM = denied claims) and the
-- specialty is the one valid on the service date (SCD2 dim_provider), so reclassified providers are counted
-- under the specialty they billed as.
SELECT dp.specialty,
       fc.claim_type,
       COUNT(*)                                             AS claims,
       SUM(fc.is_denied)                                    AS denied_claims,
       ROUND(100.0 * SUM(fc.is_denied) / COUNT(*), 2)       AS denial_rate_pct,
       SUM(fc.total_billed) FILTER (WHERE fc.is_denied = 1) AS denied_billed_amount
FROM dw.fact_claim fc
JOIN dw.dim_provider dp ON dp.provider_key = fc.provider_key
WHERE fc.service_date_key BETWEEN 20230101 AND 20251231
GROUP BY dp.specialty, fc.claim_type
ORDER BY denial_rate_pct DESC, claims DESC;

\echo '=== Q5. Out-of-network cost comparison: paid amount per member per year ==='
-- Business question: how much do we pay per member per year for in-network vs out-of-network care,
-- and how do allowed/billed ratios compare (network contract value)?
-- Why the warehouse makes it possible: network_status comes from the provider VERSION valid on the service
-- date (SCD2), so a provider who left the network mid-year is split correctly; conditional aggregation
-- (CASE inside the aggregates) produces both sides in one pass over the fact table.
SELECT dd.year_number,
       COUNT(DISTINCT CASE WHEN dp.network_status = 'In-Network'     THEN dm.member_id END) AS members_in_network,
       COUNT(DISTINCT CASE WHEN dp.network_status = 'Out-of-Network' THEN dm.member_id END) AS members_out_of_network,
       SUM(CASE WHEN dp.network_status = 'In-Network'     THEN fc.total_paid ELSE 0 END)    AS paid_in_network,
       SUM(CASE WHEN dp.network_status = 'Out-of-Network' THEN fc.total_paid ELSE 0 END)    AS paid_out_of_network,
       ROUND(SUM(CASE WHEN dp.network_status = 'In-Network' THEN fc.total_paid ELSE 0 END)
             / NULLIF(COUNT(DISTINCT CASE WHEN dp.network_status = 'In-Network' THEN dm.member_id END), 0), 2)
                                                                                            AS paid_per_member_in_network,
       ROUND(SUM(CASE WHEN dp.network_status = 'Out-of-Network' THEN fc.total_paid ELSE 0 END)
             / NULLIF(COUNT(DISTINCT CASE WHEN dp.network_status = 'Out-of-Network' THEN dm.member_id END), 0), 2)
                                                                                            AS paid_per_member_out_of_network,
       ROUND(100.0 * SUM(CASE WHEN dp.network_status = 'In-Network' THEN fc.total_allowed ELSE 0 END)
             / NULLIF(SUM(CASE WHEN dp.network_status = 'In-Network' THEN fc.total_billed ELSE 0 END), 0), 1)
                                                                                            AS allowed_to_billed_pct_in,
       ROUND(100.0 * SUM(CASE WHEN dp.network_status = 'Out-of-Network' THEN fc.total_allowed ELSE 0 END)
             / NULLIF(SUM(CASE WHEN dp.network_status = 'Out-of-Network' THEN fc.total_billed ELSE 0 END), 0), 1)
                                                                                            AS allowed_to_billed_pct_out
FROM dw.fact_claim fc
JOIN dw.dim_provider dp ON dp.provider_key = fc.provider_key
JOIN dw.dim_member   dm ON dm.member_key   = fc.member_key
JOIN dw.dim_date     dd ON dd.date_key     = fc.service_date_key
WHERE fc.service_date_key BETWEEN 20230101 AND 20251231
GROUP BY dd.year_number
ORDER BY dd.year_number;

\echo '=== Q6. Monthly claims volume trend with 3-month moving average ==='
-- Business question: is claims volume (and spend) trending up or down once month-to-month noise is smoothed?
-- Why the warehouse makes it possible: one fact table + dim_date month attributes; the moving average is a
-- window frame over the monthly result (ROWS BETWEEN 2 PRECEDING AND CURRENT ROW = this month + 2 before).
-- (11_performance.sql serves the same query from the materialized view mv_monthly_claims_summary.)
WITH monthly AS (
    SELECT dd.year_month,
           COUNT(*)            AS claims,
           SUM(fc.total_paid)  AS total_paid,
           SUM(fc.is_denied)   AS denied_claims
    FROM dw.fact_claim fc
    JOIN dw.dim_date dd ON dd.date_key = fc.service_date_key
    WHERE fc.service_date_key BETWEEN 20230101 AND 20251231
    GROUP BY dd.year_month
)
SELECT year_month,
       claims,
       ROUND(AVG(claims) OVER (ORDER BY year_month ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 0)     AS claims_3m_moving_avg,
       total_paid,
       ROUND(AVG(total_paid) OVER (ORDER BY year_month ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 2) AS paid_3m_moving_avg,
       ROUND(100.0 * denied_claims / claims, 2)                                                    AS denial_rate_pct
FROM monthly
ORDER BY year_month;

\echo '=== Q7. Member cohort analysis: claims frequency in the first 12 months after enrollment ==='
-- Business question: do newly enrolled members use more (or less) care in their first year, and does that
-- differ by enrollment year? (Onboarding / care-management planning.)
-- Why the warehouse makes it possible: dim_member keeps enrollment_date on every version and fact_claim links
-- to the member version, so all of a member's claims roll up via member_id even across plan changes.
-- Cohorts: enrollment years 2023–2025 (claims history starts 2023-01-01, so earlier cohorts' first year is
-- not observable). Exposure counts only members whose month N is inside the data window (≤ Dec 2025),
-- so the partially observed 2025 cohort is compared fairly.
WITH cohort_members AS (
    SELECT member_id,
           enrollment_date,
           EXTRACT(YEAR FROM enrollment_date)::INT                              AS cohort_year,
           DATE_TRUNC('month', enrollment_date)::DATE                           AS enroll_month
    FROM dw.dim_member
    WHERE is_current AND enrollment_date >= DATE '2023-01-01'
),
exposure AS (                         -- members observable in month offset 0..11
    SELECT cm.cohort_year, o.month_offset, COUNT(*) AS exposed_members
    FROM cohort_members cm
    CROSS JOIN generate_series(0, 11) AS o(month_offset)
    WHERE cm.enroll_month + (o.month_offset * INTERVAL '1 month') <= DATE '2025-12-01'
    GROUP BY cm.cohort_year, o.month_offset
),
first_year_claims AS (
    SELECT cm.cohort_year,
           ((EXTRACT(YEAR FROM dd.full_date) * 12 + EXTRACT(MONTH FROM dd.full_date))
          - (EXTRACT(YEAR FROM cm.enrollment_date) * 12 + EXTRACT(MONTH FROM cm.enrollment_date)))::INT AS month_offset,
           COUNT(*) AS claims
    FROM dw.fact_claim fc
    JOIN dw.dim_member dm     ON dm.member_key = fc.member_key
    JOIN cohort_members cm    ON cm.member_id  = dm.member_id
    JOIN dw.dim_date dd       ON dd.date_key   = fc.service_date_key
    WHERE dd.full_date <  cm.enroll_month + INTERVAL '12 months'
    GROUP BY 1, 2
)
SELECT e.cohort_year,
       e.month_offset + 1                                                   AS month_since_enrollment,
       FIRST_VALUE(e.exposed_members) OVER w                                AS cohort_size,
       e.exposed_members,
       COALESCE(c.claims, 0)                                                AS claims,
       ROUND(1000.0 * COALESCE(c.claims, 0) / e.exposed_members, 1)         AS claims_per_1000_members,
       ROUND(SUM(1.0 * COALESCE(c.claims, 0) / e.exposed_members) OVER w, 3) AS cumulative_claims_per_member
FROM exposure e
LEFT JOIN first_year_claims c ON c.cohort_year = e.cohort_year AND c.month_offset = e.month_offset
WINDOW w AS (PARTITION BY e.cohort_year ORDER BY e.month_offset ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)
ORDER BY e.cohort_year, e.month_offset;

\echo '=== Q8. Running cumulative paid amount by provider (YTD), flagging the month a provider crosses $1M ==='
-- Business question: which providers have passed $1M paid this year and when? Crossing $1M triggers a
-- contract/stop-loss review and payment-integrity audit.
-- Why the warehouse makes it possible: monthly provider spend is one GROUP BY on the fact; the running YTD
-- total is SUM() OVER (PARTITION BY provider, year ORDER BY month), which restarts every January; LAG of
-- the running total detects the exact month it first reaches $1M.
WITH monthly AS (
    SELECT dp.provider_id, dd.year_number, dd.month_number,
           SUM(fc.total_paid) AS paid
    FROM dw.fact_claim fc
    JOIN dw.dim_provider dp ON dp.provider_key = fc.provider_key
    JOIN dw.dim_date     dd ON dd.date_key     = fc.service_date_key
    WHERE fc.service_date_key BETWEEN 20230101 AND 20251231
    GROUP BY dp.provider_id, dd.year_number, dd.month_number
),
running AS (
    SELECT m.*,
           SUM(paid) OVER (PARTITION BY provider_id, year_number ORDER BY month_number
                           ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS ytd_paid
    FROM monthly m
),
flagged AS (
    SELECT r.*,
           r.ytd_paid >= 1000000
           AND COALESCE(LAG(r.ytd_paid) OVER (PARTITION BY provider_id, year_number ORDER BY month_number), 0) < 1000000
               AS crossed_1m_this_month
    FROM running r
)
SELECT f.year_number,
       f.month_number            AS crossing_month,
       f.provider_id,
       cur.provider_name,
       cur.provider_type,
       f.paid                    AS paid_in_month,
       f.ytd_paid                AS ytd_paid_at_crossing
FROM flagged f
JOIN dw.dim_provider cur ON cur.provider_id = f.provider_id AND cur.is_current
WHERE f.crossed_1m_this_month
ORDER BY f.year_number, f.month_number, f.ytd_paid DESC;

-- Q8 detail: the full YTD running series (with the flag) for the #1 provider of 2025
WITH monthly AS (
    SELECT dp.provider_id, dd.month_number, SUM(fc.total_paid) AS paid
    FROM dw.fact_claim fc
    JOIN dw.dim_provider dp ON dp.provider_key = fc.provider_key
    JOIN dw.dim_date     dd ON dd.date_key     = fc.service_date_key
    WHERE fc.service_date_key BETWEEN 20250101 AND 20251231
    GROUP BY dp.provider_id, dd.month_number
),
top_provider AS (
    SELECT provider_id FROM monthly GROUP BY provider_id ORDER BY SUM(paid) DESC LIMIT 1
)
SELECT m.month_number,
       m.paid,
       SUM(m.paid) OVER (ORDER BY m.month_number)                         AS ytd_paid,
       CASE WHEN SUM(m.paid) OVER (ORDER BY m.month_number) >= 1000000 THEN 'over $1M' ELSE '' END AS flag
FROM monthly m
JOIN top_provider t ON t.provider_id = m.provider_id
ORDER BY m.month_number;
