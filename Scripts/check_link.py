#!/usr/bin/env python3
"""Build 84: the way to a PC (cable, Wi-Fi, later Away) is said once, by whoever opens the session, and nothing works
it out from an address. This turns red when a new place in the app asks the address, or when another place than USB
Cable Mode's own entrance says that it is the cable. Run from the repository root:

    python3 Scripts/check_link.py

Exits 0 when everything is fine, 1 with one line per problem otherwise.
"""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parent.parent

# Code that asks whether an address is this iPhone itself.
ASKS = re.compile(r'isLoopback|[=!]= *"(?:127\.|localhost"|::1")|"(?:127\.[^"]*|localhost|::1)" *[=!]='
                  r'|(?:hasPrefix|contains)\("(?:127\.|localhost)|IPv[46]Address\.loopback')
# The places that may ask, because their question isn't the way: the file, the words in the line, and the question.
MAY_ASK = [
    ("App/WebDAVBackend.swift", "static func isLoopbackHost(_ host: String?) -> Bool {", "the question itself"),
    ("App/WebDAVBackend.swift", 'if host == "localhost" || host == "::1" { return true }', "the question itself"),
    ("App/WebDAVBackend.swift", 'url.scheme?.lowercased() == "http" && !isLoopbackHost(url.host)', "encryption: these bytes never leave the iPhone"),
    ("App/CompanionTrust.swift", "!WebDAVSession.isLoopbackHost(host), let port = comps.port else { continue }", "a new address for a saved PC in the network"),
    ("App/PhoneWiFiLink.swift", 'if target.plainLoopbackForTests, target.host == "127.0.0.1" {', "a made-up PC of the tests"),
]
# The one place that opens a session over the cable.
CABLE = ("App/USBBridge.swift", "func makeUSBWebDAVSession(")


def code(text):
    """The lines without their comments. A `//` in a text (an address) stays."""
    out = []
    for line in text.split("\n"):
        end = None
        for m in re.finditer(r"//", line):
            if line[:m.start()].count('"') % 2 == 0:
                end = m.start()
                break
        out.append(line if end is None else line[:end])
    return out


def call(lines, at, start):
    """The words of a call from its opening bracket to the closing one, also over several lines."""
    depth, words = 0, ""
    for line in [lines[at][start:]] + lines[at + 1:at + 12]:
        for c in line:
            words += c
            depth += (c == "(") - (c == ")")
            if depth == 0 and c == ")":
                return words
        words += " "
    return words


def main():
    problems = []
    left = list(MAY_ASK)
    over_cable = 0
    for path in sorted((ROOT / "App").glob("*.swift")) + sorted((ROOT / "Tests").glob("*.swift")):
        rel = path.relative_to(ROOT).as_posix()
        in_app = rel.startswith("App/")
        lines = code(path.read_text(encoding="utf-8"))
        function = ""
        for i, line in enumerate(lines):
            where = f"{rel}:{i + 1}"
            if m := re.search(r"\bfunc \w+\(", line):
                function = m.group(0)
            if in_app and ASKS.search(line):
                allowed = next((a for a in left if a[0] == rel and a[1] in line), None)
                if allowed:
                    left.remove(allowed)
                else:
                    problems.append(f"{where}: asks the address. The way of a session is `link` or `activeLink`")
            if in_app and re.search(r"\blink: *(?:CompanionLink)?\.usb\b", line):
                if (rel, function) == CABLE:
                    over_cable += 1
                else:
                    problems.append(f"{where}: only {CABLE[1]}…) opens a session over the cable")
            for m in re.finditer(r"\bWebDAVSession\.connect\(", line):
                if not re.search(r"\blink:", call(lines, i, m.end() - 1)):
                    problems.append(f"{where}: this session doesn't say which way it is (link:)")
    backend = "\n".join(code((ROOT / "App/WebDAVBackend.swift").read_text(encoding="utf-8")))
    if not re.search(r"static func connect\(url rawURL: String, link: CompanionLink,", backend):
        problems.append("App/WebDAVBackend.swift: connect(url:link:…) has to ask for the way, without a default value")
    if not re.search(r"^    let link: CompanionLink$", backend, re.M):
        problems.append("App/WebDAVBackend.swift: a session's way is set once (let link: CompanionLink)")
    if over_cable != 1:
        problems.append(f"{CABLE[0]}: {CABLE[1]}…) says link: .usb {over_cable} times, expected once")
    for rel, words, why in left:
        problems.append(f"{rel}: this place is gone, so take it out of the list in Scripts/check_link.py ({why}): {words}")
    for p in problems:
        print(p)
    print("every way is said by whoever opens the session" if not problems else f"{len(problems)} problem(s)")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
