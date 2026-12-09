-- ═══════════════════════════════════════════════════════════════
-- 09_simulate_day2_changes.sql — "a day passes in the claims system"
-- Run ONCE after the initial warehouse load, then rerun 04 → 08.
-- NOT idempotent on purpose: it is a test fixture, not ETL.
-- Exercises: SCD2 (members, providers), incremental HWM (pending claims
-- adjudicated, re-adjudications, brand-new claims), idempotent upserts.
-- ═══════════════════════════════════════════════════════════════

BEGIN;

-- 1. 200 members change plan (member_id % 2500 = 0)                 → SCD2 on dim_member
UPDATE oltp.member_plan_history SET effective_end = CURRENT_DATE - 1
WHERE effective_end IS NULL AND member_id % 2500 = 0;

UPDATE oltp.members SET plan_id = 1 + (plan_id % 8), updated_at = now()
WHERE member_id % 2500 = 0;

-- 2. 50 members move (member_id % 10000 = 17): to Columbus, OH (or Chicago if already there)
UPDATE oltp.member_plan_history SET effective_end = CURRENT_DATE - 1
WHERE effective_end IS NULL AND member_id % 10000 = 17;

UPDATE oltp.members
SET city     = CASE WHEN zip_code = '43215' THEN 'Chicago' ELSE 'Columbus' END,
    state    = CASE WHEN zip_code = '43215' THEN 'IL'      ELSE 'OH'       END,
    zip_code = CASE WHEN zip_code = '43215' THEN '60601'   ELSE '43215'    END,
    updated_at = now()
WHERE member_id % 10000 = 17;

-- New coverage periods start today for both groups
INSERT INTO oltp.member_plan_history (member_id, plan_id, city, state, zip_code, effective_start)
SELECT member_id, plan_id, city, state, zip_code, CURRENT_DATE
FROM oltp.members
WHERE member_id % 2500 = 0 OR member_id % 10000 = 17;

-- 3. 30 providers flip network status (provider_id % 500 = 1)       → SCD2 on dim_provider
UPDATE oltp.provider_network_history SET effective_end = CURRENT_DATE - 1
WHERE effective_end IS NULL AND provider_id % 500 = 1;

UPDATE oltp.providers
SET network_status = CASE network_status WHEN 'In-Network' THEN 'Out-of-Network' ELSE 'In-Network' END,
    updated_at = now()
WHERE provider_id % 500 = 1;

INSERT INTO oltp.provider_network_history (provider_id, network_status, specialty, effective_start)
SELECT provider_id, network_status, specialty, CURRENT_DATE
FROM oltp.providers WHERE provider_id % 500 = 1;

-- 4. Every Pending claim is adjudicated today and paid at 75% of allowed
UPDATE oltp.claim_lines cl
SET line_status = 'Paid', paid_amount = round(cl.allowed_amount * 0.75, 2)
FROM oltp.claims c
WHERE c.claim_id = cl.claim_id AND c.claim_status = 'Pending';

UPDATE oltp.claims SET claim_status = 'Paid', processed_date = now()
WHERE claim_status = 'Pending';

-- 5. 100 paid claims are re-adjudicated: payment reduced by 5%      → upsert of existing facts
UPDATE oltp.claim_lines cl
SET paid_amount = round(cl.paid_amount * 0.95, 2), line_status = 'Adjusted'
FROM oltp.claims c
WHERE c.claim_id = cl.claim_id AND c.claim_status = 'Paid' AND c.claim_id % 20000 = 5
  AND cl.line_status = 'Paid';

UPDATE oltp.claims SET claim_status = 'Adjusted', processed_date = now()
WHERE claim_status = 'Paid' AND claim_id % 20000 = 5;

-- 6. New claims today: one office visit for each of the 200 members who changed plan
INSERT INTO oltp.claims (member_id, provider_id, claim_type, service_date, received_date,
                         processed_date, claim_status, primary_diagnosis_code)
SELECT member_id, 301 + (member_id / 2500), 'Professional', CURRENT_DATE, CURRENT_DATE,
       now(), 'Paid', 'Z00.0'                                   -- Z00.0: general examination
FROM oltp.members
WHERE member_id % 2500 = 0
ORDER BY member_id;

INSERT INTO oltp.claim_lines (claim_id, line_number, procedure_code, diagnosis_code, service_date,
                              units, billed_amount, allowed_amount, paid_amount, line_status)
SELECT c.claim_id, l.line_number, l.procedure_code, 'Z00.0', c.service_date, 1,
       l.billed, round(l.billed * 0.55, 2), round(l.billed * 0.55 * pt.coinsurance_pct, 2), 'Paid'
FROM oltp.claims c
JOIN oltp.members m     ON m.member_id = c.member_id
JOIN oltp.plan_types pt ON pt.plan_id  = m.plan_id              -- paid under the NEW plan
CROSS JOIN (VALUES (1, '99213', 180.00), (2, '80054', 45.00)) AS l(line_number, procedure_code, billed)
WHERE c.service_date = CURRENT_DATE AND c.member_id % 2500 = 0;

-- Recompute header totals for everything touched today
UPDATE oltp.claims c
SET total_billed          = s.billed,
    total_allowed         = s.allowed,
    total_paid            = s.paid,
    member_responsibility = GREATEST(s.allowed - s.paid, 0)
FROM (SELECT claim_id, SUM(billed_amount) AS billed, SUM(allowed_amount) AS allowed, SUM(paid_amount) AS paid
      FROM oltp.claim_lines GROUP BY claim_id) s
WHERE s.claim_id = c.claim_id
  AND c.processed_date >= CURRENT_DATE;

COMMIT;

SELECT COUNT(*) FILTER (WHERE service_date = CURRENT_DATE)  AS new_claims_today,
       COUNT(*) FILTER (WHERE processed_date >= CURRENT_DATE) AS claims_processed_today
FROM oltp.claims;
