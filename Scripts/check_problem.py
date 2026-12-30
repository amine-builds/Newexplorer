#!/usr/bin/env python3
"""Build 85: no error reaches the screen without a line in the log.

    python3 Scripts/check_problem.py [repository]

The report can only name what was written down. So each place that puts an error on the screen goes through one door:
in the window's page (`Companion/ui/app.js`) that is `fail()`, or `why()` where the words go somewhere else; in the app it is
`NXProblem` (`App/Problem.swift`), and each kind of error that the app makes itself has its fixed word there.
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


# The words of an error that go into another error, which gets its own line at the end, or into no screen at all.
WORDS_THAT_GO_ON = (
    ('RustSMBBackend.swift', 'throw SMBUploadRefused(errorDescription: error.localizedDescription)'),
    ('WebDAVBackend.swift', 'throw error.localizedDescription == Self.restartStoppedCopyMessage'),
    ('WebDAVBackend.swift', 'return (ServerReply(answer, answer == .refused ? '),
    ('WebDAVBackend.swift', 'throw NoClearAnswer(inPart: inPart, words: '),
)
SCREEN = re.compile(r'\b(?:notice|info|message|errorMessage|error|failure|problem|note|lastError|loadError|currentError|presetError|'
                    r'checksumError|renderError|bookmarkWarning|companionUpdateMessage)\s*=[^=\n]*"')


def block(lines, n):
    """The lines of the block whose { stands in line n (from 0), at most 40."""
    depth, out = 0, []
    first = lines[n][lines[n].index('catch'):]
    for line in [first] + lines[n + 1:n + 40]:
        out.append(line)
        depth += line.count('{') - line.count('}')
        if depth <= 0:
            break
    return '\n'.join(out)


def app(root):
    """The words of an error go to the screen through NXProblem, a catch that shows words of its own notes the error, and no
    own kind of error is without its word."""
    found, kinds, words = [], {}, set()
    for path in sorted((root / 'App').glob('*.swift')):
        name = f'App/{path.name}'
        text = path.read_text(encoding='utf-8')
        lines = text.split('\n')
        words.update(re.findall(r'\bextension ([\w.]+): NXOwnError\b', text))
        inside = []
        for n, line in enumerate(lines):
            code = line.strip()
            if code.startswith('//'):
                continue
            kind = re.search(r'\b(?:struct|enum|class) (\w+)[^{]*:[^{]*\b(?:Localized)?Error\b[^{]*\{', code)
            if kind:
                if 'NXOwnError' in code:
                    words.add(kind[1])
                kinds.setdefault(kind[1], (name, n + 1, code))
            if path.name == 'Problem.swift':
                continue
            if 'localizedDescription' in code and 'UTType(' not in code \
                    and not any(path.name == f and t in code for f, t in WORDS_THAT_GO_ON):
                found.append((name, n + 1, "an error's words without NXProblem", code))
            if re.search(r'\bcatch\b[^{]*\{', code):
                body = block(lines, n)
                if SCREEN.search(body) and 'NXProblem.' not in body and not re.search(r'^\s*throw\b', body, re.M):
                    found.append((name, n + 1, 'a catch with words of its own and without NXProblem', code))
    last = {w.split('.')[-1] for w in words}
    for kind, (name, n, code) in kinds.items():
        if kind not in last:
            found.append((name, n, 'a kind of error without its word (NXOwnError)', code))
    return found


def main():
    found = window(ROOT) + app(ROOT)
    for file, line, what, code in found:
        print(f'{file}:{line}: {what}: {code[:140]}')
    if found:
        print(f'{len(found)} places show an error and write nothing.')
        return 1
    print('Every error on the screen has its line in the log.')
    return 0


if __name__ == '__main__':
    sys.exit(main())
