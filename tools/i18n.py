#!/usr/bin/env python3
"""Translation helper for the Cloudn English port.

  python tools/i18n.py dump <file>          print lines containing Chinese, with line numbers
  python tools/i18n.py apply <file> <json>  replace lines: JSON object {"<lineno>": "<new line>"}
  python tools/i18n.py batch <json>         apply many files: {"<file>": {"<lineno>": "<new line>"}}, then mark them done
  python tools/i18n.py done <file>...       mark files finished (remaining Chinese is functional)
  python tools/i18n.py progress             regenerate TRANSLATION_PROGRESS.md
"""
import json, re, subprocess, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DONE = ROOT / "tools" / "i18n-done.txt"
REPORT = ROOT / "TRANSLATION_PROGRESS.md"
BASE = "upstream/main"
CJK = re.compile(r"[　-〿一-鿿＀-￯]")

sys.stdout.reconfigure(encoding="utf-8")


def cjk_lines(text):
    return sum(1 for l in text.splitlines() if CJK.search(l))


def git(*args):
    return subprocess.run(["git", *args], cwd=ROOT, capture_output=True, check=True).stdout


def done_set():
    return set(DONE.read_text(encoding="utf-8").split()) if DONE.exists() else set()


def dump(f):
    for i, l in enumerate((ROOT / f).read_text(encoding="utf-8").splitlines(), 1):
        if CJK.search(l):
            print(f"{i}\t{l}")


def apply(f, mapping_path=None, mapping=None):
    p = ROOT / f
    raw = p.read_bytes().decode("utf-8")
    nl = "\r\n" if "\r\n" in raw else "\n"
    lines = raw.split(nl)
    if mapping is None:
        mapping = json.loads(Path(mapping_path).read_text(encoding="utf-8"))
    for k, v in mapping.items():
        i = int(k) - 1
        if not 0 <= i < len(lines):
            sys.exit(f"line {k} out of range in {f}")
        old = lines[i]
        lines[i] = old[: len(old) - len(old.lstrip())] + v.lstrip()  # keep original indentation
    p.write_bytes(nl.join(lines).encode("utf-8"))
    print(f"{f}: {len(mapping)} lines replaced, {cjk_lines(nl.join(lines))} lines with Chinese remain")


def batch(path):
    files = json.loads(Path(path).read_text(encoding="utf-8"))
    for f, m in files.items():
        apply(f, mapping=m)
    mark_done(files)


def dump_many(files):
    for f in files:
        print(f"===== {f}")
        dump(f)


def mark_done(files):
    d = done_set() | set(files)
    DONE.write_text("\n".join(sorted(d)) + "\n", encoding="utf-8")
    progress()


def progress():
    done = done_set()
    rows = []
    for f in git("ls-tree", "-r", "--name-only", BASE).decode().split("\n"):
        if not f or f.startswith("tools/"):
            continue
        try:
            orig = cjk_lines(git("show", f"{BASE}:{f}").decode("utf-8"))
        except (UnicodeDecodeError, subprocess.CalledProcessError):
            continue
        if not orig:
            continue
        p = ROOT / f
        now = cjk_lines(p.read_text(encoding="utf-8")) if p.exists() else 0
        status = "✅ done" if f in done or now == 0 else ("🟡 partial" if now < orig else "⬜ todo")
        rows.append((f, orig, now, status))
    total = sum(r[1] for r in rows)
    finished = [r for r in rows if r[3] == "✅ done"]
    fin_lines = sum(r[1] for r in finished)
    pct = 100 * fin_lines / total if total else 100
    out = [
        "# Translation progress (Chinese → English)",
        "",
        f"**{len(finished)} / {len(rows)} files done · {fin_lines} / {total} source lines ({pct:.1f}%)**",
        "",
        "Regenerate with `python tools/i18n.py progress`. Rules and glossary: [TRANSLATION.md](TRANSLATION.md).",
        "\"Remaining\" counts lines that still contain Chinese; a done file may keep some on purpose",
        "(regexes and matches against Chinese server responses, test fixtures).",
        "",
        "| File | Original | Remaining | Status |",
        "|---|---:|---:|---|",
    ]
    out += [f"| `{f}` | {o} | {n} | {s} |" for f, o, n, s in sorted(rows)]
    REPORT.write_text("\n".join(out) + "\n", encoding="utf-8")
    print(f"{len(finished)}/{len(rows)} files, {pct:.1f}% of lines")


if __name__ == "__main__":
    cmd, *a = sys.argv[1:] or ["progress"]
    {"dump": lambda: dump_many(a), "batch": lambda: batch(a[0]), "apply": lambda: apply(a[0], a[1]),
     "done": lambda: mark_done(a), "progress": progress}[cmd]()
