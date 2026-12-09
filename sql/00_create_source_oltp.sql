-- ═══════════════════════════════════════════════════════════════
-- 00_create_source_oltp.sql — MedInsure claims processing system (3NF OLTP)
-- Rerunnable: drops and recreates the whole oltp schema.
-- ═══════════════════════════════════════════════════════════════

DROP SCHEMA IF EXISTS oltp CASCADE;
CREATE SCHEMA oltp;

-- ── Reference data ────────────────────────────────────────────
CREATE TABLE oltp.plan_types (
    plan_id            SMALLSERIAL   PRIMARY KEY,
    plan_code          VARCHAR(10)   NOT NULL UNIQUE,
    plan_name          VARCHAR(50)   NOT NULL,
    plan_type          VARCHAR(4)    NOT NULL CHECK (plan_type IN ('HMO','PPO','EPO','HDHP')),
    metal_tier         VARCHAR(10)   NOT NULL,
    annual_deductible  NUMERIC(8,2)  NOT NULL CHECK (annual_deductible >= 0),
    oop_max            NUMERIC(8,2)  NOT NULL CHECK (oop_max >= 0),
    coinsurance_pct    NUMERIC(3,2)  NOT NULL CHECK (coinsurance_pct BETWEEN 0 AND 1),  -- share the PLAN pays in-network
    monthly_premium    NUMERIC(8,2)  NOT NULL,
    oon_covered        BOOLEAN       NOT NULL,   -- HMO/EPO: no out-of-network benefit except emergencies
    updated_at         TIMESTAMP     NOT NULL DEFAULT now()
);

CREATE TABLE oltp.diagnosis_codes (               -- ICD-10-CM
    diagnosis_code     VARCHAR(8)    PRIMARY KEY,  -- e.g. 'I10.0'
    description        VARCHAR(200)  NOT NULL,
    block_code         CHAR(3)       NOT NULL,     -- 3-character category, e.g. 'I10'
    chapter_code       VARCHAR(7)    NOT NULL,     -- e.g. 'I00-I99'
    chapter_name       VARCHAR(120)  NOT NULL,     -- e.g. 'Diseases of the circulatory system'
    is_billable        BOOLEAN       NOT NULL DEFAULT TRUE,
    updated_at         TIMESTAMP     NOT NULL DEFAULT now()
);

CREATE TABLE oltp.procedure_codes (               -- CPT
    procedure_code     CHAR(5)       PRIMARY KEY,  -- e.g. '99213'
    description        VARCHAR(200)  NOT NULL,
    category           VARCHAR(40)   NOT NULL,     -- 'Evaluation & Management', 'Surgery', ...
    subcategory        VARCHAR(60)   NOT NULL,
    updated_at         TIMESTAMP     NOT NULL DEFAULT now()
);

-- ── Members ───────────────────────────────────────────────────
CREATE TABLE oltp.members (
    member_id          SERIAL        PRIMARY KEY,
    member_number      CHAR(10)      NOT NULL UNIQUE,     -- printed on the ID card
    first_name         VARCHAR(50)   NOT NULL,
    last_name          VARCHAR(50)   NOT NULL,
    date_of_birth      DATE          NOT NULL,
    gender             CHAR(1)       NOT NULL CHECK (gender IN ('F','M','U')),
    city               VARCHAR(50)   NOT NULL,
    state              CHAR(2)       NOT NULL,
    zip_code           CHAR(5)       NOT NULL,
    plan_id            SMALLINT      NOT NULL REFERENCES oltp.plan_types(plan_id),  -- CURRENT plan
    enrollment_date    DATE          NOT NULL,
    updated_at         TIMESTAMP     NOT NULL DEFAULT now()
);

-- One row per coverage period: a new row whenever plan, state or zip changes
CREATE TABLE oltp.member_plan_history (
    history_id         SERIAL        PRIMARY KEY,
    member_id          INT           NOT NULL REFERENCES oltp.members(member_id),
    plan_id            SMALLINT      NOT NULL REFERENCES oltp.plan_types(plan_id),
    city               VARCHAR(50)   NOT NULL,
    state              CHAR(2)       NOT NULL,
    zip_code           CHAR(5)       NOT NULL,
    effective_start    DATE          NOT NULL,
    effective_end      DATE,                              -- NULL = current period
    CHECK (effective_end IS NULL OR effective_end >= effective_start)
);
CREATE INDEX idx_mph_member_start ON oltp.member_plan_history(member_id, effective_start);

-- ── Providers ─────────────────────────────────────────────────
CREATE TABLE oltp.providers (
    provider_id            SERIAL       PRIMARY KEY,
    npi                    CHAR(10)     NOT NULL UNIQUE,  -- National Provider Identifier
    provider_name          VARCHAR(100) NOT NULL,
    provider_type          VARCHAR(20)  NOT NULL CHECK (provider_type IN ('Physician','Hospital','Facility')),
    specialty              VARCHAR(50)  NOT NULL,         -- CURRENT specialty
    network_status         VARCHAR(15)  NOT NULL CHECK (network_status IN ('In-Network','Out-of-Network')),  -- CURRENT
    city                   VARCHAR(50)  NOT NULL,
    state                  CHAR(2)      NOT NULL,
    zip_code               CHAR(5)      NOT NULL,
    network_effective_date DATE         NOT NULL,         -- first credentialed with MedInsure
    updated_at             TIMESTAMP    NOT NULL DEFAULT now()
);

CREATE TABLE oltp.provider_network_history (
    history_id         SERIAL       PRIMARY KEY,
    provider_id        INT          NOT NULL REFERENCES oltp.providers(provider_id),
    network_status     VARCHAR(15)  NOT NULL CHECK (network_status IN ('In-Network','Out-of-Network')),
    specialty          VARCHAR(50)  NOT NULL,
    effective_start    DATE         NOT NULL,
    effective_end      DATE,                              -- NULL = current
    CHECK (effective_end IS NULL OR effective_end >= effective_start)
);
CREATE INDEX idx_pnh_provider_start ON oltp.provider_network_history(provider_id, effective_start);

-- ── Claims ────────────────────────────────────────────────────
CREATE TABLE oltp.claims (
    claim_id               SERIAL        PRIMARY KEY,
    member_id              INT           NOT NULL REFERENCES oltp.members(member_id),
    provider_id            INT           NOT NULL REFERENCES oltp.providers(provider_id),
    claim_type             VARCHAR(15)   NOT NULL CHECK (claim_type IN ('Professional','Outpatient','Inpatient','Emergency')),
    service_date           DATE          NOT NULL,
    received_date          DATE          NOT NULL,
    processed_date         TIMESTAMP,                     -- NULL while Pending; drives incremental ETL
    claim_status           VARCHAR(10)   NOT NULL CHECK (claim_status IN ('Pending','Paid','Denied','Adjusted')),
    denial_reason          VARCHAR(60),
    primary_diagnosis_code VARCHAR(8)    REFERENCES oltp.diagnosis_codes(diagnosis_code),
    total_billed           NUMERIC(12,2) NOT NULL DEFAULT 0,
    total_allowed          NUMERIC(12,2) NOT NULL DEFAULT 0,
    total_paid             NUMERIC(12,2) NOT NULL DEFAULT 0,
    member_responsibility  NUMERIC(12,2) NOT NULL DEFAULT 0
);

CREATE TABLE oltp.claim_lines (
    claim_id           INT           NOT NULL REFERENCES oltp.claims(claim_id),
    line_number        SMALLINT      NOT NULL,
    procedure_code     VARCHAR(5)    NOT NULL,            -- legacy free-text field: NOT validated against procedure_codes
    diagnosis_code     VARCHAR(8)    REFERENCES oltp.diagnosis_codes(diagnosis_code),  -- NULL = no diagnosis pointer
    service_date       DATE          NOT NULL,
    units              SMALLINT      NOT NULL CHECK (units > 0),
    billed_amount      NUMERIC(10,2) NOT NULL CHECK (billed_amount >= 0),
    allowed_amount     NUMERIC(10,2) NOT NULL DEFAULT 0,
    paid_amount        NUMERIC(10,2) NOT NULL DEFAULT 0,
    line_status        VARCHAR(10)   NOT NULL,
    PRIMARY KEY (claim_id, line_number)
);

-- ── Helper: deterministic pseudo-random number in [0, 1) ──────
-- Same (seed, salt) → same number on every machine and every run.
CREATE FUNCTION oltp.rnd(seed BIGINT, salt BIGINT)
RETURNS DOUBLE PRECISION
LANGUAGE sql IMMUTABLE PARALLEL SAFE
AS $$
    SELECT (hashint8extended(seed, salt) & 2147483647)::double precision / 2147483648.0
$$;
