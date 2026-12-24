#!/bin/bash
# Give the simulator a second app with a Files-visible Documents folder.
set -eu
source_app="$1"
device="$2"
fixture="$RUNNER_TEMP/PickerFixture.app"
bundle="com.example.newexplorer-picker-fixture"
cp -R "$source_app" "$fixture"
# The copy only needs a Documents folder; its Live Activity extension would keep the app ID and fail the install.
rm -rf "$fixture/PlugIns"
plist="$fixture/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $bundle" "$plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName Folder Test Source" "$plist"
codesign --force --sign - "$fixture"
xcrun simctl bootstatus "$device" -b
xcrun simctl install "$device" "$fixture"
container=$(xcrun simctl get_app_container "$device" "$bundle" data)
mkdir -p "$container/Documents/Downloads"
echo "picker round trip" > "$container/Documents/Downloads/inside.txt"
echo "top-level file" > "$container/Documents/root-file.txt"

# Two known photos for the viewer test.
photos_dir="$RUNNER_TEMP/nx-photos"
mkdir -p "$photos_dir"
python3 - "$photos_dir" <<'PNG'
import os, struct, sys, zlib
def png(path, width, height, colour):
    rows = b"".join(b"\x00" + bytes(colour) * width for _ in range(height))
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
    data = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")
    open(path, "wb").write(data)
png(os.path.join(sys.argv[1], "nx-photo.png"), 96, 64, [30, 160, 170])
png(os.path.join(sys.argv[1], "nx-photo-2.png"), 64, 48, [230, 120, 40])
PNG
xcrun simctl addmedia "$device" "$photos_dir/nx-photo.png" "$photos_dir/nx-photo-2.png"

# Build 76 review (B76-16): two fixed PNG files in NewExplorer's own App files for the viewer, Info, ZIP and
# selection test, so it never waits on Photos. Installing the built app first gives it its data folder; the
# test run installs the same build over it and keeps the data.
# Build 76 CI fix: the folder's name starts with a dot, so it is hidden and App files still looks empty on
# first launch, as the empty-pane test expects. The viewer test turns on Show hidden files to open it.
xcrun simctl install "$device" "$source_app"
app_data=$(xcrun simctl get_app_container "$device" com.example.newexplorer data)
mkdir -p "$app_data/Documents/.nx-viewer-fixture"
cp "$photos_dir/nx-photo.png" "$app_data/Documents/.nx-viewer-fixture/nx-view-1.png"
cp "$photos_dir/nx-photo-2.png" "$app_data/Documents/.nx-viewer-fixture/nx-view-2.png"

# Two folders with a file of the same name, also in a hidden folder, for the tests of the questions.
mkdir -p "$app_data/Documents/.nx-question-fixture/Here" "$app_data/Documents/.nx-question-fixture/There"
echo "the file to copy" > "$app_data/Documents/.nx-question-fixture/Here/note.txt"
echo "the file that was there" > "$app_data/Documents/.nx-question-fixture/There/note.txt"

# Five small text files, also in a hidden folder, for the test of the menu and the swipe buttons of the rows.
mkdir -p "$app_data/Documents/.nx-slide-fixture"
for name in alpha bravo charlie delta echo; do echo "$name" > "$app_data/Documents/.nx-slide-fixture/$name.txt"; done

# 40 folders, one of them with 60 files, also in a hidden folder, for the tests of where a list starts and stays.
for number in $(seq -w 0 39); do mkdir -p "$app_data/Documents/.nx-list-fixture/folder-$number"; done
for number in $(seq -w 0 59); do echo "$number" > "$app_data/Documents/.nx-list-fixture/folder-33/in-$number.txt"; done
