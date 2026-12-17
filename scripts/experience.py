"""Private project notebook, independent experience records and an intake journal."""
import argparse
import base64
from datetime import datetime, timezone
import json
from pathlib import Path
import sys

sys.dont_write_bytecode = True
if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parent))
import knowledge as kb


BOOK, LOG, VIEW, CATALOG = "项目经验.md", "入库日志.json", "入库日志.md", "经验目录.md"
ACTIONS = {"add": "新增", "revise": "修订", "backfill": "历史补录", "adopt": "登记已有", "skip": "未收录"}


def line(value):
    kb.require(isinstance(value, str) and value.strip(), "nonempty text required")
    return value.strip()


def cell(value):
    s = " ".join(str(value).split())
    for old, new in (("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("|", "&#124;"),
                     ("[", "&#91;"), ("]", "&#93;"), ("\\", "&#92;"), (chr(96), "&#96;")):
        s = s.replace(old, new)
    return s


def render(project, events):
    rows = ["# 经验入库日志", "", "[项目经验册](项目经验.md) · [独立经验目录](经验目录.md) · [原始日志](入库日志.json)",
            "", "按实际入库时间倒序。历史试验发生时间另列，补录不代表重新验证。"]
    catalog = ["# 独立经验目录", "", "[项目经验册](项目经验.md) · [入库日志](入库日志.md)", "",
               "同一结论有后续修订时，保留旧条目供追溯。证据等级只适用于该条注明的范围。", "",
               "| 经验 | 来源 | 证据日期 | 等级 | 验证范围及局限 | 后续修订 |",
               "|---|---|---|---|---|---|"]
    revisions = {}
    for ev in events:
        for item in ev["items"]:
            if item.get("revises"):
                revisions.setdefault(item["revises"], []).append(item["id"])
    for ev in reversed(events):
        rows += ["", "## " + cell(ev["at"]) + " · " + cell(ev["task"]), "", cell(ev["note"]), "",
                 "| 动作 | 来源任务 | 内容 | 变更或未收录原因 |", "|---|---|---|---|"]
        for item in ev["items"]:
            action = ACTIONS[item["action"]]
            title, task = cell(item["title"]), cell(item["source_task"])
            reason = cell(item["reason"])
            if item["action"] != "skip":
                key = kb.safe_id(item["id"])
                title = f"[{title}](../{key}.json)"
                if item.get("revises"):
                    old = kb.safe_id(item["revises"])
                    reason += f"（原条目 [{old}](../{old}.json)）"
                later = "、".join(f"[{k}](../{k}.json)" for k in revisions.get(key, [])) or "—"
                catalog.append(f'| {title} | {task} | {cell(item["observed"])} | {item["grade"]} | {cell(item["limits"])} | {later} |')
            rows.append(f"| {action} | {task} | {title} | {reason} |")
    return {name: ("\n".join(buf) + "\n").encode("utf-8") for name, buf in ((VIEW, rows), (CATALOG, catalog))}


def history(root, project, verify=True):
    kb.safe_id(project)
    if verify:
        kb.status(root, "private")
    base = "experience/" + project + "/"
    journal = kb.checked(root, base + LOG)
    parent = kb.checked(root, "experience/" + project + ".json")
    if not journal.exists():
        kb.require(not parent.exists() or not kb.parse(parent).get("journal"), "missing journal")
        return []
    kb.require(kb.parse(parent).get("journal") == project + "/" + LOG, "unregistered journal")
    parsed = kb.parse(journal)
    kb.require(parsed.get("schema") == "fea-intake/1", "unexpected journal schema")
    events = parsed["events"]
    kb.require(isinstance(events, list) and events, "empty journal")
    previous, tasks, recorded = None, set(), set()
    for ev in events:
        kb.require(ev["project"] == project and ev["task"] not in tasks and ev["previous"] == previous,
                   "project, task or journal ordering mismatch")
        tasks.add(ev["task"])
        previous = kb.sha(kb.encode(ev))
        for it in ev["items"]:
            if it["action"] == "skip":
                line(it["reason"])
                continue
            ident = kb.safe_id(it["id"])
            kb.require(ident not in recorded and (not it.get("revises") or it["revises"] in recorded),
                       "invalid revision history")
            recorded.add(ident)
            p = kb.checked(root, "experience/" + ident + ".json")
            kb.require(kb.sha(p.read_bytes()) == it["sha256"], "registered record changed: " + ident)
    kb.require(kb.parse(parent).get("journal_head") == previous, "journal fingerprint mismatch")
    kb.require(kb.sha(kb.checked(root, base + BOOK).read_bytes()) == events[-1]["book_sha256"],
               "unlogged notebook change")
    for name, data in render(project, events).items():
        kb.require(kb.checked(root, base + name).read_bytes() == data, "journal view mismatch: " + name)
    for item in kb.indexed(root, "private"):
        if item["kind"] == "experience" and project in item["related"]:
            kb.require(item["id"] in recorded, "unlogged experience: " + item["id"])
    return events


def verify_source(src):
    """Optional local file prefix, fixed at intake; an appended note is distinguishable from an edit."""
    import validation
    raw=Path(src["local_path"])
    kb.require(raw.is_absolute() and not str(raw).startswith(("//","\\\\")) and raw.resolve()==raw,
               "local evidence needs an absolute unredirected local path")
    size=src["bytes"]
    kb.require(type(size) is int and size>0 and len(src["sha256"])==64,"invalid source fingerprint")
    return validation.evidence(raw,size,src["sha256"].lower())


def prepare(root, batch):
    kb.require(set(batch) <= {"project", "task", "note", "title", "entries", "adopt", "skipped", "backfill"},
               "unknown intake field")
    project, task = kb.safe_id(batch["project"]), line(batch["task"])
    note = line(batch["note"])
    kb.require("\n" not in task and "\r" not in task, "one task identifier per event")
    kb.require(type(batch.get("backfill", False)) is bool, "backfill must be boolean")
    existing = {}
    if (root / "library.json").exists():
        kb.status(root, "private")
        existing = {r["id"]: r for r in kb.indexed(root, "private")}
    events = history(root, project, verify=False)
    digest = kb.sha(kb.encode(batch))
    for event in events:
        if event["task"] == task:
            kb.require(event["digest"] == digest, "same task with changed content: use a new task id")
            return {}, event
    at = datetime.now(timezone.utc).astimezone().isoformat(timespec="seconds")
    day = at[:10]
    base, parent = f"experience/{project}/", f"experience/{project}.json"
    files, actions = {}, []
    registered = {i["id"] for e in events for i in e["items"] if "id" in i}
    if project in existing:
        kb.require(existing[project]["path"] == parent, "project ID occupied")
        book = kb.parse(kb.checked(root, parent))
        kb.require(project + "/" + BOOK in book.get("files", []), "project notebook not registered")
        body = kb.checked(root, base + BOOK).read_bytes()
    else:
        title = line(batch["title"])
        book = dict(id=project, kind="experience", scope="private", version="1", title=title, date=day,
                    tags=["项目经验", project], summary=title, applies="本项目", limits="按各条证据范围使用。",
                    grade="D", grade_basis="汇编本身不构成独立验证。",
                    sources=[dict(ref=base + BOOK, location="逐项任务记录")], files=[], related=[])
        body = ("# " + cell(title) + "\n").encode("utf-8")
    if not events:
        for name in (LOG, VIEW, CATALOG):
            kb.require(not kb.checked(root, base + name).exists(), "occupied journal path")
        body += "\n\n## 经验条目与收录记录\n\n[按主题查阅独立经验](经验目录.md) · [按任务查看入库日志](入库日志.md)\n".encode("utf-8")
    for name in (BOOK, LOG, VIEW, CATALOG):
        if project + "/" + name not in book["files"]:
            book["files"].append(project + "/" + name)
    book["journal"] = project + "/" + LOG
    for group in ("adopt", "entries", "skipped"):
        kb.require(isinstance(batch.get(group, []), list), "expected list for " + group)
    for mode in ("adopt", "entries"):
        for data in batch.get(mode, []):
            kb.require(isinstance(data, dict), "entry must be an object")
            key = kb.safe_id(data["id"])
            kb.require(key != project and key not in registered, "duplicate ID: " + key)
            path = "experience/" + key + ".json"
            if mode == "adopt":
                kb.require(set(data) <= {"id", "source_task", "observed", "reason"}, "unexpected adoption fields")
                kb.require(key in existing and existing[key]["path"] == path, "missing prior experience")
                content = kb.checked(root, path).read_bytes()
                rec = kb.parse(kb.checked(root, path))
                kb.require(not rec.get("journal") and rec.get("project", project) == project, "not a standalone project record")
                action = "adopt"
            else:
                kb.require(key not in existing and not kb.checked(root, path).exists(), "ID occupied: " + key)
                rec = dict(data)
                kb.require(not {"journal", "journal_head"}.intersection(rec), "unexpected notebook metadata")
                for k, default in (("kind", "experience"), ("scope", "private"), ("project", project)):
                    kb.require(rec.setdefault(k, default) == default, "wrong " + k)
                rec.setdefault("date", day)
                rec.setdefault("version", "1")
                rec.setdefault("files", [])
                kb.require(not rec["files"], "use sources for original evidence and notebook attachments")
                related = rec.setdefault("related", [])
                kb.require(isinstance(related, list), "related must be a list")
                for other in (project, rec.get("revises")):
                    if other and other not in related:
                        rec["related"] = related + [other]
                        related = rec["related"]
                kb.require(all(r == project or r in existing or r in registered for r in related), "unknown related ID")
                action = "backfill" if batch.get("backfill") else "add"
                if "revises" in rec:
                    old = kb.safe_id(rec["revises"])
                    kb.require(old in registered and old in existing and rec["version"] != existing[old]["version"],
                               "revision requires a registered previous ID and changed version")
                    line(rec["reason"])
                    action = "revise"
                kb.validate(rec, "private")
                for src in rec["sources"]:
                    if "local_path" in src:
                        kb.require(verify_source(src) in ("unchanged","appended"),"original evidence unavailable or changed")
                content = files[path] = kb.encode(rec)
            item = dict(action=action, id=key, version=rec["version"], title=rec["title"],
                        source_task=line(data.get("source_task", task)), observed=line(data.get("observed", "未标明")),
                        grade=rec["grade"], limits=rec["limits"], reason=line(data.get("reason", rec["summary"])),
                        sha256=kb.sha(content))
            if action == "revise":
                item["revises"] = rec["revises"]
            actions.append(item)
            registered.add(key)
    for skip in batch.get("skipped", []):
        kb.require(isinstance(skip, dict) and set(skip) <= {"source_task", "title", "reason"}, "invalid omission")
        actions.append(dict(action="skip", source_task=line(skip.get("source_task", task)),
                            title=line(skip["title"]), reason=line(skip["reason"])))
    kb.require(actions, "no decisions: add entries or explain omitted items")
    body += ("\n### " + day + " · " + cell(task) + "\n\n" + note + "\n").encode("utf-8")
    ev = dict(project=project, task=task, at=at, digest=digest, note=note, items=actions,
              previous=kb.sha(kb.encode(events[-1])) if events else None, book_sha256=kb.sha(body))
    events.append(ev)
    book["journal_head"] = kb.sha(kb.encode(ev))
    kb.validate(book, "private")
    files[parent] = kb.encode(book)
    files[base + BOOK] = body
    files[base + LOG] = kb.encode({"schema": "fea-intake/1", "events": events})
    files.update({base + name: buf for name, buf in render(project, events).items()})
    kb.require(all(0 < len(buf) <= kb.MAX_PAYLOAD for buf in files.values()), "file too large")
    return files, ev


def commit(root, files):
    """Persist a recovery copy inside the private library before changing any indexed file."""
    marker = kb.checked(root, ".pending-add.json")
    before = {}
    for rel in list(files) + ["index.json"]:
        path = kb.checked(root, rel)
        before[rel] = path.read_bytes() if path.exists() else None
    backup = {k: base64.b64encode(v).decode("ascii") if v is not None else None for k, v in before.items()}
    kb.fresh(marker, kb.encode(dict(operation="experience", original_base64=backup,
                                    targets={k: kb.sha(v) for k, v in files.items()})))
    applied = {}
    try:
        for rel, data in files.items():
            path = kb.checked(root, rel)
            path.parent.mkdir(parents=True, exist_ok=True)
            if before[rel] is None:
                kb.fresh(path, data)
            else:
                kb.require(path.read_bytes() == before[rel], "concurrent update: " + rel)
                kb.atomic(path, data)
            applied[rel] = data
        idx = kb.encode(kb.collect(root, "private", transaction=True))
        target = kb.checked(root, "index.json")
        kb.require(target.read_bytes() == before["index.json"], "index changed")
        kb.atomic(target, idx)
        applied["index.json"] = idx
        kb.require(all(kb.checked(root, k).read_bytes() == b for k, b in applied.items()), "write verification failed")
        marker.unlink()
    except Exception:
        for key in reversed(list(applied)):
            path = kb.checked(root, key)
            kb.require(path.read_bytes() == applied[key], "external change: reconcile the private journal")
            if before[key] is None:
                path.unlink()
            else:
                kb.atomic(path, before[key])
        if all((kb.checked(root, k).read_bytes() if kb.checked(root, k).exists() else None) == v
               for k, v in before.items()):
            marker.unlink()
        raise


def run(root, batch, write=False):
    root = kb.private_root(str(root))
    if write:
        if not (root / "library.json").exists():
            prepare(root, batch)
        kb.init(root, "private")
        with kb.changing(root):
            files, ev = prepare(root, batch)
            if files:
                commit(root, files)
            kb.require(ev in history(root, ev["project"]), "journal mismatch")
    else:
        files, ev = prepare(root, batch)
    return {"status": ("recorded" if write else "preview") if files else "unchanged",
            "project": ev["project"], "task": ev["task"], "counts": {
                a: sum(x["action"] == a for x in ev["items"]) for a in ACTIONS},
            "journal": "experience/" + ev["project"] + "/" + VIEW}


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--private-root")
    subs = cli.add_subparsers(dest="command", required=True)
    for cmd in ("preview", "record"):
        subs.add_parser(cmd).add_argument("file", type=Path, help="private task JSON")
    show = subs.add_parser("history")
    show.add_argument("project")
    show.add_argument("--task")
    subs.add_parser("verify-sources").add_argument("id",type=kb.safe_id)
    args = cli.parse_args()
    root = kb.private_root(args.private_root)
    if args.command == "verify-sources":
        kb.status(root,"private")
        key=kb.safe_id(args.id)
        rec=kb.parse(kb.checked(root,"experience/"+key+".json"))
        return [{"ref":s["ref"],"status":verify_source(s) if "local_path" in s else "untracked"}
                for s in rec["sources"]]
    if args.command == "history":
        items = history(root, args.project)
        if args.task:
            items = [x for x in items if x["task"] == args.task]
        kb.require(items, "no matching journal event")
        return items
    return run(root, kb.parse(args.file), args.command == "record")


if __name__ == "__main__":
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
    try:
        print(json.dumps(main(), ensure_ascii=False, indent=2))
    except (KeyError, TypeError, OSError, ValueError) as exc:
        raise SystemExit("Private intake failed: " + str(exc))
