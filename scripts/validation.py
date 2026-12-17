"""Check requested Abaqus outputs and read back saved data. Does not launch a job or decide physical validity."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import re
import sys

FAILURE = re.compile(
    r"^\s*(?:Traceback \(most recent call last\)|[\w.]+(?:Error|Exception):|Abaqus Error:|"
    r"\*{2,3}\s*(?:ERROR|FATAL)\b|THE ANALYSIS HAS (?:NOT BEEN COMPLETED|BEEN (?:TERMINATED|STOPPED))|"
    r"Abaqus JOB \S+ (?:ABORTED|TERMINATED)|Abaqus/Analysis exited with errors)", re.I)


def need(value, why):
    if not value:
        raise ValueError(why)


def digest(path, size=None):
    h=hashlib.sha256()
    with path.open("rb") as stream:
        while size is None or size>0:
            part=stream.read(min(size,1048576) if size is not None else 1048576)
            if not part:
                break
            h.update(part)
            if size is not None:
                size-=len(part)
    return h.hexdigest()


def evidence(path, original_size, original_hash):
    """Allow append-only notes without silently accepting edits to old evidence."""
    if not path.is_file():
        return "missing"
    size=path.stat().st_size
    if size<original_size or digest(path,original_size)!=original_hash:
        return "changed"
    return "unchanged" if size==original_size else "appended"


def scan_log(path):
    with path.open(encoding="utf-8-sig",errors="replace") as log:
        for i,line in enumerate(log,1):
            if FAILURE.search(line):
                return {"file":path.name,"line":i,"message":line.strip()[:360]}


def terminal(r):
    issues=[]
    if r.get("phase")!="Analysis" or r.get("status")!="Completed":
        issues.append("analysis terminal state not confirmed")
    if type(r.get("exit_code")) is not int or r.get("exit_code")!=0 or r.get("lock") is not False:
        issues.append("launcher or lock unsettled")
    if not r.get("logs"):
        issues.append("missing native logs")
    success=False
    for path in map(Path,r.get("logs",[])):
        failure=scan_log(path)
        if failure:
            issues.append(failure)
        if path.suffix.lower() in (".sta",".msg") and path.stem==r["job"]:
            with path.open(encoding="utf-8-sig",errors="replace") as inp:
                success |= any("THE ANALYSIS HAS COMPLETED SUCCESSFULLY" in line.upper() for line in inp)
    if not success:
        issues.append("missing matching solver success marker")
    return issues


def requests(path):
    """Conservative static scan. Complex/implicit requests still require native readback."""
    step=mode=kind=None
    result=[]
    for raw in path.read_text(encoding="utf-8-sig", errors="replace").splitlines():
        line=raw.strip().upper()
        if not line or line.startswith("**"):
            continue
        if line.startswith("*"):
            kind=None
            tokens=[s.strip() for s in line[1:].split(",")]
            key=tokens[0]
            opt=dict((s.split("=",1)[0].strip(),s.split("=",1)[1].strip(' "')) for s in tokens[1:] if "=" in s)
            if key in ("STEP","END STEP"):
                step=opt.get("NAME")
                mode=None
            if key=="OUTPUT":
                mode=next((n for n in ("FIELD","HISTORY") if n in tokens),None)
                if opt.get("FREQUENCY")=="0":
                    mode=None
            if key in ("NODE OUTPUT","ELEMENT OUTPUT","CONTACT OUTPUT","ENERGY OUTPUT"):
                kind=key
                region=next((opt[k] for k in ("NSET","ELSET","SURFACE") if k in opt),None)
        elif kind and mode:
            result.extend((step,mode,region,v.strip()) for v in line.split(",") if v.strip())
    return result


def preflight(case):
    keys=requests(Path(case["input"]))
    unmatched=[]
    for q in case["outputs"]:
        var=q.get("request",q["variable"]).upper()
        if not any(step==q.get("step",case["step"]).upper() and mode==q["mode"].upper()
                   and (not q.get("set") or region==q["set"].upper()) and value==var
                   for step,mode,region,value in keys):
            unmatched.append(q["id"])
    return {"not_explicitly_matched":unmatched,"native_readback_required":True}


def check_output(step,q,start,end,tol):
    variable=q["variable"]
    if q["mode"].upper()=="HISTORY":
        domain=step.historyRegions[q["region"]]
        trace=domain.historyOutputs[variable].data
        need(len(trace)>0,"empty history")
        need(all(math.isfinite(t) and math.isfinite(v) for t,v in trace),"invalid history")
        times=[x[0] for x in trace]
    else:
        times=[]
        for frame in step.frames:
            if variable not in frame.fieldOutputs.keys():
                continue
            field=frame.fieldOutputs[variable]
            if q.get("component"):
                need(q["component"] in field.componentLabels,"component absent")
            for val in field.values:
                if q.get("instance") and getattr(val.instance,"name",None)!=q["instance"]:
                    continue
                if "node" in q and getattr(val,"nodeLabel",None)!=q["node"]:
                    continue
                if "element" in q and getattr(val,"elementLabel",None)!=q["element"]:
                    continue
                if "section" in q and getattr(getattr(val,"sectionPoint",None),"number",None)!=q["section"]:
                    continue
                if q.get("position") and str(val.position)!=q["position"]:
                    continue
                times.append(frame.frameValue)
                break
    need(times and all(math.isfinite(t) for t in times),"no matching data")
    gaps=[b-a for a,b in zip(times,times[1:])]
    need(all(g>=0 for g in gaps),"non-monotonic sampling")
    if q.get("start") is not None:
        need(times[0]<=start+tol,"missing beginning")
    need(times[-1]>=end-tol,"output truncated")
    if "max_gap" in q:
        need(len(times)>1 and max(gaps)<=q["max_gap"]+tol,"sampling too sparse")
    return dict(samples=len(times),first=times[0],last=times[-1],max_gap=max(gaps,default=None))


def odb_check(case, opener=None):
    if opener is None:
        from odbAccess import openOdb
        opener=openOdb
    odb=Path(case["odb"])
    need(odb.stem==case["job"] and odb.suffix.lower()==".odb" and not odb.with_suffix(".lck").exists(),
         "wrong ODB or live lock")
    need(odb.is_file() and odb.stat().st_size>0,"empty ODB")
    need(all(Path(p).resolve().parent==odb.resolve().parent for p in case["logs"]
             if Path(p).suffix.lower() in (".sta",".msg")), "terminal evidence belongs to a different run")
    need(odb.resolve().parent==Path(case["input"]).resolve().parent or case.get("odb_sha256"),
         "external ODB requires a recorded digest")
    if case.get("odb_sha256"):
        need(digest(odb)==case["odb_sha256"].lower(),"ODB hash mismatch")
    tol=case.get("atol",0)
    need(math.isfinite(tol) and tol>=0,"invalid tolerance")
    view=opener(path=str(odb.resolve()),readOnly=True)
    found={}
    try:
        target=view.steps[case["step"]]
        need(len(target.frames)>0 and target.frames[-1].frameValue>=case["end"]-tol,"target step incomplete")
        for q in case["outputs"]:
            try:
                if q.get("set") and q["mode"].upper()=="FIELD" and not any(k in q for k in ("node","element")):
                    raise ValueError("verify selected output region against native set")
                if ("node" in q or "element" in q) and not q.get("instance"):
                    raise ValueError("instance required for label")
                end=q.get("end",case["end"])
                found[q["id"]]=check_output(view.steps[q.get("step",case["step"])],q,q.get("start"),end,tol)
            except (ValueError,KeyError,IndexError,AttributeError,TypeError) as exc:
                found[q["id"]]={"issue":str(exc)}
    finally:
        view.close()
    return found


def audit(case, before=False, opener=None):
    need(case["outputs"] and len({q["id"] for q in case["outputs"]})==len(case["outputs"]),"unique output IDs required")
    for q in case["outputs"]:
        need(q["mode"].upper() in ("HISTORY","FIELD") and q["id"] and q["variable"],"invalid output")
    need(digest(Path(case["input"]))==case["input_sha256"].lower(),"input hash mismatch")
    if before:
        return preflight(case)
    issues=terminal(case)
    if issues:
        return dict(status="unverified",issues=issues,engineering_accepted=None)
    found=odb_check(case,opener)
    issues=[q["id"] for q in case["outputs"] if "issue" in found[q["id"]]]
    state="partial" if issues else "data_available"
    return dict(status=state,issues=issues,outputs=found,engineering_accepted=None)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest",type=Path)
    parser.add_argument("--preflight",action="store_true")
    path=parser.parse_args()
    case=json.loads(path.manifest.read_text("utf-8-sig"))
    folder=path.manifest.resolve().parent
    for name in ("input","odb"):
        if case.get(name):
            case[name]=str(folder/case[name])
    if "logs" in case:
        case["logs"]=[str(folder/p) for p in case["logs"]]
    out=audit(case,path.preflight)
    print(json.dumps(out,ensure_ascii=True,allow_nan=False))
    return 2 if out.get("issues") or out.get("not_explicitly_matched") else 0


if __name__=="__main__":
    try:
        sys.exit(main())
    except Exception as e:
        print(json.dumps({"status":"unverified","reason":str(e),"engineering_accepted":None}))
        sys.exit(1)
