#include "benchmarks/benchmark_hybrid_pgm_lipp.h"

#include "benchmark.h"
#include "benchmarks/common.h"
#include "competitors/hybrid_pgm_lipp.h"

template <int record>
void benchmark_64_hybrid_pgm_lipp(tli::Benchmark<uint64_t>& benchmark,
                                  const std::string& filename) {
  const bool supported_dataset =
      filename.find("books_100M") != std::string::npos ||
      filename.find("fb_100M") != std::string::npos ||
      filename.find("osmc_100M") != std::string::npos;
  if (!supported_dataset || filename.find("mix") == std::string::npos) {
    return;
  }

#if defined(AUTORESEARCH_SCREEN_SAFE)
  if (filename.find("0.100000i") != std::string::npos) {
    // Keep the screen canary single-variant-per-workload, but align the
    // read-heavy probe with the full-run winner so the cheap screen is more
    // predictive of lookup-miss behavior instead of over-testing the
    // insert-heavy e256 setting.
    benchmark.template Run<HybridPGMLIPP<uint64_t, BranchingBinarySearch<record>,
                                         32, 1 << 27, 1 << 12>>();
    return;
  }

  if (filename.find("0.900000i") != std::string::npos) {
    // Use a moderate screen threshold for insert-heavy runs: large enough to
    // avoid constant LIPP churn, but small enough that verify does not drown
    // under a near-global deferred overlay.
    benchmark.template Run<HybridPGMLIPP<uint64_t, BranchingBinarySearch<record>,
                                         256, 1 << 27, 1 << 16>>();
    return;
  }
#else
  if (filename.find("0.100000i") != std::string::npos) {
    // Read-heavy runs need to converge closer to pure LIPP. Keep the incumbent
    // larger-buffer points, but also probe substantially smaller owner spans
    // and flush thresholds so lookup-heavy workloads can flush overlays early.
    benchmark.template Run<HybridPGMLIPP<uint64_t, BranchingBinarySearch<record>,
                                         32, 1 << 27, 1 << 27>>();
    benchmark.template Run<HybridPGMLIPP<uint64_t, BranchingBinarySearch<record>,
                                         64, 1 << 27, 1 << 27>>();
    benchmark.template Run<HybridPGMLIPP<uint64_t, BranchingBinarySearch<record>,
                                         32, 1 << 20, 1 << 12>>();
    benchmark.template Run<HybridPGMLIPP<uint64_t, BranchingBinarySearch<record>,
                                         64, 1 << 20, 1 << 13>>();
    return;
  }

  if (filename.find("0.900000i") != std::string::npos) {
    benchmark.template Run<HybridPGMLIPP<uint64_t, BranchingBinarySearch<record>,
                                         256, 1 << 27, 1 << 27>>();
  }
#endif
}

template void benchmark_64_hybrid_pgm_lipp<0>(
    tli::Benchmark<uint64_t>& benchmark, const std::string& filename);
template void benchmark_64_hybrid_pgm_lipp<1>(
    tli::Benchmark<uint64_t>& benchmark, const std::string& filename);
template void benchmark_64_hybrid_pgm_lipp<2>(
    tli::Benchmark<uint64_t>& benchmark, const std::string& filename);
