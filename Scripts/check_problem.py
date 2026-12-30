#!/usr/bin/env python3
"""Build 85: no error reaches the screen without a line in the log.

    python3 Scripts/check_problem.py [repository]

The report can only name what was written down. So each place that puts an error on the screen goes through one door:
in the window's page (`Companion/ui/app.js`) that is `fail()`, or `why()` where the words go somewhere else.
Exits 0 when every place does, 1 with one line for each that doesn't.
"""
from pathlib import Path
import re
import sys

ROOT = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent


def window(root):
    """A red message comes only from fail(), and an error's own words go through why()."""
    found = []
    text = (root / 'Companion/ui/app.js').read_text(encoding='utf-8')
    for n, line in enumerate(text.split('\n'), 1):
        code = line.strip()
        if code.startswith(('//', 'function fail(', 'function why(')):
            continue
        if re.search(r'toast\("error"', code):
            found.append((n, 'a red message without fail()', code))
        # The error of a catch, or `err` of a picture that didn't load. A yellow message is a hint, not an error.
        shown = re.sub(r'toast\("(?:warn|ok)"[^;]*;', '', code)
        if re.search(r'\b(?:e|err|error)\.message\b', shown) and re.search(r'pvMsg\(|viewerNote\(|textContent = |innerHTML = ', shown) \
                and not re.search(r'\bwhy\(|\bfail\(|\bproblem\(|=== "', shown):
            found.append((n, "an error's words without why()", code))
    return [('Companion/ui/app.js', *x) for x in found]


def main():
    found = window(ROOT)
    for file, line, what, code in found:
        print(f'{file}:{line}: {what}: {code[:140]}')
    if found:
        print(f'{len(found)} places show an error and write nothing.')
        return 1
    print('Every error on the screen has its line in the log.')
    return 0


if __name__ == '__main__':
    sys.exit(main())
