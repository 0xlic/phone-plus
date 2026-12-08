#!/usr/bin/env python3
"""Check the Chinese translation files against the English keys in macOS L() calls.

  python3 tools/i18n.py check          # Exit 1 for missing translations or bad placeholders.
  python3 tools/i18n.py keys > k.json  # [{"en", "where"}]
"""
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LANGS = ["zh-Hans"]
SOURCES = sorted(p for p in (ROOT / "mac").rglob("*.swift")
                 if not {"Tests", "NativeLauncher"}.intersection(p.relative_to(ROOT).parts))
CALL = re.compile(r"(?<![\w.])L\(")
ESC = {"n": "\n", "t": "\t", "r": "\r", '"': '"', "\\": "\\", "'": "'", "0": "\0"}


def args_of(src, i):
    """Given index i right after '(', return the top-level comma-separated argument strings."""
    out, cur, depth = [], "", 0
    while i < len(src):
        c = src[i]
        if c == '"':  # Consume entire string literal (quotes inside \(...) interpolation aren't used in L() literals)
            j = i + 1
            while src[j] != '"':
                j += 2 if src[j] == "\\" else 1
            cur += src[i:j + 1]
            i = j + 1
            continue
        if c in "([{":
            depth += 1
        elif c in ")]}":
            if depth == 0:
                out.append(cur.strip())
                return out
            depth -= 1
        elif c == "," and depth == 0:
            out.append(cur.strip())
            cur = ""
            i += 1
            continue
        cur += c
        i += 1
    raise ValueError("Unclosed parenthesis in L() call")


def literal(a):
    """Return unescaped string value if `a` is a plain string literal without interpolation, else None."""
    m = re.fullmatch(r'"((?:[^"\\]|\\.)*)"', a)
    if not m or "\\(" in m.group(1):
        return None
    return re.sub(r"\\(.)", lambda e: ESC.get(e.group(1), e.group(1)), m.group(1))


def extract():
    keys, errors = {}, []
    for f in SOURCES:
        src = f.read_text(encoding="utf-8")
        for m in CALL.finditer(src):
            line_start = src.rfind("\n", 0, m.start()) + 1
            if re.search(r"\bfunc\s+$", src[line_start:m.start()]):
                continue  # function definition
            where = f"{f.relative_to(ROOT)}:{src.count(chr(10), 0, m.start()) + 1}"
            a = args_of(src, m.end())
            en = literal(a[0])
            if en is None:
                errors.append(f"{where}: English string is not a literal -> use {{0}} placeholders")
                continue
            keys.setdefault(en, {"en": en, "where": where})
    keys.pop("", None)
    return keys, errors


def load(lang):
    p = ROOT / "assets" / "i18n" / f"{lang}.strings"
    if not p.exists():
        return {}
    lit = r'"((?:[^"\\]|\\.)*)"'
    un = lambda s: re.sub(r"\\(.)", lambda e: ESC.get(e.group(1), e.group(1)), s)
    return {un(k): un(v) for k, v in re.findall(rf"^{lit}\s*=\s*{lit}\s*;", p.read_text(encoding="utf-8"), re.M)}


def main():
    keys, errors = extract()
    if sys.argv[1:] == ["keys"]:
        json.dump(list(keys.values()), sys.stdout, ensure_ascii=False, indent=1)
        return 0
    bad = bool(errors)
    for e in errors:
        print(e)
    for lang in LANGS:
        t = load(lang)
        missing = [k for k in keys if k not in t]
        unused = [k for k in t if k not in keys]
        holes = [k for k in keys if k in t and sorted(re.findall(r"\{\d\}", k)) != sorted(re.findall(r"\{\d\}", t[k]))]
        print(f"{lang}: {len(keys) - len(missing)}/{len(keys)} translated, {len(missing)} missing, {len(unused)} unused, {len(holes)} placeholder mismatches")
        for k in missing:
            print(f"  missing: {keys[k]['where']}: {k!r}")
        for k in unused:
            print(f"  unused: {k!r}")
        for k in holes:
            print(f"  placeholder mismatch: {k!r}")
        bad |= bool(missing or holes)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
