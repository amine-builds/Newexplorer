#!/usr/bin/env python3
"""Build 85: no private function or value of the app is left without a user.

    python3 Scripts/check_unused.py [repository]

When a page was rebuilt, the function that opens what was chosen on it stayed in `App/Browser.swift`, and nobody called it any more. The app
still compiled, and the button did nothing. Swift gives no warning for that, so this script looks at each file of its own: what is private
there can only be used there. Exits 0 when each has a user, 1 with one line for each that has none.
"""
from pathlib import Path
import re
import sys

ROOT = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
WORDS = r'(?:static|nonisolated|mutating|final|weak|lazy|class|@\w+(?:\([^)]*\))?)\s+'
# Swift itself uses them.
OF_SWIFT = {'CodingKeys', 'body', 'id'}


def code(text):
    text = re.sub(r'/\*.*?\*/', lambda m: '\n' * m[0].count('\n'), text, flags=re.S)
    return re.sub(r'(?<!:)//[^\n]*', '', text)


def unused(text):
    """Name and line of each private declaration whose name stands nowhere else in the file."""
    text, found = code(text), []
    for m in re.finditer(r'\b(?:private|fileprivate)\s+(?:' + WORDS + r')*(func|var|let|struct|class|enum)\s+`?(\w+)', text):
        kind, name = m.groups()
        if name in OF_SWIFT:
            continue
        declared = len(re.findall(r'\b(?:func|var|let|struct|class|enum|case)\s+`?' + name + r'\b', text))
        used = len(re.findall(r'\b' + name + r'\b', text)) - declared
        if kind == 'func' and used:
            # A word like it, a label or a value of another type, isn't a call: it is followed by its arguments, or it is given on.
            used = len(re.findall(r'(?<!func )\b' + name + r'\s*(?:<[^>\n]*>)?\s*[({]', text)) \
                + len(re.findall(r'[:(,=?]\s*(?:self\.|Self\.)?' + name + r'\s*[),\n]', text))
        if used <= 0:
            found.append((name, text[:m.start()].count('\n') + 1))
    return found


def main():
    left = [(p.name, *one) for p in sorted((ROOT / 'App').glob('*.swift')) for one in unused(p.read_text(encoding='utf-8'))]
    for file, name, line in left:
        print(f'App/{file}:{line}: nobody uses {name}')
    if not left:
        print('Each private function and value of the app has a user.')
    return 1 if left else 0


if __name__ == '__main__':
    sys.exit(main())
