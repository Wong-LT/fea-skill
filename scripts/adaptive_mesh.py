"""Plan two matched mesh probes and audit the next mesh. No solver, model or history writes."""
import argparse
import heapq
import json
import math
import sys
from pathlib import Path

from assess_study import delta, number, text
from mesh_plan import GROWTH, feature


def require(ok, message):
    if not ok:
        raise ValueError(message)


def positive(x):
    require(type(x) in (int, float) and math.isfinite(x) and x > 0, "expected positive finite value")
    return x


def mapping(x):
    require(isinstance(x, dict) and x and all(k.strip() for k in x), "nonempty named records required")
    return x


def names(x):
    require(isinstance(x, list) and all(isinstance(k, str) and k.strip() for k in x), "expected list of names")
    return set(x)


def select_stage(spec):
    """Filter for physics first. Cost is cumulative to this point for both runs."""
    need = names(spec["required_events"])
    require(need, "identify at least one representative event")
    budget = number(spec, "probe_budget", 0) if "probe_budget" in spec else None
    pair = number(spec, "full_pair_cost", 0) if "full_pair_cost" in spec else None
    options, skipped = [], []
    for row in spec["stages"]:
        f = positive(row["fraction"])
        require(f < 1, "probe fraction must be below full load")
        cost = number(row, "cost", 0) if row.get("cost") is not None else None
        source = text(row, "basis")
        reason = None
        if row.get("representative") is not True or not need <= names(row["events"]):
            reason = "unrepresentative"
        elif (budget is not None or pair is not None) and cost is None:
            reason = "cost_unknown"
        elif budget is not None and cost > budget:
            reason = "over_budget"
        elif pair is not None and cost >= pair:
            reason = "no_saving"
        if reason:
            skipped.append(dict(fraction=f, reason=reason))
        else:
            options.append(dict(fraction=f, cost=cost, basis=source, events=row["events"]))
    choice = min(options, key=lambda x: (x["cost"] is None, x["cost"] or 0, x["fraction"]), default=None)
    return choice, skipped


def initial(zone):
    """Resolve a directional seed size from the installed three-level table."""
    level = zone.get("level", "medium")
    require(level in GROWTH, "unknown mesh level")
    if "h" in zone:
        return positive(zone["h"])
    kind = text(zone, "feature")
    entry = feature(kind, positive(zone["length"]))["levels"][level]
    if "sizes" in entry:
        return min(entry["sizes"])
    field = zone.get("field", "size" if "size" in entry else "arc_step")
    require(field in ("size", "arc_step", "first_radial_size") and field in entry, "invalid size direction")
    return positive(entry[field])


def grade(zones, edges, desired):
    """Greatest feasible sizes below the caps for a graph of adjacent seed bands."""
    adj = {k: [] for k in zones}
    links = []
    for e in edges:
        a, b = text(e, "a"), text(e, "b")
        require(a != b and a in zones and b in zones, "unknown or self interface")
        n = e.get("steps", 1)
        require(type(n) is int and 1 <= n <= 256, "invalid transition step count")
        g = min(GROWTH[zones[i].get("level", "medium")] for i in (a, b))
        limit = min(g, positive(e.get("growth", g)))
        require(limit >= 1, "growth below one")
        span = positive(e["span"]) if "span" in e else None
        links.append((a, b, n, limit, span))
        adj[a].append((b, limit ** n))
        adj[b].append((a, limit ** n))
    sizes = dict(desired)
    queue = [(positive(h), k) for k, h in sizes.items()]
    heapq.heapify(queue)
    while queue:
        h, i = heapq.heappop(queue)
        if h != sizes[i]:
            continue
        for j, ratio in adj[i]:
            if sizes[j] > h * ratio:
                sizes[j] = h * ratio
                heapq.heappush(queue, (sizes[j], j))
    issues, transitions = [], []
    for k in sizes:
        if sizes[k] < number({"min_h": 0, **zones[k]}, "min_h", 0) * (1 - 1e-10):
            issues.append("size_floor:" + k)
    for a, b, n, limit, span in links:
        q = (sizes[b] / sizes[a]) ** (1 / n)
        sequence = [sizes[a] * q ** j for j in range(n)] + [sizes[b]]
        length = math.fsum(sequence)
        if span is not None and length > span * (1 + 1e-9):
            issues.append("extend_or_repartition:" + a + "/" + b)
        transitions.append(dict(a=a, b=b, limit=limit, adjacent_ratio=max(q, 1/q),
                                sizes=sequence, required_span=length, available_span=span))
    return dict(sizes=sizes, transitions=transitions, issues=issues)


def plan(spec):
    a = mapping(spec["regions"])
    require("*" not in a, "reserved global region")
    selection, skipped = select_stage(spec)
    ratio = positive(spec.get("refinement", 0.8))
    require(ratio < 1, "global size ratio must be below one")
    links = spec["interfaces"]
    require(isinstance(links, list), "list of interfaces required")
    first = grade(a, links, {k: initial(v) for k, v in a.items()})
    second = grade(a, links, {k: h * ratio for k, h in first["sizes"].items()})
    issues = first["issues"] + second["issues"]
    if not selection:
        issues.append("no_representative_affordable_stage")
    return dict(stage=selection, skipped=skipped, A=first, B=second,
                issues=sorted(set(issues)), status="replan" if issues else "probe_pair",
                full_path_checked=False, convergence_proven=False, engineering_accepted=None)


def sample(value, probe):
    """Interpolate only along one continuous material path, never across interfaces."""
    if "at" not in probe:
        return number({"v": value}, "v")
    x = number(probe, "at")
    require(isinstance(value, list) and len(value) >= 2, "missing path samples")
    pts = []
    for item in value:
        require(isinstance(item, list) and len(item) == 2, "expected [distance, value]")
        u, v = (number({"v": i}, "v") for i in item)
        require(not pts or u > pts[-1][0], "path stations must increase")
        pts.append((u, v))
    for (lo, left), (hi, right) in zip(pts, pts[1:]):
        if lo <= x <= hi:
            return left + (right - left) * ((x - lo) / (hi - lo))
    raise ValueError("path does not bracket prescribed material point")


def compare_values(spec, first, second):
    scores = {k: [] for k in spec["regions"]}
    pairs = {}
    for key, probe in mapping(spec["probes"]).items():
        zone = text(probe, "region")
        require(zone in scores or zone == "*", "probe outside defined regions")
        allowed = positive(probe["pct"])
        absolute = positive(probe["abs_tol"])
        zero = number(probe, "zero_abs", 0)
        unit = text(probe, "unit")
        site = text(probe, "site")
        x = sample(first["values"].get(key), probe)
        y = sample(second["values"].get(key), probe)
        diff = delta(y, x, y, zero)
        pct = diff["absolute_percent"]
        score = diff["absolute"]/absolute if pct is None else pct/allowed
        require(math.isfinite(score), "invalid normalized difference")
        for threshold in (0.4, 1, 2, 3):
            if math.isclose(score, threshold, rel_tol=1e-12):
                score = threshold
        pairs[key] = dict(region=zone, site=site, unit=unit, before=x, reference=y,
                          score=score, criterion="absolute" if pct is None else "relative", **diff)
        if zone != "*":
            scores[zone].append(score)
    return pairs, scores



def check_run(spec, run, fraction):
    require(text(run, "case") == text(spec, "case"), "different physical/extraction basis")
    require(text(run, "element") == text(spec, "element"), "changed element formulation")
    require(math.isclose(number(run, "fraction"), fraction, rel_tol=0, abs_tol=1e-8),
            "load/time checkpoint mismatch")
    text(run, "source")
    keys = set(spec["regions"])
    require(set(mapping(run["sizes"])) == keys, "incomplete actual mesh sizes")
    require(set(mapping(run["states"])) == keys, "missing regional state")
    for k, h in run["sizes"].items():
        positive(h)
        text(run["states"], k)
    require(set(mapping(run["values"])) == set(spec["probes"]), "probe set mismatch")
    require(names(spec["required_events"]) <= names(run["events"]), "required event not reached")
    require(run.get("reached") is True, "unverified checkpoint")


def run_issues(spec, run, label):
    issues = []
    if run.get("mesh_ok") is not True:
        issues.append(label + ":quality_coverage_or_interface")
    if run.get("physics_ok") is not True:
        issues.append(label + ":balance_or_history")
    applied = grade(spec["regions"], spec["interfaces"], run["sizes"])
    for k, h in applied["sizes"].items():
        if h < run["sizes"][k] * (1-1e-9):
            issues.append(label + ":growth:" + k)
    return issues + [label + ":" + v for v in applied["issues"]]


def factor(score):
    if score > 3:
        return 0.5
    if score > 2:
        return 0.65
    if score > 1:
        return 0.8
    return 1.0


def compare(spec):
    result = plan(spec)
    if result["issues"]:
        return result
    x, y = spec["A"], spec["B"]
    for run in (x, y):
        check_run(spec, run, result["stage"]["fraction"])
    require(x["source"] != y["source"], "two different result records required")
    issues = run_issues(spec, x, "A") + run_issues(spec, y, "B")
    if spec.get("global_refinement_verified") is not True:
        issues.append("global_refinement_unverified")
    if spec.get("comparable") is not True:
        issues.append("check_stage_sampling_and_conditions")
    pairs, scores = compare_values(spec, x, y)
    global_change = any(r["region"] == "*" and r["score"] > 1 for r in pairs.values())
    if global_change:
        issues.append("global_target_sensitive")
    zones = spec["regions"]
    for k in zones:
        if y["sizes"][k] >= x["sizes"][k]:
            issues.append("unrefined:" + k)
    for k, zone in zones.items():
        if zone.get("protected") is True and not scores[k]:
            issues.append("critical_region_unsampled:" + k)
    flags = names(spec.get("review_regions", []))
    require(flags <= set(zones), "unknown region for review")
    changed = {k for k in zones if x["states"][k] != y["states"][k]}
    issues.extend("state_changed:" + k for k in sorted(changed))
    issues.extend("review_singularity_or_peak:" + k for k in sorted(flags))
    if not any(scores.values()):
        issues.append("no_local_evidence")
    # A low difference in a region not yet engaged is not evidence for coarsening.
    active = {r["region"] for r in pairs.values() if r["criterion"] == "relative"}
    proposed, decisions = {}, {}
    if not active and not any(row["score"] > 1 for row in pairs.values()):
        issues.append("weak_signal_at_checkpoint")
    allow_relax = not issues
    for k, zone in zones.items():
        a, b = x["sizes"][k], y["sizes"][k]
        score = max(scores[k], default=None)
        if k in flags:
            action, raw = "review", b
        elif k in changed:
            action, raw = "inspect_state", b
        elif score is None:
            action, raw = "unsampled_hold", b
        elif score > 1:
            action, raw = "refine", b * factor(score)
        elif (score < 0.4 and k in active and zone.get("flat") is True and
              zone.get("protected") is False and allow_relax and
              y["states"][k].lower() not in ("open", "inactive", "unloaded")):
            action, raw = "coarsen", min(a, 1.5*b)
        else:
            action, raw = "hold", b
        floor = number({"min_h": 0, **zone}, "min_h", 0)
        if raw < floor:
            issues.append("size_floor:" + k)
        proposed[k] = max(raw, floor)
        decisions[k] = dict(action=action, score=score, initial=a, refined=b, requested=proposed[k])
    next_mesh = grade(zones, spec["interfaces"], proposed)
    issues.extend(next_mesh["issues"])
    for k, row in decisions.items():
        h = next_mesh["sizes"][k]
        final = ("hold" if math.isclose(h, row["refined"], rel_tol=1e-9)
                 else "refine" if h < row["refined"] else "coarsen")
        row.update(target=h, final_action=final,
                   transition_adjusted=h < row["requested"]*(1-1e-9))
    result.update(status="review_before_full" if issues else "candidate_for_full",
                  issues=sorted(set(issues)), changes=pairs, regions=decisions,
                  next_mesh=next_mesh, sources=[x["source"], y["source"]])
    return result


def review(spec):
    """Recompare the common checkpoint on the final mesh and audit the later path."""
    result = compare(spec)
    if result["status"] != "candidate_for_full":
        return result
    current = spec["C"]
    check_run(spec, current, result["stage"]["fraction"])
    full = spec["full"]
    require(text(full, "source") == current["source"], "full result and checkpoint differ")
    require(current["source"] not in result["sources"], "independent final result required")
    issues = run_issues(spec, current, "C")
    pairs, _ = compare_values(spec, current, spec["B"])
    new = names(full["new_regions"])
    require(new <= set(spec["regions"]), "map new hotspots before review")
    if full.get("reached") is not True or number(full, "fraction") != 1:
        issues.append("incomplete_full_path")
    for key in ("balance_ok", "history_ok", "targets_ok", "resolution_ok"):
        if full.get(key) is not True:
            issues.append(key + "_unverified")
    issues.extend("new_hotspot_or_regime:" + k for k in sorted(new))
    for k, h in current["sizes"].items():
        if h > result["next_mesh"]["sizes"][k]*(1+1e-8):
            issues.append("coarser_than_plan:" + k)
        if current["states"][k] != spec["B"]["states"][k]:
            issues.append("checkpoint_state_changed:" + k)
    failed = {v["region"] for v in pairs.values() if v["score"] > 1}
    issues.extend("checkpoint_change:" + k for k in sorted(failed))
    result.update(checkpoint_changes=pairs, full_path_checked=True, full_path_reached=(full.get("reached") is True and full["fraction"] == 1),
                  issues=sorted(set(issues)),
                  status="reassess" if issues else "ready_for_engineering_review",
                  sources=result["sources"]+[current["source"]])
    if issues:
        # Undo coarsening first. A further sensitivity test is a separate decision.
        caps = {k: min(current["sizes"][k], spec["B"]["sizes"][k], v["target"])
                for k, v in result["regions"].items()}
        result["rollback"] = grade(spec["regions"], spec["interfaces"], caps)
    return result


def unique(items):
    obj = {}
    for key, value in items:
        require(key not in obj, "duplicate key: " + key)
        obj[key] = value
    return obj


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["plan", "compare", "review"])
    parser.add_argument("study", type=Path)
    args = parser.parse_args()
    try:
        study = json.loads(args.study.read_text(encoding="utf-8-sig"), object_pairs_hook=unique)
        analysis = {"plan": plan, "compare": compare, "review": review}[args.action]
        print(json.dumps(analysis(study), indent=2, ensure_ascii=True, allow_nan=False))
    except (KeyError, ValueError, TypeError, AttributeError, OSError, OverflowError) as exc:
        sys.exit("Mesh study incomplete or invalid: " + str(exc))

