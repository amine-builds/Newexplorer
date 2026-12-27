#!/usr/bin/env python3
"""Build 76 (B76-01): every place that states the app version must agree.

The version is 2.0.NN and the build number is NN (Amine's rule: the version ends
with the build number). Companion/Cargo.toml is the reference; every other file
listed here must say the same thing. Run from the repository root:

    python3 Scripts/check_version.py

Exits 0 when everything matches, 1 with one line per mismatch otherwise.
"""
from pathlib import Path
import json
import re
import sys

ROOT = Path(__file__).resolve().parent.parent


def read(rel):
    return (ROOT / rel).read_text(encoding="utf-8")


def one(rel, pattern, flags=re.M):
    found = re.findall(pattern, read(rel), flags)
    return found


def main():
    ref = one("Companion/Cargo.toml", r'^version\s*=\s*"(2\.0\.(\d+))"')
    if len(ref) != 1:
        print("Companion/Cargo.toml: no single package version")
        return 1
    version, build = ref[0]
    problems = []

    def expect(rel, values, what):
        if not values:
            problems.append(f"{rel}: {what} not found")
        for v in values:
            if v != (version if what != "build number" else build):
                problems.append(f"{rel}: {what} is {v!r}, expected {version if what != 'build number' else build!r}")

    expect("Windows/Desktop/Cargo.toml", [v for v, _ in one("Windows/Desktop/Cargo.toml", r'^version\s*=\s*"(2\.0\.(\d+))"')], "version")
    expect("Windows/Desktop/tauri.conf.json", [json.loads(read("Windows/Desktop/tauri.conf.json")).get("version", "")], "version")
    expect("Windows/installer/NewExplorerCompanion.iss", one("Windows/installer/NewExplorerCompanion.iss", r'^#define AppVersion "([^"]+)"'), "version")
    expect("Scripts/generate_project.py", one("Scripts/generate_project.py", r"marketing_version = '([^']+)'"), "version")
    expect("Scripts/generate_project.py", one("Scripts/generate_project.py", r"build_number = '([^']+)'"), "build number")
    expect("Scripts/package_ipa.py", one("Scripts/package_ipa.py", r'info\["CFBundleShortVersionString"\] == "([^"]+)"'), "version")
    expect("Scripts/package_ipa.py", one("Scripts/package_ipa.py", r'info\["CFBundleVersion"\] == "([^"]+)"'), "build number")
    # Review B76-01 (Neon's Pass-1 note): the lockfiles' own package entries and the iPhone's fallback
    # version for the cable greeting. (The "2.0.76 or later" minimums for pairing are a floor, not this field.)
    expect("Companion/Cargo.lock", one("Companion/Cargo.lock", r'^name = "newexplorer-companion"\nversion = "([^"]+)"'), "version")
    expect("Windows/Desktop/Cargo.lock", one("Windows/Desktop/Cargo.lock", r'^name = "newexplorer-companion-desktop"\nversion = "([^"]+)"'), "version")
    expect("App/USBBridge.swift", one("App/USBBridge.swift", r'"CFBundleShortVersionString"\) as\? String \?\? "(2\.0\.\d+)"'), "version")
    # Artifact names in the simulator workflow carry the version.
    expect(".github/workflows/simulator.yml", one(".github/workflows/simulator.yml", r"v(2\.0\.\d+)"), "version")
    workflow = read(".github/workflows/simulator.yml")
    release = read(".github/workflows/release-assets.yml")
    code = "${{ env.NX_BUILD_SUFFIX }}"
    for name, count in [(f"newexplorer-companion-v{version}.{code}-windows-x86_64", 2),
                        (f"newexplorer-companion-v{version}.$NX_BUILD_SUFFIX-windows-x86_64", 1),
                        (f"NewExplorer-v{version}.{code}-unsigned.ipa", 1),
                        (f"NewExplorer-v{version}.$commit-unsigned.ipa", 1),
                        (f"NewExplorer-Companion-Setup-v{version}.{code}", 1)]:
        if workflow.count(name) != count:
            problems.append(f"simulator.yml: unexpected build name or count for {name}")
    for pattern in ("NewExplorer-v$dots[.]$NX_BUILD_SUFFIX-unsigned[.]ipa",
                    "NewExplorer-Companion-Setup-v$dots[.]$NX_BUILD_SUFFIX"):
        if pattern not in release:
            problems.append(f"release-assets.yml: missing {pattern}")
    # The newest CHANGELOG entry and the newest README history row.
    head = one("CHANGELOG.md", r"^### (2\.0\.\d+) \(build (\d+)\)")
    if not head:
        problems.append("CHANGELOG.md: no version heading")
    else:
        if head[0] != (version, build):
            problems.append(f"CHANGELOG.md: newest entry is {head[0][0]} (build {head[0][1]}), expected {version} (build {build})")
    rows = one("README.md", r"^\| \[(2\.0\.\d+)\]\(CHANGELOG\.md#")
    if not rows:
        problems.append("README.md: no version history row")
    elif rows[0] != version:
        problems.append(f"README.md: newest history row is {rows[0]}, expected {version}")

    for p in problems:
        print(p)
    if problems:
        return 1
    print(f"Version {version} (build {build}) matches in every checked file.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
