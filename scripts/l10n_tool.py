#!/usr/bin/env python3
"""字符串目录小工具。

  l10n_tool.py lint                   列出不在目录里的中文字面量（不用编译，规则同 harness）
  l10n_tool.py report                 列出每种语言缺几条译文
  l10n_tool.py --prune report         先删掉 stale 条目再报告
  l10n_tool.py export <lang> <out>    导出该语言缺译文的条目（JSON：key → 上下文）
  l10n_tool.py apply <lang> <in>      写入译文。JSON：key → "译文" 或 {"one": "…", "other": "…"}
  l10n_tool.py check <lang> <in>      按 harness 的规矩检查一份译文 JSON（缺条、占位符、单复数、汉字残留、术语）
  l10n_tool.py keys <out>             导出全部需翻译条目及源码上下文
"""
import json, os, re, sys, subprocess

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CATALOG = os.path.join(ROOT, "TidyMac/Resources/Localizable.xcstrings")
LANGS = ["en", "fr", "ja", "ko", "hi"]
PH = re.compile(r"%(?:\d+\$)?(?:lld|llu|ld|lu|d|u|@|\.?\d*f|lf|s)")

def load():
    with open(CATALOG, encoding="utf-8") as f:
        return json.load(f)

def save(d):
    with open(CATALOG, "w", encoding="utf-8") as f:
        json.dump(d, f, ensure_ascii=False, indent=2, sort_keys=True)
        f.write("\n")

def needs(key, entry):
    if entry.get("shouldTranslate") is False:
        return False
    stripped = PH.sub("", key.replace("%%", ""))
    # 有字母，或有非 ASCII 字符（中文标点「」，、。等在别的语言里也要换）。
    return any(ch.isalpha() or ord(ch) > 127 for ch in stripped)

def done(entry, lang):
    loc = entry.get("localizations", {}).get(lang)
    if not loc:
        return False
    if "stringUnit" in loc:
        return loc["stringUnit"].get("state") == "translated" and loc["stringUnit"].get("value")
    plural = loc.get("variations", {}).get("plural", {})
    return bool(plural) and all(v["stringUnit"].get("state") == "translated" for v in plural.values())

def context_for(key):
    """在源码里找出这条文字出现的位置，给译者看上下文。"""
    parts = [p for p in PH.split(key.replace("%%", "%")) if p.strip()]
    needle = max(parts, key=len)[:14] if parts else key[:12]
    try:
        out = subprocess.run(["grep", "-rn", "--include=*.swift", "-F", needle, os.path.join(ROOT, "TidyMac")],
                             capture_output=True, text=True).stdout.strip().splitlines()
    except Exception:
        out = []
    return [l.replace(ROOT + "/", "")[:220] for l in out[:2]]


def scan_literals(src):
    """与 TidyMacTests/Localization/SwiftLiteralScanner.swift 相同的规则（快速本地检查用）。"""
    out = []; i = 0; line = 1; n = len(src)
    def code(until_paren):
        nonlocal i, line
        depth = 0
        while i < n:
            c = src[i]
            if src.startswith("//", i):
                while i < n and src[i] != "\n": i += 1
            elif src.startswith("/*", i):
                d = 0
                while i < n:
                    if src.startswith("/*", i): d += 1; i += 2; continue
                    if src.startswith("*/", i):
                        d -= 1; i += 2
                        if d == 0: break
                        continue
                    if src[i] == "\n": line += 1
                    i += 1
            elif c == "#" and i + 1 < n and src[i+1] in "\"#":
                raw()
            elif c == '"':
                string()
            elif until_paren and c == "(":
                depth += 1; i += 1
            elif until_paren and c == ")":
                i += 1
                if depth == 0: return
                depth -= 1
            else:
                if c == "\n": line += 1
                i += 1
    def raw():
        nonlocal i, line
        start = line; h = 0
        while i < n and src[i] == "#": h += 1; i += 1
        if i >= n or src[i] != '"': return
        q = 3 if src.startswith('"""', i) else 1
        i += q; text = ""
        end = '"' * q + "#" * h
        while i < n:
            if src.startswith(end, i):
                i += len(end); out.append((start, text, True)); return
            if src[i] == "\n": line += 1
            text += src[i]; i += 1
    def string():
        nonlocal i, line
        start = line
        multi = src.startswith('"""', i)
        i += 3 if multi else 1
        text = ""
        while i < n:
            c = src[i]
            if c == "\\":
                if i + 1 < n and src[i+1] == "(":
                    i += 2; code(True); text += "{}"; continue
                i += 1
                if i < n:
                    text += {"n": "\n", "t": "\t", '"': '"', "\\": "\\", "'": "'", "0": "\0"}.get(src[i], src[i]); i += 1
                continue
            if multi:
                if src.startswith('"""', i):
                    i += 3; out.append((start, text, True)); return
            elif c == '"':
                i += 1; out.append((start, text, False)); return
            elif c == "\n":
                return
            if c == "\n": line += 1
            text += c; i += 1
    code(False)
    return out

def han(t):
    return any(0x4E00 <= ord(c) <= 0x9FFF or 0x3400 <= ord(c) <= 0x4DBF for c in t)

def normalized(key):
    return PH.sub("{}", key.replace("%%", "\x01")).replace("\x01", "%")

def lint(strings):
    keys = {normalized(k) for k in strings}
    problems = []
    base = os.path.join(ROOT, "TidyMac")
    for dirpath, _, files in os.walk(base):
        if "/DevTools" in dirpath: continue
        for fn in sorted(files):
            if not fn.endswith(".swift"): continue
            path = os.path.join(dirpath, fn)
            src = open(path, encoding="utf-8").read()
            lines = src.split("\n"); data = set(); region = False
            for idx, l in enumerate(lines, 1):
                if "l10n:data-begin" in l: region = True
                if region or "// l10n:data" in l: data.add(idx)
                if "l10n:data-end" in l: region = False
            for ln, text, multi in scan_literals(src):
                if han(text) and ln not in data and (multi or text not in keys):
                    problems.append(f"{os.path.relpath(path, ROOT)}:{ln}  {text}")
    return problems

def main(argv):
    prune = "--prune" in argv
    argv = [a for a in argv if a != "--prune"]
    d = load()
    if prune:
        stale = [k for k, v in d["strings"].items() if v.get("extractionState") == "stale"]
        for k in stale:
            del d["strings"][k]
        save(d)
        print(f"pruned {len(stale)} stale entries")
    cmd = argv[0] if argv else "report"
    strings = d["strings"]
    # 源语言（中文）也写成显式条目，编译后 zh-Hans.lproj 里才有字符串表。
    # 否则系统把应用开发语言（en）当兜底：中文用户查不到中文表，会看到英文。
    filled = 0
    for k, v in strings.items():
        loc = v.setdefault("localizations", {})
        # 任何一种语言用了单复数变体，中文也必须写成变体（只有 other）：
        # 否则系统在中文表里找不到这条的复数规则，会回落到开发语言（英文）的变体，中文界面出现英文。
        plural = any("variations" in l for lang, l in loc.items() if lang != "zh-Hans")
        want = ({"variations": {"plural": {"other": {"stringUnit": {"state": "translated", "value": k}}}}}
                if plural else {"stringUnit": {"state": "translated", "value": k}})
        current = loc.get("zh-Hans")
        if current is None or (plural and "variations" not in current) or (not plural and "variations" in current):
            loc["zh-Hans"] = want
            filled += 1
    if filled:
        save(d)
        print(f"filled {filled} source-language (zh-Hans) entries")
    if cmd == "report":
        total = sum(1 for k, v in strings.items() if needs(k, v))
        stale = sum(1 for v in strings.values() if v.get("extractionState") == "stale")
        print(f"{total} entries need translation; stale: {stale}")
        for lang in LANGS:
            missing = sum(1 for k, v in strings.items() if needs(k, v) and not done(v, lang))
            print(f"  {lang}: missing {missing}")
    elif cmd == "lint":
        problems = lint(strings)
        print("\n".join(problems))
        print(f"{len(problems)} user-facing Han literals not in the catalog")
        return 1 if problems else 0
    elif cmd in ("export", "keys"):
        lang = argv[1] if cmd == "export" else None
        out = argv[2] if cmd == "export" else argv[1]
        items = {}
        for k, v in sorted(strings.items()):
            if not needs(k, v) or (lang and done(v, lang)):
                continue
            items[k] = {"comment": v.get("comment", ""), "where": context_for(k),
                        "needsPlural": len([p for p in PH.findall(k) if p.endswith("lld")]) == 1}
        with open(out, "w", encoding="utf-8") as f:
            json.dump(items, f, ensure_ascii=False, indent=1)
        print(f"wrote {len(items)} entries to {out}")
    elif cmd == "check":
        lang, path = argv[1], argv[2]
        with open(path, encoding="utf-8") as f:
            tr = json.load(f)
        gl = json.load(open(os.path.join(ROOT, "TidyMacTests/Localization/glossary.json"), encoding="utf-8"))["terms"]
        def phs(t): return sorted(re.sub(r"\d+\$", "", m) for m in PH.findall(t.replace("%%", "")))
        problems = []
        wanted = {k for k, v in strings.items() if needs(k, v)}
        for k in sorted(wanted - set(tr)):
            problems.append(f"missing: {k}")
        for k in sorted(set(tr) - set(strings)):
            problems.append(f"unknown key (typo?): {k}")
        for k, val in tr.items():
            if k not in strings: continue
            values = list(val.values()) if isinstance(val, dict) else [val]
            single_lld = len([x for x in PH.findall(k) if x.endswith("lld")]) == 1
            if lang in ("en", "fr", "hi") and single_lld and not (isinstance(val, dict) and {"one", "other"} <= set(val)):
                problems.append(f"needs plural one/other: {k}")
            if isinstance(val, dict) and not single_lld:
                problems.append(f"plural given but key has no single %lld: {k}")
            for v in values:
                if not isinstance(v, str) or not v.strip():
                    problems.append(f"empty: {k}"); continue
                if phs(v) != phs(k):
                    problems.append(f"placeholders differ: {k} -> {v}")
                if lang in ("en", "fr", "ko", "hi") and han(v):
                    problems.append(f"Han characters left: {k} -> {v}")
                for term, targets in gl.items():
                    if term in k and lang in targets and targets[lang].lower() not in v.lower():
                        problems.append(f"glossary: '{term}' must be '{targets[lang]}': {k} -> {v}")
        print("\n".join(problems))
        print(f"{lang}: {len(problems)} problems in {len(tr)} entries (expected {len(wanted)})")
        return 1 if problems else 0
    elif cmd == "apply":
        lang, path = argv[1], argv[2]
        with open(path, encoding="utf-8") as f:
            tr = json.load(f)
        applied = skipped = 0
        for k, val in tr.items():
            if k not in strings:
                skipped += 1
                continue
            locs = strings[k].setdefault("localizations", {})
            if isinstance(val, dict):
                locs[lang] = {"variations": {"plural": {
                    form: {"stringUnit": {"state": "translated", "value": text}} for form, text in val.items()}}}
            else:
                locs[lang] = {"stringUnit": {"state": "translated", "value": val}}
            applied += 1
        save(d)
        print(f"{lang}: applied {applied}, unknown keys skipped {skipped}")
    else:
        print(__doc__)
        return 2
    return 0

if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
