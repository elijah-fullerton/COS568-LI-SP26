# Milestone 3 Replication Guide (Implementation-Independent)

This guide explains how to reproduce the **Milestone 3 result profile** without needing access to our source code. It is written as a black-box recipe: what system behavior to implement, which hyperparameters to use, how to evaluate it, and what output numbers you should expect if your implementation matches ours closely.

## 1. Replication Goal

Build a hybrid learned index that combines:

- a **mutable insert-friendly overlay**
- a **fast lookup-oriented base index**

The target is to reproduce the final winning behavior on six mixed workloads:

- Books 100M, 10% insert / 90% lookup
- Books 100M, 90% insert / 10% lookup
- Facebook 100M, 10% insert / 90% lookup
- Facebook 100M, 90% insert / 10% lookup
- OSMC 100M, 10% insert / 90% lookup
- OSMC 100M, 90% insert / 10% lookup

Your reproduced system should satisfy all of the following:

- every final point is measured with **verification enabled**
- every final point is the average of **3 repeats in one session**
- no inserted keys are dropped, skipped, or hidden
- the final configuration should beat the corresponding stored LIPP baselines on all six workloads

## 2. Core Design To Reproduce

The single most important result is this:

> **Do not try to use one universal policy for both workload families.**

The final result came from a **split policy** with one design for lookup-heavy workloads and another for insert-heavy workloads.

### 2.1 Common structure in both lanes

Both final lanes share the same high-level architecture:

1. Start with a **bulk-loaded lookup-oriented base index** built on the initial dataset.
2. Route new inserts into a **mutable overlay structure** instead of immediately pushing every update into the base index.
3. Associate inserts with a logical **owner region** or partition of the base index.
4. Periodically **flush overlay contents back into the base index** when the local deferred-update budget is exhausted.

A good way to think about the design is:

- the base index is optimized for read performance
- the overlay is optimized for absorbing updates
- the owner mapping keeps each deferred region local enough to flush back coherently

### 2.2 Lookup-heavy lane (10% insert / 90% lookup)

For lookup-heavy workloads, reproduce the following policy:

#### Structure

- keep the same owner-buffered base-plus-overlay architecture
- keep a **per-owner mutable overlay** for recent inserts
- add a **per-owner bloom-style membership filter** in front of the overlay
- maintain lightweight **owner telemetry** about how useful the overlay actually is

#### Required behavior

For each owner region:

1. **Insert path**
   - new keys are first staged in the owner's mutable overlay
   - the bloom-style filter is updated along with the overlay

2. **Lookup path**
   - before probing the overlay, consult the owner's bloom-style filter
   - if the filter says the key is definitely not present, skip the overlay probe and go directly to the base index
   - if the filter returns positive, probe the overlay and then fall back to the base index if needed

3. **Owner usefulness tracking**
   - maintain recent counts such as:
     - lookups
     - inserts
     - overlay probes
     - overlay hits
     - bloom negatives
     - bloom positives
   - use these counters to detect sparse owners whose overlays are rarely helpful during read-dominated phases

4. **Sparse-owner base preference**
   - if an owner becomes lookup-heavy and its overlay contributes very few hits, bias future reads toward the base path
   - if needed, drain a tiny residual overlay and let future inserts go directly to the base index for that owner until the workload mix changes

#### Why this mattered

The lookup-heavy bottleneck was not only overlay maintenance. The bigger problem was paying the cost of repeated **negative overlay checks**. The bloom-style filter removes most of that waste by cheaply rejecting keys that are definitely not in the overlay.

### 2.3 Insert-heavy lane (90% insert / 10% lookup)

For insert-heavy workloads, reproduce a simpler policy:

- keep the owner-buffered overlay structure
- do **not** use the bloom-guided read-optimization path as the primary strategy
- do **not** add extra read-oriented bypass logic unless it is essentially free
- favor a simple **buffer now, mutate later** regime

#### Required behavior

- stage inserts in the overlay
- defer expensive base-index mutation work
- flush only after the local threshold is reached
- keep the policy simple enough that high insert throughput is not disrupted by extra routing or telemetry overhead

#### Why this mattered

The read-oriented bloom path helped lookup-heavy workloads, but the same extra bookkeeping slowed the insert-heavy regime. The winning insert-heavy behavior came from leaving that lane as a classic deferred-update path.

## 3. Hyperparameters To Use

These were the final stable winning settings.

### 3.1 Lookup-heavy workloads

Use the following family for the 10% insert / 90% lookup workloads:

- search policy: `BinarySearch`
- PGM error candidates in the final stable sweep: `16` and `32`
- owner max size: `2147483648`
- local flush threshold: `134217728`
- bloom filter: **enabled**

Final packaged winner:

- `BinarySearch-e32-s2147483648-f134217728-bf`

Interpretation:

- `e32` = PGM error 32
- `s2147483648` = owner max size 2,147,483,648
- `f134217728` = local flush threshold 134,217,728
- `-bf` = bloom-style overlay miss filtering enabled

Important replication note:

- include **both** `e16` and `e32` in the final lookup-heavy sweep
- expect `e32` to be the most reliable winner in the final packaged results
- treat `e16` as competitive but not the primary final target

### 3.2 Insert-heavy workloads

Use the following family for the 90% insert / 10% lookup workloads:

- search policy: `BinarySearch`
- PGM error: `256`
- owner max size: `2147483648`
- local flush threshold: `134217728`
- bloom filter: **disabled**

Final packaged winner:

- `BinarySearch-e256-s2147483648-f134217728`

Interpretation:

- `e256` = PGM error 256
- `s2147483648` = owner max size 2,147,483,648
- `f134217728` = local flush threshold 134,217,728

## 4. What Not To Do

The following direction looked promising at first, but was **not** part of the stable final recipe:

- small owner spans
- aggressive flush thresholds
- applying the bloom-oriented lookup policy universally to both workload families

This regime was not robust enough under strict correctness verification.

So the final lessons are:

- keep the **large-overlay regime**
- add bloom-guided miss filtering only for **lookup-heavy** workloads
- keep the classic deferred path for **insert-heavy** workloads

## 5. External Reproduction Protocol

This section is written for someone reimplementing the result from scratch.

### Step 1: Prepare the benchmark tasks

You need six benchmark tasks formed by the cross product of:

Datasets:

- Books 100M
- Facebook 100M
- OSMC 100M

Mixed workloads:

- 10% insert / 90% lookup
- 90% insert / 10% lookup

Use the same workload sizes as the final experiment:

- base dataset size: 100M keys
- mixed operation stream: 2M operations
- lookup ratio embedded in the mixed traces above

### Step 2: Implement two lanes

Implement two externally selectable variants or one runner that switches behavior by workload family:

#### Variant A: lookup-heavy lane

Required ingredients:

- owner-buffered base-plus-overlay hybrid
- bloom-style overlay miss filter per owner
- owner telemetry that can detect when an overlay is too sparse to justify frequent probing
- large owner span
- large flush threshold
- candidate errors `e16` and `e32`

#### Variant B: insert-heavy lane

Required ingredients:

- owner-buffered base-plus-overlay hybrid
- no bloom-oriented read path as the main strategy
- large owner span
- large flush threshold
- error `e256`

### Step 3: Route workloads to the correct lane

Use this exact dispatch rule during final evaluation:

- for **10% insert / 90% lookup**, run the **lookup-heavy lane**
- for **90% insert / 10% lookup**, run the **insert-heavy lane**

This workload-sensitive selection is part of the final method. Do not force a single configuration across all six workloads.

### Step 4: Run verified final measurements

For each of the six workload/dataset pairs:

1. run the benchmark with correctness verification enabled
2. run exactly 3 repeats in one session
3. collect:
   - average throughput in Mops/s
   - index size in bytes
   - winning configuration label
4. compare against your stored DynamicPGM, LIPP, and prior hybrid baselines if you have them

A minimal command-line equivalent should conceptually do this for each workload:

```text
run benchmark(dataset, mixed_workload, configuration, verify=true, repeats=3)
```

The exact command syntax depends on your own harness. The key requirement is that the measurement protocol matches the one above.

### Step 5: Sweep only the relevant final candidates

A minimal final sweep is:

#### Lookup-heavy workloads

- `BinarySearch-e16-s2147483648-f134217728-bf`
- `BinarySearch-e32-s2147483648-f134217728-bf`

#### Insert-heavy workloads

- `BinarySearch-e256-s2147483648-f134217728`

If your benchmark harness supports more candidates, that is fine, but the three points above are the important final stable configurations.

## 6. Expected Final Results

If your implementation matches the final recipe closely, the winning per-workload points should be approximately:

| Dataset | Workload | Expected winning config | Target throughput (Mops/s) | Target index size (bytes) |
| --- | --- | --- | ---: | ---: |
| books | Mixed 10% Insert / 90% Lookup | `BinarySearch-e32-s2147483648-f134217728-bf` | 3.880580 | 12,164,578,912 |
| books | Mixed 90% Insert / 10% Lookup | `BinarySearch-e256-s2147483648-f134217728` | 3.068090 | 12,028,076,860 |
| fb | Mixed 10% Insert / 90% Lookup | `BinarySearch-e32-s2147483648-f134217728-bf` | 4.449470 | 12,976,751,712 |
| fb | Mixed 90% Insert / 10% Lookup | `BinarySearch-e256-s2147483648-f134217728` | 2.993717 | 12,810,513,316 |
| osmc | Mixed 10% Insert / 90% Lookup | `BinarySearch-e32-s2147483648-f134217728-bf` | 3.484003 | 21,086,949,760 |
| osmc | Mixed 90% Insert / 10% Lookup | `BinarySearch-e256-s2147483648-f134217728` | 2.419103 | 20,761,659,652 |

Treat small measurement drift as acceptable if:

- your benchmarking environment differs slightly
- your implementation details are equivalent but not byte-for-byte identical
- the same qualitative winners still emerge

## 7. How To Know You Have Reproduced The Result

A faithful reproduction should satisfy all of the following:

1. the 10% insert workloads are won by the **bloom-enabled** lookup-heavy lane
2. the 90% insert workloads are won by the **classic deferred** insert-heavy lane
3. the lookup-heavy winning label is approximately `BinarySearch-e32-s2147483648-f134217728-bf`
4. the insert-heavy winning label is approximately `BinarySearch-e256-s2147483648-f134217728`
5. all six final winners beat the corresponding LIPP baselines
6. verification passes without dropped keys or unstable flush behavior

## 8. Suggested Reporting Format

To mirror the Milestone 3 deliverable, report:

- throughput bar plots for both mixed workloads across Books, Facebook, and OSMC
- index size bar plots for those same six cases
- one summary table listing, for each workload:
  - winning configuration
  - average throughput
  - index size
  - whether it beats the LIPP baseline

A concise report should also state the central design conclusion:

> Bloom-guided overlay miss filtering is the correct optimization for lookup-heavy mixed workloads, while the classic large deferred overlay remains best for insert-heavy mixed workloads.

## 9. Practical Summary

If you only remember three things, remember these:

1. **Split the policy by workload family.**
2. **Use bloom-guided overlay miss filtering for lookup-heavy workloads.**
3. **Keep the classic deferred owner-buffered path for insert-heavy workloads.**

That is the implementation-independent recipe that reproduces the Milestone 3 result pattern without requiring access to our original code.
