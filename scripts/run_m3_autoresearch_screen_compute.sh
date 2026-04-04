#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${REPO_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
ITER_TAG="${ITER_TAG:?ITER_TAG must be set}"
STAGE_DIR="${STAGE_DIR:?STAGE_DIR must be set}"
ARCHIVE_ROOT="${ARCHIVE_ROOT:-${REPO_ROOT}/slurm_runs/${ITER_TAG}}"
SCRATCH_ROOT="${SCRATCH_ROOT:-/scratch/${USER}/${ITER_TAG}_job_${SLURM_JOB_ID}}"
BUILD_JOBS="${BUILD_JOBS:-${SLURM_CPUS_PER_TASK:-8}}"
DATA_CACHE_ROOT="${DATA_CACHE_ROOT:-/scratch/ef0952/cos568_data}"
OPS_CACHE_ROOT="${OPS_CACHE_ROOT:-${DATA_CACHE_ROOT}/ops_cache}"
WORKLOAD_TIMEOUT="${WORKLOAD_TIMEOUT:-3m}"
SCREEN_BASELINE_TIMEOUT="${SCREEN_BASELINE_TIMEOUT:-90s}"
SCREEN_BASELINE_RESULTS_DIR="${SCREEN_BASELINE_RESULTS_DIR:-${REPO_ROOT}/results_milestone3}"
SCREEN_USE_CACHED_BASELINES="${SCREEN_USE_CACHED_BASELINES:-1}"
SCREEN_LOOKUP_OPS="${SCREEN_LOOKUP_OPS:-25000}"
SCREEN_INSERT_OPS="${SCREEN_INSERT_OPS:-25000}"
SCREEN_SCALE_LOOKUP_OPS="${SCREEN_SCALE_LOOKUP_OPS:-5000}"
SCREEN_SCALE_DATASET_KEYS="${SCREEN_SCALE_DATASET_KEYS:-250000}"
SCREEN_PRIMARY_DATASET="${SCREEN_PRIMARY_DATASET:-}"
SCREEN_SCALE_SOURCE_DATASET="${SCREEN_SCALE_SOURCE_DATASET:-}"
SCREEN_SCALE_DATASET_NAME="${SCREEN_SCALE_DATASET_NAME:-}"
SCREEN_DATASET_KEYS="${SCREEN_DATASET_KEYS:-200000}"
SCREEN_DATASET_NAME="${SCREEN_DATASET_NAME:-}"
SCREEN_SMOKE_TIMEOUT="${SCREEN_SMOKE_TIMEOUT:-45s}"
SCREEN_SCALE_TIMEOUT="${SCREEN_SCALE_TIMEOUT:-90s}"
SCREEN_SMOKE_DATASET_KEYS="${SCREEN_SMOKE_DATASET_KEYS:-50000}"
SCREEN_SMOKE_LOOKUP_OPS="${SCREEN_SMOKE_LOOKUP_OPS:-2500}"
SCREEN_SMOKE_INSERT_OPS="${SCREEN_SMOKE_INSERT_OPS:-2500}"
SCREEN_SMOKE_DATASET_NAME="${SCREEN_SMOKE_DATASET_NAME:-}"
SCREEN_ENABLE_SCALE_CANARY="${SCREEN_ENABLE_SCALE_CANARY:-0}"
SCREEN_AUTO_ENABLE_SCALE_CANARY="${SCREEN_AUTO_ENABLE_SCALE_CANARY:-1}"
SCREEN_REQUIRE_HYBRID_WIN="${SCREEN_REQUIRE_HYBRID_WIN:-0}"
SCREEN_AUTO_REQUIRE_HYBRID_WIN="${SCREEN_AUTO_REQUIRE_HYBRID_WIN:-1}"
CURRENT_STAGE="init"

select_primary_screen_dataset() {
  if [[ -n "${SCREEN_PRIMARY_DATASET}" ]]; then
    printf '%s\n' "${SCREEN_PRIMARY_DATASET}"
    return
  fi

  local iter_number=0
  if [[ "${ITER_TAG}" =~ ([0-9]+)$ ]]; then
    iter_number="${BASH_REMATCH[1]}"
  fi

  # Preserve explicit overrides, but otherwise keep rotating across the three
  # primary datasets. Under prolonged screen-success stagnation, hard-pinning
  # to fb narrows the search context and defeats the intended strategy shift.
  case $((iter_number % 3)) in
    0) printf '%s\n' "fb_100M_public_uint64" ;;
    1) printf '%s\n' "books_100M_public_uint64" ;;
    *) printf '%s\n' "osmc_100M_public_uint64" ;;
  esac
}

select_scale_source_dataset() {
  local primary_dataset="$1"
  if [[ -n "${SCREEN_SCALE_SOURCE_DATASET}" ]]; then
    printf '%s\n' "${SCREEN_SCALE_SOURCE_DATASET}"
    return
  fi

  if [[ "${SCREEN_ENABLE_SCALE_CANARY}" -eq 0 ]]; then
    printf '%s\n' "${primary_dataset}"
    return
  fi

  local status_path="${REPO_ROOT}/autoresearch/current_status.json"
  if [[ ! -f "${status_path}" ]]; then
    printf '%s\n' "${primary_dataset}"
    return
  fi

  local status_signal=""
  status_signal="$(
    python3 - "${status_path}" <<'PY'
import json
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    status = json.load(handle)

non_advancing = int(status.get("consecutive_non_advancing_iterations", 0))
low_novelty = int(status.get("low_novelty_streak", 0))
recommended_layer = status.get("recommended_edit_layer", "")
dominant_failure = status.get("dominant_failure_class", "")

if (
    non_advancing >= 10
    and low_novelty >= 5
    and recommended_layer == "strategy"
    and dominant_failure == "screen_success"
):
    print("1")
else:
    print("0")
PY
  )"

  if [[ "${status_signal}" != "1" ]]; then
    printf '%s\n' "${primary_dataset}"
    return
  fi

  case "${primary_dataset}" in
    fb_100M_public_uint64) printf '%s\n' "books_100M_public_uint64" ;;
    books_100M_public_uint64) printf '%s\n' "osmc_100M_public_uint64" ;;
    osmc_100M_public_uint64) printf '%s\n' "fb_100M_public_uint64" ;;
    *) printf '%s\n' "${primary_dataset}" ;;
  esac
}

mark_stage() {
  CURRENT_STAGE="$1"
  echo "current_stage=${CURRENT_STAGE}" >> "${SCRATCH_ROOT}/job_env.txt"
}

maybe_downshift_screen_from_status() {
  local status_path="${REPO_ROOT}/autoresearch/current_status.json"
  if [[ ! -f "${status_path}" ]]; then
    return
  fi

  local status_signal=""
  status_signal="$(
    python3 - "${status_path}" <<'PY'
import json
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    status = json.load(handle)

dominant_failure = status.get("dominant_failure_class", "")
recommended_layer = status.get("recommended_edit_layer", "")
dominant_family = status.get("dominant_mutation_family", "")

if dominant_failure in {"screen_timeout_partial", "screen_failure_partial"} and (
    recommended_layer in {"strategy", "screening", "measurement"}
    or dominant_family == "measurement"
):
    print("1")
else:
    print("0")
PY
  )"

  if [[ "${status_signal}" == "1" ]]; then
    # Repeated partial screen failures mean the next screen should bias toward
    # observability, not larger canaries or workload escalation.
    SCREEN_AUTO_ENABLE_SCALE_CANARY=0
    if [[ "${SCREEN_ENABLE_SCALE_CANARY}" -eq 0 ]]; then
      SCREEN_ENABLE_SCALE_CANARY=0
    fi
    if (( SCREEN_DATASET_KEYS > 200000 )); then
      SCREEN_DATASET_KEYS=200000
    fi
    if (( SCREEN_LOOKUP_OPS > 25000 )); then
      SCREEN_LOOKUP_OPS=25000
    fi
    if (( SCREEN_INSERT_OPS > 25000 )); then
      SCREEN_INSERT_OPS=25000
    fi
    if (( SCREEN_SCALE_DATASET_KEYS > 250000 )); then
      SCREEN_SCALE_DATASET_KEYS=250000
    fi
    if (( SCREEN_SCALE_LOOKUP_OPS > 5000 )); then
      SCREEN_SCALE_LOOKUP_OPS=5000
    fi
    echo "screen_measurability_mode=partial_failure_downshift_from_status" \
      >> "${SCRATCH_ROOT}/job_env.txt"
    echo "screen_dataset_keys=${SCREEN_DATASET_KEYS}" >> "${SCRATCH_ROOT}/job_env.txt"
    echo "screen_lookup_ops=${SCREEN_LOOKUP_OPS}" >> "${SCRATCH_ROOT}/job_env.txt"
    echo "screen_insert_ops=${SCREEN_INSERT_OPS}" >> "${SCRATCH_ROOT}/job_env.txt"
    echo "scale_canary_dataset_keys=${SCREEN_SCALE_DATASET_KEYS}" >> "${SCRATCH_ROOT}/job_env.txt"
    echo "scale_canary_lookup_ops=${SCREEN_SCALE_LOOKUP_OPS}" >> "${SCRATCH_ROOT}/job_env.txt"
  fi
}

maybe_enable_scale_canary_from_status() {
  if [[ "${SCREEN_ENABLE_SCALE_CANARY}" -ne 0 || \
        "${SCREEN_AUTO_ENABLE_SCALE_CANARY}" -eq 0 ]]; then
    return
  fi

  local status_path="${REPO_ROOT}/autoresearch/current_status.json"
  if [[ ! -f "${status_path}" ]]; then
    return
  fi

  local status_signal=""
  status_signal="$(
    python3 - "${status_path}" <<'PY'
import json
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    status = json.load(handle)

non_advancing = int(status.get("consecutive_non_advancing_iterations", 0))
low_novelty = int(status.get("low_novelty_streak", 0))
recommended_layer = status.get("recommended_edit_layer", "")
dominant_failure = status.get("dominant_failure_class", "")

if (non_advancing >= 12 and low_novelty >= 3) or (
    recommended_layer == "strategy" and dominant_failure == "screen_success"
):
    print("1")
else:
    print("0")
PY
  )"

  if [[ "${status_signal}" == "1" ]]; then
    # Keep the main screen workload cheap and stable. Under prolonged
    # screen-success stagnation, the strategy shift should come from the extra
    # scale canary rather than inflating every primary workload and paying the
    # added cost on both lookup-heavy and insert-heavy passes.
    SCREEN_ENABLE_SCALE_CANARY=1
    if (( SCREEN_SCALE_DATASET_KEYS < 2000000 )); then
      SCREEN_SCALE_DATASET_KEYS=2000000
    fi
    if (( SCREEN_SCALE_LOOKUP_OPS < 25000 )); then
      SCREEN_SCALE_LOOKUP_OPS=25000
    fi
    echo "scale_canary_mode=auto_escalated_from_status" >> "${SCRATCH_ROOT}/job_env.txt"
    echo "screen_dataset_keys=${SCREEN_DATASET_KEYS}" >> "${SCRATCH_ROOT}/job_env.txt"
    echo "screen_lookup_ops=${SCREEN_LOOKUP_OPS}" >> "${SCRATCH_ROOT}/job_env.txt"
    echo "screen_insert_ops=${SCREEN_INSERT_OPS}" >> "${SCRATCH_ROOT}/job_env.txt"
    echo "scale_canary_dataset_keys=${SCREEN_SCALE_DATASET_KEYS}" >> "${SCRATCH_ROOT}/job_env.txt"
    echo "scale_canary_lookup_ops=${SCREEN_SCALE_LOOKUP_OPS}" >> "${SCRATCH_ROOT}/job_env.txt"
  fi
}

maybe_require_hybrid_win_from_status() {
  if [[ "${SCREEN_REQUIRE_HYBRID_WIN}" -ne 0 || \
        "${SCREEN_AUTO_REQUIRE_HYBRID_WIN}" -eq 0 ]]; then
    return
  fi

  local status_path="${REPO_ROOT}/autoresearch/current_status.json"
  if [[ ! -f "${status_path}" ]]; then
    return
  fi

  local status_signal=""
  status_signal="$(
    python3 - "${status_path}" <<'PY'
import json
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    status = json.load(handle)

non_advancing = int(status.get("consecutive_non_advancing_iterations", 0))
low_novelty = int(status.get("low_novelty_streak", 0))
recommended_layer = status.get("recommended_edit_layer", "")
dominant_failure = status.get("dominant_failure_class", "")

if (
    non_advancing >= 8
    and low_novelty >= 3
    and recommended_layer == "strategy"
    and dominant_failure == "screen_success"
):
    print("1")
else:
    print("0")
PY
  )"

  if [[ "${status_signal}" == "1" ]]; then
    # Once the loop has already accumulated a sustained run of measurable but
    # non-advancing screen results, convert the existing baseline comparison
    # into a hard gate. At that point the bottleneck is candidate quality, not
    # observability, and promoting another hybrid that loses both primary mixed
    # workloads just repeats the same low-information full-run discard.
    SCREEN_REQUIRE_HYBRID_WIN=1
    echo "screen_require_hybrid_win=auto_enabled_from_status" \
      >> "${SCRATCH_ROOT}/job_env.txt"
  fi
}

download_if_missing() {
  local output_path="$1"
  local url="$2"
  if [[ -f "${output_path}" ]]; then
    return
  fi
  if command -v wget >/dev/null 2>&1; then
    wget -O "${output_path}" "${url}"
  else
    curl -L "${url}" -o "${output_path}"
  fi
}

cache_dataset_if_missing() {
  local dataset_name="$1"
  local scratch_path="${SCRATCH_ROOT}/cos568_data/${dataset_name}"
  local cache_path="${DATA_CACHE_ROOT}/${dataset_name}"
  if [[ ! -f "${scratch_path}" || -f "${cache_path}" ]]; then
    return
  fi
  mkdir -p "${DATA_CACHE_ROOT}"
  cp -f "${scratch_path}" "${cache_path}"
}

ensure_dataset_present() {
  local dataset_name="$1"
  local url="$2"
  stage_dataset_if_present "${dataset_name}"
  download_if_missing "${SCRATCH_ROOT}/cos568_data/${dataset_name}" "${url}"
  cache_dataset_if_missing "${dataset_name}"
}

stage_dataset_if_present() {
  local dataset_name="$1"
  mkdir -p "${SCRATCH_ROOT}/cos568_data"
  if [[ -f "${SCRATCH_ROOT}/cos568_data/${dataset_name}" ]]; then
    return
  fi
  if [[ -f "${DATA_CACHE_ROOT}/${dataset_name}" ]]; then
    rsync -a "${DATA_CACHE_ROOT}/${dataset_name}" \
      "${SCRATCH_ROOT}/cos568_data/${dataset_name}"
  fi
}

shrink_uint64_dataset_in_place() {
  local dataset_path="$1"
  local keep_keys="$2"
  python3 - "$dataset_path" "$keep_keys" <<'PY'
import os
import struct
import sys

dataset_path = sys.argv[1]
keep_keys = int(sys.argv[2])

with open(dataset_path, "rb") as handle:
    raw_count = handle.read(8)
    if len(raw_count) != 8:
        raise SystemExit(f"failed to read key count from {dataset_path}")
    total_keys = struct.unpack("<Q", raw_count)[0]
    keep_keys = min(keep_keys, total_keys)
    payload = handle.read(keep_keys * 8)
    if len(payload) != keep_keys * 8:
        raise SystemExit(
            f"failed to read {keep_keys} keys from {dataset_path}; "
            f"read {len(payload) // 8}"
        )

tmp_path = dataset_path + ".screen_tmp"
with open(tmp_path, "wb") as handle:
    handle.write(struct.pack("<Q", keep_keys))
    handle.write(payload)
os.replace(tmp_path, dataset_path)
print(
    f"screen_dataset_keys={keep_keys} "
    f"(truncated from {total_keys})"
)
PY
}

format_ops_count() {
  local ops_count="$1"
  local nice_ops_count="${ops_count}"
  if (( ops_count >= 1000000000 )) && (( ops_count % 1000000000 == 0 )); then
    nice_ops_count="$((ops_count / 1000000000))B"
  elif (( ops_count >= 1000000 )) && (( ops_count % 1000000 == 0 )); then
    nice_ops_count="$((ops_count / 1000000))M"
  elif (( ops_count >= 1000 )) && (( ops_count % 1000 == 0 )); then
    nice_ops_count="$((ops_count / 1000))K"
  fi
  printf '%s\n' "${nice_ops_count}"
}

workload_needs_bulkload() {
  local workload_token="$1"
  [[ "${workload_token}" != 0.000000i* ]]
}

ops_artifact_paths() {
  local root_dir="$1"
  local dataset_name="$2"
  local ops_count="$3"
  local workload_token="$4"
  local nice_ops_count
  nice_ops_count="$(format_ops_count "${ops_count}")"

  local base_path="${root_dir}/${dataset_name}_ops_${nice_ops_count}_0.000000rq_0.500000nl_${workload_token}_0m_mix"
  printf '%s\n' "${base_path}"
  if workload_needs_bulkload "${workload_token}"; then
    printf '%s\n' "${base_path}_bulkload"
  fi
}

resolve_ops_path() {
  local dataset_name="$1"
  local ops_count="$2"
  local workload_token="$3"
  local ops_path="./data/${dataset_name}_ops_$(format_ops_count "${ops_count}")_0.000000rq_0.500000nl_${workload_token}_0m_mix"

  # Treat the screen workload as a deterministic artifact set. Insert-bearing
  # mixes require the main file and its _bulkload companion.
  while IFS= read -r artifact_path; do
    if [[ ! -f "${artifact_path}" ]]; then
      echo "unable to find generated ops artifact at ${artifact_path}" >&2
      return 1
    fi
  done < <(ops_artifact_paths "./data" "${dataset_name}" "${ops_count}" "${workload_token}")

  printf '%s\n' "${ops_path}"
}

stage_cached_ops_if_present() {
  local dataset_name="$1"
  local ops_count="$2"
  local workload_token="$3"
  while IFS= read -r cache_path; do
    local scratch_path="${SCRATCH_ROOT}/workspace/data/$(basename "${cache_path}")"
    if [[ -f "${scratch_path}" || ! -f "${cache_path}" ]]; then
      continue
    fi
    mkdir -p "${OPS_CACHE_ROOT}"
    cp -f "${cache_path}" "${scratch_path}"
  done < <(ops_artifact_paths "${OPS_CACHE_ROOT}" "${dataset_name}" "${ops_count}" "${workload_token}")
}

cache_generated_ops() {
  local dataset_name="$1"
  local ops_count="$2"
  local workload_token="$3"
  while IFS= read -r generated_path; do
    local cache_path="${OPS_CACHE_ROOT}/$(basename "${generated_path}")"
    if [[ -f "${generated_path}" && ! -f "${cache_path}" ]]; then
      mkdir -p "${OPS_CACHE_ROOT}"
      cp -f "${generated_path}" "${cache_path}"
    fi
  done < <(ops_artifact_paths "${SCRATCH_ROOT}/workspace/data" "${dataset_name}" "${ops_count}" "${workload_token}")
}

generate_ops_if_missing() {
  local dataset_name="$1"
  local ops_count="$2"
  local workload_token="$3"
  shift 3
  stage_cached_ops_if_present "${dataset_name}" "${ops_count}" "${workload_token}"
  if resolve_ops_path "${dataset_name}" "${ops_count}" "${workload_token}" >/dev/null 2>&1; then
    return
  fi
  ./build_scratch/generate "./data/${dataset_name}" "${ops_count}" "$@"
  cache_generated_ops "${dataset_name}" "${ops_count}" "${workload_token}"
}

alias_results_csv() {
  local src_dataset_name="$1"
  local src_ops_count="$2"
  local workload_token="$3"
  local dst_dataset_name="$4"
  local dst_ops_token="$5"
  local actual_ops_token
  actual_ops_token="$(format_ops_count "${src_ops_count}")"
  local src_path="${SCRATCH_ROOT}/results/${src_dataset_name}_ops_${actual_ops_token}_0.000000rq_0.500000nl_${workload_token}_0m_mix_results_table.csv"
  local dst_path="${SCRATCH_ROOT}/results/${dst_dataset_name}_ops_${dst_ops_token}_0.000000rq_0.500000nl_${workload_token}_0m_mix_results_table.csv"
  if [[ -f "${src_path}" ]]; then
    cp -f "${src_path}" "${dst_path}"
  fi
}

alias_self_eval_compat_results_csv() {
  local src_dataset_name="$1"
  local src_ops_count="$2"
  local workload_token="$3"
  local self_eval_ops_token="250000"
  if [[ "$(format_ops_count "${src_ops_count}")" == "${self_eval_ops_token}" ]]; then
    return
  fi
  alias_results_csv \
    "${src_dataset_name}" \
    "${src_ops_count}" \
    "${workload_token}" \
    "fb_100M_public_uint64" \
    "${self_eval_ops_token}"
}

append_cached_baseline_rows() {
  local src_path="$1"
  local dst_path="$2"
  python3 - "$src_path" "$dst_path" <<'PY'
import csv
import sys
from pathlib import Path

src = Path(sys.argv[1])
dst = Path(sys.argv[2])
if not src.exists():
    raise SystemExit(1)

with src.open(newline="", encoding="ascii") as handle:
    rows = list(csv.reader(handle))

if rows and rows[0] and rows[0][0] == "index_name":
    data_rows = rows[1:]
else:
    data_rows = rows

selected = [
    row for row in data_rows
    if row and row[0] in {"DynamicPGM", "LIPP"}
]
if not selected:
    raise SystemExit(2)

with dst.open("a", newline="", encoding="ascii") as handle:
    writer = csv.writer(handle)
    writer.writerows(selected)
PY
}

cache_screen_baselines() {
  local cached_results_dir="$1"
  local cached_ops_token="2M"
  local cached_lookup_csv="${cached_results_dir}/fb_100M_public_uint64_ops_${cached_ops_token}_0.000000rq_0.500000nl_0.100000i_0m_mix_results_table.csv"
  local cached_insert_csv="${cached_results_dir}/fb_100M_public_uint64_ops_${cached_ops_token}_0.000000rq_0.500000nl_0.900000i_0m_mix_results_table.csv"
  local dst_lookup_csv="${SCRATCH_ROOT}/results/fb_100M_public_uint64_ops_$(format_ops_count "${SCREEN_LOOKUP_OPS}")_0.000000rq_0.500000nl_0.100000i_0m_mix_results_table.csv"
  local dst_insert_csv="${SCRATCH_ROOT}/results/fb_100M_public_uint64_ops_$(format_ops_count "${SCREEN_INSERT_OPS}")_0.000000rq_0.500000nl_0.900000i_0m_mix_results_table.csv"

  append_cached_baseline_rows "${cached_lookup_csv}" "${dst_lookup_csv}" || return 1
  append_cached_baseline_rows "${cached_insert_csv}" "${dst_insert_csv}" || return 1
}

cache_scale_baselines() {
  local cached_results_dir="$1"
  local cached_lookup_csv="${cached_results_dir}/fb_100M_public_uint64_ops_2M_0.000000rq_0.500000nl_0.100000i_0m_mix_results_table.csv"
  local dst_scale_csv="${SCRATCH_ROOT}/results/fb_100M_public_uint64_ops_$(format_ops_count "${SCREEN_SCALE_LOOKUP_OPS}")_0.000000rq_0.500000nl_0.100000i_0m_mix_results_table.csv"
  append_cached_baseline_rows "${cached_lookup_csv}" "${dst_scale_csv}" || return 1
}

run_workload() {
  local phase_name="$1"
  local timeout_budget="$2"
  local dataset_path="$3"
  local ops_path="$4"
  local workload_token="$5"
  local index_name="$6"
  local verify_flag="$7"
  shift 7

  echo "== ${phase_name} ${workload_token} ${index_name} ==" >> "${SCRATCH_ROOT}/benchmark.stdout"
  /usr/bin/time -v \
    timeout "${timeout_budget}" \
    env TLI_RESULTS_DIR="${SCRATCH_ROOT}/results" \
    ./build_scratch/benchmark \
      "${dataset_path}" \
      "${ops_path}" \
      --through --csv --only "${index_name}" -r 1 ${verify_flag:+"${verify_flag}"} "$@" \
      >> "${SCRATCH_ROOT}/benchmark.stdout" \
      2>> "${SCRATCH_ROOT}/benchmark.stderr"
}

mkdir -p "${SCRATCH_ROOT}" "${ARCHIVE_ROOT}"
mkdir -p "${SCRATCH_ROOT}/results"
: > "${SCRATCH_ROOT}/benchmark.stdout"
: > "${SCRATCH_ROOT}/benchmark.stderr"

cleanup() {
  local rc=$?
  if [[ "${rc}" -ne 0 && ! -f "${SCRATCH_ROOT}/benchmark_status.txt" ]]; then
    echo "${rc}" > "${SCRATCH_ROOT}/benchmark_status.txt"
    echo "failure_stage=${CURRENT_STAGE}" >> "${SCRATCH_ROOT}/job_env.txt"
  fi
  if [[ "${rc}" -ne 0 ]]; then
    if ! grep -q "RESULT:" "${SCRATCH_ROOT}/benchmark.stdout" 2>/dev/null; then
      printf 'RESULT: harness_failure stage=%s rc=%s\n' \
        "${CURRENT_STAGE}" "${rc}" >> "${SCRATCH_ROOT}/benchmark.stdout"
    fi
  fi
  cp -f "${SCRATCH_ROOT}/job_env.txt" \
    "${ARCHIVE_ROOT}/job_env.${SLURM_JOB_ID}.txt" 2>/dev/null || true
  cp -f "${SCRATCH_ROOT}/benchmark_status.txt" \
    "${ARCHIVE_ROOT}/benchmark_status.${SLURM_JOB_ID}.txt" 2>/dev/null || true
  cp -f "${SCRATCH_ROOT}/benchmark.stdout" \
    "${ARCHIVE_ROOT}/benchmark.${SLURM_JOB_ID}.stdout" 2>/dev/null || true
  cp -f "${SCRATCH_ROOT}/benchmark.stderr" \
    "${ARCHIVE_ROOT}/benchmark.${SLURM_JOB_ID}.stderr" 2>/dev/null || true
  cp -rf "${SCRATCH_ROOT}/results" "${ARCHIVE_ROOT}/results.${SLURM_JOB_ID}" \
    2>/dev/null || true
  exit "${rc}"
}
trap cleanup EXIT

{
  echo "hostname=$(hostname)"
  echo "iter_tag=${ITER_TAG}"
  echo "stage_dir=${STAGE_DIR}"
  echo "slurm_job_id=${SLURM_JOB_ID:-}"
} > "${SCRATCH_ROOT}/job_env.txt"

maybe_downshift_screen_from_status
maybe_enable_scale_canary_from_status
maybe_require_hybrid_win_from_status

SCREEN_PRIMARY_DATASET="$(select_primary_screen_dataset)"
SCREEN_SCALE_SOURCE_DATASET="$(select_scale_source_dataset "${SCREEN_PRIMARY_DATASET}")"
SCREEN_SCALE_DATASET_NAME="${SCREEN_SCALE_DATASET_NAME:-${SCREEN_SCALE_SOURCE_DATASET%_uint64}_scale_uint64}"
SCREEN_DATASET_NAME="${SCREEN_DATASET_NAME:-${SCREEN_PRIMARY_DATASET%_uint64}_screen_uint64}"
SCREEN_SMOKE_DATASET_NAME="${SCREEN_SMOKE_DATASET_NAME:-${SCREEN_PRIMARY_DATASET%_uint64}_smoke_uint64}"
SCREEN_CAN_USE_CACHED_BASELINES=0
if [[ "${SCREEN_PRIMARY_DATASET}" == "fb_100M_public_uint64" ]]; then
  SCREEN_CAN_USE_CACHED_BASELINES="${SCREEN_USE_CACHED_BASELINES}"
fi
{
  echo "screen_primary_dataset=${SCREEN_PRIMARY_DATASET}"
  echo "screen_scale_source_dataset=${SCREEN_SCALE_SOURCE_DATASET}"
  echo "screen_scale_dataset_name=${SCREEN_SCALE_DATASET_NAME}"
  echo "screen_dataset_name=${SCREEN_DATASET_NAME}"
  echo "screen_smoke_dataset_name=${SCREEN_SMOKE_DATASET_NAME}"
  echo "screen_enable_scale_canary=${SCREEN_ENABLE_SCALE_CANARY}"
  echo "screen_require_hybrid_win=${SCREEN_REQUIRE_HYBRID_WIN}"
  echo "screen_use_cached_baselines_effective=${SCREEN_CAN_USE_CACHED_BASELINES}"
} >> "${SCRATCH_ROOT}/job_env.txt"

mark_stage "stage_workspace"
rsync -a --delete \
  --exclude '.git' \
  --exclude 'data' \
  --exclude 'build' \
  --exclude 'build_scratch' \
  --exclude 'results' \
  --exclude 'results_*' \
  --exclude 'slurm_runs' \
  "${REPO_ROOT}/" "${SCRATCH_ROOT}/workspace/"

rsync -a "${STAGE_DIR}/" "${SCRATCH_ROOT}/workspace/"

mkdir -p "${SCRATCH_ROOT}/cos568_data"
ln -sfn "${SCRATCH_ROOT}/cos568_data" "${SCRATCH_ROOT}/workspace/data"
mkdir -p "${SCRATCH_ROOT}/workspace/results"

cd "${SCRATCH_ROOT}/workspace"

mark_stage "prepare_datasets"
ensure_dataset_present \
  "fb_100M_public_uint64" \
  "https://www.dropbox.com/scl/fi/hngvfbz1a2tkwpebjngb9/fb_100M_public_uint64?rlkey=px31l6wj9tnic4z604bt6s55n&st=d3iuhhgx&dl=0"

for dataset in \
  "books_100M_public_uint64" \
  "osmc_100M_public_uint64"; do
  stage_dataset_if_present "${dataset}"
done
if [[ "${SCREEN_PRIMARY_DATASET}" != "fb_100M_public_uint64" && \
      ! -f "${SCRATCH_ROOT}/cos568_data/${SCREEN_PRIMARY_DATASET}" ]]; then
  bash ./scripts/download_dataset.sh
fi
if [[ "${SCREEN_ENABLE_SCALE_CANARY}" -eq 1 && \
      "${SCREEN_SCALE_SOURCE_DATASET}" != "fb_100M_public_uint64" && \
      ! -f "${SCRATCH_ROOT}/cos568_data/${SCREEN_SCALE_SOURCE_DATASET}" ]]; then
  bash ./scripts/download_dataset.sh
fi

if [[ "${SCREEN_ENABLE_SCALE_CANARY}" -eq 1 ]]; then
  cp -f \
    "${SCRATCH_ROOT}/cos568_data/${SCREEN_SCALE_SOURCE_DATASET}" \
    "${SCRATCH_ROOT}/cos568_data/${SCREEN_SCALE_DATASET_NAME}"
  shrink_uint64_dataset_in_place \
    "${SCRATCH_ROOT}/cos568_data/${SCREEN_SCALE_DATASET_NAME}" \
    "${SCREEN_SCALE_DATASET_KEYS}" | tee -a "${SCRATCH_ROOT}/job_env.txt"
else
  echo "scale_canary_dataset=skipped" >> "${SCRATCH_ROOT}/job_env.txt"
fi

cp -f \
  "${SCRATCH_ROOT}/cos568_data/${SCREEN_PRIMARY_DATASET}" \
  "${SCRATCH_ROOT}/cos568_data/${SCREEN_DATASET_NAME}"
shrink_uint64_dataset_in_place \
  "${SCRATCH_ROOT}/cos568_data/${SCREEN_DATASET_NAME}" \
  "${SCREEN_DATASET_KEYS}" | tee -a "${SCRATCH_ROOT}/job_env.txt"

cp -f \
  "${SCRATCH_ROOT}/cos568_data/${SCREEN_DATASET_NAME}" \
  "${SCRATCH_ROOT}/cos568_data/${SCREEN_SMOKE_DATASET_NAME}"
shrink_uint64_dataset_in_place \
  "${SCRATCH_ROOT}/cos568_data/${SCREEN_SMOKE_DATASET_NAME}" \
  "${SCREEN_SMOKE_DATASET_KEYS}" | tee -a "${SCRATCH_ROOT}/job_env.txt"

mark_stage "configure_build"
cmake_args=(
  -S .
  -B build_scratch
  -DCMAKE_BUILD_TYPE=Release
)
if command -v ccache >/dev/null 2>&1; then
  cmake_args+=(-DCMAKE_CXX_COMPILER_LAUNCHER=ccache)
  echo "compiler_launcher=ccache" >> "${SCRATCH_ROOT}/job_env.txt"
else
  echo "compiler_launcher=none" >> "${SCRATCH_ROOT}/job_env.txt"
fi
cmake "${cmake_args[@]}"

mark_stage "build_binaries"
cmake --build build_scratch -j "${BUILD_JOBS}"

mark_stage "generate_ops"
generate_ops_if_missing "${SCREEN_DATASET_NAME}" "${SCREEN_LOOKUP_OPS}" "0.100000i" --insert-ratio 0.1 --negative-lookup-ratio 0.5 --mix
generate_ops_if_missing "${SCREEN_DATASET_NAME}" "${SCREEN_INSERT_OPS}" "0.900000i" --insert-ratio 0.9 --negative-lookup-ratio 0.5 --mix
if [[ "${SCREEN_ENABLE_SCALE_CANARY}" -eq 1 ]]; then
  generate_ops_if_missing "${SCREEN_SCALE_DATASET_NAME}" "${SCREEN_SCALE_LOOKUP_OPS}" "0.100000i" --insert-ratio 0.1 --negative-lookup-ratio 0.5 --mix
fi
generate_ops_if_missing "${SCREEN_SMOKE_DATASET_NAME}" "${SCREEN_SMOKE_LOOKUP_OPS}" "0.100000i" --insert-ratio 0.1 --negative-lookup-ratio 0.5 --mix
generate_ops_if_missing "${SCREEN_SMOKE_DATASET_NAME}" "${SCREEN_SMOKE_INSERT_OPS}" "0.900000i" --insert-ratio 0.9 --negative-lookup-ratio 0.5 --mix

lookup_ops_path="$(resolve_ops_path "${SCREEN_DATASET_NAME}" "${SCREEN_LOOKUP_OPS}" "0.100000i")"
insert_ops_path="$(resolve_ops_path "${SCREEN_DATASET_NAME}" "${SCREEN_INSERT_OPS}" "0.900000i")"
scale_lookup_ops_path=""
if [[ "${SCREEN_ENABLE_SCALE_CANARY}" -eq 1 ]]; then
  scale_lookup_ops_path="$(resolve_ops_path "${SCREEN_SCALE_DATASET_NAME}" "${SCREEN_SCALE_LOOKUP_OPS}" "0.100000i")"
fi
smoke_lookup_ops_path="$(resolve_ops_path "${SCREEN_SMOKE_DATASET_NAME}" "${SCREEN_SMOKE_LOOKUP_OPS}" "0.100000i")"
smoke_insert_ops_path="$(resolve_ops_path "${SCREEN_SMOKE_DATASET_NAME}" "${SCREEN_SMOKE_INSERT_OPS}" "0.900000i")"

mark_stage "run_workloads"
set +e
rc_gate=0

rc_lookup=1
rc_insert=1
if [[ "${rc_gate}" -eq 0 ]]; then
  run_workload "smoke" "${SCREEN_SMOKE_TIMEOUT}" "./data/${SCREEN_SMOKE_DATASET_NAME}" "${smoke_lookup_ops_path}" "0.100000i" "HybridPGMLIPP" ""
  rc_lookup=$?

  run_workload "smoke" "${SCREEN_SMOKE_TIMEOUT}" "./data/${SCREEN_SMOKE_DATASET_NAME}" "${smoke_insert_ops_path}" "0.900000i" "HybridPGMLIPP" ""
  rc_insert=$?
fi

if [[ "${rc_gate}" -eq 0 && "${rc_lookup}" -eq 0 && "${rc_insert}" -eq 0 ]]; then
  run_workload "screen" "${WORKLOAD_TIMEOUT}" "./data/${SCREEN_DATASET_NAME}" "${lookup_ops_path}" "0.100000i" "HybridPGMLIPP" "--verify"
  rc_lookup=$?
  if [[ "${rc_lookup}" -eq 0 ]]; then
    alias_results_csv \
      "${SCREEN_DATASET_NAME}" \
      "${SCREEN_LOOKUP_OPS}" \
      "0.100000i" \
      "fb_100M_public_uint64" \
      "$(format_ops_count "${SCREEN_LOOKUP_OPS}")"
    alias_self_eval_compat_results_csv \
      "${SCREEN_DATASET_NAME}" \
      "${SCREEN_LOOKUP_OPS}" \
      "0.100000i"
  fi
fi

if [[ "${rc_gate}" -eq 0 && "${rc_lookup}" -eq 0 && "${rc_insert}" -eq 0 ]]; then
  run_workload "screen" "${WORKLOAD_TIMEOUT}" "./data/${SCREEN_DATASET_NAME}" "${insert_ops_path}" "0.900000i" "HybridPGMLIPP" "--verify"
  rc_insert=$?
  if [[ "${rc_insert}" -eq 0 ]]; then
    alias_results_csv \
      "${SCREEN_DATASET_NAME}" \
      "${SCREEN_INSERT_OPS}" \
      "0.900000i" \
      "fb_100M_public_uint64" \
      "$(format_ops_count "${SCREEN_INSERT_OPS}")"
    alias_self_eval_compat_results_csv \
      "${SCREEN_DATASET_NAME}" \
      "${SCREEN_INSERT_OPS}" \
      "0.900000i"
  fi
fi

if [[ "${rc_gate}" -eq 0 ]]; then
  # Keep collecting primary-workload baselines even when the candidate fails.
  # This turns harness-healthy candidate crashes into useful screen artifacts
  # instead of leaving only the preflight canary in the archive.
  if [[ "${SCREEN_CAN_USE_CACHED_BASELINES}" -eq 1 ]] && \
     cache_screen_baselines "${SCREEN_BASELINE_RESULTS_DIR}"; then
    echo "screen_baselines=cached:${SCREEN_BASELINE_RESULTS_DIR}" \
      >> "${SCRATCH_ROOT}/job_env.txt"
  else
    for index_name in DynamicPGM LIPP; do
      if [[ "${SCREEN_ENABLE_SCALE_CANARY}" -eq 1 ]]; then
        run_workload "baseline-scale-canary" "${SCREEN_BASELINE_TIMEOUT}" "./data/${SCREEN_SCALE_DATASET_NAME}" "${scale_lookup_ops_path}" "0.100000i" "${index_name}" ""
        rc_gate=$?
        if [[ "${rc_gate}" -ne 0 ]]; then
          break
        fi
        alias_results_csv \
          "${SCREEN_SCALE_DATASET_NAME}" \
          "${SCREEN_SCALE_LOOKUP_OPS}" \
          "0.100000i" \
          "fb_100M_public_uint64" \
          "$(format_ops_count "${SCREEN_SCALE_LOOKUP_OPS}")"
      fi

      run_workload "baseline" "${SCREEN_BASELINE_TIMEOUT}" "./data/${SCREEN_DATASET_NAME}" "${lookup_ops_path}" "0.100000i" "${index_name}" ""
      rc_gate=$?
      if [[ "${rc_gate}" -ne 0 ]]; then
        break
      fi
      alias_results_csv \
        "${SCREEN_DATASET_NAME}" \
        "${SCREEN_LOOKUP_OPS}" \
        "0.100000i" \
        "fb_100M_public_uint64" \
        "$(format_ops_count "${SCREEN_LOOKUP_OPS}")"

      run_workload "baseline" "${SCREEN_BASELINE_TIMEOUT}" "./data/${SCREEN_DATASET_NAME}" "${insert_ops_path}" "0.900000i" "${index_name}" ""
      rc_gate=$?
      if [[ "${rc_gate}" -ne 0 ]]; then
        break
      fi
      alias_results_csv \
        "${SCREEN_DATASET_NAME}" \
        "${SCREEN_INSERT_OPS}" \
        "0.900000i" \
        "fb_100M_public_uint64" \
        "$(format_ops_count "${SCREEN_INSERT_OPS}")"
    done
    if [[ "${rc_gate}" -eq 0 ]]; then
      echo "screen_baselines=live" >> "${SCRATCH_ROOT}/job_env.txt"
    fi
  fi
fi

rc_scale=1
if [[ "${SCREEN_ENABLE_SCALE_CANARY}" -eq 1 && "${rc_lookup}" -eq 0 && "${rc_gate}" -eq 0 ]]; then
  # The scale canary is lookup-only, so key it off the lookup workload instead
  # of the insert-heavy leg. This preserves a larger diagnostic sample for
  # partially stable candidates that still fail on 0.900000i.
  mark_stage "scale_canary"
  run_workload "scale-canary" "${SCREEN_SCALE_TIMEOUT}" "./data/${SCREEN_SCALE_DATASET_NAME}" "${scale_lookup_ops_path}" "0.100000i" "HybridPGMLIPP" ""
  rc_scale=$?
  if [[ "${rc_scale}" -eq 0 ]]; then
    alias_results_csv \
      "${SCREEN_SCALE_DATASET_NAME}" \
      "${SCREEN_SCALE_LOOKUP_OPS}" \
      "0.100000i" \
      "fb_100M_public_uint64" \
      "$(format_ops_count "${SCREEN_SCALE_LOOKUP_OPS}")"
    if [[ "${SCREEN_CAN_USE_CACHED_BASELINES}" -eq 1 ]]; then
      cache_scale_baselines "${SCREEN_BASELINE_RESULTS_DIR}" || true
    fi
  else
    echo "scale_canary_status=nonfatal_rc_${rc_scale}" >> "${SCRATCH_ROOT}/job_env.txt"
  fi
fi

if [[ "${rc_gate}" -eq 0 ]]; then
  mark_stage "analyze_results"
  analysis_args=(
    --results-dir "${SCRATCH_ROOT}/results"
    --screen-ops-token "$(format_ops_count "${SCREEN_LOOKUP_OPS}")"
    --screen-dataset-name "${SCREEN_DATASET_NAME}"
  )
  if [[ "${SCREEN_ENABLE_SCALE_CANARY}" -eq 1 && "${rc_scale}" -eq 0 ]]; then
    analysis_args+=(
      --scale-lookup-ops-token "$(format_ops_count "${SCREEN_SCALE_LOOKUP_OPS}")"
      --scale-dataset-name "${SCREEN_SCALE_DATASET_NAME}"
    )
  fi
  if [[ "${SCREEN_REQUIRE_HYBRID_WIN}" -eq 1 ]]; then
    analysis_args+=(--require-hybrid-win --abort-on-hybrid-loss)
  fi
  # Always analyze once the baseline gate succeeded so partial candidate runs
  # still produce a structured completeness report instead of only a raw rc.
  python3 ./scripts/analysis_m3_screen.py \
    "${analysis_args[@]}" \
    >> "${SCRATCH_ROOT}/benchmark.stdout" \
    2>> "${SCRATCH_ROOT}/benchmark.stderr"
  rc_gate=$?
fi
set -e

mark_stage "finalize_status"
if [[ "${rc_gate}" -ne 0 ]]; then
  echo "${rc_gate}" > "${SCRATCH_ROOT}/benchmark_status.txt"
elif [[ "${rc_insert}" -ne 0 ]]; then
  echo "${rc_insert}" > "${SCRATCH_ROOT}/benchmark_status.txt"
elif [[ "${rc_lookup}" -ne 0 ]]; then
  echo "${rc_lookup}" > "${SCRATCH_ROOT}/benchmark_status.txt"
else
  echo "0" > "${SCRATCH_ROOT}/benchmark_status.txt"
fi
