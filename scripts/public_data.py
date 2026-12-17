"""Read-only public feed. Never sends queries, private paths, records or credentials."""
import os
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re
import sys
import tempfile
import time
from urllib.parse import quote
from urllib.request import build_opener, HTTPRedirectHandler, Request
from xml.etree import ElementTree as ET
if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0,str(Path(__file__).resolve().parent))
import knowledge as kb

FEED = "https://raw.githubusercontent.com/Wong-LT/fea-skill/main/knowledge/"
MODES = ("auto", "notify", "offline")
MAX_TOTAL = 128 * 1024 * 1024
MAX_INDEX = 4 * 1024 * 1024
DAY = 86400
need = kb.require


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def download(rel, limit):
    request = Request(FEED + quote(rel, safe="/"), headers={"User-Agent": "fea-public-data/1"})
    with build_opener(NoRedirect).open(request, timeout=6) as resp:
        need(resp.status == 200 and resp.url == request.full_url, "unexpected data response")
        data = resp.read(limit + 1)
        need(0 < len(data) <= limit, "public data size limit")
        return data


def cache_root():
    # Cache lives in the system user cache, never in the installed skill.
    location = os.environ.get("LOCALAPPDATA" if os.name == "nt" else "XDG_CACHE_HOME")
    parent = Path(location) if location else Path.home()/".cache"
    need(parent.is_absolute() and not str(parent).startswith(("//",chr(92)*2)), "local cache required")
    root = parent / "fea-skill" / "public-cache"
    need(root.resolve() == root and not root.is_relative_to(kb.PACKAGE)
         and not kb.PACKAGE.is_relative_to(root), "unexpected public cache location")
    return root


def edition(idx):
    ver = idx["edition"]
    need(isinstance(ver, str) and re.fullmatch(r"\d{1,8}(?:\.\d{1,8}){0,4}", ver), "numeric edition required")
    return tuple(map(int, ver.split(".")))


def plan(idx, old=None):
    need(idx["scope"] == "public" and idx["schema"] == kb.SCHEMA, "incompatible public catalog")
    edition(idx)
    records = idx["records"]
    need(isinstance(records, list) and 0 < len(records) <= 10000, "invalid catalog size")
    items, names, ids = {}, set(), set()

    def add(rel, digest):
        need(isinstance(digest, str) and re.fullmatch("[0-9a-f]{64}", digest), "missing SHA-256")
        need(rel.casefold() not in names and len(rel) <= 220, "duplicate data path")
        names.add(rel.casefold())
        items[rel] = digest

    for row in records:
        key = kb.safe_id(row["id"])
        kind = row["kind"]
        need(kind in kb.KINDS and row["path"] == f"{kind}/{key}.json", "invalid catalog path")
        need(key not in ids, "duplicate public ID")
        ids.add(key)
        add(row["path"], row["sha256"])
        need(isinstance(row["files"], dict), "missing attachment inventory")
        for rel, digest in row["files"].items():
            need(rel.startswith(key + "/") and re.fullmatch(r"[\w./ -]+", rel)
                 and all(p not in ("", ".", "..") and p == p.strip().rstrip(".") and
                         not kb.RESERVED.match(p) for p in rel.split("/")), "invalid attachment")
            need(Path(rel).suffix.lower() in (".md", ".txt", ".csv", ".json", ".png", ".jpg", ".jpeg", ".svg"),
                 "unsupported automatic attachment")
            add(kind + "/" + rel, digest)
    if old:
        need(edition(idx) > edition(old), "edition was reused or rolled back")
        by_id = {row["id"]: row for row in records}
        for item in old["records"]:
            other = by_id.get(item["id"])
            need(other and item["kind"] == other["kind"], "missing or reclassified public record")
            need(item == other or item["version"] != other["version"], "changed record with unchanged version")
    return items


def inert(rel, raw):
    ext = Path(rel).suffix.lower()
    if ext == ".png":
        need(raw.startswith(b"\x89PNG\r\n\x1a\n") and raw.endswith(b"IEND\xaeB\x60\x82"), "invalid PNG")
    elif ext in (".jpg", ".jpeg"):
        need(raw.startswith(b"\xff\xd8\xff") and raw.endswith(b"\xff\xd9"), "invalid JPEG")
    elif ext == ".svg":
        txt = raw.decode("utf-8-sig")
        need(not re.search(r"(?i)<!|<\?|\\|@import|javascript:", txt), "unsupported SVG")
        for node in ET.fromstring(txt).iter():
            need(node.tag.split("}")[-1] in ("svg","circle","defs","desc","path","pattern","rect",
                  "text","title","use","g","line","ellipse","polygon","polyline","tspan"), "active SVG tag")
            for attr, value in node.attrib.items():
                name = attr.split("}")[-1].lower()
                need(not name.startswith("on") and name not in ("style","src","base") and
                     (name != "href" or value.startswith("#")) and
                     not re.search(r"(?i)url\s*\((?!#)",value), "external or active SVG content")
    else:
        need("\x00" not in raw.decode("utf-8-sig"), "binary masquerading as text")


def valid(root, digest=None):
    if not root or not (root/"index.json").is_file():
        return None
    try:
        if digest:
            need(kb.sha(kb.checked(root,"index.json").read_bytes()) == digest, "wrong cached index")
        kb.status(root, "public")
        return kb.parse(kb.checked(root, "index.json"))
    except (ValueError, OSError, KeyError, TypeError, AttributeError, OverflowError, RecursionError):
        return None


def current(cache, bundled):
    available = []
    if cache:
        try:
            meta = kb.parse(kb.checked(cache, "active.json"))
            key = meta["index_sha256"]
            need(isinstance(key, str) and re.fullmatch("[0-9a-f]{64}", key), "bad cached digest")
            candidate = kb.checked(cache, "data-" + key)
            idx = valid(candidate, key)
            if idx:
                available.append((candidate, idx))
        except (ValueError, OSError, KeyError, TypeError, AttributeError):
            pass
    idx = valid(bundled)
    if idx:
        available.append((bundled, idx))
    return max(available, key=lambda pair: edition(pair[1]), default=(None,None))


def install(cache, raw, idx, files, base, fetch):
    digest = kb.sha(raw)
    dest = kb.checked(cache, "data-" + digest)
    if not valid(dest, digest):
        with tempfile.TemporaryDirectory(prefix=".incoming-", dir=cache) as name:
            temp = Path(name)
            data = temp/"knowledge"
            data.mkdir()
            for kind in kb.KINDS:
                (data/kind).mkdir()
            kb.fresh(data/"index.json", raw)
            kb.fresh(data/"library.json", kb.encode({k:idx[k] for k in ("edition","schema","scope")}))
            remaining = MAX_TOTAL
            def read_one(rel):
                expected = files[rel]
                source = kb.checked(base, rel) if base else None
                if source and source.is_file() and source.stat().st_size <= kb.MAX_PAYLOAD:
                    content = source.read_bytes()
                    if kb.sha(content) == expected:
                        return content
                return fetch(rel, kb.MAX_PAYLOAD)

            names = list(files)
            with ThreadPoolExecutor(max_workers=4) as pool:
                for first in range(0, len(names), 4):
                    group = names[first:first+4]
                    for rel, content in zip(group, pool.map(read_one, group)):
                        remaining -= len(content)
                        need(remaining >= 0 and kb.sha(content) == files[rel], "bad public data hash or size")
                        inert(rel, content)
                        target = kb.checked(data, rel)
                        target.parent.mkdir(parents=True, exist_ok=True)
                        kb.fresh(target, content)
            kb.status(data, "public")
            if dest.exists():
                # Never overwrite a folder with unknown contents, even if cache was damaged.
                raise ValueError("cache collision, inspect damaged edition")
            data.rename(dest)
    kb.atomic(kb.checked(cache, "active.json"), kb.encode({"index_sha256":digest, "edition":idx["edition"]}))
    return dest


def choose(bundled, mode=None, force=False, fetch=download, cache=None, private=None):
    mode = mode or os.environ.get("FEA_PUBLIC_UPDATE") or "offline"
    need(mode in MODES, "FEA_PUBLIC_UPDATE must be auto, notify or offline")
    root, local = None, None
    try:
        cache = cache or cache_root()
        private = private or kb.private_root()
        need(not cache.is_relative_to(private) and not private.is_relative_to(cache), "overlapping data folders")
        root, local = current(cache,bundled)
        now = int(time.time())
        if mode == "offline":
            return root, "offline"
        stamp = kb.checked(cache, "last-" + mode + ".json")
        if not force and stamp.is_file():
            try:
                memo = kb.parse(stamp)
                if 0 <= now-int(memo["when"]) < (1800 if memo["state"]=="unavailable" else DAY):
                    if memo["state"]=="unavailable" or (root and memo.get("edition")==local["edition"]):
                        return root, memo["state"] if memo["state"] in ("unavailable","available") else "cached"
            except (ValueError, KeyError, OSError, TypeError):
                pass
        cache.mkdir(parents=True, exist_ok=True)
        with kb.changing(cache):
            root, local = current(cache,bundled)
            try:
                raw = fetch("index.json", MAX_INDEX)
                idx = kb.parse_bytes(raw)
                if local and idx == local:
                    if force and mode == "auto" and root == bundled:
                        root = install(cache,raw,idx,plan(idx),root,fetch)
                    state = "current"
                else:
                    files = plan(idx,local)
                    if mode == "notify":
                        state = "available"
                    else:
                        root = install(cache,raw,idx,files,root,fetch)
                        local, state = idx, "updated"
            except Exception:
                kb.atomic(stamp, kb.encode({"when":now,"state":"unavailable"}))
                raise
            kb.atomic(stamp,kb.encode({"when":now,"state":state,"edition":local["edition"] if local else None}))
        return root, state
    except Exception as error:
        if mode == "offline":
            # A missing or inaccessible cache must not turn a lookup into a network check.
            return bundled if valid(bundled) else None, "offline"
        print("Public data refresh unavailable ("+type(error).__name__+"). Keeping verified local data.",file=sys.stderr)
        return root or (bundled if valid(bundled) else None), "unavailable"
