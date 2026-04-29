# Milestone 3 Replication Guide

This document is the exact recipe we used to complete Milestone 3 and regenerate the archived Milestone 3 outputs in `results_milestone3/`.

If you want to reproduce the same Milestone 3 implementation and parameter sweep that produced the checked-in report, use the exact source snapshot below rather than current `main`.

## 1. Exact source snapshot

Use commit `0f8dda5` (`Implement milestone 3 hybrid index and results`).

Why this matters:

- `results_milestone3/` was generated from that milestone 3 implementation.
- Later commits added autoresearch infrastructure and changed the hybrid benchmark files, so `HEAD` is not the exact result-producing code path.

To move to the exact snapshot:

```bash
git checkout 0f8dda5
```

If you prefer to stay on a branch, create one from that commit:

```bash
git checkout -b m3-repro 0f8dda5
```

## 2. Files that implement Milestone 3

The Milestone 3 work lives in these files at commit `0f8dda5`:

- `competitors/hybrid_pgm_lipp.h`
- `benchmarks/benchmark_hybrid_pgm_lipp.h`
- `benchmarks/benchmark_hybrid_pgm_lipp.cc`
- `scripts/run_milestone3.sh`
- `scripts/analysis_milestone3.py`

The benchmark executable is enabled by `CMakeLists.txt`, which includes `benchmarks/benchmark_hybrid_pgm_lipp.cc`.

## 3. What we changed for Milestone 3

Milestone 2 used a naive flush: once the DynamicPGM buffer became too large, it synchronously pushed buffered keys into LIPP. That was correct, but the flush could stall foreground operations.

Milestone 3 replaced that with a double-buffered, cooperative flush:

1. Bulk-load the initial dataset into LIPP.
2. Send all new inserts to an `active_pgm_` buffer.
3. Once the active buffer crosses a trigger threshold, freeze it into `frozen_pgm_` and immediately reopen a fresh empty active buffer.
4. Materialize the frozen buffer into a sorted vector `frozen_items_`.
5. On every foreground operation, migrate only a bounded number of keys from `frozen_items_` into LIPP.
6. During lookup:
   - check the active buffer first if the key is inside its tracked min/max range,
   - then check the frozen buffer if present and the key is inside its tracked range,
   - then fall back to LIPP.
7. During range query, scan active and frozen buffers only if the query range overlaps their tracked key ranges, then scan LIPP.

This keeps correctness simple:

- no keys are dropped,
- inserts are still visible while a flush is in progress,
- and no persistent auxiliary structure is used beyond LIPP plus DynamicPGM buffers.

## 4. Exact hybrid hyperparameters and what they mean

The hybrid template in `competitors/hybrid_pgm_lipp.h` is:

```cpp
HybridPGMLIPP<KeyType, SearchClass, pgm_error, trigger_bps, max_frozen_keys, flush_budget>
```

Meaning of each parameter:

- `SearchClass`: search refinement used inside DynamicPGM (`BinarySearch`, `ExponentialSearch`, or `InterpolationSearch` in the result-producing sweep).
- `pgm_error`: DynamicPGM epsilon.
- `trigger_bps`: base freeze trigger in basis points of the initial bulk-loaded key count.
- `max_frozen_keys`: hard cap on the frozen-buffer size.
- `flush_budget`: how many frozen keys to migrate into LIPP per foreground step before workload-based adaptation.

### 4.1 Runtime adaptation logic

The trigger and flush budget are not used raw; the implementation adapts them:

- Base trigger threshold:

```text
min(max(4096, base_key_count * trigger_bps / 10000), max_frozen_keys)
```

- Workload classification begins only after at least `16384` total operations.
- A workload is treated as lookup-heavy if lookups are at least 70% and inserts are at most 30%.
- A workload is treated as insert-heavy if inserts are at least 70% and lookups are at most 30%.

Adaptation:

- lookup-heavy:
  - effective trigger = base trigger / 2
  - effective flush budget = `flush_budget * 4`
- insert-heavy:
  - effective trigger = `min(max_frozen_keys, base trigger * 2)`
  - effective flush budget = `max(1, flush_budget / 2)`
- otherwise:
  - use the base trigger and raw flush budget

There is also an insert-side emergency rule:

- if `active_count_ > max_frozen_keys`, flushing is temporarily boosted to at least `flush_budget * 4`.

## 5. Exact hybrid sweep used in Milestone 3

The result-producing benchmark file (`benchmarks/benchmark_hybrid_pgm_lipp.cc` at `0f8dda5`) swept exactly three hybrid candidates for each mixed workload.

### 5.1 Mixed 10% insert / 90% lookup (`0.100000i`)

1. `ExponentialSearch-e64-t25-m16384-b64`
2. `BinarySearch-e128-t50-m32768-b32`
3. `InterpolationSearch-e128-t25-m32768-b64`

### 5.2 Mixed 90% insert / 10% lookup (`0.900000i`)

1. `BinarySearch-e64-t50-m131072-b16`
2. `BinarySearch-e128-t100-m262144-b8`
3. `ExponentialSearch-e128-t50-m131072-b16`

Those strings correspond to:

```text
SearchClass - e<pgm_error> - t<trigger_bps> - m<max_frozen_keys> - b<flush_budget>
```

## 6. Optimal hyperparameters from the archived 3-run averages

These are the best configurations selected by `scripts/analysis_milestone3.py` from the CSVs in `results_milestone3/`.

### 6.1 Best Milestone 3 hybrid configuration per dataset/workload

| Dataset | Workload | Best hybrid config | Avg throughput (Mops/s) | Index size (bytes) |
| --- | --- | --- | ---: | ---: |
| Books | 90% insert / 10% lookup | `BinarySearch-e64-t50-m131072-b16` | 0.427629 | 11,750,042,232 |
| Books | 10% insert / 90% lookup | `BinarySearch-e128-t50-m32768-b32` | 0.414258 | 11,818,401,600 |
| Facebook | 90% insert / 10% lookup | `ExponentialSearch-e128-t50-m131072-b16` | 0.454256 | 12,650,407,672 |
| Facebook | 10% insert / 90% lookup | `ExponentialSearch-e64-t25-m16384-b64` | 0.444590 | 12,700,725,744 |
| OSMC | 90% insert / 10% lookup | `BinarySearch-e64-t50-m131072-b16` | 0.402413 | 20,402,463,448 |
| OSMC | 10% insert / 90% lookup | `ExponentialSearch-e64-t25-m16384-b64` | 0.448830 | 20,602,652,576 |

### 6.2 Best baseline configuration per dataset/workload

LIPP has no hyperparameters in this benchmark. DynamicPGM was selected by average throughput from its built-in sweep.

| Dataset | Workload | DynamicPGM best | DynamicPGM throughput (Mops/s) | LIPP throughput (Mops/s) |
| --- | --- | --- | ---: | ---: |
| Books | 90% insert / 10% lookup | `InterpolationSearch`, epsilon `256` | 0.405588 | 1.179166 |
| Books | 10% insert / 90% lookup | `InterpolationSearch`, epsilon `128` | 0.157526 | 3.069023 |
| Facebook | 90% insert / 10% lookup | `BinarySearch`, epsilon `64` | 0.398770 | 1.564477 |
| Facebook | 10% insert / 90% lookup | `BinarySearch`, epsilon `64` | 0.155932 | 2.796063 |
| OSMC | 90% insert / 10% lookup | `BinarySearch`, epsilon `256` | 0.360231 | 1.090732 |
| OSMC | 10% insert / 90% lookup | `BinarySearch`, epsilon `256` | 0.149019 | 2.204447 |

## 7. End-to-end replication steps

These steps regenerate the Milestone 3 CSVs, summary table, report, and plots.

### 7.1 Prerequisites

You need:

- Linux
- `cmake`
- a C++17 compiler
- Boost with the `chrono` component
- Python 3 with `pandas` and `matplotlib`
- `wget` or `curl`

### 7.2 Build and run locally

From the repository root:

```bash
git checkout 0f8dda5
bash scripts/download_dataset.sh
bash scripts/build_benchmark.sh
bash scripts/generate_workloads.sh
BENCHMARK_REPEATS=3 bash scripts/run_milestone3.sh
python3 scripts/analysis_milestone3.py
```

What each step does:

- `download_dataset.sh` downloads:
  - `data/fb_100M_public_uint64`
  - `data/books_100M_public_uint64`
  - `data/osmc_100M_public_uint64`
- `build_benchmark.sh` builds:
  - `build/benchmark`
  - `build/generate`
- `generate_workloads.sh` creates the mixed workloads used by Milestone 3:
  - `*_ops_2M_0.000000rq_0.500000nl_0.900000i_0m_mix`
  - `*_ops_2M_0.000000rq_0.500000nl_0.100000i_0m_mix`
- `run_milestone3.sh` runs DynamicPGM, LIPP, and HybridPGMLIPP on all 3 datasets and both mixed workloads with 3 repeats.
- `analysis_milestone3.py` selects the best configuration per index, writes the report, and creates plots.

### 7.3 Slurm path used for cluster execution

If you are running on the course cluster, the repo already includes a ready-made Milestone 3 job:

```bash
git checkout 0f8dda5
bash scripts/download_dataset.sh
bash scripts/submit_milestone3.sh
```

That submits `scripts/task3_job.slurm`, which does:

```bash
module load anaconda3/2023.3
cmake -S . -B build
cmake --build build -j
bash scripts/run_milestone3.sh
python3 scripts/analysis_milestone3.py
```

## 8. Expected output files

After a successful run, you should have:

- `results_milestone3/*_results_table.csv`
- `results_milestone3/milestone3_best_configs.csv`
- `results_milestone3/milestone3_report.md`
- `results_milestone3/throughput_books_mixed_90_insert.png`
- `results_milestone3/throughput_books_mixed_10_insert.png`
- `results_milestone3/throughput_fb_mixed_90_insert.png`
- `results_milestone3/throughput_fb_mixed_10_insert.png`
- `results_milestone3/throughput_osmc_mixed_90_insert.png`
- `results_milestone3/throughput_osmc_mixed_10_insert.png`
- `results_milestone3/index_size_books_mixed_90_insert.png`
- `results_milestone3/index_size_books_mixed_10_insert.png`
- `results_milestone3/index_size_fb_mixed_90_insert.png`
- `results_milestone3/index_size_fb_mixed_10_insert.png`
- `results_milestone3/index_size_osmc_mixed_90_insert.png`
- `results_milestone3/index_size_osmc_mixed_10_insert.png`

## 9. How to sanity-check that your rerun matches ours

The most important verification points are:

1. `results_milestone3/milestone3_best_configs.csv` should select the same best hybrid labels shown in Section 6.
2. The result CSVs should contain exactly three hybrid rows per workload, matching the six candidate strings in Section 5.
3. The report should state the same qualitative pattern:
   - the Milestone 3 hybrid beats DynamicPGM on all six mixed-workload settings,
   - but it does not beat LIPP on any of the archived runs.

Throughput numbers may move slightly on different CPUs or under different system noise, but on comparable hardware the best-config identities should match the archived results above.

## 10. Short summary of what Milestone 3 achieved

Milestone 3 completed the assignment by replacing the Milestone 2 synchronous flush with a double-buffered, incremental migration scheme:

- `active_pgm_` absorbs new inserts,
- `frozen_pgm_` preserves visibility during migration,
- bounded `flush_budget` work is paid incrementally on foreground operations,
- and simple range gating avoids probing buffer structures when the key cannot be present.

That implementation is exactly what produced the archived `results_milestone3/` outputs and the optimal hyperparameters listed in this guide.
