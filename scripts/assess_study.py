"""Summarize comparable FEA results or measured run costs. Python 3.9+, standard library."""
import argparse
import json
import math
from pathlib import Path
from statistics import median
import sys


def text(obj, key):
    val = obj.get(key)
    if not isinstance(val, str) or not val.strip():
        raise ValueError("missing or invalid text: " + key)
    return val.strip()


def number(obj, key, minimum=None):
    val = obj.get(key)
    if type(val) not in (int, float) or not math.isfinite(val):
        raise ValueError("finite number required: " + key)
    if minimum is not None and val < minimum:
        raise ValueError(f"{key} must be >= {minimum}")
    return val


def measured_cost(rows, basis):
    samples, excluded = [], []
    for row in rows:
        if (text(row, "basis") != basis or row.get("kind") != "solve"
                or row.get("target_reached") is not True or row.get("completed") is not True):
            excluded.append(row["id"])
            continue
        if number(row, "elapsed_s", 0) == 0:
            raise ValueError("elapsed_s must be positive")
        samples.append(row)
    summary = {}
    for field in ("elapsed_s", "work_gib", "scratch_peak_gib", "observed_working_set_mib", "input_memory_mb", "step_memory_mb", "cpus"):
        values = [number(item, field, 0) for item in samples if item.get(field) is not None]
        summary[field] = (dict(n=len(values), minimum=min(values), median=median(values),
                               maximum=max(values)) if values else None)
    scope = "no_comparable_sample" if not samples else (
        "single_observation" if len(samples) == 1 else "historical_range")
    return dict(scope=scope, observations=summary,
                included=[row["id"] for row in samples], excluded=excluded,
                guaranteed_bound=False)


def delta(current, previous, denominator, zero):
    change = current - previous
    rate = None if abs(denominator) <= zero else 100 * change / abs(denominator)
    return {"change": change, "absolute": abs(change), "signed_percent": rate,
            "absolute_percent": abs(rate) if rate is not None else None}


def assess(study):
    if not isinstance(study, dict):
        raise ValueError("JSON object required")
    mode, basis = text(study, "mode"), text(study, "basis")
    rows = study.get("rows")
    if not isinstance(rows, list) or not all(isinstance(r, dict) for r in rows):
        raise ValueError("rows must be a list of records")
    evidence = {text(r, "id"): text(r, "source") for r in rows}
    if len(evidence) != len(rows) or any(r["id"] != r["id"].strip() for r in rows):
        raise ValueError("unique record ids without outer whitespace required")
    report = dict(mode=mode, basis=basis, evidence=evidence, engineering_accepted=None)
    if mode == "cost":
        report.update(measured_cost(rows, basis))
        return report
    if mode not in ("mesh", "time", "comparison", "sensitivity", "reference"):
        raise ValueError("unsupported mode")
    if len(rows) < 2:
        raise ValueError("at least two comparable observations required")
    unit, metric, zero = text(study, "unit"), text(study, "metric"), number(study, "zero_abs", 0)
    for row in rows:
        if text(row, "basis") != basis or text(row, "unit") != unit:
            raise ValueError("incompatible comparison basis or units: " + row["id"])
        for key in ("metric", "region", "component", "reference", "window", "statistic"):
            if row.get(key,study.get(key)) != study.get(key):
                raise ValueError("comparison definition differs: " + key)
        number(row, "value")
    report.update(metric=metric, unit=unit, zero_abs=zero)
    refine = mode in ("mesh", "time")
    if refine or mode == "sensitivity":
        report.update(factor=text(study, "factor"), factor_unit=text(study, "factor_unit"))
        xs = [number(row, "x") for row in rows]
        if len(set(xs)) != len(xs):
            raise ValueError("distinct factor values required")
        if refine and (min(xs) <= 0 or any(right >= left for left, right in zip(xs, xs[1:]))):
            raise ValueError("positive characteristic sizes or time increments must decrease")
    report["denominator"] = "abs(finer)" if refine else "abs(first)"
    if mode == "reference":
        if rows[0].get("independent_reference") is not True:
            raise ValueError("declare and document the independent reference in the first row")
    pairs = []
    for i, cur in enumerate(rows[1:], 1):
        prev = rows[i - 1] if refine else rows[0]
        diff = delta(cur["value"], prev["value"], (cur if refine else prev)["value"], zero)
        diff.update(start=prev["id"], end=cur["id"])
        if refine or mode == "sensitivity":
            diff.update(x_from=prev["x"], x_to=cur["x"])
        if mode == "sensitivity":
            dx = cur["x"] - prev["x"]
            slope = diff["change"] / dx
            diff.update(secant_slope=slope,
                        normalized_slope=(slope * prev["x"] / prev["value"]
                                          if abs(prev["value"]) > zero and prev["x"] != 0 else None))
        pairs.append(diff)
    if refine:
        report["refinement_scope"] = "one_pair" if len(pairs) == 1 else "sequence"
        report["sign_reversal_in_changes"] = any(
            a["change"] * b["change"] < 0 for a, b in zip(pairs, pairs[1:]))
        report["convergence_proven"] = False
    report["pairs"] = pairs
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("study", type=Path, help="UTF-8 JSON data, see the comparison guide")
    args = parser.parse_args()
    try:
        result = assess(json.loads(args.study.read_text(encoding="utf-8-sig")))
        print(json.dumps(result, indent=2, allow_nan=False, ensure_ascii=True))
    except (ValueError, OSError, TypeError, OverflowError) as exc:
        sys.exit(f"Study not evaluated: {exc}")
