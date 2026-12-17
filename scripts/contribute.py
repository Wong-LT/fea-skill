"""Local-only community submission consent. Never reads project files or contacts GitHub."""
import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import re
import sys
import unicodedata

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import knowledge as kb

REPO = "Wong-LT/fea-skill"
FIELDS = {"title":"经验标题", "kind":"贡献类别", "scope":"适用对象与工况", "problem":"问题与现象",
          "method":"处理方法", "evidence":"验证依据与结果", "limits":"局限与反例", "credit":"署名方式"}
CATEGORIES = ("文献","材料","仿真经验","验证算例","综合")
CREDITS = ("知识条目不署名", "采用投稿账号名")
PUBLIC_NOTICE = "这是公开 Issue。提交即公开，GitHub 的账号身份可见。审核只决定是否收录。"
AUTH = "投稿人已确认有权公开以上内容，并允许维护者在公共知识库整理、引用与分发。"
# Conservative hints only. A human review of context and identifiability is still required.
RISKS = [
    r"(?i)(?:[a-z]:[\\/]|\\\\|/(?:home|users|mnt|tmp|var|opt|etc|usr)/|(?:\.{1,2}|~)[\\/])",
    r"(?i)(?:https?://|file:|www\.|\b[a-z][a-z0-9+.-]+://|data:|@|\b\d{1,3}(?:\.\d{1,3}){3}\b)",
    r"(?i)(?:\.cae|\.odb|\.inp|\.step|\.stp|\.stt|\.msg|\.log|\.res|\.sld\w+|\.docx|\.zip|\.pdf|\.png|\.jpe?g)\b",
    r"(?i)(?:github_pat_|gh[pousr]_|sk-[a-z0-9]|bearer\s|password|secret|access.token|api.key|token\s*=|密钥|密码|口令)",
    r"(?:\d{10,}|(?<!\d)1[3-9]\d{9}(?!\d)|[\w.一-龥]+(?:有限公司|研究所|大学|学院|实验室)|涉密|机密|保密协议)",
    r"(?i)(?:\b[A-Z0-9_-]{24,}\b|[<>\[\]\x60]|!\(|\]\()",
]


def now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def sanitize(fields):
    kb.require(set(fields)==set(FIELDS),"Use only the eight documented fields. No paths, media or raw records.")
    problems=[]
    out={}
    for key in FIELDS:
        value=fields[key]
        if not isinstance(value,str):
            problems.append(key); continue
        value=value.strip()
        scanned=unicodedata.normalize("NFKC",value)
        if (not value or len(value) > (90 if key=="title" else 1800)
            or any(unicodedata.category(c).startswith("C") for c in value)
            or any(re.search(pattern,scanned) for pattern in RISKS)):
            problems.append(key)
        out[key]=value
    kb.require(not problems,"Rewrite sensitive or invalid fields locally: "+", ".join(problems))
    kb.require(out["kind"] in CATEGORIES and out["credit"] in CREDITS,"Use the documented category and credit options.")
    return out


def payload(fields):
    safe=sanitize(fields)
    sections=["### "+label+"\n\n"+safe[key] for key,label in FIELDS.items() if key!="title"]
    return {"repository":REPO,"title":"[经验投稿] "+safe["title"],
            "body":"\n\n".join(sections+["### 公开授权\n\n"+AUTH])}


def signature(state, item):
    return kb.sha(kb.encode({k:state[k] for k in ("task_hash","selection","sources","revision")} | {"payload":item}))


def snapshots(root, selection):
    kb.status(root,"private")
    records={v["id"]:v for v in kb.indexed(root,"private")}
    return {k:{j:records[k][j] for j in ("version","sha256","files")} for k in selection}


def run(a):
    root=kb.private_root(a.private_root)
    kb.identity(root,"private")
    task=kb.safe_id(a.task)
    outbox=kb.checked(root,".contributions")
    ident=kb.sha(task.encode("utf-8"))
    state_path=kb.checked(root,".contributions/"+ident+".json")
    with kb.changing(root):
        state=kb.parse(state_path) if state_path.exists() else None
        if a.cmd=="offer":
            kb.require(a.completed,"Only after full task completion")
            kb.require(all(kb.safe_id(k) for k in a.records),"invalid id")
            if state:
                return {"ask":False,"state":state["state"]}
            kb.status(root,"private")
            records={r["id"] for r in kb.indexed(root,"private")
                     if not any(name.endswith(("/项目经验.md","/入库日志.json","/入库日志.md","/经验目录.md"))
                                for name in r["files"])}
            kb.require(set(a.records) <= records, "Select independent private records only. Never offer a project notebook or journal.")
            state={"task_hash":ident,"offered_at":now(),"record_ids":sorted(set(a.records)),"state":"offered"}
            outbox.mkdir(exist_ok=True)
            kb.fresh(state_path,kb.encode(state))
            return {"ask":True,"local_draft":str(outbox/("draft-"+a.task+".json")),"default":"private","options":["仅本地","选择部分","全部可公开内容"],"notice":PUBLIC_NOTICE}
        kb.require(state and state.get("task_hash")==ident,"No matching local offer")
        if a.cmd=="resolve-absent":
            kb.require(state["state"]=="pending_receipt" and a.verified_absent,
                       "Only re-open after explicit verification that no Issue was created.")
            state.update(state="offered",reconciled_at=now())
            for key in ("fields","digest","approved_at","selection","sources"):
                state.pop(key,None)
            kb.atomic(state_path,kb.encode(state))
            return {"state":"offered","send":False,"needs_new_preview_and_consent":True}
        if a.cmd=="decline":
            kb.require(state["state"] not in ("pending_receipt","submitted"),"Reconcile remote status first. No automatic deletion.")
            for key in ("fields","digest","approved_at","selection","sources"):
                state.pop(key,None)
            state["state"]="declined"
            state["declined_at"]=now()
            kb.atomic(state_path,kb.encode(state))
            return {"state":"declined","send":False}
        if a.cmd=="prepare":
            kb.require(state["state"] in ("offered","preview"),"This task is closed.")
            kb.require(a.user_opted_in and set(a.select)<=set(state["record_ids"]),
                       "Explicit user choice and valid selected record ids required.")
            draft=kb.checked(outbox,"draft-"+kb.safe_id(a.task)+".json")
            kb.require(draft.is_file() and draft.stat().st_size<=65536,"Use the task-specific draft in the private outbox.")
            fields=sanitize(kb.parse(draft))
            item=payload(fields)
            selection=sorted(set(a.select))
            state.update(state="preview",fields=fields,selection=selection,sources=snapshots(root,selection),
                         revision=state.get("revision",0)+1)
            digest=signature(state,item)
            state.update(digest=digest)
            state.pop("approved_at",None)
            kb.atomic(state_path,kb.encode(state))
            return {"preview":item,"local_selection":state["selection"],"notice":PUBLIC_NOTICE,"sha256":digest,"send":False}
        kb.require(state.get("state") in ("preview","pending_receipt"),"No active preview or already submitted.")
        item=payload(state["fields"])
        digest=signature(state,item)
        kb.require(digest==a.digest==state["digest"],"Preview changed. Recheck and obtain new consent.")
        if a.cmd=="approve":
            kb.require(state["state"]=="preview","Already released. Check GitHub for the receipt before any retry.")
            kb.require(state["sources"]==snapshots(root,state["selection"]),"Selected records changed. Prepare a new preview.")
            draft=kb.checked(outbox,"draft-"+task+".json")
            kb.require(draft.is_file() and draft.stat().st_size<=65536 and payload(kb.parse(draft))==item,
                       "Draft changed since preview. Regenerate it and confirm again.")
            kb.require(a.confirmed_public,"Only after explicit approval of this exact public preview.")
            state.update(state="pending_receipt",approved_at=now())
            kb.atomic(state_path,kb.encode(state))
            return {"approved_payload":item,"sha256":digest,"sent":False,
                    "next":"Use the authorized GitHub integration once. Check for an existing issue first."}
        kb.require(state["state"]=="pending_receipt","No prior approval")
        kb.require(re.fullmatch(r"https://github\.com/Wong-LT/fea-skill/issues/[1-9]\d*",a.issue_url),
                   "Record only an actual Issue URL from the intended repository")
        state.update(state="submitted",issue_url=a.issue_url,receipt_at=now())
        kb.atomic(state_path,kb.encode(state))
        return {"state":"submitted","issue_url":a.issue_url,"remote_verified_by_tool":False}


def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--private-root")
    cmds=cli.add_subparsers(dest="cmd",required=True)
    for name in ("offer","decline","prepare","approve","record","resolve-absent"):
        c=cmds.add_parser(name)
        c.add_argument("task",help="stable opaque task id, not a user or project name")
        if name=="offer":
            c.add_argument("--completed",action="store_true")
            c.add_argument("--records",nargs="+",required=True)
        elif name=="prepare":
            c.add_argument("--user-opted-in",action="store_true")
            c.add_argument("--select",nargs="+",required=True)
        elif name=="resolve-absent":
            c.add_argument("--verified-absent",action="store_true")
        elif name in ("approve","record"):
            c.add_argument("--digest",required=True)
            if name=="approve":c.add_argument("--confirmed-public",action="store_true")
            else:c.add_argument("--issue-url",required=True)
    return run(cli.parse_args())


if __name__=="__main__":
    if hasattr(sys.stdout,"reconfigure"):sys.stdout.reconfigure(encoding="utf-8")
    try: print(json.dumps(main(),ensure_ascii=False,indent=2))
    except (OSError,ValueError,KeyError,TypeError) as e: raise SystemExit("Contribution not cleared: "+str(e))
