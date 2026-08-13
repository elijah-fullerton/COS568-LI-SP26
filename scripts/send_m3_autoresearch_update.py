#!/usr/bin/env python3

import argparse
import base64
import csv
import json
import re
import subprocess
from datetime import datetime, timezone
from pathlib import Path
from typing import Dict, List, Tuple

import matplotlib

matplotlib.use("Agg")

import matplotlib.pyplot as plt
import matplotlib.ticker as mticker


WORKLOADS: List[Tuple[str, str]] = [
    ("books", "0.100000i"),
    ("books", "0.900000i"),
    ("fb", "0.100000i"),
    ("fb", "0.900000i"),
    ("osmc", "0.100000i"),
    ("osmc", "0.900000i"),
]
WORKLOAD_LABELS = {
    ("books", "0.100000i"): "books_mixed_10_insert",
    ("books", "0.900000i"): "books_mixed_90_insert",
    ("fb", "0.100000i"): "fb_mixed_10_insert",
    ("fb", "0.900000i"): "fb_mixed_90_insert",
    ("osmc", "0.100000i"): "osmc_mixed_10_insert",
    ("osmc", "0.900000i"): "osmc_mixed_90_insert",
}


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("--iteration", required=True)
    parser.add_argument(
        "--repo-root",
        default="/auto/u/ef0952/projects/COS568-LI-SP26",
    )
    parser.add_argument(
        "--results-dir",
        default="",
    )
    parser.add_argument(
        "--reward",
        type=float,
        required=True,
    )
    parser.add_argument(
        "--status",
        required=True,
        choices=["keep", "discard", "crash"],
    )
    parser.add_argument(
        "--screen-job",
        default="",
    )
    parser.add_argument(
        "--full-job",
        default="",
    )
    parser.add_argument(
        "--full-notes",
        default="",
    )
    parser.add_argument(
        "--change-summary",
        default="",
    )
    return parser.parse_args()


def csv_name(dataset_prefix: str, workload_token: str) -> str:
    return (
        f"{dataset_prefix}_100M_public_uint64_ops_2M_0.000000rq_0.500000nl_"
        f"{workload_token}_0m_mix_results_table.csv"
    )


def average_throughput(row: Dict[str, str]) -> float:
    cols = [
        "mixed_throughput_mops1",
        "mixed_throughput_mops2",
        "mixed_throughput_mops3",
    ]
    vals = [float(row[c]) for c in cols if row.get(c, "") != ""]
    if not vals:
        raise ValueError("No mixed throughput columns found")
    return sum(vals) / len(vals)


def parse_raw_result_row(values: List[str], path: Path) -> Dict[str, str]:
    width = len(values)
    if width < 4:
        raise ValueError(f"Unrecognized row width {width} in {path}: {values}")

    row = {"index_name": values[0]}
    if width <= 6:
        row["build_time_ns1"] = values[1]
        row["index_size_bytes"] = values[2]
        row["mixed_throughput_mops1"] = values[3]
        if width >= 5:
            row["search_method"] = values[4]
        if width >= 6:
            row["value"] = values[5]
        return row

    if width <= 10:
        row["build_time_ns1"] = values[1]
        row["build_time_ns2"] = values[2]
        row["build_time_ns3"] = values[3]
        row["index_size_bytes"] = values[4]
        row["mixed_throughput_mops1"] = values[5]
        row["mixed_throughput_mops2"] = values[6]
        row["mixed_throughput_mops3"] = values[7]
        if width >= 9:
            row["search_method"] = values[8]
        if width >= 10:
            row["value"] = values[9]
        return row

    raise ValueError(f"Unrecognized row width {width} in {path}: {values}")


def load_csv_rows(path: Path) -> List[Dict[str, str]]:
    with path.open(newline="", encoding="ascii") as handle:
        rows = list(csv.reader(handle))
    if not rows:
        return []
    if rows[0] and rows[0][0] == "index_name":
        header = rows[0]
        return [dict(zip(header, row)) for row in rows[1:]]
    return [parse_raw_result_row(row, path) for row in rows]


def read_results_tsv(path: Path) -> List[Dict[str, str]]:
    with path.open(newline="", encoding="ascii") as handle:
        return list(csv.DictReader(handle, delimiter="\t"))


def read_optional_text(path: Path) -> str:
    if not path.exists():
        return ""
    return path.read_text(encoding="ascii", errors="ignore").strip()


def read_optional_json(path: Path) -> Dict[str, object]:
    if not path.exists():
        return {}
    return json.loads(path.read_text(encoding="ascii"))


def best_baselines(baseline_dir: Path) -> Dict[str, Dict[str, float]]:
    baselines: Dict[str, Dict[str, float]] = {}
    for dataset_prefix, workload_token in WORKLOADS:
        path = baseline_dir / csv_name(dataset_prefix, workload_token)
        rows = load_csv_rows(path)
        best_dpgm = None
        best_lipp = None
        for row in rows:
            avg = average_throughput(row)
            if row["index_name"] == "DynamicPGM":
                best_dpgm = avg if best_dpgm is None else max(best_dpgm, avg)
            elif row["index_name"] == "LIPP":
                best_lipp = avg if best_lipp is None else max(best_lipp, avg)
        if best_dpgm is None or best_lipp is None:
            raise ValueError(f"Missing baselines in {path}")
        baselines[WORKLOAD_LABELS[(dataset_prefix, workload_token)]] = {
            "DynamicPGM": best_dpgm,
            "LIPP": best_lipp,
        }
    return baselines


def current_hybrid_throughputs(results_dir: Path) -> Dict[str, float]:
    current: Dict[str, float] = {}
    for dataset_prefix, workload_token in WORKLOADS:
        path = results_dir / csv_name(dataset_prefix, workload_token)
        if not path.exists():
            continue
        rows = load_csv_rows(path)
        best_hybrid = None
        for row in rows:
            if row["index_name"] != "HybridPGMLIPP":
                continue
            avg = average_throughput(row)
            best_hybrid = avg if best_hybrid is None else max(best_hybrid, avg)
        if best_hybrid is not None:
            current[WORKLOAD_LABELS[(dataset_prefix, workload_token)]] = best_hybrid
    return current


def workload_gap_sum(
    baselines: Dict[str, Dict[str, float]],
    current: Dict[str, float],
) -> float:
    if any(label not in current for label in baselines):
        return float("nan")
    total = 0.0
    for label, base in baselines.items():
        h_cur = current[label]
        total += max(0.0, max(base["DynamicPGM"], base["LIPP"]) - h_cur)
    return total


def experiment_number(iteration: str, fallback_index: int) -> int:
    match = re.search(r"(\d+)$", iteration)
    if match:
        return int(match.group(1))
    return fallback_index


def compute_history_points(
    rows: List[Dict[str, str]],
    baselines: Dict[str, Dict[str, float]],
) -> List[Tuple[int, str, float]]:
    points = []
    for idx, row in enumerate(rows, start=1):
        results_dir_str = row.get("results_dir", "").strip()
        if not results_dir_str or row.get("status") == "crash":
            continue
        results_dir = Path(results_dir_str)
        try:
            current = current_hybrid_throughputs(results_dir)
            gap = workload_gap_sum(baselines, current)
        except Exception:
            continue
        if gap == gap:
            points.append((experiment_number(row["iteration"], idx), row["iteration"], gap))
    return points


def make_progress_figure(
    output_path: Path,
    points: List[Tuple[int, str, float]],
    current_iteration: str,
) -> None:
    output_path.parent.mkdir(parents=True, exist_ok=True)
    fig, ax = plt.subplots(figsize=(9, 5))
    if points:
        xs = [p[0] for p in points]
        ys = [p[2] for p in points]
        best_so_far = []
        running = None
        for y in ys:
            running = y if running is None else min(running, y)
            best_so_far.append(running)
        ax.plot(xs, ys, marker="o", linewidth=1.5, label="per experiment")
        ax.plot(xs, best_so_far, linestyle="--", linewidth=1.5, label="best so far")
        ax.annotate(current_iteration, (xs[-1], ys[-1]), xytext=(6, 6), textcoords="offset points")
        ax.legend()
    ax.set_title("Autoresearch Progress")
    ax.set_xlabel("Experiment Number")
    ax.set_ylabel("Gap Sum vs Best Baseline Across 6 Workloads")
    ax.xaxis.set_major_locator(mticker.MaxNLocator(integer=True))
    ax.grid(alpha=0.25)
    fig.tight_layout()
    fig.savefig(output_path, dpi=160)
    plt.close(fig)


def read_last_experiment_summary(repo_root: Path) -> str:
    path = repo_root / "autoresearch" / "last_codex_message.txt"
    if not path.exists():
        return ""
    return path.read_text(encoding="ascii", errors="ignore").strip()


def solved_workloads(
    baselines: Dict[str, Dict[str, float]],
    reward_state_path: Path,
) -> Tuple[int, int, List[str]]:
    if reward_state_path.exists():
        state = json.loads(reward_state_path.read_text(encoding="ascii"))
        best = state.get("best_hybrid_throughput", {})
    else:
        best = {}
    solved = []
    for label, base in baselines.items():
        h = best.get(label, 0.0)
        if h >= base["DynamicPGM"] and h >= base["LIPP"]:
            solved.append(label)
    return len(solved), len(baselines), solved


def recent_outcome_summary(rows: List[Dict[str, str]], limit: int = 3) -> str:
    recent = rows[-limit:]
    if not recent:
        return "No completed experiment history is available yet."
    parts = [f"{row.get('iteration', 'unknown')} {row.get('status', 'unknown')}" for row in recent]
    return "Recent experiments: " + ", ".join(parts) + "."


def project_state_summary(
    status: str,
    reward: float,
    current_gap_sum: float,
    best_gap: float,
    solved_count: int,
    total_workloads: int,
) -> str:
    status_map = {
        "keep": "The latest experiment improved the incumbent and was kept.",
        "discard": "The latest experiment completed, but it did not outperform the incumbent and was discarded.",
        "crash": "The latest experiment did not produce a usable full result, so progress is currently limited by execution reliability rather than model quality.",
    }
    gap_text = "current aggregate gap is unavailable" if current_gap_sum != current_gap_sum else f"current aggregate gap is {current_gap_sum:.3f} Mops"
    best_text = "best aggregate gap is unavailable" if best_gap != best_gap else f"best aggregate gap so far is {best_gap:.3f} Mops"
    reward_text = f"Reward for this iteration was {reward:.6g}."
    solved_text = f"The hybrid is currently ahead of both baselines on {solved_count} of {total_workloads} target workloads."
    return " ".join([status_map[status], reward_text, f"At this point, {gap_text} and {best_text}.", solved_text])


def next_step_summary(
    current_status: Dict[str, object],
    blocker_text: str,
) -> str:
    layer = str(current_status.get("recommended_edit_layer", "") or "implementation")
    layer_map = {
        "implementation": "The next step is another bounded implementation change in the hybrid design, because the current signal suggests the harness is working and the bottleneck is now design quality.",
        "measurement": "The next step is to improve measurement reliability so each iteration produces clearer diagnostic signal before more optimization work.",
        "screening": "The next step is to adjust the screening path so promising candidates can be evaluated more cheaply and failures become easier to classify.",
        "strategy": "The next step is to shift search strategy rather than continue with another local tweak in the same direction.",
        "design_family": "The next step is to pivot the design family or diagnostic path, because repeated failures suggest the current line of tuning is not restoring useful signal.",
    }
    base = layer_map.get(layer, f"The next step is to focus on the {layer} layer.")
    blocker_line = ""
    for line in blocker_text.splitlines():
        if line.startswith("- Recommended edit layer:"):
            blocker_line = line.replace("- Recommended edit layer:", "").strip().strip("`")
            break
    if blocker_line and blocker_line != layer:
        return f"{base} The blocker file currently points to `{blocker_line}`."
    return base


def compose_body(
    iteration: str,
    status: str,
    reward: float,
    change_summary: str,
    prior_experiment_summary: str,
    recent_results_summary: str,
    project_state_text: str,
    next_step_text: str,
    points: List[Tuple[int, str, float]],
    current_gap_sum: float,
    solved_count: int,
    total_workloads: int,
    solved_labels: List[str],
    screen_job: str,
    full_job: str,
    full_notes: str,
) -> str:
    best_gap = min((p[2] for p in points), default=float("nan"))
    current_gap_text = "n/a" if current_gap_sum != current_gap_sum else f"{current_gap_sum:.6f}"
    best_gap_text = "n/a" if best_gap != best_gap else f"{best_gap:.6f}"
    lines = [
        f"Iteration: {iteration}",
        f"Status: {status}",
        f"Reward: {reward:.12g}",
        f"Current gap sum: {current_gap_text}",
        f"Best gap sum so far: {best_gap_text}",
        f"Solved workloads: {solved_count}/{total_workloads}",
        f"Screen job: {screen_job or 'n/a'}",
        f"Full job: {full_job or 'n/a'}",
    ]
    if full_notes:
        lines.extend(["", "Run notes:", full_notes])
    if solved_labels:
        lines.extend(["", "Solved workloads:", *[f"- {label}" for label in solved_labels]])
    if change_summary:
        lines.extend(["", "Change summary:", change_summary])
    if prior_experiment_summary:
        lines.extend(["", "What we did in the prior experiment:", prior_experiment_summary])
    lines.extend(
        [
            "",
            "Progress summary:",
            project_state_text,
            recent_results_summary,
        ]
    )
    if change_summary:
        lines.append(f"Recently we focused on: {change_summary}")
    lines.append(next_step_text)
    return "\n".join(lines) + "\n"


def build_mime_message(
    to_addr: str,
    subject: str,
    body: str,
    attachment_name: str,
    attachment_bytes: bytes,
) -> bytes:
    boundary = "===============m3autoresearch=="
    encoded = base64.b64encode(attachment_bytes).decode("ascii")
    chunks = [encoded[i : i + 76] for i in range(0, len(encoded), 76)]
    lines = [
        f"To: {to_addr}",
        f"Subject: {subject}",
        "MIME-Version: 1.0",
        f'Content-Type: multipart/mixed; boundary="{boundary}"',
        "",
        f"--{boundary}",
        'Content-Type: text/plain; charset="utf-8"',
        "Content-Transfer-Encoding: 8bit",
        "",
        body,
        f"--{boundary}",
        f'Content-Type: image/png; name="{attachment_name}"',
        "Content-Transfer-Encoding: base64",
        f'Content-Disposition: attachment; filename="{attachment_name}"',
        "",
        *chunks,
        f"--{boundary}--",
        "",
    ]
    return "\n".join(lines).encode("utf-8")


def send_mail(message: bytes) -> None:
    subprocess.run(
        ["/usr/sbin/sendmail", "-t", "-oi"],
        input=message,
        check=True,
    )


def main() -> None:
    args = parse_args()
    repo_root = Path(args.repo_root)
    autoresearch_dir = repo_root / "autoresearch"
    baseline_dir = repo_root / "results_milestone3"
    results_dir = Path(args.results_dir) if args.results_dir else Path("")
    email_config = json.loads((autoresearch_dir / "email_config.json").read_text(encoding="ascii"))
    to_addr = email_config["to"]

    baselines = best_baselines(baseline_dir)
    results_rows = read_results_tsv(autoresearch_dir / "results.tsv")
    points = compute_history_points(results_rows, baselines)
    current = current_hybrid_throughputs(results_dir) if results_dir and str(results_dir) != "." else {}
    current_gap_sum = workload_gap_sum(baselines, current) if current else float("nan")
    best_gap = min((p[2] for p in points), default=float("nan"))
    solved_count, total_workloads, solved_labels = solved_workloads(
        baselines, autoresearch_dir / "reward_state.json"
    )
    current_status = read_optional_json(autoresearch_dir / "current_status.json")
    blocker_text = read_optional_text(autoresearch_dir / "current_blocker.md")

    figure_path = autoresearch_dir / "progress.png"
    make_progress_figure(figure_path, points, args.iteration)

    prior_experiment_summary = read_last_experiment_summary(repo_root)
    body = compose_body(
        iteration=args.iteration,
        status=args.status,
        reward=args.reward,
        change_summary=args.change_summary,
        prior_experiment_summary=prior_experiment_summary,
        recent_results_summary=recent_outcome_summary(results_rows),
        project_state_text=project_state_summary(
            args.status,
            args.reward,
            current_gap_sum,
            best_gap,
            solved_count,
            total_workloads,
        ),
        next_step_text=next_step_summary(current_status, blocker_text),
        points=points,
        current_gap_sum=current_gap_sum,
        solved_count=solved_count,
        total_workloads=total_workloads,
        solved_labels=solved_labels,
        screen_job=args.screen_job,
        full_job=args.full_job,
        full_notes=args.full_notes,
    )
    subject = f"[LI-SP26 autoresearch] {args.iteration} {args.status} reward={args.reward:.6g}"
    message = build_mime_message(
        to_addr=to_addr,
        subject=subject,
        body=body,
        attachment_name=figure_path.name,
        attachment_bytes=figure_path.read_bytes(),
    )
    send_mail(message)

    log_entry = {
        "sent_at_utc": datetime.now(timezone.utc).isoformat(),
        "iteration": args.iteration,
        "status": args.status,
        "reward": args.reward,
        "to": to_addr,
        "subject": subject,
    }
    with (autoresearch_dir / "email_log.jsonl").open("a", encoding="ascii") as handle:
        handle.write(json.dumps(log_entry, sort_keys=True) + "\n")


if __name__ == "__main__":
    main()
