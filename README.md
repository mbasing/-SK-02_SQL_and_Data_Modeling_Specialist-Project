# SK-02 Capstone — MedInsure Healthcare Claims Data Warehouse

MedInsure has a healthcare-claims OLTP system: about 500k members, 15k providers, 2M claims and 7.5M claim lines. This project builds a PostgreSQL star-schema warehouse on top of it, with:

- SCD Type 2 member and provider history
- idempotent incremental fact loads with a dead-letter queue and reconciliation
- 8 analytical queries
- index and materialized-view tuning
- a data-quality report

## Deliverables

| # | Deliverable | Where |
|---|---|---|
| 1 | Dimensional model design: grain, SCD decisions, conformed dimensions, bus matrix | [docs/01_dimensional_model_design.md](docs/01_dimensional_model_design.md) |
| 2 | Physical DDL | [sql/02_dw_ddl.sql](sql/02_dw_ddl.sql) |
| 3 | ETL SQL: dimensions, SCD2, incremental facts | [sql/03](sql/03_load_dim_date.sql) to [sql/08](sql/08_load_fact_claim_line.sql); day-2 test in [sql/09](sql/09_simulate_day2_changes.sql) and [sql/09b](sql/09b_verify_day2_history.sql) |
| 4 | Analytical queries Q1–Q8 | [sql/10_analytical_queries.sql](sql/10_analytical_queries.sql), output in [outputs/04_analytical_queries.txt](outputs/04_analytical_queries.txt) |
| 5 | Performance optimization report | [docs/05_performance_optimization_report.md](docs/05_performance_optimization_report.md), script [sql/11_performance.sql](sql/11_performance.sql) |
| 6 | Data quality report | [docs/06_data_quality_report.md](docs/06_data_quality_report.md), script [sql/12_data_quality_checks.sql](sql/12_data_quality_checks.sql) |

Every script has been run end to end. The console output of each stage is in [outputs/](outputs/).

## Setup

You need Docker Desktop. The container listens on host port **5434**, so it does not clash with a local PostgreSQL.

```bash
docker compose up -d                     # container medinsure-postgres, db medinsure, user/password postgres/postgres
```

`./sql` is mounted at `/sql` inside the container. Run each script with:

```bash
# On Git Bash for Windows, run `export MSYS_NO_PATHCONV=1` first
docker exec medinsure-postgres psql -U postgres -d medinsure -v ON_ERROR_STOP=1 -f /sql/<script>.sql
```

## Run order

| Step | Scripts | What it does | Time (approx.) |
|---|---|---|---|
| 1. Source | `00_create_source_oltp.sql`, `01_seed_source_oltp.sql` | Builds the `oltp` schema and generates deterministic synthetic data, including deliberate defects | about 15 min |
| 2. Warehouse | `02_dw_ddl.sql` | Creates the `dw` schema: dimensions, facts, `etl_control`, `etl_dead_letter` | seconds |
| 3. Initial load | `03` → `04` → `05` → `06` → `07` → `08` | Date dimension; Type 1 dimensions; SCD2 member and provider; `fact_claim`; `fact_claim_line` | about 27 min |
| 4. Day 2 | `09_simulate_day2_changes.sql`, then `04` → `08` again, then `09b_verify_day2_history.sql` | Plan changes, moves and network flips, pending claims paid, adjustments and new claims; incremental reload and verification | a few minutes |
| 5. Analytics | `10_analytical_queries.sql` | Q1–Q8 | about 1 min |
| 6. Performance | `11_performance.sql` | EXPLAIN ANALYZE, covering index, materialized view | about 30 s |
| 7. Data quality | `12_data_quality_checks.sql` | 10 checks with PASS/FAIL at a 99% threshold | about 15 s |

Every ETL script is **idempotent**: running it twice changes nothing. Fact loads read a high-water mark from `dw.etl_control`, and dimension and fact writes use `ON CONFLICT` upserts or SCD2 change detection with `IS DISTINCT FROM`.

## Design highlights

- **Grain**
  - `fact_claim`: one row per claim (header); the dashboard KPIs (paid, denied, days to process) are at this level.
  - `fact_claim_line`: one row per claim line (procedure); used for procedure cost analysis.
  - Both are transaction facts, upserted when a claim's status changes.
- **SCD Type 2**
  - `dim_member` tracks `plan_id`, `state` and `zip_code`; its history is backfilled from `member_plan_history`.
  - `dim_provider` tracks `network_status` and `specialty`.
  - Facts look up the version that was valid on the claim's service date, so a claim is always attributed to the plan and network status in force when care was delivered.
- **Placeholder rows:** `-1` means Not Applicable (no secondary diagnosis) and `-2` means Unknown code (an invalid procedure or diagnosis code). Lines still load and money still reconciles.
- **Dead-letter queue:** claims whose member had no coverage on the service date are parked in `dw.etl_dead_letter` instead of being loaded with a guessed key.

## Key results

| Area | Result |
|---|---|
| Initial load | 1,972,866 claims and 7,438,330 lines loaded; 302 claims dead-lettered; paid reconciles to the cent |
| Day-2 incremental | 250 member and 30 provider SCD2 versions; 27,099 claims and 101,734 lines upserted; rerun loads 0 |
| Final warehouse | 1,999,898 claims and 7,539,781 lines; $2,346,480,898.84 paid = source; 0 duplicates |
| Q6 monthly trend | 1,252 ms → **1.5 ms** using the materialized view `dw.mv_monthly_claims_summary` |
| Quarter-level provider tile | 33,492 → 1,904 buffers using the covering index (Index Only Scan) |
| Data quality | 10/10 checks PASS; failures trace to known source defects (see report) |

## Notes on the synthetic data

`01_seed_source_oltp.sql` generates data deterministically by hashing (`oltp.rnd(seed, salt)`), so every run produces the same rows.

- **Deliberate defects** for the data quality report:
  - claims dated before the member's enrollment, which are dead-lettered
  - 150 providers with a back-dated credentialing date, which produce anachronistic claims
  - `T####` invalid procedure codes
  - claims paid at 112% of allowed
- **High denial rate:** the denial rate is about 24% overall and rises from about 16% to 30% over 2023–2025. The cause is that 7,000 providers switch to out-of-network over time, and HMO/EPO plans deny out-of-network, non-emergency care. The trend is visible in Q4 and Q6 and is an artifact of the generator, not a warehouse error.
- **Duplicate provider names:** different providers can share a name, so Q1 and Q8 show `provider_id` alongside the name.
