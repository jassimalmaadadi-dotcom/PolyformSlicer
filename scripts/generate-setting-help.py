#!/usr/bin/env python3
"""Extract Bambu Studio's setting explanations from the pinned source, without building or running it.

Reads, for the pinned commit only:
  - ParamTooltip.cpp: each setting's short description, details, note, picture
    name and the per-choice tips of its dropdowns;
  - Tab.cpp: each setting's Bambu Wiki path (the second argument of
    append_single_option_line);
  - resources/tooltip/images and resources/images/param_<choice>.svg: which
    pictures exist.

Writes Studio/Resources/SettingHelp.json. Text is the desktop's English source
text; translations are not captured. This is a bounded parser, not a C++
interpreter: it fails loudly when the source no longer has the expected shape.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re

from native_inputs import REPO, upstream_source, verify_upstream
NATIVE = REPO  # this work copy (native, or a worktree beside it)
SOURCE = upstream_source()
TOOLTIP = SOURCE / "src/slic3r/GUI/ParamTooltip.cpp"
TAB = SOURCE / "src/slic3r/GUI/Tab.cpp"
OPTIONS = SOURCE / "src/slic3r/GUI/OptionsGroup.cpp"
DEFAULT_OUTPUT = NATIVE / "Studio/Resources/SettingHelp.json"
PIN = "56a57d00a591360cf41bf21383915ee5bf357be5"
WIKI = "https://wiki.bambulab.com/en/software/bambu-studio/"
STRING = r'"(?:\\.|[^"\\])*"'
TOKEN = re.compile(STRING + r"|'(?:\\.|[^'\\])*'|//[^\n]*|/\*[\s\S]*?\*/")
ESCAPES = {"n": "\n", "t": "\t", '"': '"', "\\": "\\", "'": "'"}


def without_comments(text):
    """Comments become spaces (line numbers kept); string literals are untouched."""
    return TOKEN.sub(lambda m: re.sub(r"[^\n]", " ", m[0]) if m[0].startswith(("//", "/*")) else m[0], text)


def unescape(literal):
    body, out, i = literal[1:-1], [], 0
    while i < len(body):
        if body[i] == "\\":
            i += 1
            if body[i] not in ESCAPES:
                raise SystemExit(f"unsupported escape \\{body[i]} in {literal[:60]}")
            out.append(ESCAPES[body[i]])
        else:
            out.append(body[i])
        i += 1
    return "".join(out)


def literals(text):
    """Adjacent C string literals in `text`, joined as the compiler joins them."""
    return "".join(unescape(m) for m in re.findall(STRING, text))


def balanced(text, start, open_char, close_char):
    """The text between the bracket at `start` and its partner, skipping string literals."""
    assert text[start] == open_char
    depth, i = 0, start
    while i < len(text):
        if text[i] == '"':
            i = re.compile(STRING).match(text, i).end()
            continue
        if text[i] == open_char:
            depth += 1
        elif text[i] == close_char:
            depth -= 1
            if depth == 0:
                return text[start + 1:i], i
        i += 1
    raise SystemExit("unbalanced brackets in the pinned source")


def arguments(text):
    """Top-level comma-separated arguments."""
    parts, depth, start, i = [], 0, 0, 0
    while i < len(text):
        if text[i] == '"':
            i = re.compile(STRING).match(text, i).end()
            continue
        if text[i] in "({":
            depth += 1
        elif text[i] in ")}":
            depth -= 1
        elif text[i] == "," and depth == 0:
            parts.append(text[start:i]); start = i + 1
        i += 1
    tail = text[start:].strip()
    return [p.strip() for p in parts] + ([tail] if tail else [])


def wiki_url(path):
    """OptionsGroup::get_url: the anchor is lower-cased and its spaces become hyphens."""
    if "#" in path:
        page, anchor = path.split("#", 1)
        path = page + "#" + anchor.lower().replace(" ", "-")
    return WIKI + path.replace(" ", "%20")


def extract(source_root=SOURCE):
    tooltip = without_comments(TOOLTIP.read_text(encoding="utf-8"))
    tab = without_comments(TAB.read_text(encoding="utf-8"))
    if "software/bambu-studio/%s" not in OPTIONS.read_text(encoding="utf-8"):
        raise SystemExit("OptionsGroup::get_url no longer builds the Bambu Wiki address this script reproduces")
    images = source_root / "resources/tooltip/images"
    settings = {}
    for match in re.finditer(r"\{\s*(" + STRING + r")\s*,\s*make_entry\(", tooltip):
        key = unescape(match[1])
        body, _ = balanced(tooltip, match.end() - 1, "(", ")")
        args = arguments(body)
        if not 1 <= len(args) <= 4 or not re.fullmatch(STRING, args[0]):
            raise SystemExit(f"unexpected make_entry shape for {key}")
        image = unescape(args[0])
        texts = []
        for arg in args[1:]:
            if arg in ("{}", "wxString()"):  # an explicitly empty text
                texts.append("")
                continue
            if not re.fullmatch(r"_L\((?:\s*" + STRING + r")+\s*\)", arg):
                raise SystemExit(f"unexpected text argument for {key}: {arg[:60]}")
            texts.append(literals(arg))
        texts += [""] * (3 - len(texts))
        if key in settings:
            raise SystemExit(f"duplicate entry {key}")
        entry = {"description": texts[0], "details": texts[1], "note": texts[2], "choices": {}}
        if image:
            if not (images / f"{image}.png").is_file():
                raise SystemExit(f"missing picture {image}.png for {key}")
            entry["picture"] = image
            entry["picture_has_dark"] = (images / f"{image}_dark.png").is_file()
        settings[key] = entry
    for match in re.finditer(r'm_map\[(' + STRING + r')\]\.value_tips\s*=\s*\{', tooltip):
        key = unescape(match[1])
        body, _ = balanced(tooltip, match.end() - 1, "{", "}")
        pairs = re.findall(r"\{\s*(" + STRING + r")\s*,\s*_L\(((?:\s*" + STRING + r")+)\s*\)\s*\}", body)
        if not pairs or len(pairs) != len(arguments(body)):
            raise SystemExit(f"unexpected value_tips shape for {key}")
        settings.setdefault(key, {"description": "", "details": "", "note": "", "choices": {}})["choices"] = {
            unescape(value): literals(text) for value, text in pairs}
    declared = len(re.findall(r"\bmake_entry\(", tooltip)) - 1  # minus the function's own definition
    if len([s for s in settings.values() if s["description"] or s.get("picture")]) != declared:
        raise SystemExit(f"parsed {len(settings)} entries, the source declares {declared}")

    wiki = {}
    # 2.9.1 appends layer height and the line widths through append_nozzle_scaled_option(optgroup, key, path).
    # ... and some rows through append_multi_nozzle_auto_line(optgroup, key[, path[, index]]).
    for key, path in re.findall(r'append_(?:single_option_line\(|nozzle_scaled_option\(\s*optgroup\s*,|multi_nozzle_auto_line\(\s*optgroup\s*,)\s*(' + STRING + r')\s*,\s*(' + STRING + r')', tab):
        key, path = unescape(key), unescape(path)
        if path and key not in wiki:
            wiki[key] = wiki_url(path)

    pictures = sorted(p.stem[len("param_"):] for p in (source_root / "resources/images").glob("param_*.svg"))
    return settings, wiki, pictures


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    parser.add_argument("--check", action="store_true", help="fail when the output file is out of date; write nothing")
    options = parser.parse_args()
    verify_upstream(upstream_source())
    settings, wiki, pictures = extract()
    digest = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
    result = {
        "version": 1,
        "source_commit": PIN,
        "source_files_sha256": {str(p.relative_to(SOURCE)): digest(p) for p in (TOOLTIP, TAB, OPTIONS)},
        "language": "English source text; translated desktop strings are not captured",
        "settings": dict(sorted(settings.items())),
        "wiki": dict(sorted(wiki.items())),
        # A dropdown choice whose value has resources/images/param_<value>.svg gets that picture on the desktop.
        "choice_pictures": pictures,
        "summary": {"explained_settings": len(settings), "with_picture": sum("picture" in s for s in settings.values()),
                    "with_choice_tips": sum(bool(s["choices"]) for s in settings.values()),
                    "wiki_links": len(wiki), "choice_pictures": len(pictures)},
    }
    text = json.dumps(result, indent=1, ensure_ascii=False) + "\n"
    if options.check:
        if not options.output.is_file() or options.output.read_text(encoding="utf-8") != text:
            raise SystemExit(f"{options.output} is out of date; run scripts/generate-setting-help.py")
        print("up to date:", json.dumps(result["summary"]))
        return
    options.output.write_text(text, encoding="utf-8")
    print(json.dumps(result["summary"]))


if __name__ == "__main__":
    main()
