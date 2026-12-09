-- ═══════════════════════════════════════════════════════════════
-- 05_scd2_dim_member.sql — SCD Type 2 load for dw.dim_member
-- Tracked (Type 2): plan_id, state, zip_code (city moves with zip_code).
-- Overwritten (Type 1): member_number, first_name, last_name, date_of_birth, gender.
--
-- Step 0  backfill the full coverage history of members never seen before
--         (oltp.member_plan_history: the 3-year audit history OLTP cannot retain)
-- Step A  CLOSE current versions whose tracked attributes changed (IS DISTINCT FROM)
-- Step B  INSERT a new current version for every member without one
-- Step C  overwrite Type 1 attributes on all versions
-- One transaction. Idempotent: a rerun on unchanged source closes and inserts nothing.
-- ═══════════════════════════════════════════════════════════════

BEGIN;

-- Stage the current OLTP snapshot (DROP first: rerunnable in the same session)
DROP TABLE IF EXISTS stg_member;
CREATE TEMPORARY TABLE stg_member AS
SELECT member_id, member_number, first_name, last_name, date_of_birth, gender,
       city, state, zip_code, plan_id, enrollment_date, updated_at AS source_updated_at
FROM oltp.members;
CREATE INDEX ON stg_member (member_id);
ANALYZE stg_member;

-- STEP 0: initial history backfill — one version per coverage period, for new members only.
-- The first version starts on the enrollment date: there is no coverage before it.
INSERT INTO dw.dim_member (
    member_id, member_number, first_name, last_name, date_of_birth, gender,
    city, state, zip_code, plan_id, enrollment_date,
    effective_start, effective_end, is_current, source_updated_at
)
SELECT
    h.member_id, s.member_number, s.first_name, s.last_name, s.date_of_birth, s.gender,
    h.city, h.state, h.zip_code, h.plan_id, s.enrollment_date,
    h.effective_start,
    COALESCE(h.effective_end, DATE '9999-12-31'),     -- open period → 9999-12-31, never NULL
    h.effective_end IS NULL,
    s.source_updated_at
FROM oltp.member_plan_history h
JOIN stg_member s ON s.member_id = h.member_id
WHERE NOT EXISTS (SELECT 1 FROM dw.dim_member d WHERE d.member_id = h.member_id)
ORDER BY h.member_id, h.effective_start;             -- deterministic surrogate keys

-- STEP A: close current versions whose tracked attributes changed.
-- effective_end is inclusive, so the old version ends yesterday.
UPDATE dw.dim_member d
SET effective_end = CURRENT_DATE - 1,
    is_current    = FALSE
FROM stg_member s
WHERE d.member_id  = s.member_id
  AND d.is_current = TRUE
  AND (   d.plan_id  IS DISTINCT FROM s.plan_id       -- NULL-safe: NULL vs value counts as a change
       OR d.state    IS DISTINCT FROM s.state
       OR d.zip_code IS DISTINCT FROM s.zip_code);

-- STEP B: insert a new current version for members without one (changed in Step A,
-- or brand new with no coverage history row).
INSERT INTO dw.dim_member (
    member_id, member_number, first_name, last_name, date_of_birth, gender,
    city, state, zip_code, plan_id, enrollment_date,
    effective_start, effective_end, is_current, source_updated_at
)
SELECT
    s.member_id, s.member_number, s.first_name, s.last_name, s.date_of_birth, s.gender,
    s.city, s.state, s.zip_code, s.plan_id, s.enrollment_date,
    CASE WHEN EXISTS (SELECT 1 FROM dw.dim_member h WHERE h.member_id = s.member_id)
         THEN CURRENT_DATE              -- changed member: new version starts today
         ELSE s.enrollment_date         -- first version ever: starts at enrollment
    END,
    DATE '9999-12-31',
    TRUE,
    s.source_updated_at
FROM stg_member s
WHERE NOT EXISTS (SELECT 1 FROM dw.dim_member d WHERE d.member_id = s.member_id AND d.is_current)
ORDER BY s.member_id;

-- STEP C: Type 1 attributes — corrections overwrite every version
UPDATE dw.dim_member d
SET member_number = s.member_number,
    first_name    = s.first_name,
    last_name     = s.last_name,
    date_of_birth = s.date_of_birth,
    gender        = s.gender
FROM stg_member s
WHERE d.member_id = s.member_id
  AND (   d.member_number IS DISTINCT FROM s.member_number
       OR d.first_name    IS DISTINCT FROM s.first_name
       OR d.last_name     IS DISTINCT FROM s.last_name
       OR d.date_of_birth IS DISTINCT FROM s.date_of_birth
       OR d.gender        IS DISTINCT FROM s.gender);

COMMIT;

ANALYZE dw.dim_member;

-- Verification: no member may have more than one is_current = TRUE row (expected: 0 rows)
SELECT member_id, COUNT(*) AS current_versions
FROM dw.dim_member
WHERE is_current
GROUP BY member_id
HAVING COUNT(*) > 1;

SELECT COUNT(*)                            AS total_versions,
       COUNT(*) FILTER (WHERE is_current)  AS current_versions,
       COUNT(DISTINCT member_id)           AS members
FROM dw.dim_member;
