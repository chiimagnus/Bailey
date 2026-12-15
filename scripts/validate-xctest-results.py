"""Validate the actual XCTest result instead of launching a second test enumeration."""

import json
import subprocess
import sys
from urllib.parse import unquote, urlsplit


def cases(nodes):
    for node in nodes:
        if node["nodeType"] == "Test Case":
            # XCTest URLs contain the test plan followed by bundle/class/method.
            path = unquote(urlsplit(node["nodeIdentifierURL"]).path)
            yield path.split("/", 2)[2].removesuffix("()"), node["result"]
        yield from cases(node.get("children", []))


def main():
    bundle, selectors = sys.argv[1:]
    result = json.loads(subprocess.check_output([
        "xcrun", "xcresulttool", "get", "test-results", "tests",
        "--path", bundle, "--compact",
    ], text=True))
    actual = dict(cases(result["testNodes"]))
    missing = [selector for selector in selectors.split()
               if not any(method == selector or method.startswith(selector + "/")
                          for method in actual)]
    if missing:
        sys.exit("Unmatched XCTest selector: " + ", ".join(missing))
    if not actual:
        sys.exit("No XCTest methods executed")
    skipped = sum(status == "Skipped" for status in actual.values())
    passed = sum(status == "Passed" for status in actual.values())
    print(f"XCTest methods: {len(actual)}; passed: {passed}; skipped: {skipped}")
    if skipped == len(actual):
        sys.exit("All selected XCTest methods were skipped")
    if passed + skipped != len(actual):
        sys.exit("XCTest contains unsuccessful or incomplete methods")


if __name__ == "__main__":
    main()
