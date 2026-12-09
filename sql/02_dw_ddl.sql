-- ═══════════════════════════════════════════════════════════════
-- 02_dw_ddl.sql — MedInsure claims data warehouse (star schema, schema "dw")
-- Deliverable 2. Rerunnable: drops and recreates the dw schema (all data lost).
-- Design rationale: docs/01_dimensional_model_design.md
-- ═══════════════════════════════════════════════════════════════

DROP SCHEMA IF EXISTS dw CASCADE;
CREATE SCHEMA dw;

-- ── dim_date (calendar year only; role-plays as service & processed date) ──
CREATE TABLE dw.dim_date (
    date_key          INT          PRIMARY KEY,       -- YYYYMMDD: readable, compact, sorts chronologically
    full_date         DATE         NOT NULL UNIQUE,
    day_of_week       SMALLINT     NOT NULL,          -- ISO: 1 = Monday … 7 = Sunday
    day_name          VARCHAR(9)   NOT NULL,
    day_of_month      SMALLINT     NOT NULL,
    day_of_year       SMALLINT     NOT NULL,
    week_of_year      SMALLINT     NOT NULL,          -- ISO week
    month_number      SMALLINT     NOT NULL,
    month_name        VARCHAR(9)   NOT NULL,
    month_short       CHAR(3)      NOT NULL,
    month_start_date  DATE         NOT NULL,          -- first day of the month: easy monthly grouping/joins
    quarter_number    SMALLINT     NOT NULL,
    quarter_name      CHAR(2)      NOT NULL,          -- 'Q1' .. 'Q4'
    year_number       SMALLINT     NOT NULL,
    year_month        CHAR(7)      NOT NULL,          -- '2025-01'
    is_weekend        BOOLEAN      NOT NULL,
    is_holiday        BOOLEAN      NOT NULL DEFAULT FALSE,
    holiday_name      VARCHAR(30)
);

-- ── dim_plan (SCD Type 1) ─────────────────────────────────────
CREATE TABLE dw.dim_plan (
    plan_key           SERIAL        PRIMARY KEY,
    plan_id            SMALLINT      NOT NULL UNIQUE,      -- natural key (oltp.plan_types)
    plan_code          VARCHAR(10)   NOT NULL,
    plan_name          VARCHAR(50)   NOT NULL,
    plan_type          VARCHAR(4)    NOT NULL,             -- HMO | PPO | EPO | HDHP
    metal_tier         VARCHAR(10)   NOT NULL,
    annual_deductible  NUMERIC(8,2)  NOT NULL,
    oop_max            NUMERIC(8,2)  NOT NULL,
    coinsurance_pct    NUMERIC(3,2)  NOT NULL,             -- share the plan pays in-network
    monthly_premium    NUMERIC(8,2)  NOT NULL,
    oon_covered        BOOLEAN       NOT NULL              -- FALSE for HMO/EPO (emergencies excepted)
);

-- ── dim_diagnosis (SCD Type 1, ICD-10 with chapter hierarchy denormalized) ──
CREATE TABLE dw.dim_diagnosis (
    diagnosis_key   SERIAL        PRIMARY KEY,
    diagnosis_code  VARCHAR(8)    NOT NULL UNIQUE,
    description     VARCHAR(200)  NOT NULL,
    block_code      VARCHAR(3)    NOT NULL,     -- 3-character ICD-10 category, e.g. 'I10'
    category_code   VARCHAR(7)    NOT NULL,     -- ICD-10 chapter range, e.g. 'I00-I99'
    category_name   VARCHAR(120)  NOT NULL,     -- ICD-10 chapter name ("diagnosis category" for Finance)
    is_billable     BOOLEAN       NOT NULL
);
-- Placeholders: facts never hold a NULL diagnosis key
INSERT INTO dw.dim_diagnosis (diagnosis_key, diagnosis_code, description, block_code, category_code, category_name, is_billable)
VALUES (-1, 'N/A',     'Not Applicable (no diagnosis on claim/line)', 'N/A', 'N/A', 'Not Applicable', FALSE),
       (-2, 'UNKNOWN', 'Unknown code (not in ICD-10 reference)',      'UNK', 'UNK', 'Unknown',        FALSE);

-- ── dim_procedure (SCD Type 1, CPT with category hierarchy) ───
CREATE TABLE dw.dim_procedure (
    procedure_key   SERIAL        PRIMARY KEY,
    procedure_code  VARCHAR(7)    NOT NULL UNIQUE,     -- CPT codes are 5 chars; 7 leaves room for the placeholders
    description     VARCHAR(200)  NOT NULL,
    category        VARCHAR(40)   NOT NULL,
    subcategory     VARCHAR(60)   NOT NULL
);
INSERT INTO dw.dim_procedure (procedure_key, procedure_code, description, category, subcategory)
VALUES (-1, 'N/A',     'Not Applicable (no procedure on line)',   'Not Applicable', 'Not Applicable'),
       (-2, 'UNKNOWN', 'Unknown code (not in CPT reference)',     'Unknown',        'Unknown');

-- ── dim_member (SCD Type 2: tracks plan_id, state, zip_code) ──
CREATE TABLE dw.dim_member (
    member_key         SERIAL       PRIMARY KEY,       -- surrogate: one per member VERSION
    member_id          INT          NOT NULL,          -- natural key — NOT unique (one row per version)
    member_number      CHAR(10)     NOT NULL,
    first_name         VARCHAR(50)  NOT NULL,          -- Type 1
    last_name          VARCHAR(50)  NOT NULL,          -- Type 1
    date_of_birth      DATE         NOT NULL,          -- Type 1
    gender             CHAR(1)      NOT NULL,          -- Type 1
    city               VARCHAR(50)  NOT NULL,          -- moves with zip_code
    state              CHAR(2)      NOT NULL,          -- Type 2 (tracked)
    zip_code           CHAR(5)      NOT NULL,          -- Type 2 (tracked)
    plan_id            SMALLINT     NOT NULL,          -- Type 2 (tracked): plan in force for this version
    enrollment_date    DATE         NOT NULL,
    -- SCD Type 2 columns (inclusive range; open version ends 9999-12-31, never NULL)
    effective_start    DATE         NOT NULL,          -- first version starts at enrollment (no coverage before)
    effective_end      DATE         NOT NULL DEFAULT '9999-12-31',
    is_current         BOOLEAN      NOT NULL DEFAULT TRUE,
    source_updated_at  TIMESTAMP,
    CHECK (effective_end >= effective_start)
);
-- Date-range lookup used by the fact load (natural key + service date)
CREATE INDEX idx_dim_member_daterange ON dw.dim_member(member_id, effective_start, effective_end);
-- Guard: at most ONE current version per member
CREATE UNIQUE INDEX uq_dim_member_one_current ON dw.dim_member(member_id) WHERE is_current;

-- ── dim_provider (SCD Type 2: tracks network_status, specialty) ──
CREATE TABLE dw.dim_provider (
    provider_key            SERIAL       PRIMARY KEY,
    provider_id             INT          NOT NULL,     -- natural key — NOT unique
    npi                     CHAR(10)     NOT NULL,     -- Type 1
    provider_name           VARCHAR(100) NOT NULL,     -- Type 1
    provider_type           VARCHAR(20)  NOT NULL,     -- Type 1: Physician | Hospital | Facility
    specialty               VARCHAR(50)  NOT NULL,     -- Type 2 (tracked)
    network_status          VARCHAR(15)  NOT NULL,     -- Type 2 (tracked): In-Network | Out-of-Network
    city                    VARCHAR(50)  NOT NULL,
    state                   CHAR(2)      NOT NULL,
    zip_code                CHAR(5)      NOT NULL,
    network_effective_date  DATE         NOT NULL,     -- first credentialed: used by the anachronistic-claims DQ check
    -- SCD Type 2 columns. The FIRST version starts 1900-01-01: services before credentialing are
    -- billable (out of network), so those claims load and are flagged by DQ instead of being rejected.
    effective_start         DATE         NOT NULL,
    effective_end           DATE         NOT NULL DEFAULT '9999-12-31',
    is_current              BOOLEAN      NOT NULL DEFAULT TRUE,
    CHECK (effective_end >= effective_start)
);
CREATE INDEX idx_dim_provider_daterange ON dw.dim_provider(provider_id, effective_start, effective_end);
CREATE UNIQUE INDEX uq_dim_provider_one_current ON dw.dim_provider(provider_id) WHERE is_current;

-- ── fact_claim — GRAIN: one row per adjudicated claim (header) ─────────────
-- Transaction fact. Re-adjudicated claims are updated in place (upsert on claim_id).
CREATE TABLE dw.fact_claim (
    claim_key              BIGSERIAL     PRIMARY KEY,
    -- Dimension foreign keys (all mandatory; unresolved claims go to etl_dead_letter)
    service_date_key       INT           NOT NULL REFERENCES dw.dim_date(date_key),
    processed_date_key     INT           NOT NULL REFERENCES dw.dim_date(date_key),   -- role-playing dim_date
    member_key             INT           NOT NULL REFERENCES dw.dim_member(member_key),
    provider_key           INT           NOT NULL REFERENCES dw.dim_provider(provider_key),
    plan_key               INT           NOT NULL REFERENCES dw.dim_plan(plan_key),   -- plan of the member version on the service date
    primary_diagnosis_key  INT           NOT NULL DEFAULT -1 REFERENCES dw.dim_diagnosis(diagnosis_key),
    -- Degenerate dimensions
    claim_id               INT           NOT NULL,       -- OLTP claim id: drill-through + parent link for lines
    claim_type             VARCHAR(15)   NOT NULL,       -- Professional | Outpatient | Inpatient | Emergency
    claim_status           VARCHAR(10)   NOT NULL,       -- Paid | Denied | Adjusted
    denial_reason          VARCHAR(60),                  -- NULL unless Denied
    -- Measures
    line_count             SMALLINT      NOT NULL,
    total_billed           NUMERIC(12,2) NOT NULL,
    total_allowed          NUMERIC(12,2) NOT NULL,
    total_paid             NUMERIC(12,2) NOT NULL,
    member_responsibility  NUMERIC(12,2) NOT NULL,
    is_denied              SMALLINT      NOT NULL CHECK (is_denied IN (0,1)),  -- additive flag: SUM = denied claims
    days_to_process        SMALLINT      NOT NULL,       -- non-additive: average it, never sum
    etl_loaded_at          TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT uq_fact_claim_claim_id UNIQUE (claim_id) -- one row per claim: reloads are idempotent
);
-- Every FK has an index (Deliverable 5 explains each one)
CREATE INDEX idx_fc_service_date   ON dw.fact_claim(service_date_key);
CREATE INDEX idx_fc_processed_date ON dw.fact_claim(processed_date_key);
CREATE INDEX idx_fc_member         ON dw.fact_claim(member_key);
CREATE INDEX idx_fc_provider       ON dw.fact_claim(provider_key);
CREATE INDEX idx_fc_plan           ON dw.fact_claim(plan_key);
CREATE INDEX idx_fc_diagnosis      ON dw.fact_claim(primary_diagnosis_key);

-- ── fact_claim_line — GRAIN: one row per service line within an adjudicated claim ──
CREATE TABLE dw.fact_claim_line (
    claim_line_key     BIGSERIAL     PRIMARY KEY,
    claim_key          BIGINT        NOT NULL REFERENCES dw.fact_claim(claim_key),  -- found via degenerate claim_id
    -- Keys copied from the header at load time (no join through fact_claim needed)
    service_date_key   INT           NOT NULL REFERENCES dw.dim_date(date_key),
    member_key         INT           NOT NULL REFERENCES dw.dim_member(member_key),
    provider_key       INT           NOT NULL REFERENCES dw.dim_provider(provider_key),
    plan_key           INT           NOT NULL REFERENCES dw.dim_plan(plan_key),
    procedure_key      INT           NOT NULL DEFAULT -1 REFERENCES dw.dim_procedure(procedure_key),
    diagnosis_key      INT           NOT NULL DEFAULT -1 REFERENCES dw.dim_diagnosis(diagnosis_key),
    -- Degenerate dimensions
    claim_id           INT           NOT NULL,
    line_number        SMALLINT      NOT NULL,
    line_status        VARCHAR(10)   NOT NULL,
    -- Measures
    units              SMALLINT      NOT NULL,
    billed_amount      NUMERIC(10,2) NOT NULL,
    allowed_amount     NUMERIC(10,2) NOT NULL,
    paid_amount        NUMERIC(10,2) NOT NULL,
    etl_loaded_at      TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT uq_fact_claim_line UNIQUE (claim_id, line_number)   -- grain natural key: idempotent reloads
);
CREATE INDEX idx_fcl_claim        ON dw.fact_claim_line(claim_key);
CREATE INDEX idx_fcl_service_date ON dw.fact_claim_line(service_date_key);
CREATE INDEX idx_fcl_member       ON dw.fact_claim_line(member_key);
CREATE INDEX idx_fcl_provider     ON dw.fact_claim_line(provider_key);
CREATE INDEX idx_fcl_plan         ON dw.fact_claim_line(plan_key);
CREATE INDEX idx_fcl_procedure    ON dw.fact_claim_line(procedure_key);
CREATE INDEX idx_fcl_diagnosis    ON dw.fact_claim_line(diagnosis_key);

-- ── ETL control: high-water marks ─────────────────────────────
CREATE TABLE dw.etl_control (
    table_name       VARCHAR(30)  PRIMARY KEY,
    high_water_mark  TIMESTAMP    NOT NULL,   -- latest oltp.claims.processed_date already loaded
    last_run_at      TIMESTAMP,
    last_rows        BIGINT
);
INSERT INTO dw.etl_control (table_name, high_water_mark)
VALUES ('fact_claim', '1970-01-01'), ('fact_claim_line', '1970-01-01');

-- ── ETL dead-letter log: rows that could not be loaded (pipeline does not fail) ──
CREATE TABLE dw.etl_dead_letter (
    dead_letter_id  BIGSERIAL    PRIMARY KEY,
    target_table    VARCHAR(30)  NOT NULL,
    source_key      VARCHAR(40)  NOT NULL,      -- e.g. claim_id
    reason          VARCHAR(100) NOT NULL,
    member_id       INT,
    provider_id     INT,
    service_date    DATE,
    payload         JSONB        NOT NULL,      -- full source row for investigation / replay
    first_seen_at   TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    last_seen_at    TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT uq_dead_letter UNIQUE (target_table, source_key, reason)   -- reruns do not duplicate entries
);
