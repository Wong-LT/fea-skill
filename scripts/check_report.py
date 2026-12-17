"""Read-only checks on a trusted DOCX report. No Office, network or solver calls."""
import argparse
import hashlib
import json
from pathlib import Path
import posixpath
import re
import sys
from urllib.parse import unquote, urlsplit
import xml.etree.ElementTree as ET
import zipfile

NS = {"w": "http://schemas.openxmlformats.org/wordprocessingml/2006/main",
      "m": "http://schemas.openxmlformats.org/officeDocument/2006/math",
      "r": "http://schemas.openxmlformats.org/officeDocument/2006/relationships",
      "a": "http://schemas.openxmlformats.org/drawingml/2006/main"}


def check(path, attachments, require_math=False, evidence=None):
    errors, review = [], []
    rels, known_links = {}, set()
    with zipfile.ZipFile(path) as z:
        names = set(z.namelist())
        if not {"word/document.xml", "word/_rels/document.xml.rels", "[Content_Types].xml"} <= names:
            raise ValueError("Incomplete Word package")
        doc = ET.fromstring(z.read("word/document.xml"))
        for link in ET.fromstring(z.read("word/_rels/document.xml.rels")):
            key, target = link.get("Id"), unquote(link.get("Target", ""))
            known_links.add(key)
            if link.get("TargetMode") == "External":
                if link.get("Type", "").endswith("/image"):
                    errors.append(f"external_image:{key}")
                elif link.get("Type", "").endswith("/hyperlink"):
                    url = urlsplit(target)
                    if url.scheme in ("http", "https", "mailto") or target.startswith("#"):
                        continue
                    if url.scheme or url.netloc or target.startswith(("\\", "/")):
                        review.append(f"nonportable_link:{key}")
                    elif not (path.parent / url.path).is_file():
                        errors.append(f"missing_relative_link:{key}")
                continue
            member = posixpath.normpath(posixpath.join("word", target)).lstrip("/")
            rels[key] = member
            if member not in names:
                errors.append(f"missing_relation:{key}")
        pictures = set()
        for pic in doc.findall(".//a:blip", NS):
            ref = pic.get("{" + NS["r"] + "}embed")
            if not ref or rels.get(ref) not in names:
                errors.append(f"missing_picture:{ref}")
            else:
                pictures.add(rels[ref])
        mascot = Path(__file__).resolve().parents[1] / "assets/report-mascot.png"
        stamp = hashlib.sha256(mascot.read_bytes()).digest()
        has_mascot = False
        for member in pictures:
            if not z.getinfo(member).file_size:
                errors.append("empty_picture:" + member)
            if z.getinfo(member).file_size == mascot.stat().st_size:
                has_mascot |= hashlib.sha256(z.read(member)).digest() == stamp
        if not has_mascot:
            review.append("check_first_page_mascot_or_reencoding")
        if len(pictures) <= int(has_mascot):
            review.append("no_distinct_result_image_detected")
        paragraphs = ["".join(t.text or "" for t in p.findall(".//w:t", NS))
                      for p in doc.findall(".//w:p", NS)]
        unresolved = [i for i, s in enumerate(paragraphs, 1)
                      if re.search(r"〔[^〕]{1,600}〕|\bTODO\b|待填|待插图", s, re.I)]
        if unresolved:
            errors.append("review_unfilled_template_fields")
        eq = len(doc.findall(".//m:oMath", NS))
        if require_math and not eq:
            errors.append("no_editable_math_detected")
        if not any(s.strip() for s in paragraphs):
            errors.append("empty_body")
        bookmarks={e.get("{"+NS["w"]+"}name") for e in doc.findall(".//w:bookmarkStart",NS)}
        for tag in ("instrText","fldSimple"):
            for item in doc.findall(".//w:"+tag, NS):
                code=item.get("{"+NS["w"]+"}instr") or item.text or ""
                target=re.match(r'\s*(?:REF|PAGEREF|NOTEREF)\s+"?([^\s"\\]+)',code,re.I)
                if target and target.group(1) not in bookmarks:
                    errors.append("missing_field_target:"+target.group(1))
        if re.search(r'未找到引用源|错误[!！]\s*未定义书签|Error!\s*(Reference source not found|Bookmark not defined)',"\n".join(paragraphs),re.I):
            errors.append("unresolved_cross_reference")
        for node in doc.findall(".//w:hyperlink", NS):
            ref = node.get("{" + NS["r"] + "}id")
            anchor=node.get("{"+NS["w"]+"}anchor")
            if anchor and not ref and anchor not in bookmarks and anchor!="_top":
                errors.append("missing_bookmark:"+anchor)
            if ref and ref not in known_links:
                errors.append("missing_link_id:" + ref)
    if evidence is not None:
        required=json.loads(Path(evidence).read_text("utf-8-sig"))
        body=re.sub(r"\s+","","".join(paragraphs))
        if not isinstance(required,dict) or not required:
            raise ValueError("expected a mapping of question to required evidence strings")
        for q,items in required.items():
            if not isinstance(items,list) or not items or not all(isinstance(t,str) and t.strip() for t in items):
                raise ValueError("each question needs at least one evidence string")
            for t in items:
                if re.sub(r"\s+","",t) not in body:
                    errors.append("missing_evidence_text:"+q+":"+t)
    for item in attachments:
        if Path(item).anchor or ".." in Path(item).parts:
            errors.append("nonportable_attachment:" + str(item))
            continue
        p = path.parent / item
        if not p.is_file() or p.stat().st_size == 0:
            errors.append("missing_or_empty_attachment:" + str(item))
    return {"paragraphs_with_unresolved_fields": unresolved, "unique_body_images": len(pictures),
            "original_mascot_detected": has_mascot, "native_equations": eq,
            "body_tables": len(doc.findall(".//w:tbl", NS)), "attachments_checked": len(attachments),
            "errors": errors, "manual_review": review, "engineering_accepted": None}


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("docx", type=Path)
    cli.add_argument("--attachment", action="append", default=[], help="File relative to the DOCX directory, repeatable")
    cli.add_argument("--require-math", action="store_true")
    cli.add_argument("--evidence",type=Path,help="UTF-8 JSON mapping question IDs to expected report text")
    opts = cli.parse_args()
    try:
        result = check(opts.docx, opts.attachment, opts.require_math, opts.evidence)
        print(json.dumps(result, indent=2, ensure_ascii=True))
        sys.exit(2 if result["errors"] else 0)
    except (OSError, ValueError, zipfile.BadZipFile, ET.ParseError, KeyError) as error:
        sys.exit(f"Cannot inspect document: {error}")
