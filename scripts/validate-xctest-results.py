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
            yield path.split("/", 2)[2].removesuffix("()"), node
        yield from cases(node.get("children", []))


def main():
    bundle, selectors = sys.argv[1:3]
    excluded = sys.argv[3].split() if len(sys.argv) > 3 else []
    selectors = selectors.split()
    result = json.loads(subprocess.check_output([
        "xcrun", "xcresulttool", "get", "test-results", "tests",
        "--path", bundle, "--compact",
    ], text=True))
    actual = dict(cases(result["testNodes"]))
    def matches(method, selector):
        return method == selector or method.startswith(selector + "/")

    missing = [selector for selector in selectors
               if not any(matches(method, selector) for method in actual)]
    if missing:
        sys.exit("Unmatched XCTest selector: " + ", ".join(missing))
    if not actual:
        sys.exit("No XCTest methods executed")
    unexpected = [method for method in actual
                  if any(matches(method, selector) for selector in excluded)
                  or (selectors and not any(matches(method, selector) for selector in selectors))]
    if unexpected:
        sys.exit("Unexpected XCTest methods executed: " + ", ".join(unexpected))
    skipped = sum(node["result"] == "Skipped" for node in actual.values())
    passed = sum(node["result"] == "Passed" for node in actual.values())
    print(f"XCTest methods: {len(actual)}; passed: {passed}; skipped: {skipped}")
    if skipped == len(actual):
        sys.exit("All selected XCTest methods were skipped")
    if passed + skipped != len(actual):
        sys.exit("XCTest contains unsuccessful or incomplete methods")
    durations = sorted(((node["durationInSeconds"], method) for method, node in actual.items()
                        if "durationInSeconds" in node and node["result"] == "Passed"), reverse=True)
    if durations:
        print(f"XCTest method time: {sum(seconds for seconds, _ in durations):.3f}s (sum, not wall time)")
        for seconds, method in durations[:10]:
            if seconds >= 1:
                print(f"  {seconds:8.3f}s  {method}")


if __name__ == "__main__":
    main()
