#!/bin/bash
# Records the pane switch of each measured app on an iPhone with iOS 27.2 in the simulator (.github/workflows/pane-switch.yml):
#   bash Scripts/pane_switch_record.sh <apps> <videos>
# <apps> holds one folder per build, pane-app-<name>, with app.tar and ways.txt (from Scripts/pane_switch_probe.py).
# The builds before this one are recorded as they are; this one ("now") in every way it can try.
set -euo pipefail
apps=$1
videos=$2
bundle=com.example.newexplorer
work=$(mktemp -d)
mkdir -p "$videos"

cat > "$work/device.py" <<'PY'
import json, subprocess
def simctl(*words):
    return json.loads(subprocess.run(["xcrun", "simctl", *words, "-j"], capture_output=True, text=True, check=True).stdout)
runtimes = [r for r in simctl("list", "runtimes")["runtimes"] if r["isAvailable"] and r["version"].startswith("27.2") and "iOS" in r["identifier"]]
for name in ["iPhone 17 Pro Max", "iPhone 18 Pro Max", "iPhone 18 Pro", "iPhone 17"]:
    for runtime in runtimes:
        for kind in runtime.get("supportedDeviceTypes", []):
            if kind["name"] == name:
                made = subprocess.run(["xcrun", "simctl", "create", "Pane switch", kind["identifier"], runtime["identifier"]],
                                      capture_output=True, text=True)
                if made.returncode == 0:
                    print(made.stdout.strip())
                    raise SystemExit
raise SystemExit("No iPhone with iOS 27.2 in this simulator.")
PY
id=$(python3 "$work/device.py")
xcrun simctl boot "$id"
xcrun simctl bootstatus "$id" -b
xcrun simctl status_bar "$id" override --time 9:41 --batteryState charged --batteryLevel 100
xcrun simctl list devices booted

# About 170 files and folders in each pane, with different names, as on a phone in use.
seed() {
  python3 - "$1" <<'PY'
import pathlib, sys
root = pathlib.Path(sys.argv[1])
for folder, word in [(root, "Report"), (root / "Second", "Holiday")]:
    folder.mkdir(parents=True, exist_ok=True)
    for n in range(1, 21):
        (folder / f"{word} folder {n:02}").mkdir(exist_ok=True)
    for n in range(1, 151):
        kind = ["txt", "zip", "pdf", "stl", "mp4"][n % 5]
        (folder / f"{word} number {n:03} of the list.{kind}").write_bytes(b"x" * (1000 * n))
PY
}

# record <name> <way> <video>: one start of the installed app, filmed until the probe says it has finished.
record() {
  local data film
  data=$(xcrun simctl get_app_container "$id" "$bundle" data)
  rm -f "$data/tmp/pane-probe-done"
  xcrun simctl terminate "$id" "$bundle" 2>/dev/null || true
  # In a group of its own (set -m): a background program of a script would otherwise ignore the Ctrl-C that ends the film.
  set -m
  xcrun simctl io "$id" recordVideo --codec=h264 --force "$3" > "$work/film.log" 2>&1 &
  film=$!
  set +m
  for _ in $(seq 1 60); do grep -q "Recording started" "$work/film.log" && break; sleep 0.5; done
  xcrun simctl launch "$id" "$bundle" -NXPaneProbe "$2" > /dev/null
  for _ in $(seq 1 180); do [ -f "$data/tmp/pane-probe-done" ] && break; sleep 0.5; done
  [ -f "$data/tmp/pane-probe-done" ] || echo "::warning::$1 $2: the probe did not finish in 90 seconds"
  kill -INT "$film"
  for _ in $(seq 1 40); do kill -0 "$film" 2>/dev/null || break; sleep 0.5; done
  kill -KILL "$film" 2>/dev/null || true
  wait "$film" 2>/dev/null || true
  xcrun simctl terminate "$id" "$bundle" 2>/dev/null || true
  echo "$1 $2: $(stat -f %z "$3") bytes"
}

warm=yes
for folder in "$apps"/pane-app-*; do
  name=${folder##*/pane-app-}
  rm -rf "$work/app" && mkdir "$work/app"
  tar -C "$work/app" -xf "$folder/app.tar"
  xcrun simctl uninstall "$id" "$bundle" 2>/dev/null || true
  xcrun simctl install "$id" "$work/app/Newexplorer.app"
  seed "$(xcrun simctl get_app_container "$id" "$bundle" data)/Documents"
  if [ "$warm" = yes ]; then
    # A phone that has just started is busy with itself; the first film is thrown away.
    sleep 60
    record "$name" shipped "$work/warm-up.mp4"
    warm=no
  fi
  ways=shipped
  [ "$name" = now ] && ways=$(cat "$folder/ways.txt")
  for way in $ways; do record "$name" "$way" "$videos/$name-$way.mp4"; done
done
xcrun simctl shutdown "$id"
