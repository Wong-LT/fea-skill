"""FEA library. Public refresh is download-only. Private queries never use the network. Python 3.9+."""
import argparse
from contextlib import contextmanager
from datetime import datetime, timezone
import hashlib
import json
import math
import os
from pathlib import Path, PurePosixPath
import re
import sys
import uuid

PACKAGE = Path(__file__).resolve().parents[1]
PUBLIC = PACKAGE / "knowledge"
KINDS = ("literature", "materials", "experience", "benchmarks")
SCHEMA = "fea-library/1"
SAFE_ID = re.compile(r"[a-z0-9][a-z0-9_-]{0,70}")
RESERVED = re.compile(r"(?:con|aux|nul|prn|com[1-9]|lpt[1-9])(?:\.|$)", re.I)
SUFFIXES = {".md", ".csv", ".png", ".jpg", ".jpeg", ".svg", ".txt", ".json", ".pdf"}
MAX_PAYLOAD = 32 * 1024 * 1024


def require(ok, why):
    if not ok:
        raise ValueError(why)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def encode(value):
    return (json.dumps(value, ensure_ascii=False, indent=2, sort_keys=True, allow_nan=False) + "\n").encode("utf-8")


def parse(path):
    return parse_bytes(path.read_bytes())


def parse_bytes(data):
    def reject_duplicate(pairs):
        result = {}
        for key, val in pairs:
            require(key not in result, f"duplicate JSON key {key}")
            result[key] = val
        return result
    obj = json.loads(data.decode("utf-8-sig"), object_pairs_hook=reject_duplicate)
    require(isinstance(obj, dict), "expected JSON object")
    encode(obj)  # reject non-finite values everywhere
    return obj


def safe_id(value):
    require(isinstance(value, str) and SAFE_ID.fullmatch(value) and not RESERVED.match(value), "invalid identifier")
    return value


def checked(root, rel):
    """Confine indexed files to the intended library. Do not follow Windows junctions."""
    require(isinstance(rel, str) and rel and not re.search(r'[:\\*?"<>|\x00-\x1f]', rel), "invalid relative path")
    parts = rel.split("/")
    require(all(p not in ("", ".", "..") and not RESERVED.match(p) and p == p.strip().rstrip(".") for p in parts),
            "use a safe relative path, separated by /")
    child = root.joinpath(*parts)
    require(child.resolve() == child and child.is_relative_to(root), "redirected library path")
    return child


def private_root(custom=None):
    codex = Path(os.environ.get("CODEX_HOME") or Path.home()/".codex").expanduser()
    locations = (Path.home()/".fea-skill"/"config.json", codex/"fea-skill.local.json")
    raw = custom or os.environ.get("FEA_PRIVATE_ROOT")
    if not raw:
        for settings in locations:
            if settings.is_file():
                raw = parse(settings).get("private_root")
                require(raw,"local configuration lacks private_root")
                break
    raw = Path(raw or (Path.home() / ".fea-skill" / "private")).expanduser()
    require(raw.is_absolute() and not str(raw).startswith(("//", "\\\\")), "use an absolute local private path")
    p = raw.resolve()
    require(p != Path(p.anchor) and p != Path.home() and p == raw, "use a dedicated unredirected library folder")
    require(not (p.is_relative_to(PACKAGE) or PACKAGE.is_relative_to(p)), "private library must be outside the skill")
    for skill_root in {Path.home()/".codex"/"skills",codex.resolve()/"skills",Path.home()/".agents"/"skills"}:
        require(not p.is_relative_to(skill_root) and not skill_root.is_relative_to(p), "keep private library separate from installed skills")
    for ancestor in (p, *p.parents):
        require(not (ancestor / "SKILL.md").is_file() and not (ancestor / ".git").exists(),
                "keep the private library outside skill and Git directories")
    return p


def fresh(path, data):
    with path.open("xb") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())


def atomic(path, data):
    tmp = path.with_name("." + path.name + "." + uuid.uuid4().hex + ".tmp")
    fresh(tmp, data)
    os.replace(tmp, path)


@contextmanager
def changing(root):
    lock = checked(root, ".fea-write.lock")
    fresh(lock, encode(dict(pid=os.getpid(), time=datetime.now(timezone.utc).isoformat())))
    try:
        yield
    finally:
        lock.unlink()


def init(root, scope):
    if scope == "private":
        require(root == private_root(str(root)), "invalid private location")
    else:
        require(scope == "public" and root == PUBLIC, "invalid public location")
    if root.exists() and not (root / "library.json").exists():
        require(not any(root.iterdir()), "refuse to adopt an unrelated nonempty directory")
    root.mkdir(parents=True, exist_ok=True)
    marker = checked(root, "library.json")
    if not marker.exists():
        fresh(marker, encode({"schema": SCHEMA, "scope": scope, "edition": "1"}))
    identity(root, scope)
    for kind in KINDS:
        checked(root, kind).mkdir(exist_ok=True)
    if not checked(root, "index.json").exists():
        with changing(root):
            reindex(root, scope)


def identity(root, scope):
    meta = parse(checked(root, "library.json"))
    require(meta.get("schema") == SCHEMA and meta.get("scope") == scope, "wrong library or visibility")
    return meta


def has_text(obj, key):
    return isinstance(obj.get(key), str) and bool(obj[key].strip())


def validate(rec, scope):
    require(rec.get("scope") == scope, "scope mismatch")
    key = safe_id(rec.get("id"))
    kind = rec.get("kind")
    require(kind in KINDS, "invalid kind")
    for field in ("title", "summary", "applies", "limits", "version", "date"):
        require(has_text(rec, field), "missing " + field)
    datetime.strptime(rec["date"], "%Y-%m-%d")
    require(isinstance(rec.get("tags"), list) and rec["tags"] and all(
        isinstance(x, str) and x.strip() for x in rec["tags"]), "nonempty list of tags required")
    sources = rec.get("sources")
    require(isinstance(sources, list) and sources and all(isinstance(s, dict)
            and has_text(s, "ref") and has_text(s, "location") for s in sources),
            "provide source references and precise locations")
    if scope == "public":
        require(not {"journal","journal_head","source_task","project","source_excerpt","evidence_review"}.intersection(rec),
                "publish a reviewed synthesis, never an internal experience record")
        require(all(not {"local_path","private_root","source_task"}.intersection(s) for s in sources),
                "remove internal source fields from public records")
        require(all(s["ref"].startswith(("https://", "urn:fea:")) for s in sources),
                "public sources must use an explicitly public URL or library id")
        require(not re.search(r'(?i)(?:(?<![a-z])[a-z]:[\\/]|\\\\\\\\|/users/|/home/|@[\w.-]+\.[a-z]{2,}|file://|\.odb\b|\.cae\b)',
                              json.dumps(rec, ensure_ascii=False)), "review suspected private data in public record")
    if kind == "experience":
        require(rec.get("grade") in ("A","B","C","D") and has_text(rec,"grade_basis"),
                "experience needs a grade and justification")
    if kind == "materials":
        require(has_text(rec,"material") and isinstance(rec.get("values"),list) and rec["values"],
                "material needs a name and measured or reference values")
        for v in rec["values"]:
            require(isinstance(v,dict) and all(has_text(v,k) for k in ("property","unit","condition","method")),
                    "property, unit, method and conditions required")
            n = v.get("value")
            require(type(n) in (int,float) and math.isfinite(n), "material value must be finite")
            require(type(v.get("source")) is int and 1 <= v["source"] <= len(sources), "invalid 1-based source")
    if kind == "literature":
        require(all(has_text(rec,k) for k in ("author","year","read_scope","integrity")), "incomplete literature metadata")
    if kind == "benchmarks":
        require(isinstance(rec.get("inputs"),dict) and rec["inputs"] and isinstance(rec.get("expected"),dict)
                and rec["expected"] and has_text(rec,"method") and has_text(rec,"status"),
                "missing benchmark model, method or evidence")
    files = rec.get("files", [])
    require(isinstance(files, list) and len(files) == len(set(files)), "files must be unique")
    for name in files:
        require(isinstance(name,str) and name.startswith(key+"/") and Path(name).suffix.lower() in SUFFIXES,
                "attachments must be data files under <id>/")
    return key


def collect(root,scope,transaction=False):
    meta=identity(root,scope)
    records=[]
    inventory=set()
    seen=set()
    allowed=set(KINDS)|{"library.json","index.json",".fea-write.lock"}
    if scope=="private":allowed.add(".contributions")
    if transaction and scope=="private":allowed.add(".pending-add.json")
    for child in root.iterdir():
        require(child.name in allowed, "unregistered file at library root: "+child.name)
        checked(root,child.name)
    for kind in KINDS:
        directory=checked(root,kind)
        require(directory.is_dir(), "missing category "+kind)
        for file in sorted(directory.glob("*.json")):
            inventory.add(kind+"/"+file.name)
            record=parse(checked(root,kind+"/"+file.name))
            key=validate(record,scope)
            require(file.name==key+".json" and record['kind']==kind, "filename or category mismatch")
            require(key not in seen,"duplicate ID: "+key)
            seen.add(key)
            attachments={}
            for child in record.get("files",[]):
                item=checked(directory,child)
                require(item.is_file() and 0 < item.stat().st_size <= MAX_PAYLOAD,"missing, empty or oversized data: "+child)
                content=item.read_bytes()
                require(item.relative_to(root).as_posix() not in inventory,"duplicate attachment")
                inventory.add(item.relative_to(root).as_posix())
                if scope=="public" and item.suffix.lower() in (".md",".txt",".csv",".json",".svg"):
                    s=content.decode("utf-8-sig")
                    require(not re.search(r"(?i)(?<![a-z])[a-z]:[\\/]|/users/|/home/|file://|[\w.+-]+@[\w.-]+\.[a-z]{2,}|<script\b|\bonload\s*=",s),
                            "review private or active content in text attachment")
                attachments[child]=sha(content)
            paths=record.get("related",[])
            require(isinstance(paths,list) and all(isinstance(p,str) for p in paths),"invalid related ids")
            records.append(dict(id=key,kind=kind,title=record["title"],tags=record["tags"],
                               summary=record["summary"],version=record["version"],grade=record.get("grade"),
                               path=kind+"/"+file.name,sha256=sha(file.read_bytes()),files=attachments,related=paths))
    for kind in KINDS:
        for p in (root/kind).rglob("*"):
            rel=p.relative_to(root).as_posix()
            checked(root,rel)
            require(p.is_dir() or rel in inventory, "unregistered attachment: "+rel)
    for item in records:
        for other in item["related"]:
            require(safe_id(other) in seen,f"missing related record: {other}")
    return {"schema":SCHEMA,"scope":scope,"edition":meta["edition"],"records":records}


def tracked_books(root, idx):
    return [r["id"] for r in idx["records"] if r["kind"] == "experience"
            and r["id"] + "/入库日志.json" in r["files"]]


def reindex(root, scope):
    idx=collect(root,scope)
    if scope == "private" and (root/"index.json").exists():
        before=parse(checked(root,"index.json"))
        registered=set(tracked_books(root,before))
        if registered or tracked_books(root,idx):
            old={v["id"]:v for v in before["records"] if v["kind"]=="experience"}
            new={v["id"]:v for v in idx["records"] if v["kind"]=="experience"}
            require(old==new, "review unexpected experience changes first. Use experience.py record for journaled work.")
    atomic(checked(root,"index.json"), encode(idx))
    return idx


def status(root,scope):
    current=collect(root,scope)
    require(current==parse(checked(root,"index.json")),"index stale; review and reindex this library")
    return {"scope":scope,"edition":current["edition"],"records":len(current["records"]),
            "kinds":{k:sum(e["kind"]==k for e in current["records"]) for k in KINDS},
            "attachments":sum(len(e["files"]) for e in current["records"])}

def add_private(root, source):
    """Add a new local record. An existing ID is immutable. Explicit file list only."""
    source=source.resolve(strict=True)
    rec=parse(source)
    rec.setdefault("scope","private")
    key=validate(rec,"private")
    kind=rec["kind"]
    base=source.parent
    attachments={}
    for name in rec.get("files",[]):
        f=checked(base,name)
        require(f.is_file() and 0 < f.stat().st_size <= MAX_PAYLOAD,"invalid or oversized attachment")
        attachments[name]=f
    init(root,"private")
    with changing(root):
        status(root,"private")
        idx=parse(checked(root,"index.json"))
        existing={item["id"]:item for item in idx["records"]}
        rel=kind+"/"+key+".json"
        dst=checked(root,rel)
        if key in existing:
            unchanged=(existing[key]["path"]==rel and parse(dst)==rec
                       and all(sha(f.read_bytes())==existing[key]["files"].get(n) for n,f in attachments.items()))
            require(unchanged,"ID already in use. Create a new version with its own id and a related link.")
            return {"status":"unchanged","id":key,"scope":"private"}
        if kind=="experience" and (tracked_books(root,idx) or rec.get("project") or rec.get("journal")):
            raise ValueError("Use experience.py record to update the project notebook, records and journal together.")
        refs=rec.get("related",[])
        require(isinstance(refs,list) and all(safe_id(k) in existing for k in refs), "linked record missing")
        rels={kind+"/"+n:f.read_bytes() for n,f in attachments.items()}
        rels[rel]=encode(rec)
        require(len({n.casefold() for n in rels})==len(rels),"duplicate target")
        for n in rels:
            require(not checked(root,n).exists(),"attachment path occupied")
        previous_index=checked(root,"index.json").read_bytes()
        transaction=checked(root,".pending-add.json")
        fresh(transaction,encode({"id":key,"targets":{n:sha(b) for n,b in rels.items()}}))
        owned={}
        try:
            for n,buf in rels.items():
                target=checked(root,n)
                target.parent.mkdir(parents=True,exist_ok=True)
                with target.open("xb") as stream:
                    owned[n]=target
                    stream.write(buf)
                    stream.flush()
                    os.fsync(stream.fileno())
            newindex=collect(root,"private",transaction=True)
            require(checked(root,"index.json").read_bytes()==previous_index,"concurrent index update")
            atomic(checked(root,"index.json"),encode(newindex))
        except Exception:
            if checked(root,"index.json").read_bytes()==previous_index:
                intact=True
                for n,t in reversed(list(owned.items())):
                    if t==checked(root,n) and t.is_file() and sha(t.read_bytes())==sha(rels[n]):
                        t.unlink()
                    else:
                        intact=False
                if intact:transaction.unlink()
            raise
        transaction.unlink()
    return {"status":"added","scope":"private","id":key,"files":len(attachments)}


def indexed(root,scope):
    meta=identity(root,scope)
    idx=parse(checked(root,"index.json"))
    require(idx.get("scope")==scope and idx.get("schema")==SCHEMA and idx["edition"]==meta["edition"],"invalid or stale index")
    require(not (root/".pending-add.json").exists(),"interrupted library write; reconcile the local journal")
    return idx["records"]


def full_record(root,scope,item):
    p=checked(root,item["path"])
    require(sha(p.read_bytes())==item["sha256"],"record changed; verify before use")
    r=parse(p)
    require(validate(r,scope)==item["id"] and item["path"]==r["kind"]+"/"+r["id"]+".json","index record mismatch")
    for k in ("title","kind","summary","grade","tags","version","related"):
        require(item[k]==r.get(k,[] if k=="related" else None),"stale search metadata: "+k)
    require(set(item["files"])==set(r.get("files",[])),"stale attachment list")
    return r


def select(root,scope,query,kind=None,full_text=False):
    tokens=[v.casefold() for v in query.split()]
    hits=[]
    for item in indexed(root,scope):
        if kind and item["kind"]!=kind:
            continue
        head=(item["id"]+" "+item["title"]+" "+" ".join(item["tags"])).casefold()
        summary=item["summary"].casefold()
        matches=[]
        if full_text and tokens:
            rec=full_record(root,scope,item)
            containers=[(item["path"],checked(root,item["path"]).read_text(encoding="utf-8-sig").casefold())]
            for name,digest in item["files"].items():
                if Path(name).suffix.lower() not in (".md",".txt",".csv"):continue
                p=checked(root,rec["kind"]+"/"+name)
                data=p.read_bytes()
                require(sha(data)==digest,"attachment changed since indexing")
                containers.append((rec["kind"]+"/"+name,data.decode("utf-8-sig").casefold()))
            for filename,body in containers:
                for line_no,line in enumerate(body.splitlines(),1):
                    if any(t in line for t in tokens):
                        matches.append([filename,line_no])
                        if len(matches)>=6: break
                if len(matches)>=6:break
            joined=" ".join(b for _,b in containers)
        else:
            joined=""
        if not all(t in head or t in summary or t in joined for t in tokens):
            continue
        full_record(root,scope,item)
        score=sum((4 if t in head else 2 if t in summary else 1) for t in tokens)
        result={k:item[k] for k in ("id","kind","title","summary","grade","version","path")}
        result.update(scope=scope,matched_locations=matches)
        hits.append((score,result))
    return hits


def roots_for(args):
    if args.scope in ("both","public"):
        mode = getattr(args,"update_mode",None)
        if args.cmd=="check" and not mode:
            mode="offline"
        sys.path.insert(0,str(PACKAGE/"scripts"))
        import public_data
        root, state = public_data.choose(PUBLIC, mode, private=private_root(args.private_root))
        if state in ("available","unavailable"):
            print("Public data: " + state, file=sys.stderr)
        if root:
            yield "public",root
        elif args.scope=="public":
            raise ValueError("No verified public data. Check connectivity or local package.")
        else:
            print("Public data absent. Searching local private library only.",file=sys.stderr)
    if args.scope in ("both","private"):
        root=private_root(args.private_root)
        if (root/"library.json").is_file():
            yield "private",root
        elif root.exists() and any(root.iterdir()):
            raise ValueError("private root has no valid marker")
        elif args.scope=="private":
            raise ValueError("private library not initialized")


def run(args):
    if args.cmd=="update":
        sys.path.insert(0,str(PACKAGE/"scripts"))
        import public_data
        # A deliberate update is a one-shot request. Respect a configured offline policy.
        mode = args.update_mode or os.environ.get("FEA_PUBLIC_UPDATE") or "auto"
        root, state=public_data.choose(PUBLIC,mode,force=True,private=private_root(args.private_root))
        require(state!="unavailable", "download failed, previous data retained")
        return dict(state=state,public_root=str(root) if root else None,
                    catalog=status(root,"public") if root else None)
    if args.cmd=="init":
        root=private_root(args.private_root)
        init(root,"private")
        return status(root,"private")
    if args.cmd=="add":
        return add_private(private_root(args.private_root),args.record)
    if args.cmd=="reindex":
        root=PUBLIC if args.scope=="public" else private_root(args.private_root)
        identity(root,args.scope)
        with changing(root):
            reindex(root,args.scope)
        return status(root,args.scope)
    roots=list(roots_for(args))
    if args.cmd=="check":
        report=[status(root,scope) for scope,root in roots]
        for scope,root in roots:
            if scope=="private":
                for book in tracked_books(root,parse(checked(root,"index.json"))):
                    if str(PACKAGE/"scripts") not in sys.path:
                        sys.path.insert(0,str(PACKAGE/"scripts"))
                    import experience
                    experience.history(root,book,verify=False)
        return report
    if args.cmd=="show":
        result=[]
        for scope,root in roots:
            for item in indexed(root,scope):
                if item["id"]==safe_id(args.id):
                    rec=full_record(root,scope,item)
                    result.append({"record":rec,"location":str(checked(root,item["path"]))})
        require(result,"no record with this id")
        return result
    require(1<=args.limit<=100,"limit must be between 1 and 100")
    results=[]
    for scope,root in roots:
        for score,row in select(root,scope,args.query,args.kind,args.full_text):
            row["location"]=str(checked(root,row["path"]))
            results.append((score,row))
    results.sort(key=lambda e:(-e[0],e[1]["id"],e[1]["scope"]))
    return {"searched":[scope for scope,_ in roots],"total":len(results),
            "hits":[r for _,r in results[:args.limit]]}


def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--private-root",help="absolute isolated data directory, overriding FEA_PRIVATE_ROOT and local user settings")
    cli.add_argument("--update-mode",choices=("auto","offline","notify"),help="public lookups are offline by default. Overrides FEA_PUBLIC_UPDATE for this command only")
    sub=cli.add_subparsers(dest="cmd",required=True)
    sub.add_parser("update", help="manually refresh public data once without changing lookup defaults")
    sub.add_parser("init",help="initialize the local private library")
    sub.add_parser("add",help="add one private entry and its explicit attachments").add_argument("record",type=Path)
    sub.add_parser("reindex",help="rebuild a reviewed library index locally").add_argument("--scope",choices=("public","private"),required=True)
    for name in ("check","show","search"):
        c=sub.add_parser(name)
        c.add_argument("--scope",choices=("public","private","both"),default="both")
        if name=="show":c.add_argument("id")
        if name=="search":
            c.add_argument("query",nargs="?",default="")
            c.add_argument("--kind",choices=KINDS)
            c.add_argument("--limit",type=int,default=8)
            c.add_argument("--full-text",action="store_true")
    return run(cli.parse_args())


if __name__=="__main__":
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
    try:
        print(json.dumps(main(),ensure_ascii=False,indent=2,allow_nan=False))
    except (ValueError,OSError,KeyError,TypeError,OverflowError) as exc:
        raise SystemExit("Library operation failed: "+str(exc))
