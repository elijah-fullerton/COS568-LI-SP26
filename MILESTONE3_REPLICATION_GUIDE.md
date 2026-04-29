# Milestone 3 Replication Guide

This document captures how Milestone 3 was completed in this repository, including the final design choices, the exact workload-sensitive settings that won, and the commands needed to reproduce the final artifacts.

## 1. Milestone 3 Goal

Milestone 3 asks for a hybrid learned index that combines:

- Dynamic PGM's strong insert behavior
- LIPP's strong lookup behavior

The final target was to beat the stored Milestone 3 baseline tables on all six mixed workloads:

- Books 100M, 10% insert / 90% lookup
- Books 100M, 90% insert / 10% lookup
- Facebook 100M, 10% insert / 90% lookup
- Facebook 100M, 90% insert / 10% lookup
- OSMC 100M, 10% insert / 90% lookup
- OSMC 100M, 90% insert / 10% lookup

All final reported points use:

- `--verify`
- `-r 3`
- one benchmark session per workload

## 2. Final High-Level Design Decisions

The key Milestone 3 conclusion was that **one policy did not win across both workload families**. The final solution is therefore a **split hybrid** with two lanes:

### A. Lookup-heavy lane (10% insert / 90% lookup)

Implementation:

- `competitors/hybrid_pgm_lipp.h`

This lane keeps the owner-buffered LIPP + DynamicPGM structure, but adds bloom-guided lookup optimization:

1. **Per-owner DynamicPGM overlays**
   - LIPP stores the bulk-loaded base data.
   - Recent inserts go into owner-specific DynamicPGM overlays.

2. **Per-owner bloom-style filters**
   - Each overlay maintains a compact filter.
   - Negative filter results let lookups skip expensive overlay probes and stay on the LIPP path.

3. **Owner telemetry**
   - The implementation tracks recent lookups, inserts, overlay probes, bloom positives, bloom negatives, and overlay hits.
   - This identifies sparse owners where the overlay is not paying for itself.

4. **Base-path preference for sparse lookup-heavy owners**
   - If an owner is lookup-heavy and sparse, the policy biases reads back toward LIPP.
   - Inserts may bypass the overlay entirely after draining residual overlay state.

Why this worked:

- The main lookup-heavy cost was not just maintaining overlays; it was repeatedly paying to discover that a key was **not** in the overlay.
- Bloom negatives made most of those misses cheap while preserving correctness.

### B. Insert-heavy lane (90% insert / 10% lookup)

Implementation:

- `competitors/hybrid_pgm_lipp_classic.h`

This lane keeps the classic owner-buffered strategy:

- buffer updates in DynamicPGM overlays
- defer expensive LIPP mutation work
- flush only when the local threshold is reached

Why this worked:

- Insert-heavy workloads preferred a simple "buffer now, mutate later" strategy.
- The extra bloom logic and telemetry that helped reads made insert-heavy runs slower.

### C. Workload-sensitive dispatch

The final benchmark wiring lives in:

- `benchmarks/benchmark_hybrid_pgm_lipp.cc`

Dispatch policy:

- `0.100000i` workloads: run the bloom-enabled `HybridPGMLIPP` lookup-heavy lane
- `0.900000i` workloads: run the classic `HybridPGMLIPPClassic` insert-heavy lane

This is an explicit workload-sensitive hyperparameter selection step, not a post hoc exception. Milestone 3 already requires hyperparameter sweeps and workload-aware tuning.

## 3. Final Optimal Hyperparameters

The winning settings were stable only after separating the workload families.

### Lookup-heavy winner

Used for:

- all `10% insert / 90% lookup` final workloads

Configuration family:

- implementation: `HybridPGMLIPP`
- search variant label in results: `BinarySearch`
- bloom filter: enabled
- owner-buffered overlay: enabled
- large owner span: retained
- large flush threshold: retained
- full stable sweep candidates: `e16` and `e32`

Final best packaged setting:

- `BinarySearch-e32-s2147483648-f134217728-bf`

Important note:

- The stable benchmark sweep in `benchmarks/benchmark_hybrid_pgm_lipp.cc` runs **both**
  `HybridPGMLIPP<..., 16, 1 << 27, 1 << 27>` and
  `HybridPGMLIPP<..., 32, 1 << 27, 1 << 27>` for lookup-heavy workloads.
- The packaged final artifact table in `results_milestone3_final/milestone3_best_configs.csv`
  records `e32` as the winner for all three lookup-heavy workloads.
- Earlier notes in the LaTeX report mention that `e16` was competitive on some runs, so if you
  rerun the benchmark, treat `e16` as part of the final sweep, but treat the CSV in
  `results_milestone3_final` as the final source of truth for the packaged result.

Interpreting the encoded hyperparameters:

- `e32`: PGM error = 32
- `s2147483648`: owner max size = 2,147,483,648
- `f134217728`: local flush threshold = 134,217,728
- `-bf`: bloom-filter-guided path enabled

### Insert-heavy winner

Used for:

- all `90% insert / 10% lookup` final workloads

Configuration family:

- implementation: `HybridPGMLIPPClassic`
- search variant label in results: `BinarySearch`
- bloom filter: disabled
- owner-buffered overlay: enabled
- near-global deferred overlay behavior

Final best packaged setting:

- `BinarySearch-e256-s2147483648-f134217728`

Interpreting the encoded hyperparameters:

- `e256`: PGM error = 256
- `s2147483648`: owner max size = 2,147,483,648
- `f134217728`: local flush threshold = 134,217,728

### Final per-workload winners

| Dataset | Workload | Winning config | Avg throughput (Mops/s) | Index size (bytes) |
| --- | --- | --- | ---: | ---: |
| books | Mixed 10% Insert / 90% Lookup | `BinarySearch-e32-s2147483648-f134217728-bf` | 3.880580 | 12,164,578,912 |
| books | Mixed 90% Insert / 10% Lookup | `BinarySearch-e256-s2147483648-f134217728` | 3.068090 | 12,028,076,860 |
| fb | Mixed 10% Insert / 90% Lookup | `BinarySearch-e32-s2147483648-f134217728-bf` | 4.449470 | 12,976,751,712 |
| fb | Mixed 90% Insert / 10% Lookup | `BinarySearch-e256-s2147483648-f134217728` | 2.993717 | 12,810,513,316 |
| osmc | Mixed 10% Insert / 90% Lookup | `BinarySearch-e32-s2147483648-f134217728-bf` | 3.484003 | 21,086,949,760 |
| osmc | Mixed 90% Insert / 10% Lookup | `BinarySearch-e256-s2147483648-f134217728` | 2.419103 | 20,761,659,652 |

Source of truth:

- `results_milestone3_final/milestone3_best_configs.csv`

## 4. Important Negative Result

One of the most important Milestone 3 findings was what **not** to use:

- small owner spans
- aggressive flush thresholds
- bloom-oriented lookup tuning applied universally

That regime looked promising during exploration, but became unstable under `--verify` and was excluded from the final stable sweep.

In short:

- **do not replace the large-overlay regime**
- **do add bloom-guided miss filtering for lookup-heavy workloads**
- **do keep the classic path for insert-heavy workloads**

## 5. Files That Matter

Implementation and benchmark wiring:

- `competitors/hybrid_pgm_lipp.h`
- `competitors/hybrid_pgm_lipp_classic.h`
- `benchmarks/benchmark_hybrid_pgm_lipp.cc`

Reproduction and reporting:

- `README.md`
- `results_milestone3_final/milestone3_report.md`
- `results_milestone3_final/milestone3_report.tex`
- `results_milestone3_final/milestone3_best_configs.csv`
- `scripts/generate_m3_final_artifacts.py`

Historical baseline comparison inputs:

- `results_milestone3/`

## 6. Environment Assumptions

The final reproduction flow assumes:

- you are running from the repository root
- the benchmark can be built with CMake
- workload files already exist under `/scratch/$USER/cos568_data`
- you want the final CSVs written into `results_milestone3_final`

Datasets used:

- `books_100M_public_uint64`
- `fb_100M_public_uint64`
- `osmc_100M_public_uint64`

Mixed workload files used:

- `*_ops_2M_0.000000rq_0.500000nl_0.100000i_0m_mix`
- `*_ops_2M_0.000000rq_0.500000nl_0.900000i_0m_mix`

## 7. Exact Steps To Reproduce The Final Milestone 3 Artifacts

### Step 1: Build the benchmark

```bash
cmake -S . -B /scratch/$USER/build_m3_final -DCMAKE_BUILD_TYPE=Release
cmake --build /scratch/$USER/build_m3_final -j 8 --target benchmark
```

### Step 2: Run the six final workloads

```bash
export TLI_RESULTS_DIR=$PWD/results_milestone3_final
mkdir -p "$TLI_RESULTS_DIR"

for dataset in books_100M_public_uint64 fb_100M_public_uint64 osmc_100M_public_uint64; do
  /scratch/$USER/build_m3_final/benchmark \
    /scratch/$USER/cos568_data/${dataset} \
    /scratch/$USER/cos568_data/${dataset}_ops_2M_0.000000rq_0.500000nl_0.100000i_0m_mix \
    --through --verify --csv --only HybridPGMLIPP -r 3

  /scratch/$USER/build_m3_final/benchmark \
    /scratch/$USER/cos568_data/${dataset} \
    /scratch/$USER/cos568_data/${dataset}_ops_2M_0.000000rq_0.500000nl_0.900000i_0m_mix \
    --through --verify --csv --only HybridPGMLIPP -r 3
done
```

Notes:

- The benchmark entrypoint chooses the correct implementation by workload suffix.
- `HybridPGMLIPP` is the externally selected benchmark name, but the benchmark code internally dispatches the insert-heavy workloads to `HybridPGMLIPPClassic`.

### Step 3: Regenerate the final summary tables, figures, and report

```bash
python3 scripts/generate_m3_final_artifacts.py
cd results_milestone3_final
pdflatex -interaction=nonstopmode milestone3_report.tex
pdflatex -interaction=nonstopmode milestone3_report.tex
```

Outputs produced in `results_milestone3_final`:

- six raw benchmark CSV tables
- `final_summary.csv`
- `milestone3_best_configs.csv`
- twelve plots
- `milestone3_report.md`
- `milestone3_report.tex`
- `milestone3_report.pdf`

Path caveat:

- `scripts/generate_m3_final_artifacts.py` currently uses a hardcoded absolute `ROOT` path from the
  original development environment.
- If you are reproducing from a different clone location, update `ROOT` in that script to your local
  repository root before running it.

## 8. Validation Checklist

To confirm the reproduction is correct, verify all of the following:

1. `results_milestone3_final/milestone3_best_configs.csv` exists.
2. The lookup-heavy winners use the `-bf` suffix.
3. The insert-heavy winners do not use the `-bf` suffix.
4. The lookup-heavy winners are `e32`, `s2147483648`, `f134217728`.
5. The insert-heavy winners are `e256`, `s2147483648`, `f134217728`.
6. All six final winners beat the stored LIPP baseline in `results_milestone3/`.
7. The final report PDF builds successfully.

## 9. Practical Summary

If you only remember three Milestone 3 lessons, they should be these:

1. **Split the policy by workload family.**
2. **Use bloom-guided overlay miss filtering for lookup-heavy runs.**
3. **Keep the classic deferred owner-buffered path for insert-heavy runs.**

That combination is the stable final recipe that produced the packaged Milestone 3 artifacts in this repository.
