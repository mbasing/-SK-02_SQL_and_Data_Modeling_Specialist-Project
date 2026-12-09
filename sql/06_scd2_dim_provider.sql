-- ═══════════════════════════════════════════════════════════════
-- 06_scd2_dim_provider.sql — SCD Type 2 load for dw.dim_provider
-- Tracked (Type 2): network_status, specialty.
-- Overwritten (Type 1): npi, provider_name, provider_type, city, state, zip_code,
--                       network_effective_date.
-- Same pattern as dim_member: Step 0 history backfill, Step A close,
-- Step B insert, Step C Type 1 overwrite — one transaction, idempotent.
-- ═══════════════════════════════════════════════════════════════

BEGIN;

DROP TABLE IF EXISTS stg_provider;
CREATE TEMPORARY TABLE stg_provider AS
SELECT provider_id, npi, provider_name, provider_type, specialty, network_status,
       city, state, zip_code, network_effective_date
FROM oltp.providers;

-- STEP 0: backfill network history for providers never seen before.
-- The FIRST version is extended back to 1900-01-01: a provider can bill MedInsure before
-- being credentialed; those claims must load (and are flagged by the DQ report).
INSERT INTO dw.dim_provider (
    provider_id, npi, provider_name, provider_type, specialty, network_status,
    city, state, zip_code, network_effective_date,
    effective_start, effective_end, is_current
)
SELECT
    h.provider_id, s.npi, s.provider_name, s.provider_type, h.specialty, h.network_status,
    s.city, s.state, s.zip_code, s.network_effective_date,
    CASE WHEN ROW_NUMBER() OVER (PARTITION BY h.provider_id ORDER BY h.effective_start) = 1
         THEN DATE '1900-01-01' ELSE h.effective_start END,
    COALESCE(h.effective_end, DATE '9999-12-31'),
    h.effective_end IS NULL
FROM oltp.provider_network_history h
JOIN stg_provider s ON s.provider_id = h.provider_id
WHERE NOT EXISTS (SELECT 1 FROM dw.dim_provider d WHERE d.provider_id = h.provider_id)
ORDER BY h.provider_id, h.effective_start;

-- STEP A: close current versions whose tracked attributes changed
UPDATE dw.dim_provider d
SET effective_end = CURRENT_DATE - 1,
    is_current    = FALSE
FROM stg_provider s
WHERE d.provider_id = s.provider_id
  AND d.is_current  = TRUE
  AND (   d.network_status IS DISTINCT FROM s.network_status
       OR d.specialty      IS DISTINCT FROM s.specialty);

-- STEP B: new current version for changed providers (and brand-new ones without history)
INSERT INTO dw.dim_provider (
    provider_id, npi, provider_name, provider_type, specialty, network_status,
    city, state, zip_code, network_effective_date,
    effective_start, effective_end, is_current
)
SELECT
    s.provider_id, s.npi, s.provider_name, s.provider_type, s.specialty, s.network_status,
    s.city, s.state, s.zip_code, s.network_effective_date,
    CASE WHEN EXISTS (SELECT 1 FROM dw.dim_provider h WHERE h.provider_id = s.provider_id)
         THEN CURRENT_DATE ELSE DATE '1900-01-01' END,
    DATE '9999-12-31',
    TRUE
FROM stg_provider s
WHERE NOT EXISTS (SELECT 1 FROM dw.dim_provider d WHERE d.provider_id = s.provider_id AND d.is_current)
ORDER BY s.provider_id;

-- STEP C: Type 1 attributes — overwrite every version
UPDATE dw.dim_provider d
SET npi                    = s.npi,
    provider_name          = s.provider_name,
    provider_type          = s.provider_type,
    city                   = s.city,
    state                  = s.state,
    zip_code               = s.zip_code,
    network_effective_date = s.network_effective_date
FROM stg_provider s
WHERE d.provider_id = s.provider_id
  AND (   d.npi                    IS DISTINCT FROM s.npi
       OR d.provider_name          IS DISTINCT FROM s.provider_name
       OR d.provider_type          IS DISTINCT FROM s.provider_type
       OR d.city                   IS DISTINCT FROM s.city
       OR d.state                  IS DISTINCT FROM s.state
       OR d.zip_code               IS DISTINCT FROM s.zip_code
       OR d.network_effective_date IS DISTINCT FROM s.network_effective_date);

COMMIT;

ANALYZE dw.dim_provider;

-- Verification: no provider may have more than one is_current = TRUE row (expected: 0 rows)
SELECT provider_id, COUNT(*) AS current_versions
FROM dw.dim_provider
WHERE is_current
GROUP BY provider_id
HAVING COUNT(*) > 1;

SELECT COUNT(*)                            AS total_versions,
       COUNT(*) FILTER (WHERE is_current)  AS current_versions,
       COUNT(DISTINCT provider_id)         AS providers
FROM dw.dim_provider;
