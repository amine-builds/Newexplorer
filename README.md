# <img src="docs/media/icon.png" width="44" alt=""> NewExplorer

**NewExplorer for iPhone** and **NewExplorer Companion for Windows** are independent dual-pane file managers. On iPhone, view SCAD, STEP, STP, IGES, IGS, STL, OBJ, 3MF, DXF and G-code, and browse ZIP, RAR, 7Z, TAR, TGZ, TAR.GZ and ISO archives. On Windows, work across drives in two panes or tabs, open the same files in built-in viewers and see 3D models, drawings and toolpaths. Pair the apps for Wi-Fi or USB transfers.

[Website](https://amine-builds.github.io/Newexplorer/) · [Supported files and limits](#supported-files-and-limits) · [Installation](#installation) · [User guide](#usage) · [Technical documentation](#technical-documentation)

## Downloads

**[Version 2.0.71 · Prerelease · December 2026](https://github.com/amine-builds/Newexplorer/releases/tag/v2.0.71)**

| Application | Version | Download | Requirements |
| --- | --- | --- | --- |
| NewExplorer for iPhone | 2.0.71 | [**↓ Unsigned IPA**](https://github.com/amine-builds/Newexplorer/releases/download/v2.0.71/NewExplorer-v2.0.71-unsigned.ipa) | iOS 18+ and [signing](#signing-and-the-bundle-id) |
| NewExplorer Companion for Windows | 2.0.71 | [**↓ Windows setup EXE**](https://github.com/amine-builds/Newexplorer/releases/download/v2.0.71/NewExplorer-Companion-v2.0.71-Setup.exe) | x64-compatible Windows 10 version 1809 or later |

[SHA-256 checksums](https://github.com/amine-builds/Newexplorer/releases/download/v2.0.71/SHA256SUMS.txt) · [All releases](https://github.com/amine-builds/Newexplorer/releases)

> **Before signing the IPA** — Keep the same bundle ID for updates and make sure your profile covers it. The app may open and show its own files even when some Files selections fail. [Check signing and folder access](#signing-and-the-bundle-id).

## What’s new in 2.0.71

Version 2.0.71 brings together builds 57 to 70.

- **iPhone** — A new frosted-glass look with a background you choose, **Trust this PC** (no PIN, the Wi-Fi link starts by itself), simpler connections and settings, 2 to 6 tiles per row, search that finds words in pictures, and a section cut through one selected part with solid cut faces.
- **Windows Companion** — Now a full explorer: a built-in viewer (pictures, video, music, PDF, Markdown, text), archives as folders (ZIP, 7Z, RAR, TAR, TGZ, ISO), a 3D view for STL, OBJ, 3MF, STEP and IGES with Measure, Section cut and Parts, OpenSCAD with the Customizer and export, G-code and DXF viewers, a 3MF Print panel, Sort by, compare folders, find duplicates and a Compact layout.

## Screenshots

| iPhone · Files and Photos | Windows Companion · This PC |
| :---: | :---: |
| <img src="docs/media/iphone.webp" alt="Two iPhone panes with Files locations and photo albums" width="185"> | <img src="docs/media/thispc.webp" alt="Two folders open in the Windows desktop app" width="575"> |

[More screenshots](https://amine-builds.github.io/Newexplorer/#screenshots) · Windows pictures are from the installed 2.0.71 app with demo data; the iPhone picture is from an earlier build.

## Version history

| Build | Highlights |
| --- | --- |
| [2.0.76](CHANGELOG.md#2076-build-76) | Paired test build, pushed for CI, not merged. Settings > Testing on both apps (logs, benchmarks with throwaway checked files, Auto optimize, Advanced piece size and connections, Restore Build 75 defaults), a clearer connection icon with details, trust that needs Approve on both sides, and fuller benchmark records. Review fixes: a share key for each trusted iPhone, other WebDAV apps off by default, short IDs for same-named devices, safer Apply and Auto optimize. Local PNG and JPEG stills use the photo pager in folders with neighbouring files when supported. Problem, cause and fix for each review finding and CI fix are in [HANDOVER.md](HANDOVER.md). |
| [2.0.75](CHANGELOG.md#2075-build-75) | Paired test build, held for review. Resumable copies both ways, cable first with Wi-Fi fallback, faster large copies, quick Cancel, streamed remote video and music, progressive photos, screen kept awake only while copying, phases and notifications, a new connection icon (broken chain when nothing is connected), diagnostics from each pane menu, a benchmark script. Neon's 23 pre-push review fixes on top, then CI fixes after the push. |
| [2.0.74](CHANGELOG.md#2074-build-74) | Paired test build. Crash recovery for interrupted file operations, one menu for several selected files, a connection indicator for USB, Wi-Fi, SMB and SFTP, one diagnostics report from both apps, remote edits that never overwrite a changed file, checked Send to iPhone and safer photo retries. Review fixes: recorded replaces on every route, checked final replies, content checks before remote saves, full photo range checks. |
| [2.0.73](CHANGELOG.md#2073-build-73) | Paired test build. If a PC file changes while Replace is open on iPhone, the transfer can stop and keep the source. |
| [2.0.72](CHANGELOG.md#2072-build-72) | Development build for both apps. Safer transfers, archive checks and diagnostic export. |
| [2.0.71](CHANGELOG.md#2071-version-2071) | Version 2.0.71: builds 57 to 70 merged into `main` and published as one release |
| [1.0.70](CHANGELOG.md#1070-build-70) | Windows: globe turns freely like the iPhone's, Compact layout with a Normal/Compact button, 3MF Print panel (printer, plates, bed with 1 cm grid, colors, settings, time and weight when sliced) |
| [1.0.69](CHANGELOG.md#1069-build-69) | Windows: G-code viewer (layers, travel, summary, Code, plates of sliced 3MF) and DXF viewer (sheets, layers, measure, pictures, text, 3D) |
| [1.0.68](CHANGELOG.md#1068-build-68) | Both apps: cut only the selected part, filled cut faces with holes left open, Measure on a cut model. Windows: globe no longer jumps while dragging |
| [1.0.67](CHANGELOG.md#1067-build-67) | Windows: 3D globe like the iPhone's, iPhone-style icons and thumbnails (pictures, PDF, 3D), ISO opens inside the app, app logo, whole iPhone photos with retry and logging, Open log folder |
| [1.0.66](CHANGELOG.md#1066-build-66) | Windows 3D view: OpenSCAD files with the Customizer and presets, Save values, code and console, export to STEP, STP and STL |
| [1.0.65](CHANGELOG.md#1065-build-65) | Windows 3D view: measure (Point, Face, Circle, Edge), section cut, camera views, parts list with hide and isolate |
| [1.0.64](CHANGELOG.md#1064-build-64) | Windows: 3D view for STL, OBJ, 3MF, STEP and IGES (turn, move, zoom, Fit, edges, size) |
| [1.0.63](CHANGELOG.md#1063-build-63) | Fixes: engine no longer stops and restarts itself, This PC works without the iPhone, still rows, viewer Close, single click option, Shift and box selection, iPhone keyboard closes |
| [1.0.62](CHANGELOG.md#1062-build-62) | Windows: viewer for pictures, video, sound, PDF, Markdown and text; ZIP, 7Z, RAR and TAR open like folders; ISO; compare folders; find duplicates |
| [1.0.61](CHANGELOG.md#1061-build-61) | Grid size on iPhone and Windows, Sort by on Windows, text in pictures search, clearer search box, iPhone PNG thumbnails |
| [1.0.60](CHANGELOG.md#1060-build-60) | Windows: grid tiles show their names, readable drive and tab titles, Settings ordered Connections, Appearance, Sounds, About |
| [1.0.59](CHANGELOG.md#1059-build-59) | New look: edge-to-edge glass panes and bars with no gaps, a background picker (sample, plain or your own photo), the Companion's blue |
| [1.0.58](CHANGELOG.md#1058-build-58) | Trust this PC (no PIN, Wi-Fi link starts by itself), one PC section in the menu, fewer settings, frozen transfer pieces retried in seconds |
| [1.0.57](CHANGELOG.md#1057-build-57) | Companion installs in Program Files, Wi-Fi shared-folder status, iPhone updates with an administrator prompt |
| [1.0.56](CHANGELOG.md#1056-build-56) | Connection status, 3D thumbnails, PIN handling and Windows transfer progress |
| [1.0.55](CHANGELOG.md#1055-build-55) | New Tauri desktop window, appearance and sound settings, WebView2 setup |
| [1.0.54](CHANGELOG.md#1054-build-54) | Two-pane Windows file browsing, ZIP operations and checksums |

[Full version history](CHANGELOG.md)

## Features

- **Two independent panes or tabs** for local files, iCloud Drive, Photos and shared folders.
- **Network access** over SMB, SFTP and WebDAV, plus Wi-Fi and USB transfers with Windows Companion.
- **File tools** for searching, renaming, comparing folders, checking hashes and finding duplicates.
- **iPhone viewers** for archives, CAD drawings, 3D models, toolpaths, Markdown and code. See [supported operations](#locations).
- **Windows Companion** — Open **This PC** to browse drives in two panes or tabs, search subfolders, copy or move files, open files in the built-in viewers, browse archives, view 3D models, compare folders, find duplicates and check file hashes.

### Supported files and limits

**Copying and previewing are separate operations.** You can copy a file that has no built-in viewer, provided you can read the source and write to the destination. For example, you can transfer a DWG drawing even though the iPhone drawing viewer cannot display it.

#### iPhone

| Type | Formats | What to expect in 2.0.71 |
| --- | --- | --- |
| [Archives](#archives) | ZIP, 7Z, RAR, TAR, TGZ, TAR.GZ, ISO | Browse read-only and extract. Create ZIP. Password extraction for ZIP and 7Z. No encrypted or multipart RAR, and no RAR creation. |
| [3D models](#3d-models) | STL, OBJ, 3MF, STEP/STP, IGES/IGS | 500 MB input limit for STL, OBJ and 3MF. 200 MB for STEP and IGES. Large models may need coarser meshes. Keep OBJ materials and textures alongside the file. IGES colors are ignored. |
| OpenSCAD | SCAD | Preview, edit parameters and export STL, STEP or STP. The source limit is 10 MiB. Some OpenSCAD features are unsupported. |
| [Drawings](#dxf-drawings) | Text and binary DXF | 2D and 3D views. No DWG, DXF 3D solids or multileaders. In 3D, only the first 2,000 fills and 1,000 text items are shown. |
| Toolpaths | GCODE, GCO, G, NC, CNC, TAP, MPF, sliced .gcode.3mf | Preview print layers. For G-code over 10 MiB, the Code tab shows the first 2 MiB. Sliced 3MF opens by plate when supported. |
| Markdown | MD, MARKDOWN, MDOWN, MKD, MKDN | Rendered preview and source. Text loading is limited to 10 MiB. |
| Text, data and code | TXT, LOG, CSV, TSV, JSON, XML, INI, YAML, TOML, Swift, Python, JavaScript and more | View and edit supported text up to 10 MiB when writable. HTML, HTM and SVG can also be edited as source. |
| Documents and images | For example PDF, RTF, DOCX, XLSX, PPTX, Pages, Numbers, Keynote, JPEG, PNG and HEIC | System Quick Look handles compatible files. The available previews depend on iOS and the individual file. |
| Media and Photos | For example MOV, MP4, M4A and MP3 | Playback depends on the codec and iOS. Photos access follows the library permission you grant. Only pictures and videos can be pasted into Photos. |

<details>
<summary>Full list of explicitly recognized plain-text extensions and filenames</summary>

- Documents and markup — `txt text md markdown mdown mkd mkdn rst log`
- Settings and data — `cfg conf config ini toml yaml yml env properties json jsonl ndjson geojson xml plist csv tsv`
- Toolpaths — `gcode gco g nc cnc tap mpf`
- Scripts and code — `sql sh bash zsh fish ps1 bat cmd py js mjs cjs ts tsx jsx swift c h cpp hpp cc cxx m mm rs go java kt kts rb php lua pl r css scss less cmake gradle podspec`
- Filenames — `Makefile Dockerfile README LICENSE COPYING AUTHORS CHANGELOG .gitignore .gitattributes .editorconfig .clang-format .env`

NewExplorer also checks the file type reported by iOS. A recognized extension alone cannot guarantee that a file contains decodable text. See [TextFile.swift](App/TextFile.swift).

</details>

#### Windows Companion

| Type | Formats | What to expect in 2.0.71 |
| --- | --- | --- |
| Local files | Any | Two panes or tabs, list or grid (2 to 8 tiles per row), Sort by, search with **Text in pictures**, copy, move, rename, hashes, **Compare with** and **Find duplicate files**. Normal or Compact layout. |
| Viewer | Pictures, video, music, PDF, Markdown, text and code | Opens inside the app. Pictures zoom and pan, ← → go to the next file, Ctrl+F finds words in text. Office files and others open with **Open with Windows**. |
| Archives | ZIP, 7Z, RAR, TAR, TGZ, ISO | Open like a folder (read-only) and extract. Password for ZIP and 7Z. ISO files open inside the app; UDF-only discs are opened by Windows. **Compress to ZIP** creates ZIP files. |
| 3D models | STL, OBJ, 3MF, STEP/STP, IGES/IGS | 3D view with Measure, Section cut, Views, Parts and the X/Y/Z globe. 3MF files have a **Print** panel: printer, plates, the bed with a 1 cm grid, filaments, print settings, and time and weight for sliced plates. |
| OpenSCAD | SCAD | 3D view with the Customizer and presets, Code and Console, and export to STL, STEP or STP. |
| Toolpaths | GCODE, GCO, G, NC, CNC, TAP, MPF, sliced .gcode.3mf | Layers with travel moves, the slicer's summary and a Code tab (first 2 MB). Sliced 3MF opens by plate. |
| Drawings | Text and binary DXF | Sheets and layouts, layers, Measure, pictures, text and a 3D view. No DWG or 3D solids. |
| **iPhone Files** and **Photos** when paired | Pictures and videos | Browse, preview and save to the PC. Photos are downloaded whole, picking up where they stopped. |

## Installation

### iPhone

1. Download the [unsigned IPA](#downloads). Check its SHA-256 hash before signing.
2. Use your own certificate and provisioning profile with a signer such as KravaSigner. Check that the signed bundle ID is covered by the profile. Sign the embedded AMSMB2 framework and Live Activity extension too.
3. Install the signed app. Open a folder in Files and confirm that you can reopen it after relaunching.

### Windows Companion

1. Download the [Windows setup program](#downloads) and compare its SHA-256 hash with the published checksum. This installer is unsigned.
2. Run setup and click **Yes** on the Windows administrator prompt. From 1.0.57 it installs the desktop window, the transfer engine and, if needed, WebView2 in `C:\Program Files\NewExplorer Companion`. An older copy installed for your account is removed. Your settings and shared folder stay in `%APPDATA%\NewExplorer`. Running setup again over an installed copy updates it and says from which version.
3. Open **This PC** to start managing local files. No phone or pairing is required.
4. **Optional iPhone connection** — For USB, install the Apple device driver via Apple Devices or iTunes. For Wi-Fi, use the pairing options on the Home page.

### Signing and the bundle ID

The IPA built here is unsigned. Sign it with your own certificate and provisioning profile, for example with a signing service such as KravaSigner, an on-device signer or Xcode. The signer must also sign the embedded `AMSMB2.framework`.

#### Why some files can open while others are missing

**App files** is NewExplorer’s own storage. It can still work when iOS does not deliver a file or folder selected through the Files picker. Photos and network shares use separate permissions. Opening the app or seeing its own files only confirms that part of the setup.

| What changed | Effect on access |
| --- | --- |
| Downloaded IPA filename, display name, version or build number alone | These are separate from the signed bundle ID. Renaming the IPA alone does not change file permissions. If your signer changes more than the name, check the resulting bundle ID. |
| Signed bundle ID | iOS treats a new ID as a different app. Do not expect the previous installation’s local data or saved folder grants to carry over. Back up important files before removing the original installation. |
| Signing profile or signing settings | An incompatible signature can prevent installation. Even if the app launches, test opening originals in Files and reopening saved folders. Use a bundle ID authorized by the profile. |
| Only the top of On My iPhone or iCloud Drive was granted | Use **Add app folders** for each additional folder that Files makes available. Granting the root does not unlock every app’s private storage. |
| Only some photos appear | Check the iOS Photos permission. Limited access exposes only the items you allowed. |

**What happened in my early builds** — In [0.2.2](https://github.com/amine-builds/Newexplorer/commit/83d3011), some open-in-place selections failed with Cocoa error 257. Tapping **Open** appeared to do nothing. I temporarily imported selected files as copies. In [0.3.0](https://github.com/amine-builds/Newexplorer/commit/488fc23), I matched the bundle ID to my KravaSigner profile and could open originals again. This was a partial access issue. A missing folder alone does not establish a signing problem.

#### Check the signing identity

For an explicit App ID, match the bundle ID exactly, including capitalization. In the provisioning profile’s `application-identifier`, the part after the App ID prefix and first dot is the bundle ID or allowed pattern. The source placeholder is `com.example.newexplorer`. Check what your signer actually installs. Keep the Live Activity extension’s identifier aligned with the app (`<bundle ID>.transferactivity`) and sign it with a compatible profile. See [Apple’s provisioning profile guide](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles).

#### How to get a working app

| Way | What to do | When it works |
|---|---|---|
| 1. Build with your App ID (recommended) | GitHub: add the repository secret `BUNDLE_ID` (steps below). Xcode: generate the project with your App ID, see [Xcode](#xcode). | When building from source with your own signing profile |
| 2. Let the signer change it | When signing, set the app's bundle ID to exactly the profile's App ID: same spelling, no extra suffix. | If your signer can change the bundle ID |
| 3. Use a wildcard profile | A profile whose App ID ends in `*`, such as `com.yourname.*`, can cover matching bundle IDs. Check the extension and required capabilities separately. | If you have a wildcard profile |

To add the `BUNDLE_ID` secret on GitHub:

1. Open your repository on github.com, then **Settings** › **Secrets and variables** › **Actions**.
2. Tap **New repository secret**.
3. Name: `BUNDLE_ID`. Secret: your App ID, such as `com.yourname.newexplorer`.
4. Tap **Add secret**. The next build on `main` uses it.

Without the secret, the build shows the warning "The BUNDLE_ID secret is not set" and the IPA keeps the placeholder. The secret doesn't appear in the code or in the build logs. The IPA itself always contains its bundle ID.

For updates, keep the same signing identity and bundle ID when possible. If a folder stops reopening, grant it again through Files and test after relaunch.

## Usage

Open the location menu in each pane and choose a source and destination. Select files, tap **Copy**, then tap **Paste here** in the other pane. For a PC connection, see [Wi-Fi and WebDAV](#webdav--fast-companion) or [USB and pairing](#wired-usb-c-mode-both-directions-zero-cli-on-windows).

### Two panes or tabs

- Two independent panes, each with its own location, folder, search, sort order and selection. They stack in portrait and sit side by side in landscape.
- **Tab mode**: the button next to the ⚙︎ gear shows one pane over the whole screen, with a Chrome-style tab for each pane at the bottom, labelled with its address. Both panes stay loaded, so each tab keeps its folder and scroll position. Tap the button again to see both panes. The app remembers the mode.
- On first launch both panes show **App files**. While it's empty, a pane lists the places it can open.

### Address bar and location menu

- Each pane shows its full address, for example `On My iPhone/Downloads/Documents`, `MSI/shared` or `Photos/Others`. Tap any part to go back to it. ↑ opens the parent folder.
- The bordered icon before the address opens the location menu:
  - At the top: **On My iPhone**, **iCloud Drive** and **Open Photos**. From 1.0.58 a **PC** section follows with your saved PCs, **PC Connection** and **Add a PC**, then **Other connections** with **Network share (SMB)**, **SFTP / SSH**, **WebDAV server** and their saved items.
  - Below a divider: **App files**, **Reopen** *(the pane's last Files folder)*, **Open a folder in this pane** and **Browse Files locations**.
  - Then your saved Windows shares, saved SFTP servers and saved WebDAV / Companion servers.

### Locations

| Location | What it shows |
|---|---|
| App files | NewExplorer's own Documents folder. It also appears in the Files app under On My iPhone › NewExplorer. |
| On My iPhone, iCloud Drive | One list: the items at the top level plus the app folders you added. |
| Files folder | Any folder opened with **Open a folder in this pane**, from any provider the Files app shows. |
| Selected files | Single files chosen with **Browse Files locations**, for this session. |
| Photos | The photo library in folders: All, Pictures, Videos, Screenshots, Others and your albums. |
| Windows share | A shared folder on a PC, Mac or NAS drive, over SMB. |
| SFTP server | A remote SSH/SFTP server browsed directly inside either pane (Password or SSH private key auth, Keychain saved servers, strict TOFU SHA-256 host-key verification before sending credentials). |
| WebDAV / Companion | Any standard RFC 4918 WebDAV server (Nextcloud, Synology, Caddy, Apache, rclone) or the portable zero-dependency Rust Windows `newexplorer-companion.exe` with auto-detected 4-stream parallel transfers, instant server-side search, folder measurement and server-side SHA-256. |
| Wired USB-C (`USB Cable Mode`) | Bidirectional USB-C transfer with Windows via Apple `usbmuxd` — browse/search/save iPhone Photos (by real albums) & Files from a zero-CLI Windows desktop companion, AND browse your Windows shared folder inside NewExplorer on iPhone over USB with Wi-Fi off. |
| Archive | A ZIP, 7z (including password-protected), RAR, TAR, TGZ or ISO file opened read-only like a folder. |

What you can do in each:

| Location | Copy from | Paste into | Cut (move) | Delete | New folder, Rename | Search subfolders | Thumbnails |
|---|:-:|:-:|:-:|:-:|:-:|:-:|:-:|
| App files, Files folder | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| On My iPhone, iCloud Drive | ✅ | ✅ ¹ | ✅ | ✅ ² | ✅ ¹ | ✅ | ✅ |
| Selected files | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ | ✅ |
| Photos | ✅ | ✅ ³ | ❌ | ✅ ⁴ | ❌ | ❌ | ✅ |
| Windows share | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ❌ |
| SFTP server | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ❌ |
| WebDAV / Companion | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ ⁶ |
| Archive | ✅ ⁵ | ❌ | ❌ | ❌ | ❌ | ✅ | ❌ |

1. Paste and New folder act on the top level. Inside an added app folder, the pane works like a Files folder.
2. Deletes the items stored at the top level. Added app folders are only removed from the list.
3. Images and videos only. Pasting into an album folder also adds them to that album.
4. iOS asks you to confirm. With iCloud Photos on, they're deleted on your other devices too.
5. Copy then Paste unpacks only the selected items.
6. NewExplorer Companion folders only: the PC makes the thumbnails. Other WebDAV servers show file icons.

### On My iPhone and iCloud Drive

- Choose **On My iPhone** or **iCloud Drive** in a pane's location menu. The first time, tap **Open the top of On My iPhone** (or iCloud Drive) and press **Open** at the top level in Files.
- iOS gives an app only the items stored directly at that top level. Each app's folder (in iCloud Drive, for example Pages) is a separate grant, so tap **Add app folders** and tick the ones you want, several at a time when the picker allows.
- Both panes share the list, and it stays after a relaunch. If iOS supplies only the name `Documents`, NewExplorer offers an optional friendly display name with a small contents preview. Long-press an added folder for **Rename in list** or **Remove from list**. The larger rename sheet changes only the saved shortcut name, not the folder or its permissions.
- iCloud files that aren't downloaded show a cloud icon and download when you open or copy them.

### Files folders and single files

- **Open a folder in this pane**: pick any folder in Files and confirm it with Open or Done. The pane browses it and can paste, rename and delete there. **Reopen** *(name)* in the location menu brings it back later.
- **Browse Files locations** shows the Files app's own listing, which helps when a provider returns an empty folder, and lets you choose single files to preview or copy. They appear as **Selected files**.
- Each provider decides what it returns. For example, picking the On My iPhone root as a folder doesn't include other apps' folders, which is why On My iPhone and iCloud Drive have their own combined lists.

### Photos

- Allow full or selected access the first time you open Photos. To change a selected-access choice later, use **Open Settings** in the empty Photos pane, or the Settings app.
- Photos opens to folders: **All**, **Pictures**, **Videos**, **Screenshots**, **Others**, then one folder per album with its Photos name.
  - **Pictures** holds camera shots: photos with a location, Live, HDR, Portrait, Panorama or burst photos, or photos in the camera's HEIC or RAW format.
  - **Others** holds every other image, such as saved or downloaded ones.
  - iOS doesn't tell apps which app saved an image, so Pictures and Others are a best guess. Neither includes screenshots.
- A folder loads 150 items at a time. **Show more photos** at the bottom adds the next 150 and keeps your place.
- The date order comes from Photos, so it's right for the whole folder. Sorting by Name or Kind, and searching, load the whole folder first.
- Copy and Send give one file as Photos shows it: the edited version when there is one, and the still image of a Live Photo. iCloud may need to download the original first.

### Windows shares

- **Network share (SMB)** (called **Connect to Windows** before 1.0.58) asks for the computer name or IP address, the shared folder name, a Windows username and its password. **Show shared folders** lists the computer's shares so you can pick one.
- If the computer doesn't answer within 5 seconds, you get an error instead of a long wait. **Cancel** works at any time, even while connecting.
- **Find devices** looks on the same Wi-Fi for computers that accept file sharing on port 445, and for Macs and NAS drives that announce it (Bonjour). It shows the PC's name when the PC gives it. A PC whose firewall blocks file sharing doesn't appear.
- Use the password of the Windows account that has access to the share. A Windows Hello PIN only signs you in on the PC and doesn't work here.
- Addresses show the PC's name, from Find devices or asked from a PC you connect to by IP address. The IP address appears only in Find devices.
- **Remember this share** adds the share to the location menus and the Windows sheet, and keeps its password in this iPhone's Keychain (this device only). Swipe left on a saved share to forget it and its password.
- Files on a share open in the viewer after downloading, and you can swipe through them.

### Viewer and Info

- Tap a file, photo or video to open it. Photos fit the screen and zoom with two fingers or a double tap. Videos play in the system player, plain-text, config, code and G-code files open in a built-in text viewer with Find, and other files open in Quick Look.
- G-code of any size opens in the G-code preview. For a file over 10 MB the preview covers the whole print and the **Code** tab shows its first 2 MB.
- For editable local text, config, G-code or HTML/SVG files up to 10 MB, tap the pencil button in the viewer (or long-press the row and choose **Edit text**) to edit and save atomically while preserving encoding and line endings.
- Swipe left or right for the next or previous file in the list, in the order shown. In the 3D view, use the ‹ › buttons instead.
- Swipe in from the left edge of the screen to go back to the folder, the same as **Close**.
- **Send to** *(the other pane's address)* copies the item there in one tap, the same as Copy and Paste. **Share** opens the share sheet.
- **ⓘ Info** shows the name, kind, size, dates, where the item is, and **SHA-256** and **MD5** checksums (calculated automatically up to 64 MB and on demand for larger files).
  - Photos add dimensions, camera, lens, focal length, aperture, shutter speed, ISO, date taken and location.
  - Videos add duration, resolution and frame rate.
  - For a folder (long-press, then **Info**), it shows the total size and how many files and folders it holds.

### DXF drawings

- Tap a `.dxf` file anywhere: on the iPhone, in a Files folder, on a Windows share or inside an archive. It opens in NewExplorer's drawing viewer, fitted to the screen.
- Pinch or double-tap to zoom, and drag to move around. Lines stay thin at every zoom, while dashes, text and pictures grow with the drawing. When it isn't zoomed, swipe to the next file as usual.
- The main drawing shows its size underneath, such as "120 × 80 mm", in the units the file names ("units" when it names none).
- The **2D | 3D** switch at the top right turns the main drawing around in 3D, with the same moves as [3D models](#3d-models). Layouts show in 2D.
- The sheet button at the top left switches between the main drawing (**Model**) and each layout. A layout's windows show the main drawing at their own scale, without the layers frozen in that window.
- Colors are the file's. The background is white in light mode and black in dark mode, and white lines in the drawing (color 7) show black on white.
- Pictures in a drawing are looked for by file name in the drawing's folder. When one isn't there, a frame with its name shows instead.
- DXF files in the lists show a small picture of the drawing, up to 20 MB per file.

| In the DXF | Shown |
|---|---|
| Lines, polylines (including curved segments and widths), circles, arcs, ellipses, splines, points, leaders | ✅ |
| Blocks, including arrays, attributes, dimensions and tables | ✅ |
| Text and multi-line text: plain text in the system font, with symbols such as Ø, ° and ± | ✅ |
| Hatches | ✅ solid and gradient ones filled, patterned ones as outlines |
| Layer and object colors, line types (dashes and dots) and line weights | ✅ hidden and frozen layers left out |
| Layouts with rectangular windows | ✅ |
| Meshes, polyface meshes and 3D faces | ✅ as outlines in 2D, as surfaces in 3D |
| Pictures | ⚠️ only when the picture file is in the same folder |
| Binary DXF files | ✅ |
| Line types with text or symbols inside them (like "GAS" lines) | ⚠️ drawn as solid lines |
| 3D drawings | ✅ turned around with the 2D \| 3D switch; in 3D, lines are thin and solid, and only the first 2,000 fills and 1,000 texts show |
| 3D solids, multileaders, DWG files | ❌ |

### 3D models

- Tap a `.stl`, `.obj`, `.3mf`, `.step`/`.stp`, `.iges`/`.igs` or `.scad` file anywhere: on the iPhone, in a Files folder, on a Windows share or inside an archive. It opens in NewExplorer's 3D view, fitted to the screen and seen from the front, a little from above.
- A 3MF file with the slicer's own picture (Bambu Studio, OrcaSlicer, PrusaSlicer) uses that picture as its thumbnail, however big the file is. A sliced Bambu file (`.gcode.3mf`) opens in the G-code preview instead of the 3D view, with a **Plate** menu when it has more than one plate.
- One finger turns the model, two fingers move it, pinch zooms, and double-tap fits it back.
- One finger turns the model, so swiping to the next file is off in the 3D view. The ‹ and › buttons at the sides go to the previous and next file.
- Files up to 500 MB (STEP and IGES up to 200 MB) and 6 million triangles open. A STEP or IGES model that needs more triangles is shown coarser.
- STEP and IGES models are read and meshed with [Open CASCADE Technology](https://github.com/Open-Cascade-SAS/OCCT) 7.9.3. A big one takes a while to open.
- **OpenSCAD (`.scad`)**: renders 3D previews, Customizer slider updates and `.stl` exports interactively with [Manifold](https://github.com/elalish/manifold) + [Clipper2](https://github.com/AngusJohnson/Clipper2), and builds analytical ISO-10303-21 B-Rep CAD solids on demand via Open CASCADE 7.9.3 when exporting **`.step`** or **`.stp`**. Includes a **3D | Code** switch, in-place code editing (**Edit text**), interactive **Parameters** (OpenSCAD Customizer sliders, toggles, choices and vectors with optional **Save Parameter Values to `.scad` File**), **Inspect** (assembly tree, X/Y/Z dimensions and two-point surface measurement), and **Export** to **`.step`**, **`.stp`** and binary **`.stl`** — both inside the viewer and from a local file's long-press **Export 3D model** menu.

| File | Shown |
|---|---|
| STL, binary and text | ✅ in light gray-blue |
| 3MF, including objects made of parts in other files (as slicers save them) | ✅ |
| 3MF colors | ⚠️ the colors stored in the model; filament colors a slicer keeps in its own settings aren't used, so those parts show in light gray-blue |
| OBJ | ✅ with its materials and textures when their files are in the same folder |
| STEP/STP and IGES/IGS solids and surfaces | ✅ STEP keeps original surface colors and assembly tree; curved faces are made of small flat triangles |
| IGES wireframes and loose curves | ✅ as lines |
| OpenSCAD (`.scad`) | ✅ fast Manifold 3D CSG preview, 2D extrusions/offsets, `hull()`, `text()`, colors, `include`/`use`, Customizer parameters, and export to `.step`, `.stp`, and `.stl` |

### Copy, Cut, Paste and Send

- Tap ✓ at the top of a pane to show the selection circles, tick items, then tap **Copy** or **Cut**. In the other pane, tap **Paste here**. Tap ✓ again to hide the circles and clear the ticks. The ⋯ menu also has **Select visible items** and **Clear selection**.
- **Cut** moves the items. Inside one storage area, it only renames: for example inside On My iPhone, or inside one shared folder on a PC, even when the two panes opened that share separately. Elsewhere it copies and then deletes the original. Photos, archives and selected files can only be copied.
- A folder can't be moved into itself or one of its own folders, and can't be replaced by an item that's inside it.
- Copies go straight into the destination under a hidden `.NX-` name and get their real name when complete. On the same drive, files are cloned instantly; elsewhere they're copied in 4 MB chunks.
- When a name is taken, choose **Replace**, **Keep both** (adds a number) or **Skip**, the same for all remaining items, or **Stop**. Replace keeps the old item as a hidden backup until the new one has its name, so a dropped connection doesn't lose it.
- If a paste fails, or you cancel or stop it, the clipboard keeps only the items that weren't finished, and **Paste here** carries on from there.
- Copies, moves, pastes and **Send to** keep running after you leave NewExplorer. On iOS 26 and later the system shows their progress with a Stop button, which cancels like **Cancel**; swiping NewExplorer away in the app switcher stops them.
- The bar under the panes shows MB, percent, rolling effective transfer speed and estimated time remaining when the byte total is known. It has **Cancel** and suppresses the ETA during a conflict, stall or unknown-size operation. You can keep browsing while it runs. Only panes that show a changed folder reload, and they keep their scroll position.
- Long-press an item for **Send to** *(the other pane's address)*, **Share**, **Info**, **Rename**, **Delete…**, **Extract here** and **Create ZIP**. Send isn't offered when the other pane shows Photos, iCloud Drive, Selected files, an archive or the item's own folder.

### SMB speed test

- Connect to a writable Windows share in either pane, open the pane's ⋯ menu and select **SMB speed test…**. Choose 16, 32, 64 or 128 MiB and start.
- The benchmark uploads and downloads random data through the existing SMB connection, verifies the round-trip SHA-256 and deletes its own temporary file. Cancel is available; if cleanup is interrupted, reopen the same shared folder with the same account to reconcile the journal.
- Results report each direction in MB/s and Mbps. This measures effective SMB throughput, including storage/cache and protocol overhead, not raw Wi-Fi or internet speed. Compare with a separate LAN benchmark under the same conditions.

### WebDAV & Fast Companion

- **Connect to WebDAV / Companion** works with any standard RFC 4918 WebDAV server (Nextcloud, Synology, Caddy, Apache, rclone) over HTTP on your local network or HTTPS with strict trust-on-first-use (TOFU) SHA-256 certificate pinning for self-signed LAN certificates. Supports **Companion Token**, **Username & Password** (HTTP Basic), or **No Authentication**, with Keychain saved servers and Bonjour LAN discovery (`_newexplorer._tcp`, `_webdav._tcp`, `_webdavs._tcp`).
- For maximum LAN transfer speed to a Windows PC without SMB overhead, run the portable zero-dependency Rust companion binary (`newexplorer-companion.exe`, about 1 MB zipped, no runtime or DLLs needed):

  ```powershell
  .\newexplorer-companion.exe --root D:\Shared
  ```

  (Or drag-and-drop a folder onto `newexplorer-companion.exe`.) It prints the LAN URL and a random pairing token.
- **Over Wi-Fi the Companion speaks HTTPS only** (1.0.49 and later). Its LAN URL starts with `https://`, and its dashboard and console show the certificate's SHA-256 fingerprint. The first time NewExplorer connects it shows the same fingerprint: check that the two match, then trust it. Typing the old `http://` address also works: NewExplorer moves to `https://` by itself. The certificate is made once and kept next to the Companion's settings, so the fingerprint stays the same. USB and `127.0.0.1` stay on plain HTTP because they never leave the PC. When NewExplorer connects, it automatically detects `X-NewExplorer-Companion: 1` (`GET /_nx/v1/caps`) and unlocks 4-stream parallel byte-range downloads, 4-stream parallel chunked uploads with SHA-256 commit verification, fast JSON directory listings, instant server-side subfolder search, server-side folder measurement, and server-side SHA-256 checksums in **ⓘ Info**.
- In a NewExplorer Companion folder on a Windows PC, photos, videos and PDFs show the thumbnails Windows makes for them.
- From 1.0.58 the app always uses **Auto (Companion Fast)**, which falls back to standard WebDAV by itself; the **⚙︎ → WebDAV mode** setting is gone. **⋯ → WebDAV speed test…** still benchmarks both modes side by side against the raw TCP LAN peer (`py -3 Scripts/lan_peer.py`). Network shares (SMB) always use the Rust engine; the engine picker is gone too.

### Wired USB-C Mode (Both Directions, Zero-CLI on Windows)

- **No CMD/PowerShell needed:** From 1.0.50, run `NewExplorer-Companion-Setup.exe` once; it installs NewExplorer Companion with its native Windows window and everything it needs. It runs quietly in the Windows System Tray (with a one-click **Start automatically with Windows** toggle). Older versions are a single `newexplorer-companion.exe` with a WebView2 window. USB needs Apple's standard USB driver (**Apple Devices** from the Microsoft Store, or **iTunes**).
- **Direction 1 — Browse iPhone Photos & Files from Windows over USB:** Plug in a USB-C cable, tap the USB Cable icon in NewExplorer (or **Location menu → Connect via USB Cable**), and enter the 6-digit pairing PIN in the Windows companion. Browse Photos by real albums (**All**, **Pictures**, **Videos**, **Screenshots**, **Others** and custom albums) with thumbnails, search, video playback, optional **HEIC → JPEG** conversion, direct **Save to PC Folder**, and streaming **Download ZIP** — plus browse, search, upload, rename and delete inside **App files**, **On My iPhone**, **iCloud Drive**, and open **Pane A / B** folders (or mount via WebDAV at `http://127.0.0.1:8089/iphone/dav/`).
- **Direction 2 — Browse Windows PC from NewExplorer on iPhone over USB (Wi-Fi off):** Choose your shared Windows folder inside the desktop companion's visual folder picker (persisted across reboots). In NewExplorer's **USB Cable Mode** sheet, tap **Open `<PC>` in Pane A / B** to browse and transfer files at full USB-C speed using the 4-stream parallel Fast Companion engine with Wi-Fi turned off.
- **Security:** NewExplorer's USB server binds strictly to `127.0.0.1` (unreachable from Wi-Fi), requires explicit **USB Cable Mode** + the 6-digit pairing PIN, and keeps the screen awake automatically while active.
- **PIN:** the PIN only travels in request headers, never in links. After 10 different wrong PINs the iPhone makes a new PIN and says so in **USB Cable Mode**. WebDAV apps on the PC sign in at `http://127.0.0.1:8089/iphone/dav/` with any user name and the PIN as password (Windows Explorer refuses that over plain HTTP unless its WebClient setting allows it).
- **Dashboard:** the local dashboard only answers its own page, so other websites can't use it. **Share over Wi-Fi** turns the Wi-Fi side of the Companion off and on; USB keeps working either way.
- **Without the cable (1.0.50 and later):** turn on **Let my PC browse over Wi-Fi** in **USB Cable Mode** and pick the PC. From 1.0.51 the switch is always shown, and if no PC is saved yet, **Scan QR code on PC** adds it from the QR code on the Companion's Home page. The iPhone keeps a few encrypted connections open to that PC's Companion, and the PC uses them in place of the cable. From 1.0.52 the switch works on its own: it doesn't start the USB part of USB Cable Mode, and the screen stays awake while it is on. From 1.0.53 the switch is off each time the app starts, and opening USB Cable Mode starts nothing until you pick USB or Wi-Fi. The PIN is still needed, and nothing on the iPhone listens on Wi-Fi. Keep NewExplorer open on the iPhone.
- **Trust this PC (1.0.58 and later):** the switch is replaced by **Trust this PC** for each saved PC in **PC Connection**. A PC added with its QR code is trusted, and PCs saved before 1.0.58 are trusted once on the update. The iPhone gives a trusted PC its own key, so the PC needs no PIN, and the Wi-Fi link to it starts by itself when NewExplorer opens on the same Wi-Fi. Turning trust off, or **Forget this PC**, deletes the key and the PC asks for the PIN again. The PIN stays for a PC you don't trust and for other PC apps such as WinSCP or rclone. If the iPhone isn't on Wi-Fi it says so, and a saved PC that got a new IP address is found again on Wi-Fi. The plug icon at the top only shows how the PC is connected.
- **This PC (1.0.54 and later):** the Companion's **This PC** page browses the whole PC: every drive, plus Desktop, Documents, Downloads, Pictures, Music, Videos and your user folder. It shows two panes side by side or one pane at a time with a tab for each (**Two panes** | **Tabs**). Each pane has Back, Up, a clickable address, **Type a folder's address**, search (tick **Subfolders** for the first 500 matches below), and a ⋯ menu with **Paste here**, **New folder**, **Select all**, **Refresh**, **Show hidden files** and **Sort by** Name, Date modified, Size or Kind (pick the current order again to reverse it). Right-click items for **Open**, **Extract here** (ZIP), **Copy**, **Cut**, **Rename**, **Create ZIP**, **Send to iPhone** (to the folder open on the iPhone Files page), **Info** (with SHA-256 and MD5, automatic up to 64 MB) and **Delete** (to the Recycle Bin, asks first). Ctrl+C, Ctrl+X, Ctrl+V, F2, Delete, Enter, Backspace and F5 work in the list. Copies show size, percent, speed and time left with **Cancel**; a taken name asks **Replace**, **Keep both** or **Skip**. Double-click opens a file in its usual Windows app. Each pane reopens its folder after a restart. The iPhone still sees only the shared folder.
- **Updating the Companion:** the IPA carries the matching Windows Companion. When the PC's Companion is older, **USB Cable Mode** offers **Update PC Companion** over the cable; the PC checks the file (SHA-256, 64-bit Windows program, version, never older) before it swaps itself and restarts. A Companion older than 1.0.41 has to be replaced by hand once. From 1.0.57 the Companion lives in Program Files, so the PC shows the Windows administrator prompt during the update. Click **Yes** on the PC within 2 minutes; if you click **No** or nobody answers, nothing changes and the iPhone says so.

### Archives

- Tap a ZIP, RAR, TAR, TGZ (.tar.gz) or ISO file to browse it like a folder without extracting it. Files inside open in the viewer, and Copy then Paste unpacks only the selected items. Archives are read-only.
- In App files, a Files folder or at the top of On My iPhone or iCloud Drive, long-press an archive for **Extract here**, or a file or folder for **Create ZIP**. If the name is taken, a number is added.
- **Compress selected items…** in the ⋯ menu puts all ticked items into one ZIP that you name.
- Long-press a local 7z file to extract it. For a password-protected 7z or ZIP, choose **Extract with password…**. RAR encryption, multipart RAR and RAR creation remain unsupported.

### Search

- **Search this location** filters the loaded list as you type.
- Tick **Subfolders** to also search every folder below. This works in App files, Files folders, On My iPhone and iCloud Drive (with their added app folders), Windows shares and archives, and shows the first 500 matches.
- Results show the folder they're in. Tap one to open it, long-press for Send, Share, Info or **Show in folder**, or tick results for Copy and Cut.

### Saving files from other apps

- In another app's share sheet, choose NewExplorer (Open in or Copy to). Choose **Preview now** (or **Browse archive** for a single ZIP, RAR, TAR, TGZ or ISO) to inspect the file immediately without saving a copy first, or save to **App files** or an open pane location that accepts it. Photos takes only images and videos.
- iOS's temporary Inbox copy is removed afterwards.

### Reopening where you were

- After a relaunch, each pane reopens in the exact folder it showed. This covers App files, its Files folder, On My iPhone and iCloud Drive with their app folders, Photos folders (when access was already given) and remembered Windows shares.
- Selected files last only until the app closes.
- Each pane also remembers its sort order, and the app remembers Tab mode and the open tab.

### Lists, sorting and tools

- Each row shows a thumbnail or a type icon, the name, and below it the date and time and the size. Photos show the date and time taken.
- Photos, videos and PDFs on this iPhone get a Quick Look thumbnail, DXF drawings a small picture of the drawing, and Photos items show their own picture. Other files show an icon for their type.
- The ⋯ pane menu has:
  - **Refresh** and **Show hidden files**
  - **Sort by** Name, Date, Size or Kind. Pick the current order again to reverse it.
  - **Select visible items** and **Clear selection**
  - **Compress selected items…**, **New folder**, **New text file** and **Delete selected…** (asks first)
  - **Find duplicates and empty folders**
- Folders stay on top, and each pane keeps its own order. Photos keeps its own order: newest first by default, and no Size.
- Long-press an item to edit text, rename or delete it.
- The ⚙︎ menu shows the version and has **Clear temporary transfer files**.

### Storage review

- **Find duplicates and empty folders** works in **On My iPhone** and **iCloud Drive** roots (scanning their top-level items plus added app folders while skipping undownloaded iCloud stubs) as well as **App files** and **Files folders**. It lists files with identical contents (same size and SHA-256), the space their extra copies take, the top 25 **Largest files**, and **Empty folders**.
- Tick multiple duplicate copies, large files or empty folders (or use **Select extra copies** to keep one preferred copy per duplicate group automatically), tap any file name to preview it in the viewer, then tap **Delete selected…** to remove them all in a single confirmed pass.

### Permissions

| Permission | Used for |
|---|---|
| Photos | Browsing and copying photos and videos, with full or selected access |
| Add to Photos | Saving pasted images and videos into Photos |
| Local Network | Finding computers and drives on your Wi-Fi, and connecting to a share |
| Files | Each folder or file you open in the Files picker is its own grant |

## System requirements and compatibility

| Platform | Requirements |
| --- | --- |
| iPhone | iOS 18 or later. File access depends on the selected folder permissions and matching signing profile. |
| Windows Companion | x64-compatible Windows 10 version 1809 (build 17763) or later, including Windows 11. WebView2 is required. Its bootstrapper needs internet access if the runtime is missing. |
| USB | Data cable, Apple device driver on Windows and PIN pairing. |
| Wi-Fi | Both devices on the same trusted network. Keep NewExplorer open while connected. |

## Limits and known issues

See [file formats by platform](#supported-files-and-limits) and [why only some files may be accessible](#signing-and-the-bundle-id).

- Keep the app open during large transfers, because iOS can pause it in the background.
- Reopen the affected Windows folder using the same host, share and account to recover a build 17 transfer. Earlier builds created unnamed `.NX-` backups without a record of their destination. Those are left alone.
- Check the location and selection before deleting. Some iPhone operations cannot be undone. On Windows, This PC uses the Recycle Bin for supported deletions.
- iOS gives each app folder in On My iPhone and iCloud Drive as its own grant, so add each one once.
- Find devices doesn't find a PC whose firewall blocks file sharing. Type its name or IP address instead.
- Drag and drop between panes (build 43) still needs a check on an iPhone; in build 40 an earlier version broke taps, long presses and the Files picker in the simulator tests.
- Undo after Delete covers deletes and renames only, not moves.
- In 3D, lines are thin and solid: dashes and line widths show only in 2D, and a DXF drawing shows only its first 2,000 fills and 1,000 texts. DXF 3D solids, multileaders and DWG files can't be shown, and IGES colors aren't used.

## Technical documentation

### Building

#### GitHub Actions

The workflow in `.github/workflows/simulator.yml` runs on pushes and pull requests unless skipped, and supports manual dispatch:

1. It prepares the patched SMB client (`Scripts/prepare_amsmb2.sh`), the SFTP client (`Scripts/prepare_citadel.sh`), the Manifold + Clipper2 CSG engine (`Scripts/prepare_manifold.sh`), the pure-Rust SMB2/3 client (`Scripts/build_rust_smb.sh`, cached across runs), and Open CASCADE 7.9.3 (`Scripts/build_occt.sh`, cached across runs).
2. It builds the app for an iPhone simulator and runs the unit and UI tests.
3. On `main` and `dev/build*`, it builds an unsigned arm64 Release app with your `BUNDLE_ID`. It checks the version, bundle ID, arm64 code, the embedded AMSMB2 framework and the permission texts, then packages the IPA.
4. It uploads the unsigned IPA and its checksum, the matching Windows engine and its checksum, the full Windows installer and its checksum, simulator results and Windows screenshots. These Actions artifacts expire. Use the [release downloads](#downloads) for installation.

In a fork, add the `BUNDLE_ID` secret first. GitHub also keeps workflows off in a new fork until you turn them on in its **Actions** tab.

#### Xcode

You need a Mac with Xcode 16.3 or later, Rust 1.90 or later (`rustup`), and an iPhone with iOS 18 or later. The workflow runs on GitHub's macOS 15 runner, using the runner’s selected Xcode version.

1. Clone the repository and run `bash Scripts/prepare_amsmb2.sh`, `bash Scripts/prepare_citadel.sh`, `bash Scripts/prepare_manifold.sh` and `bash Scripts/build_rust_smb.sh` to prepare the pinned AMSMB2 client, SFTP client, Manifold + Clipper2 CSG sources, and pure-Rust `smb2` static library (`Vendor/rust-smb`).
2. Install CMake (`brew install cmake`). In Terminal, in the repository folder, run `bash Scripts/build_occt.sh` once. It downloads Open CASCADE 7.9.3 and builds it for iPhone and simulator into `Vendor/occt`, which takes about an hour.
3. In the same folder, run this with your App ID:

   ```sh
   BUNDLE_ID=com.yourname.newexplorer python3 Scripts/generate_project.py
   ```

   It rewrites `Newexplorer.xcodeproj` with that bundle ID. Without `BUNDLE_ID`, it uses the placeholder.
4. Open `Newexplorer.xcodeproj`, choose the **Newexplorer** scheme and your iPhone, pick your team under **Signing & Capabilities**, and run.

Notes:

- `Scripts/generate_project.py` generates the Xcode project, so make lasting project changes there. Running it again overwrites `project.pbxproj`.
- The version and build numbers are set in `Scripts/generate_project.py` and checked by `Scripts/package_ipa.py`.
- Xcode resolves these Swift packages:
  - AMSMB2 4.0.3 (patched with credit-aware pipelining, Apple CommonCrypto AES-CMAC/CCM batching and diagnostic tracing via `Scripts/prepare_amsmb2.sh`) for Windows shares (LGPL-2.1)
  - ZIPFoundation 0.9.20 for making ZIPs (MIT)
  - LibArchive 0.1.6 for reading archives (BSD)
  - PLzmaSDK 1.6.2 for 7z extraction (MIT and LZMA SDK)
  - Citadel 0.12.1 for SSH and SFTP (MIT)
- `smb2` 0.43.4 (`vdavid/smb2`, MIT OR Apache-2.0) provides the optional pure-Rust **Rust (smb2)** SMB2/3 engine (`RustSMB/`, built by `Scripts/build_rust_smb.sh` and statically linked into the app).
- `Companion/` builds `newexplorer-companion` (zero external crate dependencies) for Windows, macOS and Linux using `cargo build --release --manifest-path Companion/Cargo.toml`.
- Manifold 3.0.1 (Apache-2.0) and Clipper2 1.5.2 (Boost-1.0) evaluate interactive OpenSCAD 3D CSG previews, 2D offsets and STL exports (`Scripts/prepare_manifold.sh`).
- Open CASCADE Technology 7.9.3 reads STEP and IGES files and exports OpenSCAD B-Rep `.step`/`.stp` CAD solids (LGPL-2.1 with the Open CASCADE exception). `Scripts/build_occt.sh` builds it and the app links it in.

  Their licenses are in `App/ThirdPartyNotices.txt`, which ships inside the app.

### Tests

- **Unit tests** cover:
  - copying, streaming and cancelling, name conflicts, moves and unique names
  - folder Info, SHA-256 and MD5 checksums, ZIPs, archive browsing and extraction
  - plain-text, config and G-code viewing, creating and atomic editing
  - the On My iPhone and iCloud Drive lists and their deletes, and picked files
  - sorting, the Send rule, Photos folders and export names, and Info formatting
  - saved shares, NetBIOS names and the Wi-Fi scan
  - share paths, case-only renames, SMB engine settings, mock SMB transfer/benchmark/recovery flows and two connections to the same share
  - WebDAV URL normalization, RFC 4918 multistatus XML parsing, saved WebDAV servers, settings/reports, and live loopback Fast Companion + Standard WebDAV parallel/streaming transfers, conflict/cancel preservation, case-only rename, search, measure, server-side SHA-256 and bidirectional benchmarks
  - Wired USB-C bridge: PIN authentication, streaming uploads/Range downloads, overwrite conflict preservation, path jailing, WebDAV-over-USB, Apple `usbmuxd` framing & plist parsing, direct Save-to-PC, streaming Store-ZIP, and live 4-stream parallel Reverse USB Tunnel transfers
  - DXF drawings: text and binary files, blocks, layers, line types, curves, hatches, text codes, pictures, layouts and the size
  - 3D models: binary and text STL, 3MF parts, moves and colors, OBJ files, and DXF drawings in 3D
  - STEP, IGES and OpenSCAD: STEP/IGES reading, parametric `.scad` B-Rep evaluation, Customizer overrides, and `.step`/`.stp`/`.stl` round-trip export
  - subfolder search, reopening the exact folder, receiving files, file icons and interactive storage review
  - the transfer queue: every queued copy reports exactly once (removed, stopped by iOS or finished), in queue order, and temporary-file cleanup waits for the queue; the viewer's left-edge back swipe
- **UI tests** cover:
  - empty panes, the Windows connection form and the Photos permission request
  - picking folders and files in Files, and relaunching
  - Photos folders, the viewer (swipe, Info, Send, swipe back from the left edge), Cut, long-press Info and archives
- The workflow allows warnings for three timing-sensitive tests covering folder reopening, Photos and queued actions. The single-file picker has a separate expected failure. See the [workflow](.github/workflows/simulator.yml) for the precise criteria.

### Companion roadmap

I’m bringing the iPhone app’s features to Windows Companion in six milestones. See the [full plan](HANDOVER.md#companion-roadmap-milestones-1-to-6).

| Milestone | Scope | Status |
| --- | --- | --- |
| 1 | PC explorer (This PC) | Done in build 54, rebuilt in the new window in build 55 |
| 2 | Built-in viewer for file formats supported on iPhone, archive browsing and file tools | Next milestone |
| 3 | 3D view for STEP, STP, IGES, IGS, STL, 3MF and OBJ | Not started |
| 4 | 3D tools, OpenSCAD (.scad) and export to STL, STEP and STP | Not started |
| 5 | DXF and G-code | Not started |
| 6 | Content search | Scope undecided |

## License and contributions

The repository has no project-wide license file. See the [bundled third-party notices](App/ThirdPartyNotices.txt), [Companion manifest](Companion/Cargo.toml) and [Inter font license](docs/media/Inter-LICENSE.txt) for component-specific terms.

[Report an issue](https://github.com/amine-builds/Newexplorer/issues) with your platform, build number, steps and expected result. Remove personal information and credentials from logs. Read [AGENTS.md](AGENTS.md) and the [handover](HANDOVER.md) before proposing a code change.
