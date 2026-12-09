# Deliverable 6 — Data Quality Report

These checks ran against the warehouse after the initial load and the day-2 incremental load.
Script: `sql/12_data_quality_checks.sql`. Full output: `outputs/06_data_quality.txt`.

Status rule: **PASS** if the pass rate is at least 99%, otherwise **FAIL**.

## Summary

| # | Check | Rows evaluated | Passed | Failed | Pass rate | Status |
|---|---|---:|---:|---:|---:|:---:|
| 1 | `fact_claim`: valid service `date_key` (exists in `dim_date`) | 1,999,898 | 1,999,898 | 0 | 100.000% | PASS |
| 2 | `fact_claim`: valid `member_key` (exists in `dim_member`) | 1,999,898 | 1,999,898 | 0 | 100.000% | PASS |
| 3 | `fact_claim`: valid `provider_key` (exists in `dim_provider`) | 1,999,898 | 1,999,898 | 0 | 100.000% | PASS |
| 4 | `fact_claim`: `total_paid <= total_allowed * 1.05` | 1,999,898 | 1,999,604 | 294 | 99.985% | PASS |
| 5 | `dim_member`: at most one `is_current = TRUE` row per member | 500,000 | 500,000 | 0 | 100.000% | PASS |
| 6 | `dim_provider`: at most one `is_current = TRUE` row per provider | 15,000 | 15,000 | 0 | 100.000% | PASS |
| 7 | Referential integrity: every `claim_id` in `fact_claim_line` exists in `fact_claim` | 7,539,781 | 7,539,781 | 0 | 100.000% | PASS |
| 8 | Orphaned procedure codes: line procedure code exists in `dim_procedure` | 7,539,781 | 7,533,114 | 6,667 | 99.912% | PASS |
| 9 | Anachronistic claims: `service_date >= provider network_effective_date` | 1,999,898 | 1,992,481 | 7,417 | 99.629% | PASS |
| 10 | ETL completeness: processed source claims loaded (not dead-lettered) | 2,000,200 | 1,999,898 | 302 | 99.985% | PASS |

**All 10 checks pass.** Checks 1–3 and 5–7 have zero failures, because the database enforces them:

- Checks 1–3 and 7 are guaranteed by foreign keys and by the lookup-then-dead-letter design of the fact loads.
- Checks 5 and 6 are guaranteed by the partial unique indexes `uq_dim_member_one_current` and `uq_dim_provider_one_current`.

The four checks with failures all trace back to known source-data defects. None of them is a pipeline error.

## Failure details

### Check 4 — Overpaid claims (294 claims, $83,480.48 overpaid)

Every failing claim has a paid-to-allowed ratio of exactly **1.12**. This is a systematic source-system pricing error, not rounding: one claim in every 5,000 is paid at 112% of the allowed amount.

**Action:** keep the claims in the fact table, because finance must see what was actually paid. Send the 294 claim ids to payment integrity for recovery. Q2, Q5 and the other analyses report what was actually paid.

### Check 8 — Orphaned procedure codes (6,667 lines)

The source column `claim_lines.procedure_code` is a legacy free-text field with no foreign key. The orphan codes all follow the pattern `T####`, for example `T0001` and `T0201` with 67 lines each. They are not valid CPT codes.

**Action:** the lines are loaded with `procedure_key = -2` ("Unknown procedure code"), so their money still reconciles to the claim header. Report the codes to the claims-intake team. If valid codes are supplied later, a Type 1 update of `dim_procedure` followed by a re-key of the lines fixes the history.

### Check 9 — Anachronistic claims (7,417 claims)

These claims have a service date earlier than the provider's `network_effective_date`. All of them belong to 150 providers whose credentialing date was recorded in 2024 while they were billing from January 2023. The top offenders are provider 200 (Cincinnati General Hospital, 375 claims) and provider 100 (Lansing General Hospital, 357 claims).

The pattern is a **back-dated credentialing record**: the date was overwritten at re-credentialing. The claims themselves are genuine.

**Action:** the warehouse still resolves these claims, because the first SCD2 version of each provider starts at 1900-01-01 ("known since the beginning"). Ask provider data management to restore the original credentialing dates.

### Check 10 — Dead-lettered claims (302 claims)

All 302 claims are in `dw.etl_dead_letter` with the reason *"Member version not found for service date (no coverage)"*. Their service dates fall between 2023-01-10 and 2025-06-19, and each one is **before the member's enrollment date**. No `dim_member` version covers those dates, so there is no correct `member_key` (or `plan_key`) to assign.

Loading these claims with a guessed key would misattribute cost to the wrong plan, so the load parks them instead. Their 1,113 claim lines are skipped by the line load and counted in its reconciliation.

**Action:** return the claims to the source team. Either the enrollment date is wrong or the claim was keyed to the wrong member. Once the source is corrected, the next incremental run picks them up automatically, because the dead-letter table is unique on (`target_table`, `source_key`, `reason`) and the fact upsert is idempotent.

## Reconciliation, run on every load

The fact loads end with a reconciliation query. Both reconcile exactly after day 2:

| Measure | Value |
|---|---|
| Source processed claims | 2,000,200 = 1,999,898 loaded + 302 dead-lettered |
| Total paid: source vs `fact_claim` + dead-letter | $2,346,480,898.84 = $2,346,480,898.84 |
| Line paid vs header paid (loaded claims) | equal |
| Duplicate `claim_id` in `fact_claim` / (`claim_id`, `line_number`) in `fact_claim_line` | 0 / 0 |
