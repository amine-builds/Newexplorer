#!/usr/bin/env python3
"""Build 81: the tests that also run on iOS 18 and iOS 26 (the job "older" in simulator.yml).

  older_ios_tests.py --only                 the arguments for xcodebuild that choose the tests of the two questions
  older_ios_tests.py questions FILE.xcresult    each of these has to pass, by its name, and none may be skipped
  older_ios_tests.py others FILE.xcresult       every other code test: a failed one only warns

The result stands on the page of the run. The words of every failed test stand in the log.
"""
import json
import os
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
# "Delete …?" and "Name already exists".
SUITES = [("NewexplorerTests", "Tests", "NameExistsTests"), ("NewexplorerUITests", "UITests", "QuestionTouchTests")]
SINGLE = [("NewexplorerUITests", "UITests", "SlideRowTests", "testRowsActOnTheirOwnFileAfterSortingSearchingAndDeleting")]


def names(folder, suite):
    return re.findall(r"\bfunc (test\w*)\(", (ROOT / folder / (suite + ".swift")).read_text())


def required():
    """The tests as Xcode names them. A test that has another name in the code by now ends this here, not in silence."""
    found = [f"{suite}/{name}()" for _, folder, suite in SUITES for name in names(folder, suite)]
    for _, folder, suite, name in SINGLE:
        if name not in names(folder, suite):
            sys.exit(f"::error::{suite}.{name} is not in the code any more")
        found.append(f"{suite}/{name}()")
    return found


def only():
    return [f"-only-testing:{target}/{suite}" for target, _, suite in SUITES] + \
           [f"-only-testing:{target}/{suite}/{name}" for target, _, suite, name in SINGLE]


def tests_in(tree):
    """[(name, result, seconds, [what went wrong])] of every test in what xcresulttool says."""
    found = []

    def words(node):
        own = [node["name"]] if node.get("nodeType") == "Failure Message" else []
        return own + [word for child in node.get("children", []) for word in words(child)]

    def look(node):
        if node.get("nodeType") == "Test Case":
            found.append((node.get("nodeIdentifier", node["name"]), node.get("result", "unknown"), node.get("durationInSeconds") or 0, words(node)))
        else:
            for child in node.get("children", []):
                look(child)

    for node in tree.get("testNodes", []):
        look(node)
    return found


def note(kind, title, text):
    text = text.replace("%", "%25").replace("\r", "").replace("\n", "%0A")
    print(f"::{kind} title={title}::{text}", flush=True)


def judge(kind, tests, ios):
    """Writes what came out and answers whether it is good enough."""
    results = {name: result for name, result, _, _ in tests}
    count = {result: sum(1 for value in results.values() if value == result) for result in ["Passed", "Failed", "Skipped", "Expected Failure"]}
    count["other"] = len(results) - sum(count.values())
    title = f"iOS {ios}"
    line = f"{'The two questions' if kind == 'questions' else 'The other code tests'}: {count['Passed']} passed, {count['Failed']} failed, {count['Skipped']} skipped"
    if count["Expected Failure"]:
        line += f", {count['Expected Failure']} failed as expected"
    if count["other"]:
        line += f", {count['other']} without a result"
    for name, result, seconds, wrong in tests:
        print(f"{result:<16} {seconds:7.1f} s  {name}")
        for words in wrong:
            print("    " + words[:6000].replace("\n", "\n    "))
    good = True
    if kind == "questions":
        for name in required():
            result = results.get(name, "didn't run")
            if result != "Passed":
                good = False
                wrong = next((words for test, _, _, words in tests if test == name and words), [])
                note("error", title, f"{name}: {result}. " + " ".join(wrong)[:700])
    else:
        for name, result, _, wrong in tests:
            if result not in ("Passed", "Skipped", "Expected Failure"):
                note("warning", title, f"{name}: {result}. " + " ".join(wrong)[:300])
        if not tests:
            note("warning", title, "The other code tests didn't run. The log says why.")
    note("notice", title, line)
    page = os.environ.get("GITHUB_STEP_SUMMARY")
    if page:
        with open(page, "a") as out:
            out.write(f"### {title}\n\n{line}\n\n")
            for name, result, _, _ in tests:
                if result != "Passed":
                    out.write(f"- {result}: `{name}`\n")
            out.write("\n")
    return good


def main():
    if sys.argv[1:] == ["--only"]:
        print(" ".join(only()))
        return
    kind, path = sys.argv[1:]
    tests = []
    if pathlib.Path(path).exists():
        said = subprocess.run(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", path], stdout=subprocess.PIPE)
        if said.returncode == 0:
            tests = tests_in(json.loads(said.stdout))
    if not judge(kind, tests, os.environ.get("IOS", "?")):
        sys.exit(1)


if __name__ == "__main__":
    main()
