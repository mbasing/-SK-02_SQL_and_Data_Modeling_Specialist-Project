-- ═══════════════════════════════════════════════════════════════
-- 04_load_type1_dims.sql — dim_plan, dim_diagnosis, dim_procedure (SCD Type 1)
-- Type 1 = overwrite in place: INSERT … ON CONFLICT (natural key) DO UPDATE.
-- Idempotent. Placeholder rows (-1, -2) come from the DDL and are never touched.
-- ═══════════════════════════════════════════════════════════════

-- ── dim_plan ──────────────────────────────────────────────────
INSERT INTO dw.dim_plan (plan_id, plan_code, plan_name, plan_type, metal_tier, annual_deductible,
                         oop_max, coinsurance_pct, monthly_premium, oon_covered)
SELECT plan_id, plan_code, plan_name, plan_type, metal_tier, annual_deductible,
       oop_max, coinsurance_pct, monthly_premium, oon_covered
FROM oltp.plan_types
ORDER BY plan_id
ON CONFLICT (plan_id) DO UPDATE SET
    plan_code         = EXCLUDED.plan_code,
    plan_name         = EXCLUDED.plan_name,
    plan_type         = EXCLUDED.plan_type,
    metal_tier        = EXCLUDED.metal_tier,
    annual_deductible = EXCLUDED.annual_deductible,
    oop_max           = EXCLUDED.oop_max,
    coinsurance_pct   = EXCLUDED.coinsurance_pct,
    monthly_premium   = EXCLUDED.monthly_premium,
    oon_covered       = EXCLUDED.oon_covered;

-- ── dim_diagnosis: ICD-10 code with its chapter (category) denormalized ──
INSERT INTO dw.dim_diagnosis (diagnosis_code, description, block_code, category_code, category_name, is_billable)
SELECT diagnosis_code, description, block_code, chapter_code, chapter_name, is_billable
FROM oltp.diagnosis_codes
ORDER BY diagnosis_code
ON CONFLICT (diagnosis_code) DO UPDATE SET
    description   = EXCLUDED.description,
    block_code    = EXCLUDED.block_code,
    category_code = EXCLUDED.category_code,
    category_name = EXCLUDED.category_name,
    is_billable   = EXCLUDED.is_billable;

-- ── dim_procedure: CPT code with category / subcategory ───────
INSERT INTO dw.dim_procedure (procedure_code, description, category, subcategory)
SELECT procedure_code, description, category, subcategory
FROM oltp.procedure_codes
ORDER BY procedure_code
ON CONFLICT (procedure_code) DO UPDATE SET
    description = EXCLUDED.description,
    category    = EXCLUDED.category,
    subcategory = EXCLUDED.subcategory;

-- Verify
SELECT (SELECT COUNT(*) FROM dw.dim_plan)                                AS plans,
       (SELECT COUNT(*) FROM dw.dim_diagnosis WHERE diagnosis_key > 0)   AS diagnosis_codes,
       (SELECT COUNT(*) FROM dw.dim_procedure WHERE procedure_key > 0)   AS procedure_codes,
       (SELECT COUNT(*) FROM dw.dim_diagnosis WHERE diagnosis_key < 0)
     + (SELECT COUNT(*) FROM dw.dim_procedure WHERE procedure_key < 0)   AS placeholder_rows;
