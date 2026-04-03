import argparse
import csv
from pathlib import Path

WORKLOADS = [
    ("0.100000i", "Mixed Throughput (10% Insert, 90% Lookup)"),
    ("0.900000i", "Mixed Throughput (90% Insert, 10% Lookup)"),
]
ABORT_EXIT_CODE = 42
DEFAULT_ABORT_AVG_RELATIVE_THRESHOLD = -0.20
DEFAULT_ABORT_MAX_RELATIVE_THRESHOLD = -0.10


def csv_name_glob(ops_token: str, workload_token: str) -> str:
    return (
        f"*_ops_{ops_token}_0.000000rq_0.500000nl_{workload_token}"
        "_0m_mix_results_table.csv"
    )


def rank_results_csv(path: Path, preferred_dataset_name: str = "") -> tuple:
    preferred_prefix = (
        f"{preferred_dataset_name}_ops_" if preferred_dataset_name else ""
    )
    return (
        -len(summarize(path)),
        not (preferred_prefix and path.name.startswith(preferred_prefix)),
        "_screen_uint64_ops_" not in path.name
        and "_scale_uint64_ops_" not in path.name,
        path.name.startswith("fb_100M_public_uint64_ops_"),
        path.name,
    )


def find_results_csv(
    results_dir: Path,
    ops_token: str,
    workload_token: str,
    preferred_dataset_name: str = "",
) -> Path:
    matches = sorted(results_dir.glob(csv_name_glob(ops_token, workload_token)))
    if not matches:
        raise FileNotFoundError(
            "missing screening CSV for workload token "
            f"{workload_token} with ops token {ops_token}"
        )
    # Prefer the richest matching CSV rather than blindly taking the live
    # screen artifact. Candidate rows may live in *_screen_uint64_* while
    # cached/live baselines are appended to the fb compatibility alias.
    # Choose the most complete file first, and only use dataset preference as
    # a tiebreaker so the analyzer can recover from partial aliasing.
    ranked_matches = sorted(
        matches,
        key=lambda path: rank_results_csv(
            path, preferred_dataset_name=preferred_dataset_name
        ),
    )
    return ranked_matches[0]


def summarize(csv_path: Path) -> dict:
    with csv_path.open(newline="", encoding="ascii") as handle:
        rows = list(csv.reader(handle))

    if not rows:
        raise ValueError(f"empty screening CSV: {csv_path}")

    if rows[0] and rows[0][0] == "index_name":
        parsed_rows = [dict(zip(rows[0], row)) for row in rows[1:]]
    else:
        parsed_rows = []
        for values in rows:
            if len(values) < 4:
                raise ValueError(f"unrecognized row width {len(values)} in {csv_path}")
            if len(values) >= 8:
                # Cached baseline rows are appended without a header but retain
                # the full benchmark column layout:
                # index_name, build_time_ns{1,2,3}, index_size_bytes,
                # mixed_throughput_mops{1,2,3}, [search_method], [value]
                row = {
                    "index_name": values[0],
                    "mixed_throughput_mops1": values[5],
                    "mixed_throughput_mops2": values[6] if len(values) >= 7 else "",
                    "mixed_throughput_mops3": values[7] if len(values) >= 8 else "",
                    "search_method": values[8] if len(values) >= 9 else "",
                    "value": values[9] if len(values) >= 10 else "",
                }
            else:
                # Live screen candidate rows use the compact schema:
                # index_name, build_time_ns, index_size_bytes,
                # mixed_throughput_mops, search_method, value
                row = {
                    "index_name": values[0],
                    "mixed_throughput_mops": values[3],
                    "search_method": values[4] if len(values) >= 5 else "",
                    "value": values[5] if len(values) >= 6 else "",
                }
            parsed_rows.append(row)

    result = {}
    for row in parsed_rows:
        throughput_cols = [
            "mixed_throughput_mops1",
            "mixed_throughput_mops2",
            "mixed_throughput_mops3",
            "mixed_throughput_mops",
        ]
        throughput_values = [
            float(row[col])
            for col in throughput_cols
            if row.get(col, "") not in ("", None)
        ]
        if not throughput_values:
            raise ValueError(f"missing mixed throughput columns in {csv_path}")
        throughput = sum(throughput_values) / len(throughput_values)
        name = row["index_name"]
        best = result.get(name)
        if best is None or throughput > best["throughput"]:
            result[name] = {
                "throughput": throughput,
                "variant": (
                    f"{row.get('search_method', '') or 'n/a'} / "
                    f"{row.get('value', '') or 'n/a'}"
                ),
            }
    return result


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("--results-dir", default="results")
    parser.add_argument("--require-hybrid-win", action="store_true")
    parser.add_argument("--abort-on-hybrid-loss", action="store_true")
    parser.add_argument("--screen-ops-token", default="250000")
    parser.add_argument("--scale-lookup-ops-token", default="")
    parser.add_argument("--screen-dataset-name", default="")
    parser.add_argument("--scale-dataset-name", default="")
    parser.add_argument(
        "--abort-avg-relative-threshold",
        type=float,
        default=DEFAULT_ABORT_AVG_RELATIVE_THRESHOLD,
    )
    parser.add_argument(
        "--abort-max-relative-threshold",
        type=float,
        default=DEFAULT_ABORT_MAX_RELATIVE_THRESHOLD,
    )
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    results_dir = Path(args.results_dir)
    lines = ["# Screening Summary", ""]
    success = True
    primary_success = True
    primary_incomplete = False
    primary_relative_gaps = []
    primary_loses_to_both_workloads = []
    workload_specs = [
        (args.screen_ops_token, workload_token, workload_name, True)
        for workload_token, workload_name in WORKLOADS
    ]
    if args.scale_lookup_ops_token:
        workload_specs.append(
            (
                args.scale_lookup_ops_token,
                "0.100000i",
                "Scale Canary Throughput (10% Insert, 90% Lookup)",
                False,
            )
        )

    for ops_token, workload_token, workload_name, counts_for_gate in workload_specs:
        preferred_dataset_name = (
            args.screen_dataset_name if counts_for_gate else args.scale_dataset_name
        )
        csv_path = find_results_csv(
            results_dir,
            ops_token,
            workload_token,
            preferred_dataset_name=preferred_dataset_name,
        )
        summary = summarize(csv_path)
        lines.append(f"## {workload_name}")
        lines.append(f"- Ops token: {ops_token}")
        lines.append(f"- CSV source: {csv_path.name}")
        required_indexes = ["DynamicPGM", "LIPP", "HybridPGMLIPP"]
        missing_indexes = [
            index_name for index_name in required_indexes if index_name not in summary
        ]
        for index_name in required_indexes:
            row = summary.get(index_name)
            if row is None:
                lines.append(f"- {index_name}: unavailable")
                continue
            lines.append(
                f"- {index_name}: {row['throughput']:.3f} Mops/s ({row['variant']})"
            )
        if missing_indexes:
            lines.append(
                "- Workload completeness: incomplete "
                f"(missing {', '.join(missing_indexes)})"
            )
            success = False
            if counts_for_gate:
                primary_incomplete = True
                primary_success = False
            lines.append("")
            continue
        hybrid = summary["HybridPGMLIPP"]["throughput"]
        dpgm = summary["DynamicPGM"]["throughput"]
        lipp = summary["LIPP"]["throughput"]
        best_baseline = max(dpgm, lipp)
        relative_gap = (hybrid / best_baseline) - 1.0 if best_baseline > 0.0 else 0.0
        loses_to_both = hybrid <= dpgm and hybrid <= lipp
        passed = hybrid > dpgm and hybrid > lipp
        success &= passed
        if counts_for_gate:
            primary_success &= passed
            primary_relative_gaps.append(relative_gap)
            primary_loses_to_both_workloads.append(loses_to_both)
        lines.append(f"- Hybrid beats both baselines: {'yes' if passed else 'no'}")
        lines.append(
            f"- Hybrid loses to both baselines: {'yes' if loses_to_both else 'no'}"
        )
        lines.append(
            f"- Hybrid vs best baseline: {relative_gap * 100.0:+.1f}%"
        )
        lines.append("")

    avg_relative_gap = (
        sum(primary_relative_gaps) / len(primary_relative_gaps)
        if primary_relative_gaps
        else float("-inf")
    )
    max_relative_gap = (
        max(primary_relative_gaps) if primary_relative_gaps else float("-inf")
    )
    strong_loss = (
        primary_relative_gaps
        and avg_relative_gap <= args.abort_avg_relative_threshold
        and max_relative_gap <= args.abort_max_relative_threshold
    )

    lines.append(
        "Primary-workload screening success: "
        + ("yes" if primary_success else "no")
    )
    if args.scale_lookup_ops_token:
        lines.append(
            "Diagnostic canaries included in report: yes (excluded from abort gate)"
        )
    lines.append(f"Overall screening success: {'yes' if success else 'no'}")
    lines.append(
        "Uniform primary-workload loss vs both baselines: "
        + (
            "yes"
            if bool(primary_loses_to_both_workloads)
            and all(primary_loses_to_both_workloads)
            else "no"
        )
    )
    lines.append(
        "Strong-loss abort gate: "
        + ("triggered" if strong_loss else "not triggered")
    )
    lines.append(
        "Strong-loss thresholds: "
        f"avg<={args.abort_avg_relative_threshold * 100.0:+.1f}% and "
        f"best<={args.abort_max_relative_threshold * 100.0:+.1f}%"
    )
    (results_dir / "screening_summary.md").write_text("\n".join(lines), encoding="ascii")
    if primary_incomplete:
        raise SystemExit(1)
    if not primary_success:
        if args.abort_on_hybrid_loss and strong_loss:
            raise SystemExit(ABORT_EXIT_CODE)
        if args.require_hybrid_win:
            raise SystemExit(2)


if __name__ == "__main__":
    main()
