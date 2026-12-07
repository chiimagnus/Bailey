#!/usr/bin/env python3
"""Build the offline catalogue from Unicode 17 emoji-test.txt and CLDR 48 zh annotations."""
import argparse
from pathlib import Path
import re
from xml.etree import ElementTree


def key(glyph):
    return glyph.replace("\ufe0f", "")


def load_annotations(files):
    out = {}
    for path in files:
        for node in ElementTree.parse(path).iterfind(".//annotations/annotation"):
            if "cp" not in node.attrib or not node.text:
                continue
            row = out.setdefault(key(node.attrib["cp"]), {"short": "", "words": []})
            parts = " ".join(node.text.split())
            if node.get("type") == "tts":
                row["short"] = parts
            else:
                row["words"].append(parts)
    return out


def generate(emoji_test, annotations):
    rows = []
    group = ""
    for line in emoji_test.read_text(encoding="utf-8").splitlines():
        if line.startswith("# group: "):
            group = line.removeprefix("# group: ")
        match = re.match(r"^[0-9A-F ]+;\s*(fully-qualified|component)\s+#\s+(\S+)\s+E[\d.]+\s+(.+)$", line)
        if not match:
            continue
        glyph, english = match.group(2, 3)
        zh = annotations.get(key(glyph), {})
        rows.append("\t".join((glyph, english, zh.get("short", ""), " ".join(zh.get("words", [])), group)))
    assert len(rows) > 3900 and len({row.split("\t")[0] for row in rows}) == len(rows)
    return rows


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("emoji_test", type=Path)
    parser.add_argument("zh", type=Path, nargs=2)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    entries = generate(args.emoji_test, load_annotations(args.zh))
    args.output.write_text(
        "# Unicode Emoji 17.0 + CLDR 48 zh; see UNICODE-LICENSE.txt\n" + "\n".join(entries) + "\n",
        encoding="utf-8",
    )
    print(f"{len(entries)} emoji entries")
