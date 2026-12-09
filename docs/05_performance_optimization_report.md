# Deliverable 5 — Performance Optimization Report

All figures come from `sql/11_performance.sql`. Every plan below is the verbatim output of that script.
Environment: PostgreSQL 16 in Docker. `fact_claim` has 1,999,898 rows and `fact_claim_line` has 7,539,781 rows.
Each plan was captured with `EXPLAIN (ANALYZE, BUFFERS)` on a warm cache.

## 1. Index strategy

### 1.1 Indexes on `dw.fact_claim`

| Index | Columns | Type | Size | Supports |
|---|---|---|---|---|
| `fact_claim_pkey` | `claim_key` | B-tree, unique (PK) | 43 MB | Line-to-header joins (`fact_claim_line.claim_key`) |
| `uq_fact_claim_claim_id` | `claim_id` | B-tree, unique | 57 MB | Idempotent upsert (`ON CONFLICT (claim_id)`) in 07; line-load lookup in 08; DQ check 7 |
| `idx_fc_service_date_covering` | `service_date_key` INCLUDE (`provider_key, member_key, plan_key, total_paid, is_denied`) | B-tree, **covering** | 90 MB | Selective date-range dashboards (a quarter or month), which it answers with an Index Only Scan; it replaced the plain `idx_fc_service_date` |
| `idx_fc_processed_date` | `processed_date_key` | B-tree | 17 MB | Q7 processing-lag analysis; operational "what was processed yesterday" lookups |
| `idx_fc_member` | `member_key` | B-tree | 35 MB | Q5 per-member cost, member drill-through, SCD2 version checks |
| `idx_fc_provider` | `provider_key` | B-tree | 18 MB | Q1/Q8 provider drill-through, single-provider statements |
| `idx_fc_plan` | `plan_key` | B-tree | 12 MB | Q2 denial rate by plan when filtered to one plan |
| `idx_fc_diagnosis` | `primary_diagnosis_key` | B-tree | 18 MB | Q3 top diagnoses when filtered to one diagnosis or chapter |

### 1.2 Indexes on `dw.fact_claim_line`

| Index | Columns | Type | Size | Supports |
|---|---|---|---|---|
| `fact_claim_line_pkey` | `claim_line_key` | B-tree, unique (PK) | 162 MB | Surrogate identity |
| `uq_fact_claim_line` | `claim_id, line_number` | B-tree, unique | 270 MB | Idempotent upsert of lines in 08 (natural key) |
| `idx_fcl_claim` | `claim_key` | B-tree | 124 MB | Header-to-line join; DQ check 7 |
| `idx_fcl_service_date` | `service_date_key` | B-tree | 51 MB | Date-filtered procedure analysis |
| `idx_fcl_member` / `idx_fcl_provider` / `idx_fcl_plan` | one FK each | B-tree | 81 / 65 / 46 MB | Drill-through from the header dimensions |
| `idx_fcl_procedure` | `procedure_key` | B-tree | 57 MB | Q4 procedure-cost ranking for one procedure; DQ check 8 |
| `idx_fcl_diagnosis` | `diagnosis_key` | B-tree | 56 MB | Line-level diagnosis drill-through |

### 1.3 Indexes deliberately not created

| Candidate | Why it was rejected |
|---|---|
| `fact_claim(claim_status)`, `fact_claim(claim_type)`, `fact_claim(is_denied)` | Low cardinality: 4, 3 and 2 values. Any single value matches at least 1% of the table, usually 24–72%, so the planner prefers a Seq Scan anyway. Each extra index costs about 15–20 MB and slows every insert and upsert in the nightly load. |
| `fact_claim(total_paid)` / `(total_billed)` | Measures are aggregated, not filtered. No query in the workload has a range predicate on money. |
| Composite `fact_claim(provider_key, service_date_key)` | Q1 and Q8 read every provider over 1–3 years, which is most of the table, so a composite would not be chosen. The covering index already serves the selective date-range pattern. |
| Extra covering or composite indexes on `fact_claim_line` | The table has 7.5M rows and already carries 9 indexes (≈ 910 MB, larger than the heap). Every additional index adds write cost to the most expensive load step (08, about 19 minutes initially). Line-level analytics such as Q4 aggregate whole years and are Seq-Scan-shaped. |
| Index on `dim_*` attribute columns (`specialty`, `state`, `plan_type`) | The dimensions are small (≤ 750k rows) and are hashed whole in every join. Filtering happens after the join. |

### 1.4 Write-overhead trade-off

`fact_claim` carries 8 indexes (≈ 290 MB) on a heap of about 262 MB (33,492 pages × 8 kB). The nightly incremental load touches about 27k claims and 100k lines, so index maintenance costs only seconds.
We accept that cost for the FK indexes because the dashboards drill through by member and provider. Status, type and measure columns get no index (section 1.3).

## 2. Query plan analysis

### 2.1 Q1 — Top 20 providers by paid amount, with year-over-year change (baseline)

```text
 Sort  (cost=109532.17..109533.57 rows=562 width=151) (actual time=3485.154..3485.160 rows=20 loops=1)
   Sort Key: r.paid_rank
   Sort Method: quicksort  Memory: 27kB
   Buffers: shared hit=33926
   ->  Merge Join  (cost=108778.95..109506.50 rows=562 width=151) (actual time=3485.106..3485.148 rows=20 loops=1)
         Merge Cond: (cur.provider_id = r.provider_id)
         Buffers: shared hit=33926
         ->  Index Scan using uq_dim_provider_one_current on dim_provider cur  (cost=0.29..673.57 rows=15000 width=43) (actual time=0.035..0.051 rows=29 loops=1)
               Buffers: shared hit=4
         ->  Sort  (cost=108778.66..108780.72 rows=825 width=84) (actual time=3436.590..3436.595 rows=20 loops=1)
               Sort Key: r.provider_id
               Sort Method: quicksort  Memory: 26kB
               Buffers: shared hit=33922
               ->  Subquery Scan on r  (cost=108716.01..108738.70 rows=825 width=84) (actual time=3436.537..3436.560 rows=20 loops=1)
                     Buffers: shared hit=33922
                     ->  WindowAgg  (cost=108716.01..108730.45 rows=825 width=86) (actual time=3436.533..3436.553 rows=20 loops=1)
                           Run Condition: (rank() OVER (?) <= 20)
                           Buffers: shared hit=33922
                           ->  Sort  (cost=108716.01..108718.07 rows=825 width=76) (actual time=3436.495..3436.500 rows=21 loops=1)
                                 Sort Key: yoy.paid DESC
                                 Sort Method: quicksort  Memory: 1296kB
                                 Buffers: shared hit=33922
                                 ->  Subquery Scan on yoy  (cost=103313.55..108676.05 rows=825 width=76) (actual time=3409.242..3430.466 rows=15000 loops=1)
                                       Filter: (yoy.year_number = 2025)
                                       Rows Removed by Filter: 15000
                                       Buffers: shared hit=33922
                                       ->  WindowAgg  (cost=103313.55..106613.55 rows=165000 width=78) (actual time=3409.233..3428.031 rows=30000 loops=1)
                                             Buffers: shared hit=33922
                                             ->  Sort  (cost=103313.55..103726.05 rows=165000 width=46) (actual time=3409.194..3412.631 rows=30000 loops=1)
                                                   Sort Key: dp.provider_id, dd.year_number
                                                   Sort Method: quicksort  Memory: 2367kB
                                                   Buffers: shared hit=33922
                                                   ->  HashAggregate  (cost=86952.06..89014.56 rows=165000 width=46) (actual time=3387.766..3401.481 rows=30000 loops=1)
                                                         Group Key: dp.provider_id, dd.year_number
                                                         Batches: 1  Memory Usage: 18449kB
                                                         Buffers: shared hit=33922
                                                         ->  Hash Join  (cost=1016.08..72237.00 rows=1471506 width=12) (actual time=17.112..2123.654 rows=1504312 loops=1)
                                                               Hash Cond: (fc.service_date_key = dd.date_key)
                                                               Buffers: shared hit=33922
                                                               ->  Hash Join  (cost=874.67..68228.82 rows=1471506 width=14) (actual time=14.882..1530.418 rows=1504312 loops=1)
                                                                     Hash Cond: (fc.provider_key = dp.provider_key)
                                                                     Buffers: shared hit=33871
                                                                     ->  Seq Scan on fact_claim fc  (cost=0.00..63490.69 rows=1471506 width=14) (actual time=0.043..517.208 rows=1504312 loops=1)
                                                                           Filter: ((service_date_key >= 20240101) AND (service_date_key <= 20251231))
                                                                           Rows Removed by Filter: 495586
                                                                           Buffers: shared hit=33492
                                                                     ->  Hash  (cost=599.30..599.30 rows=22030 width=8) (actual time=14.764..14.765 rows=22030 loops=1)
                                                                           Buckets: 32768  Batches: 1  Memory Usage: 1117kB
                                                                           Buffers: shared hit=379
                                                                           ->  Seq Scan on dim_provider dp  (cost=0.00..599.30 rows=22030 width=8) (actual time=0.011..7.434 rows=22030 loops=1)
                                                                                 Buffers: shared hit=379
                                                               ->  Hash  (cost=91.18..91.18 rows=4018 width=6) (actual time=2.212..2.212 rows=4018 loops=1)
                                                                     Buckets: 4096  Batches: 1  Memory Usage: 189kB
                                                                     Buffers: shared hit=51
                                                                     ->  Seq Scan on dim_date dd  (cost=0.00..91.18 rows=4018 width=6) (actual time=0.034..1.239 rows=4018 loops=1)
                                                                           Buffers: shared hit=51
 Planning:
   Buffers: shared hit=288 read=6
 Planning Time: 1.319 ms
 JIT:
   Functions: 45
   Options: Inlining false, Optimization false, Expressions true, Deforming true
   Timing: Generation 5.096 ms, Inlining 0.000 ms, Optimization 1.334 ms, Emission 47.326 ms, Total 53.756 ms
 Execution Time: 3522.135 ms
```

**Interpretation.** The plan filters `fact_claim` to 2024–2025 with a single Seq Scan, which returns 1,504,312 of 1,999,898 rows (75%). It hash-joins to `dim_provider` and `dim_date`, aggregates to 30,000 provider-year groups in a HashAggregate, then runs a `LAG` window, keeps 2025 and applies the `rank() <= 20` run condition.
**The most expensive node is the HashAggregate on `(provider_id, year_number)`**: 3,401 ms cumulative, of which about 1,280 ms is its own work above the joins. The joins themselves cost about 1,600 ms, and the Seq Scan underneath is only 517 ms.
Everything is served from shared buffers (`shared hit=33922`, no reads), and the aggregate fits in memory (18 MB, one batch). The query is CPU-bound by joining and aggregating 1.5M rows, not I/O-bound.

### 2.2 Q6 — Monthly claim trend with 3-month moving average (baseline)

```text
 WindowAgg  (cost=57572.00..57612.37 rows=132 width=144) (actual time=1236.962..1251.672 rows=36 loops=1)
   Buffers: shared hit=33687
   ->  Finalize GroupAggregate  (cost=57572.00..57607.75 rows=132 width=56) (actual time=1236.931..1251.379 rows=36 loops=1)
         Group Key: dd.year_month
         Buffers: shared hit=33687
         ->  Gather Merge  (cost=57572.00..57602.80 rows=264 width=56) (actual time=1236.887..1251.190 rows=108 loops=1)
               Workers Planned: 2
               Workers Launched: 2
               Buffers: shared hit=33687
               ->  Sort  (cost=56571.97..56572.30 rows=132 width=56) (actual time=1222.434..1222.441 rows=36 loops=3)
                     Sort Key: dd.year_month
                     Sort Method: quicksort  Memory: 29kB
                     Buffers: shared hit=33687
                     Worker 0:  Sort Method: quicksort  Memory: 29kB
                     Worker 1:  Sort Method: quicksort  Memory: 29kB
                     ->  Partial HashAggregate  (cost=56565.68..56567.33 rows=132 width=56) (actual time=1222.274..1222.304 rows=36 loops=3)
                           Group Key: dd.year_month
                           Batches: 1  Memory Usage: 48kB
                           Buffers: shared hit=33673
                           Worker 0:  Batches: 1  Memory Usage: 48kB
                           Worker 1:  Batches: 1  Memory Usage: 48kB
                           ->  Hash Join  (cost=141.41..48303.88 rows=826180 width=16) (actual time=2.295..781.878 rows=666566 loops=3)
                                 Hash Cond: (fc.service_date_key = dd.date_key)
                                 Buffers: shared hit=33673
                                 ->  Parallel Seq Scan on fact_claim fc  (cost=0.00..45991.46 rows=826180 width=12) (actual time=0.013..262.470 rows=666566 loops=3)
                                       Filter: ((service_date_key >= 20230101) AND (service_date_key <= 20251231))
                                       Rows Removed by Filter: 67
                                       Buffers: shared hit=33492
                                 ->  Hash  (cost=91.18..91.18 rows=4018 width=12) (actual time=2.224..2.225 rows=4018 loops=3)
                                       Buckets: 4096  Batches: 1  Memory Usage: 205kB
                                       Buffers: shared hit=153
                                       ->  Seq Scan on dim_date dd  (cost=0.00..91.18 rows=4018 width=12) (actual time=0.049..1.254 rows=4018 loops=3)
                                             Buffers: shared hit=153
 Planning:
   Buffers: shared hit=35
 Planning Time: 0.282 ms
 Execution Time: 1251.811 ms
```

**Interpretation.** PostgreSQL runs this query in parallel: 2 workers plus the leader each scan a third of `fact_claim` (666,566 rows per loop, 99.99% of the table survives the 2023–2025 filter). Each process hash-joins its share to `dim_date` and pre-aggregates to 36 months. A Gather Merge then combines the 3 × 36 partial groups, and the `AVG() OVER (ROWS 2 PRECEDING)` window runs on only 36 rows.
**The most expensive node is the parallel Hash Join to `dim_date`** (about 782 ms per worker, of which about 520 ms is above the scan), followed by the Partial HashAggregate (about 440 ms). The window function is negligible.
Like Q1, the query aggregates nearly the whole fact table, so no B-tree index can remove the work. Only pre-aggregation can.

## 3. Optimizations applied

### 3.1 Covering index on `service_date_key`

```sql
CREATE INDEX idx_fc_service_date_covering ON dw.fact_claim (service_date_key)
    INCLUDE (provider_key, member_key, plan_key, total_paid, is_denied);
DROP INDEX dw.idx_fc_service_date;   -- superseded
VACUUM (ANALYZE) dw.fact_claim;      -- sets the visibility map so Index Only Scan is possible
```

**Honest result for Q1 and Q6: the plans did not change.** After the index was built, both queries still chose a Seq Scan, with identical node shapes and buffer counts.
Q1 took 3,522 ms before and 2,925 ms after; Q6 took 1,252 ms before and 1,352 ms after. These differences are run-to-run noise, not an improvement.
The planner is right: Q1 reads 75% and Q6 reads almost 100% of the table, and a sequential read of 33k pages is cheaper than walking the index.

**Where the covering index does pay off is a selective date range.** For example, a dashboard tile showing the top providers for one quarter (Q4 2025, about 11% of claims):

```text
 Limit  (cost=10640.02..10640.07 rows=20 width=36) (actual time=141.637..141.644 rows=20 loops=1)
   Buffers: shared hit=587 read=1317
   ->  Sort  (cost=10640.02..10677.73 rows=15084 width=36) (actual time=141.635..141.638 rows=20 loops=1)
         Sort Key: (sum(total_paid)) DESC
         Sort Method: top-N heapsort  Memory: 26kB
         Buffers: shared hit=587 read=1317
         ->  HashAggregate  (cost=10050.09..10238.64 rows=15084 width=36) (actual time=131.572..138.123 rows=15247 loops=1)
               Group Key: provider_key
               Batches: 1  Memory Usage: 8977kB
               Buffers: shared hit=587 read=1317
               ->  Index Only Scan using idx_fc_service_date_covering on fact_claim fc  (cost=0.43..9033.68 rows=203282 width=10) (actual time=0.033..42.504 rows=231096 loops=1)
                     Index Cond: ((service_date_key >= 20251001) AND (service_date_key <= 20251231))
                     Heap Fetches: 415
                     Buffers: shared hit=587 read=1317
 Planning:
   Buffers: shared hit=4
 Planning Time: 0.200 ms
 Execution Time: 141.756 ms
```

The same query with index scans disabled:

```text
 Limit  (cost=51436.19..51436.24 rows=20 width=36) (actual time=279.597..279.705 rows=20 loops=1)
   Buffers: shared hit=33492
   ->  Sort  (cost=51436.19..51473.90 rows=15084 width=36) (actual time=279.596..279.701 rows=20 loops=1)
         Sort Key: (sum(total_paid)) DESC
         Sort Method: top-N heapsort  Memory: 26kB
         Buffers: shared hit=33492
         ->  Finalize HashAggregate  (cost=50846.26..51034.81 rows=15084 width=36) (actual time=270.843..276.691 rows=15247 loops=1)
               Group Key: provider_key
               Batches: 1  Memory Usage: 8977kB
               Buffers: shared hit=33492
               ->  Gather  (cost=47414.65..50620.00 rows=30168 width=36) (actual time=222.216..236.469 rows=43139 loops=1)
                     Workers Planned: 2
                     Workers Launched: 2
                     Buffers: shared hit=33492
                     ->  Partial HashAggregate  (cost=46414.65..46603.20 rows=15084 width=36) (actual time=204.894..212.409 rows=14380 loops=3)
                           Group Key: provider_key
                           Batches: 1  Memory Usage: 8977kB
                           Buffers: shared hit=33492
                           Worker 0:  Batches: 1  Memory Usage: 8977kB
                           Worker 1:  Batches: 1  Memory Usage: 8977kB
                           ->  Parallel Seq Scan on fact_claim fc  (cost=0.00..45991.14 rows=84701 width=10) (actual time=0.034..133.891 rows=77032 loops=3)
                                 Filter: ((service_date_key >= 20251001) AND (service_date_key <= 20251231))
                                 Rows Removed by Filter: 589601
                                 Buffers: shared hit=33492
 Planning:
   Buffers: shared hit=4
 Planning Time: 0.186 ms
 Execution Time: 279.837 ms
```

| Q4-2025 tile | Plan | Buffers | Execution time |
|---|---|---|---|
| Without index | Parallel Seq Scan, 3 processes | 33,492 | 279.8 ms |
| With covering index | Index Only Scan (Heap Fetches 415) | 1,904 | 141.8 ms |

The index reads **94% fewer pages** and finishes in half the time using a **single process**, which leaves the other cores free for concurrent dashboard users.
`Heap Fetches: 415` shows that the visibility map is almost fully set. Only the pages touched by the day-2 upserts after the last VACUUM need a heap visit. Autovacuum keeps this low after each nightly load.

### 3.2 Materialized view for the monthly trend (fix for Q6)

`dw.mv_monthly_claims_summary` has the grain month × claim_type × plan_type × network_status and holds 1,160 rows.
It stores only additive measures (claim counts, denied counts, billed, allowed, paid). Rates and averages are recomputed from these sums at query time, so they stay correct at any roll-up level.
The view has a unique index `uq_mv_monthly_claims_summary` on its grain columns, which is what `REFRESH ... CONCURRENTLY` requires.

Q6 rewritten against the materialized view:

```text
 WindowAgg  (cost=62.53..63.73 rows=37 width=168) (actual time=1.399..1.501 rows=36 loops=1)
   Buffers: shared hit=32
   ->  Sort  (cost=62.53..62.62 rows=37 width=104) (actual time=1.385..1.388 rows=36 loops=1)
         Sort Key: mv_monthly_claims_summary.year_month
         Sort Method: quicksort  Memory: 26kB
         Buffers: shared hit=32
         ->  HashAggregate  (cost=60.92..61.57 rows=37 width=104) (actual time=1.305..1.327 rows=36 loops=1)
               Group Key: mv_monthly_claims_summary.year_month
               Batches: 1  Memory Usage: 48kB
               Buffers: shared hit=32
               ->  Seq Scan on mv_monthly_claims_summary  (cost=0.00..49.40 rows=1152 width=31) (actual time=0.009..0.704 rows=1152 loops=1)
                     Filter: ((year_month >= '2023-01'::bpchar) AND (year_month <= '2025-12'::bpchar))
                     Rows Removed by Filter: 8
                     Buffers: shared hit=32
 Planning:
   Buffers: shared hit=21
 Planning Time: 0.201 ms
 Execution Time: 1.543 ms
```

| Q6 | Rows scanned | Buffers | Execution time |
|---|---|---|---|
| Base tables (baseline) | ≈ 2.0M fact rows | 33,687 | 1,251.8 ms |
| Materialized view | 1,152 rows | 32 | **1.5 ms** (about 800× faster) |

**Correctness check:** the script compares Q6 on the base tables with Q6 on the materialized view using `EXCEPT` in both directions. Both returned 0 rows, so the results are identical.

### 3.3 Refresh strategy

- **When:** nightly, as the last ETL step, right after `07_load_fact_claim.sql` and `08_load_fact_claim_line.sql` finish and reconcile. The materialized view can never be fresher than the facts, and the business reviews trends monthly, so the view is never more than one load behind.
- **How:** `REFRESH MATERIALIZED VIEW CONCURRENTLY dw.mv_monthly_claims_summary;` takes about 7 s. It builds the new contents beside the old ones and swaps the diff in, so dashboards can keep reading during the refresh. A plain `REFRESH` is about as fast but takes an exclusive lock.
- **Then:** `ANALYZE dw.mv_monthly_claims_summary;`
- **Late-arriving claims:** a claim adjusted months later changes an old month. A full refresh handles this automatically. At 1,160 rows a full refresh is cheaper than any incremental scheme.

## 4. Summary

| Query | Before | After | Technique |
|---|---|---|---|
| Q1 top providers YoY (2 years, 75% of the table) | 3,522 ms | 2,925 ms (noise, same plan) | None effective. The query reads most of the table; a Seq Scan is optimal. A provider-year materialized view would be the next step if Q1 became a hot dashboard. |
| Q6 monthly trend | 1,252 ms | **1.5 ms** | Materialized view at month × type × plan type × network grain |
| Quarter-level provider tile | 280 ms, 33,492 buffers | **142 ms, 1,904 buffers** | Covering index plus VACUUM (Index Only Scan) |
