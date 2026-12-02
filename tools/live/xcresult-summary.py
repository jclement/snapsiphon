#!/usr/bin/env python3
"""Prints the counts and every failure message from an xcresult bundle."""
import json, subprocess, sys

path = sys.argv[1]
def get(kind):
    out = subprocess.run(["xcrun", "xcresulttool", "get", "test-results", kind, "--path", path],
                         capture_output=True, text=True)
    return json.loads(out.stdout) if out.returncode == 0 else None

summary = get("summary")
if not summary:
    sys.exit("no test results")
print(f"passed {summary.get('passedTests')}, failed {summary.get('failedTests')}, "
      f"skipped {summary.get('skippedTests')}, expected failures {summary.get('expectedFailures')}")
for failure in summary.get("testFailures", []):
    print(f"FAILED {failure.get('testIdentifierString')}: {failure.get('failureText')}")

def walk(nodes, depth=0):
    for n in nodes:
        if n.get("nodeType") == "Test Case":
            print(f"  {n.get('result'):<16} {n.get('duration', ''):>8}  {n.get('nodeIdentifier')}")
        walk(n.get("children", []), depth + 1)
tests = get("tests")
if tests:
    walk(tests.get("testNodes", []))
