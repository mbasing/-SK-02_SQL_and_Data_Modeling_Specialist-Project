# Deliverable 1 — Dimensional Model Design: MedInsure Claims Data Warehouse

## 1. Context and goals

MedInsure's Claims Analytics team reports directly against the 3NF OLTP claims system. The warehouse
must answer four business needs without touching OLTP:

| Need | How the model serves it |
|---|---|
| Provider Performance Report (6 h today) | `fact_claim` keyed by `provider_key` + date, pre-summed money measures, covering index, monthly MV |
| Member Utilization Dashboard (crashes OLTP) | `fact_claim` × `dim_member` / `dim_plan` / `dim_date`, one join per dimension |
| "Paid per diagnosis category last quarter" | `dim_diagnosis` carries the ICD-10 chapter (category) denormalized on every code |
| 3-year history of member plan changes for audit | `dim_member` is SCD Type 2: every plan/address version kept with effective dates, independent of OLTP's 18-month retention |

Business process: **health-insurance claims adjudication** (a claim is submitted, adjudicated and paid or denied).

Schemas: source system in `oltp`, warehouse in `dw`.

## 2. Fact tables

### 2.1 `fact_claim` — header grain

**Grain:** one row per adjudicated (non-pending) claim — one member's visit/encounter with one
billing provider, as processed by MedInsure.

| Column group | Columns |
|---|---|
| Dimension keys | `service_date_key`, `processed_date_key` (both role-playing `dim_date`), `member_key`, `provider_key`, `plan_key`, `primary_diagnosis_key` |
| Degenerate dimensions | `claim_id` (natural key of the grain, `UNIQUE`), `claim_type`, `claim_status`, `denial_reason` |
| Measures (additive) | `line_count`, `total_billed`, `total_allowed`, `total_paid`, `member_responsibility`, `is_denied` (0/1 flag so `SUM` = denied count) |
| Measures (non-additive) | `days_to_process` (average it, never sum) |

**Type: transaction fact table.** Each row records one discrete business event (the adjudication of
a claim) at the moment it happens; rows are not re-snapshotted on a schedule. Claims that are
re-adjudicated (`Adjusted`) receive a new `processed_date` in the source and are **updated in place**
by the idempotent upsert, so the table always shows the latest adjudication.
An *accumulating snapshot* (received → adjudicated → paid → appealed milestones) was considered and
rejected: the source only exposes `received_date` and `processed_date`, so there are no further
milestones to accumulate. A *periodic snapshot* (e.g. monthly member exposure) answers a different
question and can be added later without changing these tables.

### 2.2 `fact_claim_line` — line grain

**Grain:** one row per service line within an adjudicated claim (one procedure billed on one claim).

| Column group | Columns |
|---|---|
| Parent link | `claim_key` → `fact_claim` (looked up through the degenerate `claim_id`) |
| Dimension keys | `service_date_key`, `member_key`, `provider_key`, `plan_key`, `procedure_key`, `diagnosis_key` |
| Degenerate dimensions | `claim_id`, `line_number` (`UNIQUE (claim_id, line_number)`), `line_status` |
| Measures (additive) | `units`, `billed_amount`, `allowed_amount`, `paid_amount` |

**Type: transaction fact table** — one row per billed service line, the finest grain the source offers.
Member, provider, plan and date keys are **copied from the header fact** at load time, so line-level
queries need no join through `fact_claim` and both facts always agree on "who/where/when".

Why two facts? Header measures (claim count, denial flag, days to process) are not true at line grain
(summing a claim count over lines would multiply it), and procedure-level analysis is impossible at
header grain. Each fact keeps only measures that are true at its grain.

## 3. Dimensions and SCD decisions

| Dimension | SCD type | Tracked attributes | Justification |
|---|---|---|---|
| `dim_date` | — (static) | — | Generated once for 2020–2030 (calendar year only, no fiscal calendar). Role-plays as service date and processed date. |
| `dim_member` | **Type 2** | `plan_id`, `state`, `zip_code` | Compliance needs a 3-year history of plan changes; utilization by plan must use the plan **in force on the service date**. Name, DOB, gender are Type 1 (corrections, overwrite). |
| `dim_provider` | **Type 2** | `network_status`, `specialty` | In- vs out-of-network cost and denial analysis must use the status **on the service date**, not today's. Name/NPI/address are Type 1. |
| `dim_diagnosis` | Type 1 | — | ICD-10 codes rarely change; a corrected description should apply to all history. Category (chapter) and block are denormalized onto each code (snowflake → star). |
| `dim_procedure` | Type 1 | — | Same reasoning for CPT codes; category and subcategory denormalized. |
| `dim_plan` | Type 1 | — | Plan attributes (deductible, OOP max, coinsurance) are reference data; history of *which* plan a member had lives in `dim_member` (Type 2 on `plan_id`). |

### SCD Type 2 conventions

- Surrogate keys (`SERIAL`) — required because a natural key appears once per version.
- `effective_start` / `effective_end` are **inclusive** dates; the open version ends `9999-12-31`
  (not NULL) so `service_date BETWEEN effective_start AND effective_end` matches exactly one version.
- `is_current` + a partial unique index `(natural_key) WHERE is_current` makes two current versions impossible.
- **Members:** the first version starts on the **enrollment date** (from `member_plan_history`). A claim
  with a service date before enrollment has no coverage — it cannot be matched and is written to the
  dead-letter table instead of being loaded with a wrong key.
- **Providers:** the first version starts on `1900-01-01`. A provider can legitimately render services
  before contracting with MedInsure (billed out-of-network), so the first known status is extended back
  in time; such claims are loaded and then **reported** by the data-quality check "anachronistic claims"
  (`service_date < network_effective_date`), which compares against the attribute
  `network_effective_date` kept on the dimension.
- Initial load: the full history is **backfilled** from `member_plan_history` / `provider_network_history`
  (the 3-year audit history MedInsure cannot keep in OLTP). Ongoing loads use the lab's
  **close-then-insert** pattern on the current OLTP snapshot with `IS DISTINCT FROM` change detection.

## 4. Conformed dimensions (shared with a future `fact_pharmacy`)

A pharmacy claim is also "a member, a plan, a prescriber, a date", so these dimensions are designed
to be reused unchanged by `fact_pharmacy`:

| Dimension | Role in `fact_pharmacy` |
|---|---|
| **`dim_member`** (primary conformed dimension) | The member who filled the prescription — same surrogate keys, same SCD2 versions, so medical + pharmacy cost per member lines up |
| `dim_date` | Fill date |
| `dim_plan` | Plan in force (pharmacy benefit) |
| `dim_provider` | Prescribing provider |

Because the keys and attribute definitions are identical, "total cost of care per member per plan"
becomes a drill-across of `fact_claim` and `fact_pharmacy` on the shared dimensions.

## 5. Degenerate dimensions

| Fact | Degenerate columns | Why no dimension table |
|---|---|---|
| `fact_claim` | `claim_id` | Unique per row; used for drill-through to OLTP/audit and to link line facts |
| `fact_claim` | `claim_type`, `claim_status`, `denial_reason` | 4–6 low-cardinality values with no further attributes; kept on the fact (a junk dimension `dim_claim_profile` is the alternative if more flags appear) |
| `fact_claim_line` | `claim_id`, `line_number`, `line_status` | Together `(claim_id, line_number)` is the line grain's natural key → `UNIQUE` constraint makes reloads idempotent |

## 6. Placeholder ("Not Applicable") members

| Dimension | Key | Meaning |
|---|---|---|
| `dim_diagnosis` | `-1` | Not Applicable — the source code is NULL (e.g. a line with no diagnosis pointer) |
| `dim_diagnosis` | `-2` | Unknown Code — a code is present but not in the ICD-10 reference |
| `dim_procedure` | `-1` | Not Applicable — no procedure code |
| `dim_procedure` | `-2` | Unknown Code — code not in the CPT reference (counted by the orphaned-procedure DQ check) |

Facts never hold NULL foreign keys, so an `INNER JOIN` to a dimension never silently drops claims.
`member_key`, `provider_key`, `plan_key` and the date keys are mandatory: a claim that cannot resolve
them goes to `etl_dead_letter` rather than to a placeholder, because a paid claim without a member is
a genuine data error that must be investigated.

## 7. ETL control objects

| Object | Purpose |
|---|---|
| `etl_control` | High-water marks: `fact_claim` on `claims.processed_date`; `fact_claim_line` bounded by the header's mark (lines load only after their header) |
| `etl_dead_letter` | Claims whose member or provider version cannot be found for the service date — logged with the reason, pipeline continues |

## 8. Bus matrix

| Business process | dim_date | dim_member | dim_provider | dim_plan | dim_diagnosis | dim_procedure |
|---|---|---|---|---|---|---|
| Claims (header) `fact_claim` | ✔ (service, processed) | ✔ | ✔ | ✔ | ✔ (primary) | |
| Claims (line) `fact_claim_line` | ✔ (service) | ✔ | ✔ | ✔ | ✔ (line) | ✔ |
| Pharmacy (future) `fact_pharmacy` | ✔ (fill) | ✔ | ✔ (prescriber) | ✔ | | |
