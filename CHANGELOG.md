# NewExplorer changelog

[Downloads and installation](README.md#downloads) · [Published releases](https://github.com/amine-builds/Newexplorer/releases)

## Version history

The published version is [2.0.81](https://github.com/amine-builds/Newexplorer/releases/tag/v2.0.81). Builds 72–80 were development snapshots after [2.0.71](https://github.com/amine-builds/Newexplorer/releases/tag/v2.0.71), and their changes are in 2.0.81. Use matching iPhone and Windows versions for paired features.

### 2.0.87 (build 87)

Development build. Paired device testing is pending. Both the iPhone app and the Windows Companion have changes.

- **Rules for each device** on the PC. On its page in **My devices** you choose the folders that it may open, each with one of three levels: **Look and copy**, **Also add** and **Everything**. Devices that are trusted already keep the shared folder with Everything.
- The app shows the folders of a PC by name, in the location menu and on the page of the PC. With one folder everything looks as before. What isn't allowed in a folder is grey or missing.
- A new device begins with Look and copy. You choose it in the question on the PC.
- A rule that gets narrower counts at once. A copy that runs stops, and the original stays.
- **What this PC may see** on the page of a PC belongs to this PC now: Photos, App files, On My iPhone and iCloud Drive, with the same three levels. What was set before is taken over. A place that is off is closed on every way, also for a folder that is open in a pane.
- **Texts** have a symbol of their own: in the app at the top, in the Companion beside the sign of the connection. It shows the last ten of each direction for one hour, each with **Copy**, and a field with **Paste** and **Send**. **Clear** deletes them at once.
- When a text comes, the Companion shows a bar on every page. When its window is closed, Windows says from which device it is, without its words.
- **Keep screen awake** stands in the three dashes now.
- **Home** in the Companion shows Away in one line, one row for each device that is here with **Open files** and **Send text**, the drives with their free space, your pinned folders, and copies while they run. Right-click a folder in This PC and choose **Pin to Home**.
- The switches for Wi-Fi, the start with Windows and other WebDAV apps stand in the Settings under **Connections**. **Photos** and **iPhone Files** show at the left only while a phone is there.
- **Name already exists** shows size and date of both files, in the app and in the Companion. **Keep both**, **Skip** and **Replace** have one switch, **Do this for all**, which is off each time. **Stop** ends the copy.
- **Replace** with **Do this for all** counts only for the files that were there when you answered. For a new or changed one the Companion asks again, and two files with the same name in one copy always stay beside each other.
- A favorite and the last folder of a pane open the folder of the PC that you chose, also when the PC has a new address, when another PC has its old one, or when the folders are in another order. If the folder isn't open any more, the app says so. An older favorite can ask once which PC it is on.
- **Copy**, **Cut**, **Send** and **Paste here** at the bottom of a pane show only when they can do something. What waits to be pasted stays visible, also while a copy runs.
- **Compare & Sync** says **A** and **B** with the name of the folder.
- In the app's Settings, logs, the report and **Clear temporary transfer files** stand together under **Help**.
- When a copy in the Companion ends, it says for example "8 copied, 2 skipped", with **Show in folder**.
- One PC is one device. An SMB share, an SFTP server or a WebDAV server on one of your PCs stands on the page of that PC in **My devices**, beside Cable, Wi-Fi and Away. When the app isn't certain, it asks once: "Is this …?". A wrong one can be taken apart there.
- A tap on the sign at the top shows all ways to your PC, and a tap on one chooses it. A way that isn't there now is grey.
- A row under **Other servers** has a short name.
- **Always** after a restart while another program still has the port: the Companion says that Away waits for its port, and **Close now** ends that.
- Replacing, renaming, moving and deleting from outside is one switch for each device. It is off at first, and it never allows more than at home.

### 2.0.86 (build 86)

Development build. Paired device testing is pending. Both the iPhone app and the Windows Companion have changes.

- **Away** is new: it opens the files of your PC when you aren't at home. You open it on the PC for 12 hours, for 7 days or always. With a time it closes by itself. With **Always** it stays open until you close it, also after a restart. **Close now** ends it at once.
- Each iPhone needs its own key. **Set up** on the page of the PC makes it, at home, and the PC asks you before it lets the iPhone in. Face ID is asked before a PC is opened from outside.
- From outside, the app looks and copies. It doesn't delete, move, rename or replace anything on the PC.
- Away needs one rule in your router, and a line that lets calls in from outside. The Companion shows how, and says when the address of your line is one that many homes share.
- A copy that began at home and lost the PC asks once whether it may go on from outside.
- Addresses with **http://** work only in your home network. For a server in the internet the app asks for **https://**, before anything is sent.
- **Send report to PC** sends with one tap. Away from home the app keeps the last five, each with its own screen, and tries again when you open it at home. One tap is one report, and one that waits says why. The answer to your tap comes first, and the earlier ones after it, with their number on each PC.
- Without Wi-Fi the app says at once that your PC isn't here, and offers **Open it away from home**.
- **Connect** on the page of a PC finds the best way by itself: the cable, then your Wi-Fi at home, then Away with Face ID.
- In the Companion, hold and drag over files to select them, from everywhere in a row. Drag a file by its icon or its name. At the edge the list scrolls.

### 2.0.85 (build 85)

Development build. Paired device testing is pending. Both the iPhone app and the Windows Companion have changes.

- The report that you send to your PC begins with **What went wrong**. It names what was being done, why it failed and the place in the code, without any name, path or address.
- **My devices** is new in both apps. It shows every PC and every iPhone that is paired, connected or not, with its model, space and battery, and what can be done with it. In the app it opens with the icon at the top left, and Settings and **Send report to PC** are behind the three dashes at the top right.
- With the cable and Wi-Fi both there, a tap on the sign changes from one to the other. The one in use stays until the other has answered.
- Text can be sent from the iPhone to the PC and back. It is off until you allow it on the PC.
- While one PC copies to or from the iPhone over Wi-Fi, a second one waits for its turn and is connected afterwards.
- After a change of the Wi-Fi the app finds the PC again by itself, and faster.
- The word that a search in a text has found is marked. **Refresh** keeps its place. A file that doesn't fit on the iPhone isn't begun.
- A running copy keeps the PC awake, on battery too. When it has ended or stands still, the PC sleeps as usual.
- The QR code and the address in the Companion's window are always the ones of the network that the PC is in now.
- Small repairs for Replace after **Stop** and for renamed folders on network drives. The PC looks at an uploaded file and at the old one once more before the new one takes its place.

### 2.0.84 (build 84)

Development build. Paired device testing is pending. Both the iPhone app and the Windows Companion have changes.

- A folder that you replace on a PC or a network drive is never deleted by the app any more. It gets a name with the date and stays beside the new one until you delete it.
- A single file on a network drive is replaced only while it is still the one that the question was about. **Replace all** there covers only what was in the folder when you tapped it.
- **Delete** in the Windows Companion puts things into the Recycle Bin or leaves them where they are, and names what has stayed. It asks before it deletes something for good.
- The app and the Companion know which way a connection comes, over the cable or the network, and no longer work it out from an address.

### 2.0.83 (build 83)

Development build. Paired device testing is pending. Both the iPhone app and the Windows Companion have changes.

- Copies between the iPhone and a PC over slow Wi-Fi move steadily. The app sends small pieces first and larger ones only when the Wi-Fi is fast enough. A slow answer or a piece without an answer drops straight back to 128 KiB pieces, and **Sent again** counts only bytes that had already left before. Copies over the cable, SMB and SFTP work as before.
- The transfer bar shows the speed of the last 8 seconds, also between two pieces. **Waiting for data…** comes only after 5 seconds without new data, and **Preparing…** ends when the first piece leaves.
- The transfer bar names what a copy runs through: **Wi-Fi · Companion**, **USB · Companion**, **SMB**, **SFTP** or **WebDAV**.
- Automatic USB Cable Mode never stops while a copy is running, a PC is connected over the cable, the app is in the background, or the iPhone is locked; it stops by itself only once idle in the foreground with no allowed PC left.
- **Info** on a Companion folder still shows size and item counts when a nested folder can't be read or exceeds the folder limit, while the folder-copy progress bar hides its percentage for incomplete counts.
- An open PC session recovers automatically after the PC restarts with the same shared folder instead of asking you to reconnect. A different shared folder or PC is still refused, and a copy already under way stops safely without replacing files.
- Both panes find a saved PC at its new Wi-Fi address when reopening together, scanning a PC's QR code replaces older unencrypted entries for that host while keeping entries with another certificate, and Windows Wi-Fi discovery accepts non-ASCII letters and digits in PC names.
- Copying files or folders between two folders on the same PC stays directly on the PC (**On the PC** in the transfer bar) with SHA-256 verification and crash-safe staging, without transferring the file through the iPhone.
- Copies and moves from the PC Companion to the iPhone verify the SHA-256 checksum against the original before publishing (inline for small files under 4 MiB, in parallel with the PC for larger files). A move keeps the original on the PC if verification cannot be confirmed.
- Long Wi-Fi copies with a PC whose cable speed is known and at least three times faster show a quiet **With the cable: about …** estimate in the transfer bar.
- The first page of **Send report** summarizes the latest troubled or newest copy with evidence-backed causes, PC network speed, separate disk-vs-connection metrics, and preserved incident snapshots.
- Removed the **Testing** screen and Companion tab, SMB/WebDAV speed tests, **Auto optimize**, and manual **Advanced** transfer settings; saved test settings and old test folders are cleaned up automatically, and **Report folder** in Companion moved to **Settings → About**.
- Automatic USB Cable Mode no longer shows the waiting cable icon on a charger, and multiple open connections now show their icons side by side (with active connections highlighted) instead of a number.

### 2.0.82 (build 82)

Development build. Settings, the Companion and diagnostic reports show the build alongside the version. Over USB you can compare both build names before replacing the Companion with a different build of the same version. Lower versions are still refused.

- When Share over Wi-Fi is on, the Windows app announces its HTTPS service to nearby devices. A saved PC can be found at a new address with its existing certificate.
- PC Connection can start USB Cable Mode automatically for trusted PCs. Turn this off there to start manually. Stopping USB manually also turns off automatic start.
- When copying folders from Companion, the transfer bar can show a byte percentage and estimated time once the PC has counted the selection.
- In Settings, choose Default, Light (short movements without bounce) or Disabled for in-app animations. System transitions and transfer progress bars keep their own timing.

### 2.0.81 (build 81)

Published in December 2026, with everything from builds 72–80. Since build 80 only **Pair over Wi-Fi** in Settings has changed in the Windows Companion: it also shows the pairing token and the certificate, and it follows **Share over Wi-Fi** at once.

- **7z files with a password** open like every other archive. If the file names are locked, the question comes over the folder, and after Cancel you are where you were. If only the files are locked, the list opens, and the first tap, **Copy**, **Send**, **Share** or **Compare with** asks. One right password is enough for the whole archive while it is open, and a wrong one starts nothing. It also works for a 7z that another app hands over. The password stays in memory and is never saved.
- The questions for an archive's password no longer offer your saved passwords. iOS's bubble with them could lie over **Open**.
- Pictures in a locked 7z show their previews only after the password, and these previews are no longer saved on the iPhone. The previews saved by earlier builds are deleted once and come back by themselves, except those of locked pictures.
- A tap on a saved server, or on one found on the Wi-Fi with another address than the one in the form, empties the password, token or key that was there. An address that you change by hand keeps them, as before.
- The pairing token of a PC no longer goes over the Wi-Fi without encryption. Up to 2.0.80 it did once when you typed the PC's address without https://. Now it waits for the HTTPS connection.
- **Trust** in the question about a changed SFTP key, and **Trust and connect** in the one about a server's certificate, go on with the server that the question is about. A new SFTP key is saved once the connection stands.
- After a wrong SFTP password or a refused SSH key the app says so. It no longer says **Host Key Changed!** when the server's key is still the saved one.
- **Name already exists** comes on the screen in front, also in the viewer, and waits while a page lies over it. **Stop** can be seen again on iOS 26 and later. A viewer that you close no longer stops the copy.
- **Delete …?** and other questions open at the item or button they belong to on iOS 26 and later.
- iOS asks about notifications only after you have answered the app's own question.
- Large folders open much faster, start at the right place, and **Refresh** keeps the place. Going back in the grid shows the folder you come from.
- The files of a pane move along when you switch between tabs and two panes.
- When you drag files to the other pane and open another folder in their own pane in the meantime, nothing is copied. Up to 2.0.80 a file with the same name in that folder could be copied instead.
- Open pages, such as Info, can be used and closed while files are being deleted.
- File actions start in the order you gave them. New text file, batch rename, **Create ZIP** and **Extract** wait until a deletion has ended.
- On iOS 27, colored words can be read in the light and the dark look, also **Delete** and the other red words on iOS's questions. Buttons in Settings, Logs and Testing that are off are grey. The address bar shows the open folder's name, and nothing lies on each other in the drawing and 3D viewers.
- Messages, notes and the places of an empty pane lie on the glass, like the files, and no longer in a white or black box.
- **WebDAV server** no longer opens as **Add a PC** at the first tap.
- **Add a PC** says where the QR code is: in the Companion's **Settings**, under **Pair over Wi-Fi**. If you type the address, you find the pairing token there too, and the certificate that the iPhone asks about. **PCs on this Wi-Fi** only appears when a PC is in it.
- Settings shows which commit the app was made from.

### 2.0.80 (build 80)

Development build. Paired device testing is pending.

- On Windows, the tray opens the NewExplorer window every time, and **Export diagnostics** says "Diagnostics saved." once the file is saved, even when File Explorer couldn't show it. The old backup window is gone: the Companion has one window.
- On iPhone, the panes slide again between tabs and two panes, and the files of the pane that comes in move with it. On iOS 27.2 they stayed blank for almost a second. This way of sliding wasn't measured; a test on an iPhone decides whether it stays.
- The Companion sorts the iPhone's files by name, date modified, size or kind, from the ⋯ button or a right-click on the empty list. A new order sorts the list at once and keeps the selection.
- **Send report** writes one report of both apps into a folder of the PC that you choose, for example one that Google Drive syncs. It names no files, folders, addresses or passwords. On the iPhone it is in Settings, Logs and the pane menu, and it can wait until the PC connects.
- **Find the best setting** measures the speed first. On a link below 2 MB/s it stops and says why, on a slow link it uses smaller files, and it stops as soon as the current setting can't give a good run. A run that can't count ends at once, the status shows the time left, and leaving the app stops the test.
- Copies from the iPhone wait up to 60 seconds for a piece on a slow link instead of 12, so fewer pieces are sent twice. From about 4 MB/s nothing changes.
- A copy paused right after its start no longer asks about notifications at once.
- Deleting duplicates on the iPhone looks at each file's revision once more, so a file that was rewritten or replaced since the search stays, even with the same size and date.
- On Windows, while **Save to PC** copies a file, other programs can only read its hidden copy: they can't change, rename or delete it.
- **Send report** overwrites `LATEST-REPORT.md` only when NewExplorer made it. Another file with that name is left as it is, nothing is written, and both apps say so.

### 2.0.79 (build 79)

Development build. Paired device testing is pending.

- **Save to PC** can be paused, resumed and cancelled in the Companion, and cancelled on the iPhone. A cancelled file is never kept, and a Cancel that comes too late says so. While Wi-Fi goes on, the save looks for the cable and moves a file back to it once the cable is steady. Replugging no longer uses up the retries.
- Every saved file is checked before it gets its name: a photo by its checksum, a file by its revision on the iPhone, and by its whole SHA-256 when it arrived in more than one part. A finished copy whose check can't run is kept until it can.
- **Pause** on a send to the iPhone stops before the next piece and shows Paused only when nothing is on its way. A batch started on the iPhone can pause after the current item. Test runs and Save as ZIP have no Pause, because it changed the result or broke the file.
- **Find duplicates** can be cancelled at any point, shows what it is doing and stops when you leave the app instead of holding files. Right before deleting, each file must still be the one that was found, and one copy must be left.
- Speed tests work again on Windows, including tests with many small files. A refused test ends at once and says why. Status, Stop and result stand beside the button that started it, and the screen stays awake.
- On iPhone, the gear opens **Settings**, with Testing and Logs as pages. Clearing results no longer deletes the diagnostic records. That is a separate choice, blocked while anything runs.
- New on the iPhone's main screen: keep the screen awake until you leave the app. Browsing starts in On My iPhone once you added a folder there. A long press on selected items shows how many there are.
- The diagnostics report shared from the iPhone keeps the PC's engine, route and reasons.

### 2.0.78 (build 78)

Local development candidate. Paired device testing is pending.

- On wake, NewExplorer checks its local server and both USB browsing directions. Restoring a listener leaves accepted transfers in place. The iPhone can still request PC diagnostics over a working Wi-Fi link while its own server recovers.
- Companion verifies access before showing Connected again. It retries the current Photos or Files listing and can reopen a folder or album for the same authorized session. F5 and Backspace respect the wait for recovery. Recovery never repeats a file change.
- Disconnecting or revoking a phone clears its saved window PIN even if a second phone is attached. The fallback window shows the correct Wi-Fi icon and PIN instructions. Denying Photos access leaves Files available.

### 2.0.77 (build 77)

Local development candidate. Device checks and independent review are pending.

- Companion keeps keyboard actions in the visible pane, preserves the selected file through sorting and keeps the file list still during selection. Ctrl+C and Ctrl+V work within This PC.
- Use Left and Right in iPhone Photos and Files to move between media. Open displays a preview or offers Save to PC. Supported text previews use private temporary storage. On iPhone, tap outside a photo in the in-app viewer to leave it.
- Local Replace and Replace All check the destination again before publishing. Delayed local Delete and Undo Rename check the original item. Cut and Send check the whole selection.
- Browsing refreshes after returning to the window. Startup checks the saved PC pairing and limits automatic recovery to reads. Transfer progress distinguishes failures, busy jobs and cancellation. Cancel reaches ZIP compression.
- Testing adds eight 64 MiB files, separate storage and authenticated transport checks, and an optional 30-second scrolling sample. Default transfer settings are unchanged.

### 2.0.76 (build 76)

- Compare the six digits on both screens and approve the iPhone on the PC. Each trusted iPhone has a separate key. Disconnect temporarily or revoke trust on either device. Short IDs distinguish devices with the same name.
- Other WebDAV apps need the separate shared-password option, which starts off. After upgrading, confirm trust again if prompted.
- Tap the connection symbol for details. In Settings → Testing, inspect recent transfers, share a diagnostics report, or clear history. Benchmarks use temporary files and check the copied bytes.
- Auto optimize compares combinations with the current settings. Review the recommendation before applying it. Advanced offers 1, 2 or 4 MiB pieces and 2 or 4 connections where supported. Adaptive adjusts the piece size between files in a batch.
- Turning Advanced off keeps saved settings. Restore Build 75 defaults removes them. Applying a new setting affects subsequent transfers.
- Swipe between supported local JPEG and PNG images in a folder. Zoom to pan. Animated images and unsupported stills keep their single-file viewer. Windows header buttons wrap in narrow windows.

### 2.0.75 (build 75)

- Interrupted transfers can resume missing portions in either direction. A lost final reply can be checked against the completed transfer before trying again.
- Compatible transfers can switch from USB to Wi-Fi and back on the same trusted PC and share. Progress distinguishes preparation, transfer, reconnection and verification.
- Eligible uploads calculate the source checksum as data is read, reducing the wait before the first bytes are sent. The receiver still verifies the copy.
- Play and seek supported media on Companion, SMB and SFTP without first saving the entire file. Preview remote pictures before requesting the original.
- The screen stays awake during active copies. The connection indicator shows the active link.

### 2.0.74 (build 74)

- After interruption, recovery checks replacements, moves and batch renames. Where recovery cannot safely discard a backup, look for a `Recovered-` item before deleting anything.
- Long-press a selected item to act on the group in either list or grid view. Swipe deletion still targets one row.
- Remote text saves check for outside changes. PC sends check for changed source files and report uncertain delivery. Interrupted picture downloads check that the resumed bytes belong to the same picture.
- The connection indicator distinguishes USB, Companion Wi-Fi, SMB and SFTP. The iPhone can include Companion records and both versions in a shared diagnostic report.

### 2.0.73 (build 73)

- Before replacing a PC file, both iPhone upload methods check the file revision captured before the Replace prompt. If it changed or disappeared, the operation stops and keeps the source.
- Replace All records each file separately. A new conflict needs another decision. If the PC cannot confirm a revision, choose Keep Both, Skip or Stop.
- A same-size edit with identical timestamps can escape this check. Another program can still change the destination between the last check and replacement.

### 2.0.72 (build 72)

- Detect changed destinations, keep the original when a move cannot finish safely, and roll back more partial batch renames.
- Reject incomplete ZIP data and unsupported sizes. Export diagnostic events on each device for troubleshooting.

### 2.0.71 (version 2.0.71)

- iPhone adds customizable backgrounds, adjustable grids, text search in pictures, simpler PC pairing and section cuts through selected model parts.
- Windows Companion works independently with two panes, archive browsing, file previews, 3D measurement and section cuts, OpenSCAD, G-code, DXF, folder comparison and duplicate search.

### 1.0.70 (build 70)

- Windows: the 3D view's globe turns freely like the iPhone's: drag it over the top or the bottom and keep going.
- Windows: a Compact layout beside the existing one: a side bar of icons, the page title in the window bar with its tools beside it, one-line file rows with Date modified, Type and Size columns, drive chips with free space and more photos per row. Switch with the Normal / Compact button beside the window buttons, or in Settings > Appearance > Layout.
- Windows: a Print panel for 3MF files in the 3D view: printer and nozzle, plates (one at a time or all, with the slicer's picture), the bed at its real size with a 1 cm grid you can turn off, filament colors, print settings, and print time and weight for sliced plates. Another printer's bed can be shown for a look; the file isn't changed.
- The iPhone app is unchanged in this build (only its version number).

### 1.0.69 (build 69)

- Windows: G-code files open in the viewer, as on the iPhone: the toolpath layer by layer with the layers below it, travel moves, the slicer's summary (time, filament, layer height, temperatures) and a Code tab. Sliced Bambu Studio and OrcaSlicer files (`.gcode.3mf`) have a Plate menu.
- Windows: DXF drawings open in the viewer: the plan and its layouts, layers to show or hide, Measure, pictures from the drawing's folder, text, and a 3D view for drawings with 3D parts.

### 1.0.68 (build 68)

- Both apps: the section cut can go through only the selected part of a multi-part model (**All parts / Selected part** on Windows, **Cut through** in the iPhone's Section cut menu).
- Both apps: cut faces are filled, so a cut model looks solid; holes and inner spaces stay open.
- Both apps: Measure works on a cut model. On Windows you can also measure on the filled cut face, including the circle of a hole.
- Windows: the 3D globe no longer jumps to the left while you drag it, and the picture viewer pans in place.

### 1.0.67 (build 67)

- Windows: the 3D view has the X/Y/Z globe from the iPhone in its corner. It turns with the model; drag it to turn the model, click an axis to look along it.
- Windows: files show the iPhone's colored icons, and pictures, PDFs and 3D files (STL, OBJ, 3MF, STEP, IGES, SCAD) show thumbnails, in list and grid view.
- Windows: ISO files open inside the app like a ZIP, with no Explorer window. Discs that only use UDF (like Windows install discs) are opened by Windows in the background.
- Windows: the app logo is in the top left.
- Windows: iPhone photos are downloaded whole before they show, picking up where they stopped if the link breaks, and each try is written to the log.
- Windows: Settings → About shows where the log is, with an **Open log folder** button.

### 1.0.66 (build 66)

- Windows: double-click an OpenSCAD file (`.scad`) to see it in 3D. The **Customizer** shows the file's parameters in their groups (sliders, lists, switches, numbers, text and vectors); each change draws the model again. Presets are kept beside the file in OpenSCAD's own format (`name.json`): pick one, save the current values as a new one, or delete one. **Save values to the .scad file** writes the changed values into the file itself. **Code** shows the file (the line of an error is marked), **Console** shows `echo()` lines, and **Export** saves STEP (`.step` or `.stp`) or STL next to the file with the current values. Measure, Section cut, Views and Parts work on OpenSCAD models too.

### 1.0.65 (build 65)

- Windows: the 3D view has **Measure** (Point, Face, Circle and Edge, as on the iPhone), **Section cut** along X, Y or Z with a slider, **Views** (Isometric, Top, Front, Right, Left, Back, Bottom) and, for STEP and 3MF assemblies, **Parts** with Hide, Isolate and Show all.

### 1.0.64 (build 64)

- Windows: double-click an STL, OBJ, 3MF, STEP or IGES file to see it in 3D inside the app. Drag to turn, right-drag to move, use the wheel to zoom, and press **Fit** (or double-click) to see all of it. Edges are drawn, STEP and 3MF colors are kept, and the bar shows the model's size in mm.

### 1.0.63 (build 63)

- Windows: the Companion engine no longer stops when the iPhone's Wi-Fi link has trouble, and if it ever stops, the window starts it again. Problems are written to `companion.log`.
- Windows: This PC no longer waits behind iPhone photo loads, and leaving Photos stops them.
- Windows: rows and tiles in This PC stay still under the pointer.
- Windows: the picture viewers have a **Close** button, and a click beside the picture closes it.
- Windows: Settings → Appearance → **Open with a single click**.
- Windows: Shift+click selects a range, and dragging a box selects several items, in This PC, iPhone Files and Photos.
- iPhone: the keyboard goes away after searching, when you scroll, or with the keyboard button beside the search box.

### 1.0.62 (build 62)

- Windows: double-click a picture, video, song, PDF, Markdown or text file to see it inside the app. Pictures zoom with the mouse wheel and drag; ← → go to the next file; Ctrl+F finds words in text and code. **Open with Windows** is still there, and Office files still open in their own app.
- Windows: ZIP, 7Z, RAR, TAR and TGZ archives open like a folder (read-only). Open a file inside, or extract the ones you pick to the other pane, next to the archive, or by dragging them across. Protected ZIP and 7Z archives ask for their password.
- Windows: an ISO file opens as its own drive; ⋯ → **Eject ISO** closes it.
- Windows: ⋯ → **Compare with** the other pane shows what's only on one side and what's different.
- Windows: ⋯ → **Find duplicate files** lists identical files, and you choose which copies go to the Recycle Bin.

### 1.0.61 (build 61)

- iPhone: pinch the grid, or ⋯ → **Grid size**, to show 2 to 6 tiles per row. Each pane remembers its choice; 3 stays the default.
- Windows: Ctrl + mouse wheel over a grid, or ⋯ → **Larger tiles** / **Smaller tiles**, shows 2 to 8 tiles per row; **Fit to width** goes back to the automatic fit. Each pane remembers it.
- Windows: ⋯ → **Sort by** Name, Date modified, Size or Kind. Pick it again to reverse; folders stay on top; each pane remembers its sort.
- iPhone: **Search inside files** also finds words written in JPEG, PNG and HEIC pictures (read on the iPhone with Apple's text recognition). Each picture is read once.
- Windows: a **Text in pictures** switch in the search box finds pictures by the words in them, using Windows' own text recognition. Each picture is read once.
- iPhone and Windows: a darker, bolder magnifier and a visible border make the search box easy to find.
- iPhone: PNG files show their thumbnail and long-press preview again, and pictures on a PC share, SFTP and in archives (up to 20 MB) get thumbnails too.

### 1.0.60 (build 60)

- Windows: grid view on This PC shows each tile with its name; tiles no longer overlap.
- Windows: the drives row above the panes and the tab titles in Tabs mode are fully readable again.
- Windows: Settings is ordered **Connections**, **Appearance**, **Sounds**, then a new **About** tab with a short description, the project page (github.com/amine-builds/Newexplorer) and the version.
- Links now use the new GitHub name, amine-builds.

### 1.0.59 (build 59)

- iPhone: a new look. The panes, the top bar and the copy and transfer bars are frosted glass edge to edge, with no gaps or floating cards, so the files get the whole screen. A hairline divides pane A and pane B.
- iPhone: ⚙︎ → **Background** puts a picture behind the glass: **Sample** (sky and hills), **Plain light**, or your own photo with **Choose photo…**. Your photo stays on this iPhone; **Remove my photo** goes back to the sample.
- iPhone: the Companion's blue replaces the teal, and the pane location button is a solid blue button.
- iPhone: **PC Connection** is one full-height glass sheet with sections split by lines.

### 1.0.58 (build 58)

- iPhone: **Trust this PC** in **PC Connection**, one switch for each saved PC. A trusted PC reaches the iPhone with no PIN, and the Wi-Fi link to it starts by itself when NewExplorer opens on the same Wi-Fi (no more **Let my PC browse over Wi-Fi** switch, no question after scanning the QR code). A PC added with its QR code is trusted; PCs saved before are trusted once on the update. Turning trust off or **Forget this PC** removes the key, and the PC asks for the PIN again. The PIN stays only for a PC you don't trust and for other PC apps.
- iPhone: the location menu has one **PC** section (saved PCs, **PC Connection**, **Add a PC**) and **Other connections** (Network share (SMB), SFTP / SSH, WebDAV server). A saved network share on a PC that is already saved as a PC (such as MSI/shared next to MSI) is no longer listed; it stays saved.
- iPhone: the plug icon at the top only shows the connection (not connected, USB, Wi-Fi, or Wi-Fi with the PC browsing); it is no longer a button.
- iPhone: fewer settings. Network shares always use the Rust engine, PCs always use the fast Companion mode; the engine and WebDAV mode pickers, and the PC's sign-in method picker, are gone.
- iPhone: "This iPhone isn't on Wi-Fi" when a PC or share can't be reached because the iPhone uses mobile data. A saved PC that got a new IP address is found again on Wi-Fi.
- iPhone and Windows Companion: a piece of a PC transfer that gets no data for 12 seconds is asked for again (it waited 35 seconds before, shown as "Waiting for data…"). Both sides log such pieces.

### 1.0.57 (build 57)

- Windows: setup installs in `C:\Program Files\NewExplorer Companion` and asks for administrator rights. When the Companion is already installed it says "Updating NewExplorer Companion from X to Y". It closes the running Companion, removes an older copy installed for the user in AppData, and keeps settings, PIN pairing and the shared folder. **Start with Windows** ticked points to the engine in Program Files; unticked removes the entry. The Companion opens as the user, not as administrator.
- Windows Companion: **Update PC Companion** from the iPhone still works. The PC shows the administrator prompt; after **Yes** the new Companion starts as the user. After **No**, or no answer within 2 minutes, nothing changes and the iPhone says the update needs Yes on the PC.
- Windows Companion: while the iPhone copies to or from the PC's shared folder over Wi-Fi without **Let my PC browse over Wi-Fi**, the status says "Using shared folder · Wi-Fi" instead of "Not connected", with a note on how to see the iPhone's photos and files on the PC.
- Windows Companion: the Home switch is now called **Share over Wi-Fi**, which is what it controls. The old window no longer leaves an empty grey strip on the right in wide windows. The log records which window the tray icon opened, or why the new window didn't start.

### 1.0.56 (build 56)

- Windows Companion: checking the PIN shows "Checking the PIN…" and gives a clear answer within seconds, also when the iPhone doesn't answer over Wi-Fi. If the engine is stuck, the window stops it and starts a fresh one. The engine keeps a log in `%APPDATA%\NewExplorer\companion.log`.
- Windows Companion: pictures in iPhone Files open in the viewer; the sidebar status shows a running transfer (name, %, time left) and opens Home when clicked; My Music, My Pictures and My Videos in Documents open the real folders.
- iPhone: the PC Connection status stays steady while Wi-Fi connections are replaced; 3D thumbnails draw the whole model (detailed models are simplified evenly) and are kept after scrolling away.

### 1.0.55 (build 55)

- Windows Companion: a new window in the approved light design, with see-through Windows 11 glass (a solid light look when transparency is off or on Windows 10), rounded corners, animations and sounds. Home, This PC, Photos, iPhone Files and Settings keep their layout. Settings adds **Sounds** (a switch, voice, volume and preview for each of the 34 sounds) and **Appearance** (transparency, glass, tint, animations, reduce motion).
- Windows: the setup file installs Microsoft Edge WebView2 first on a PC that doesn't have it (Windows 11 already does).
- Wi-Fi: the PC connection no longer flickers to "Connecting" while photo thumbnails load over Wi-Fi.

### 1.0.54 (build 54)

- Windows Companion: new **This PC** page that browses every drive of the PC in two panes or tabs, with copy, cut, paste, rename, delete to the Recycle Bin, new folder, ZIP and extract, search with Subfolders, Info with checksums, Send to iPhone, and each pane reopening where you left it. This is the first of the steps that bring NewExplorer's features to the PC.

### 1.0.53 (build 53)

- The USB Cable Mode button shows a plug until the PC is connected, then a cable for USB or Wi-Fi for Wi-Fi. The icon at the top of USB Cable Mode does the same.
- Opening USB Cable Mode starts nothing: USB starts with **Start USB Cable Mode**, Wi-Fi with **Let my PC browse over Wi-Fi**. That switch is off each time the app starts.
- The USB Cable Mode screen is now called **PC Connection**, since it covers USB and Wi-Fi. The Companion's hints on the PC use the new name.

### 1.0.52 (build 52)

- USB Cable Mode: **Let my PC browse over Wi-Fi** no longer starts the USB part. The USB part starts only with **Start USB Cable Mode**, and the top line says whether the PC is connected over USB or Wi-Fi. The pairing PIN shows for Wi-Fi too.
- Faster Wi-Fi: the iPhone keeps 8 connections ready for the PC, the PC waits a moment for a free one instead of failing, and the Companion's Photos page tries a missing thumbnail again.
- Thumbnails for the PC use the preview already saved on the iPhone, so browsing doesn't download photos from iCloud.
- The iPhone screen stays awake while the Wi-Fi switch is on (with **Keep screen awake during transfers**).
- Windows: **Your iPhone is browsing this PC** stays steady while NewExplorer shows the PC and goes away about 40 seconds after it stops. When the iPhone browses the PC but the Wi-Fi switch is off, Home says to turn it on.
- After scanning the PC's QR code, NewExplorer asks whether the PC may also see the iPhone's photos and files.
- Wi-Fi icon in the PC transfer bar and on the USB Cable Mode button when only Wi-Fi is on.

### 1.0.51 (build 51)

- Pair by QR code: the Companion's Home page shows a QR code with the PC's address, pairing token and certificate fingerprint. In NewExplorer, **Connect to WebDAV / Companion → Scan QR code from PC** (or **Scan QR code on PC** in USB Cable Mode) adds the PC with nothing to type and no certificate question.
- The pairing token is accepted in any case, with or without dashes, and the token field shows what you type.
- USB Cable Mode: **Let my PC browse over Wi-Fi** is always shown (under **Without the cable**), and turning it on starts what it needs.
- Windows: Home shows **Your iPhone is browsing this PC** while NewExplorer browses the PC over Wi-Fi.
- Send: with several files ticked, **Send** in the long-press menu sends them all, and the bottom bar has a **Send** button.

### 1.0.50 (build 50)

- Windows: NewExplorer Companion has a native Windows window (WinUI 3, Mica, light and dark), in place of the web page. Home shows the iPhone and the PIN entry, then **Photos**, **iPhone Files** and **Settings**; transfers run in a queue at the bottom of the window.
- Windows: one installer, `NewExplorer-Companion-Setup.exe`, with everything included (no WebView2 or .NET to install). It adds a Start menu entry and an uninstaller, and can start NewExplorer Companion with Windows. It installs for the current user only, so it needs no administrator rights. The file isn't signed yet, so Windows SmartScreen may warn the first time.
- **Let my PC browse over Wi-Fi** (USB Cable Mode): the PC can browse the iPhone without the cable. The iPhone connects to NewExplorer Companion over HTTPS, only to the certificate saved when the PC was added, and the PC still needs the PIN. Nothing on the iPhone listens on Wi-Fi. NewExplorer has to stay open on the iPhone.

### 1.0.49 (build 49)

- Measure: picks stay on the model until you tap off the model. A point, an edge length or a circle diameter stays lit; for a centre-to-centre or face-to-face result both picks stay. Tapping the model again starts a new measurement. Holding a finger still on the model picks once when you lift it.
- Measure: the camera button in the measure bar shares a picture of the model with the marks and the result written along the bottom.
- Companion: Wi-Fi connections use HTTPS with a pinned certificate (see [WebDAV & Fast Companion](README.md#webdav--fast-companion)). A PC saved over `http://` now stops with a certificate message: add it once more with **Connect to WebDAV / Companion**, trust the fingerprint, and the old `http://` entry is replaced by the `https://` one. The Companion also refuses new connections past 64 at once.
- Faster SFTP downloads and uploads (several requests in flight), safer Photos export, one shared Keychain store for SMB, SFTP and WebDAV passwords (saved passwords are kept), and faster edge picking in Measure.

### 1.0.48 (build 48)

- Measure: Face, Circle and Edge read the model's triangles again. The 3D view draws models without an index list, and the measuring tool read none, so Circle and Edge failed on every tap and Face used only the spot under the finger.
- Edge and Circle pick the edge line nearest your finger on screen, within about a fingertip (22 points), on the model or just beside it. Edges hidden behind the model are skipped.
- While your finger rests on the model in Edge or Circle, the edge it would pick lights up in yellow before you lift.
- A tap that finds no edge says how far away the nearest edge was.

### 1.0.47 (build 47)

- The X/Y/Z globe turns the model freely in any direction, like a trackball, and no longer stops when you drag over the top or bottom.
- The dark outline is half as thick, and the sharp-edge lines are a lighter grey.
- In grid view the small file-type badge sits inside the picture's corner, so it is no longer cut off. The globe's bottom lines up with the tool bar's bottom, and the Measure and Section panels sit higher to clear it.
- Circle: tapping a round edge or the flat face next to it now follows the edge all the way round and gives the diameter and centre. Tapping the round wall works as before.
- Edge: snaps to the nearest edge within a fingertip's reach, curved or straight, and lights up the whole edge. A full round edge also shows its diameter.

### 1.0.46 (build 46)

- 3D models: no more soft corner shadows, which left patches of different shade on flat faces. Sharp edges get thin dark lines, the model gets a dark outline whether or not its edge is sharp, and faces farther away are a little darker. A small disc on a bigger plate now stands out seen from the top.
- Changing tabs slides the pages with a springy bounce and a light haptic tap.
- Switching between tabs and two panes moves and resizes the panes in one layout, with the same bounce and haptic.
- The X/Y/Z globe is 1.5 times bigger (108 points) and sits in from the screen edge; the tool bar moves left to make room.

### 1.0.45 (build 45)

- Switching between two panes and tabs is animated: pane A grows to fill the screen while pane B slides away, and back. Changing tabs slides the pages left or right with a spring.
- 3D models are shaded by a main light, a softer second light and soft shadows in corners, so faces turned different ways look different. The lights turn with the camera.
- The X/Y/Z globe is now a see-through ball: drag it to turn the model, or tap an axis to look along it.
- Circle finds the triangle actually under your tap and uses only the round wall, so fillets and long STL triangles no longer give "That spot isn't round".
- Face lights up the whole flat face, takes its direction from the whole face, and counts faces within 1° as parallel.
- New Edge mode: tap two edges. Parallel edges give the distance between them; other edges give the closest distance and the angle, with ΔX, ΔY and ΔZ.

### 1.0.44 (build 44)

- 3D viewer: the Inspect menu is now a tool bar at the bottom (Measure, Section, Views, Parts, Hide and Show).
- Measure has three modes: Point, Face (the gap between two parallel faces, or the angle between them) and Circle (the diameter of a hole or round edge, and the distance between two centres). Results show ΔX, ΔY and ΔZ.
- An X/Y/Z globe at the bottom right turns with the model; tap an axis and the view glides to it. Camera presets glide too.
- Pull down to close now works for videos, documents and text, not only photos. Pages that scroll close only when pulled down from the top.
- In grid view, files open out of their thumbnail and shrink back into it when closed (needs iOS 18, now the minimum). List view keeps the fade, because the zoom broke the long-press menu on list rows.

### 1.0.43 (build 43)

- Photo and file viewer: pull a photo down to close it, tap to hide or show the bars, and the back swipe now follows your finger and springs back if you let go early. Send from the viewer copies the file it already loaded.
- File lists: swipe a row to Send, Delete or see Info, pull down to refresh, and long-press for a preview. Delete waits 5 seconds with an Undo bar; Rename can be undone too.
- New: grid view per pane, Recent files, drag files from one pane to the other, and a Shortcuts action that opens a favorite folder.
- Live Activity: a running copy or move shows on the Lock Screen and in the Dynamic Island (iOS 18 to 25; iOS 26 shows its own progress there).
- Smoother animations that follow Reduce Motion, larger thumbnails, and one surface style for the transfer and progress bars.
- Windows Companion: the NewExplorer icon on the .exe, the tray and the window; Cancel on a PC upload shows as cancelled, not as an error.

### 1.0.42 (build 42)

- Native Windows WebView2 companion with compact teal workspace; the tray keeps the service running when the window is hidden.
- Queue additional transfers while browsing, close previews during transfers and defer incoming-file cleanup until queued work finishes.
- Save to PC and PC uploads report receiver-measured progress on Windows and iPhone, sharing an explicit FIFO and cancellation controls. iPhone-initiated Fast Companion transfers mirror their meter to Windows over USB or LAN.
- Transfer cancellation diagnostics distinguish user requests from system expiration; display speed in MB/s.
- Swipe in from the left edge of a file or photo to go back to its folder; swipes elsewhere still move between files.

### 1.0.41 (build 41)

- The Companion's browser dashboard only answers its own page (host name and session cookie checked), and **Share over Wi-Fi** really turns the Wi-Fi side off; USB keeps working.
- USB PIN: only in headers, never in links; the dashboard keeps it on the PC side; 10 different wrong PINs make a new PIN. WebDAV apps sign in with the PIN as password and get links under `/iphone/dav/`.
- One name, **NewExplorer**, everywhere you see it; committed Python cache files removed.
- Copies, moves, pastes and **Send to** keep running after you leave the app (iOS 26 continued processing, with the system's progress and Stop button).
- NewExplorer Companion folders show Windows thumbnails for photos, videos and PDFs.
- Bambu Studio, OrcaSlicer and PrusaSlicer 3MF pictures as thumbnails at any size; `.gcode.3mf` opens in the G-code preview with a plate menu; G-code over 10 MB opens with the whole print in the preview.
- The IPA carries the Windows Companion 1.0.41, and **USB Cable Mode** can update an older Companion (1.0.41 or later) over the cable.

### 1.0.40 (build 40)

Seaglass adds a frosted toolbar and transfer strip around the iPhone’s dual-pane workspace. Silverline groups the Windows companion’s existing destinations in a silver sidebar on wide displays. Both follow system appearance with a charcoal and champagne dark palette. The iPhone uses opaque control surfaces when Reduce Transparency is enabled.

### 1.0.39 (build 39)

- **Multi-GB (>2 GB) USB & Companion transfer reliability**:
  - **Constant-memory POSIX chunked streaming on iOS**: replaced Objective-C `FileHandle` chunk reads in parallel Companion uploads and streaming WebDAV downloads with pure-POSIX file descriptors (`Darwin.open`/`Darwin.read`/`Darwin.write`), pre-read worker slot throttling, and `URLSession.uploadTask(with:from:)` inside `autoreleasepool` — capping peak upload memory at ~16 MiB instead of accumulating ~2 GB of autoreleased buffers on 3+ GB files.
  - **Automatic idempotent per-chunk retries**: parallel Companion uploads and `Range` downloads now automatically retry transient socket drops, timeouts, HTTP `408`/`5xx` errors, and truncated byte ranges (up to 4 attempts with backoff) without double-counting transfer progress, with 10-minute timeouts for multi-GB SHA-256 commit verification.
  - **Windows Companion single-handle uploads & clean keep-alive rotation (`1.0.39`)**: keeps a single open staged `File` handle per active upload session (eliminating hundreds of Windows handle open/close and antivirus scan cycles per multi-GB file while closing cleanly before commit/abort rename), periodically rotates HTTP/1.1 keep-alive connections every `32` requests / `128 MiB`, uses clean TCP half-close (`SHUT_WR`) across the USB reverse tunnel splice, and debounces USB health pings during heavy transfers.

### 1.0.38 (build 38)

- **Bidirectional Wired USB-C Mode & Zero-CLI Windows Companion**:
  - **Zero-CLI Windows Companion (`newexplorer-companion.exe` `1.0.38`, zero external dependencies)**: double-clicking launches quietly in the Windows System Tray (no CMD/PowerShell window, single-instance safe), opens an offline local browser dashboard (`http://127.0.0.1:8089`), persists settings in `%APPDATA%\NewExplorer\config.json`, includes a visual Windows drive/folder picker, and offers a one-click **Start automatically with Windows** toggle (`HKCU\...\Run`, no admin needed).
  - **Direction 1 — Browse iPhone Photos & Files from Windows over USB-C**: native pure-Rust `usbmuxd` client connects over a regular USB-C cable to NewExplorer's loopback-only server (`127.0.0.1:27889`, protected by a 6-digit pairing PIN). Browse Photos by real albums (**All**, **Pictures**, **Videos**, **Screenshots**, **Others**, and custom albums) with thumbnails, search, video scrubbing (`Range`), optional **HEIC → JPEG** conversion, direct **Save to PC Folder**, and streaming **Download ZIP**; browse, search, drag-and-drop upload, rename and delete inside **App files**, **On My iPhone**, **iCloud Drive**, and open **Pane A / B** folders, plus standard WebDAV at `http://127.0.0.1:8089/iphone/dav/`.
  - **Direction 2 — Browse Windows PC inside NewExplorer on iPhone over USB-C**: 6-stream pooled Reverse USB Tunnel (`127.0.0.1:27890`) delivers your PC's shared folder directly into Pane A or Pane B in one tap from **USB Cable Mode**, running the full 4-stream parallel Fast Companion engine over USB-C with Wi-Fi off.

### 0.20.37 (build 37)

- **Hybrid WebDAV & Portable Fast Companion (Milestone 3 / Option C)**:
  - Adds first-class **WebDAV / Companion** browsing in either pane (`Location.webdav`) supporting standard RFC 4918 WebDAV servers (`OPTIONS`, `PROPFIND`, `GET`/`HEAD` with byte ranges, atomic staged `PUT`+`MOVE`, `MKCOL`, `DELETE`, `MOVE`, `COPY`), HTTP on local LAN (`NSAllowsLocalNetworking`), HTTPS with strict trust-on-first-use (TOFU) SHA-256 certificate pinning for self-signed LAN certificates, Bearer Token / HTTP Basic / Anonymous auth, Keychain saved servers, Bonjour discovery (`_newexplorer._tcp`, `_webdav._tcp`, `_webdavs._tcp`), remote text file edit-and-save-back, and **WebDAV speed test…** with **Copy report** and **Raw LAN comparison**.
  - Adds automatic capability detection (`X-NewExplorer-Companion: 1` + `GET /_nx/v1/caps`) unlocking 4-stream parallel byte-range downloads (`Darwin.pwrite`), 4-stream parallel chunked uploads with SHA-256 commit verification & abort cleanup, fast JSON directory listings, instant server-side subfolder search, server-side folder measurement, and server-side SHA-256 in **ⓘ Info**, with a **WebDAV mode** selector (**Auto (Companion Fast)** / **Standard WebDAV**) in **⚙︎** and the speed test sheet.
  - Ships the standalone, zero-dependency Rust Companion (`Companion/` → `newexplorer-companion.exe`, ~500 KB, built and tested in CI for Windows x86_64, macOS, and Linux) with strict root path jailing, mandatory auth by default (auto-generated random token or Basic), Windows-safe parallel upload handles, and atomic case-preserving renames.

### 0.19.36 (build 36)

- **Pure-Rust SMB2/3 Engine (`Rust (smb2)`, Milestone 2 / Option B)**:
  - Integrates the pure-Rust `vdavid/smb2` (`0.43.4`, MIT OR Apache-2.0, zero C dependencies) SMB2/3 client as a selectable **SMB engine** (**Rust (smb2)**) alongside **Pipelined (Fast)** (default) and **Legacy (8 MiB)** across **⚙︎**, **Connect to Windows**, and **SMB speed test**.
  - Supports SMB 2.0.2–3.1.1, AES-CMAC/GMAC/HMAC signing, SMB3 encryption, LZ4 compression, adaptive sliding-window pipelined reads and writes, dedicated background transfer sessions, read-size comparison, and detailed per-transfer session & timing diagnostics.
  - Adds live engine switching (`SwitchableSMBBackend`) with lazy per-engine share connection so you can switch between **Pipelined (Fast)**, **Rust (smb2)**, and **Legacy (8 MiB)** on an already-open Windows share and benchmark all three back-to-back without reconnecting.
  - Statically linked into the app binary (`libnx_smb_rust.a`), requiring no extra framework bundle for signing.

### 0.18.35 (build 35)

- **Dual-Pane & Archive Power**:
  - **Compare & Sync two panes** (`⋯ → Compare with other pane…`): highlights files only in left, only in right, newer in either pane (2 s timestamp tolerance), or differing in size, with one-tap sync of missing & newer files or selective row sync in either direction.
  - **Batch Rename** (`⋯ → Batch rename selected…`): live preview of Find & Replace (with optional extension inclusion), prefix/suffix, letter case, sequential numbering, conflict & Windows-name validation, and two-phase collision-free renaming (supporting swap cycles and shifts safely).
  - **Browse `.7z` archives like folders**: tap local `.7z` archives (including password-protected `.7z` files, with interactive password prompting) to browse and selectively unpack files without extracting the whole archive.
  - **Full-text content search (grep)**: toggle the search-inside-files icon in the pane search bar to search inside local text, config, Markdown, G-code and source files (skipping binaries) with matching line numbers and snippets.
- **Code/Text Editor & Non-Blocking Operations**:
  - **Upgraded Text & Code Editor**: adds a **Find & Replace** bar (case-sensitive toggle, match counter, Next/Previous, Replace & Replace All), **Line numbers** gutter + **Go to line**, code symbol keyboard accessory bar, syntax highlighting (OpenSCAD, G-code, JSON, CFG/YAML/INI, Markdown, source code) across both viewer and editor, and direct **Edit & save back** for text files on SFTP servers.
  - **Non-blocking background operations**: Archive Extract, Create ZIP / Compress, Duplicate & Empty Folder Scan, and OpenSCAD Export now run in a cancellable bottom bar with `ScreenWakeLock` so both panes stay browsable.
- **CAD, 3D Printing & DXF Power**:
  - **3D Inspector, Camera Presets & Section-Cut Plane**: X/Y/Z dimensions and two-point surface measurement now work on STL, 3MF, OBJ and OpenSCAD models, alongside orthographic **Camera View** presets (`Iso`, `Top`, `Front`, `Right`, `Left`, `Back`, `Bottom`) and an interactive **Section Cut** plane (`X`/`Y`/`Z` axis + slider).
  - **OpenSCAD Console & Presets**: adds an `echo()` **Console** drawer and standard OpenSCAD Customizer `<model>.json` **Presets** (load, save, delete) inside **Parameters**.
  - **G-code Print Summary & 2D Layer Preview**: `.gcode`/`.gco`/`.nc`/`.cnc` files now open in a dedicated G-code viewer with slicer metadata summary (slicer, print time, filament, layer height, nozzle/bed temperatures, build dimensions), zoomable 2D layer canvas with layer slider/steppers, **Travel** moves toggle, and **Preview | Code** switch.
  - **DXF Layers & 2D Distance Ruler**: adds a **Layers** visibility sheet and a tap-to-measure **2D Ruler** (`L · ΔX · ΔY` in drawing units).
  - **3D Model Thumbnails**: file lists now render isometric shaded thumbnails for `.stl`, `.3mf`, `.obj` and `.scad` files.
- **Networking & Media**:
  - **First-class SFTP Pane**: connect via **Connect to SFTP** in the location menu (Password or Ed25519/RSA/ECDSA SSH private key, Keychain saved servers, strict TOFU SHA-256 host-key verification before sending credentials) and browse, copy, move, rename, delete, search, inspect and edit remote text files directly inside either pane with atomic staged uploads.
  - **Dedicated SMB Transfer Connection**: background SMB transfers open a dedicated session so browsing the same Windows share in either pane stays responsive during large transfers.
  - **HEIC → JPEG for Windows Shares**: optional **⚙︎** toggle converts iPhone Photos `.heic`/`.heif` images to `.jpg` (preserving EXIF/GPS metadata) when copying to Windows shares.

### 0.18.34 (build 34)

- **Preserved folder navigation & scroll position**:
  - Hitting **Back (`‹`)**, **Parent (`↑`)**, or an address-bar breadcrumb now restores your scroll position and highlights the folder or archive you just left instead of jumping back to the top of the list (including across local folders, On My iPhone/iCloud Drive, SMB shares, archives, Photos folders, and cold relaunches).
  - Adds a **Back (`‹`)** button beside **Parent (`↑`)** and **Forward** in the pane `⋯` menu, and remembers loaded photo pages per album.
- **Color-coded file-type icons & thumbnail badges**:
  - Files without previews now show a color-coded rounded icon card with an extension badge (covering Markdown, OpenSCAD, STEP/IGES, STL/3MF/OBJ, DXF, G-code/CNC, archives, PDF, media, spreadsheets/presentations/docs, config/JSON/YAML/CFG, shell scripts, installers/IPA, source code, and generic extensions).
  - Files and Photos items that do have thumbnail previews now show a small bottom-right type badge (e.g., photo vs video play icon, PDF, DXF).
- **Persistent files/folders sorting**:
  - Sort settings persist per folder across launches, panes, and tabs, and stay synced live across panes.
  - Adds a **Folders on top** toggle, **Use as default for all folders** (inherited by newly added tabs and uncustomized folders), and **Reset folder to default** in the **Sort by** menu.
- **Quick wins**:
  - **Keep screen awake during transfers** (on by default, toggle in **⚙︎**): prevents auto-lock while transfers, SMB/LAN speed tests, storage scans, archive extraction/compression, or OpenSCAD exports are running.
  - **Copy report** in **SMB speed test**: copies a paste-ready summary of throughput, engine, SHA-256 verification, request timings, and raw LAN results in one tap.
  - **Paste-to-Verify checksums** in **ⓘ Info**: paste a SHA-256, MD5, or `SHA256.txt` line for instant green/red verification against the computed digests.
  - **Smart "Send to" target picker in Tab Mode**: when 3 or more tabs are open, long-pressing a row offers a **Send to** menu listing every eligible tab instead of sending only to the first tab.

### 0.17.33 (build 33)

- **Formatted Markdown (`.md`) preview**:
  - `.md`, `.markdown`, `.mdown`, `.mkd` and `.mkdn` files now open in a formatted offline Markdown viewer with full GitHub-Flavored Markdown (GFM) support: horizontally scrollable tables (with alignment, escaped pipes, pipes inside inline code and `<br>` breaks), headings with anchor links, fenced and indented code blocks with language badges, nested lists and task checkboxes, blockquotes and GitHub callout alerts, YAML frontmatter cards, inline bold/italic/strikethrough with intraword-underscore preservation, reference and bare links, local relative image embedding, native Light/Dark Mode styling and Find-in-page.
  - Adds a **Preview | Raw** switch in the status bar while keeping the toolbar **Edit** button and atomic text editor (refreshing the formatted view on save).
  - Hardened with JavaScript disabled, strict Content Security Policy and external link routing so untrusted Markdown files cannot run scripts or fetch remote resources.

### 0.17.32 (build 32)

- **SMB, transfer diagnostics & networking fixes**:
  - **Compare SMB read sizes** now runs both the 512 KiB and server-maximum passes through the active SMB engine (including pipelined chunk-size capping and detailed call/request/peak-inflight timings) instead of mixing Pipelined vs Legacy.
  - Hardened pipelined SMB transfers against oversized server I/O counts and zero-credit deadlocks, fixed lock-gap races when invalidating broken sessions, zeroized failed AES-CCM encryptions, and added automatic SMB share reconnection so recovery and refreshes succeed after a dropped pipelined transfer.
  - Fixed `TransferRate` stall-recovery spikes, excluded conflict-prompt wait time and metadata-only moves from average transfer speed, preserved benchmark run errors if cleanup also fails, added a fast 10 s connect timeout to **Test LAN connection** (with corrected `py -3 Scripts/lan_peer.py` hint), improved Find Devices over USB-C Ethernet and first-time Local Network permission prompts, and added SFTP cancellation, relaxed file-type detection, and coordinated iCloud uploads.
- **Files, viewer, iCloud, search, favorites, archives & text editor fixes**:
  - Replaced SwiftUI's smart-quote `TextEditor` with a code-safe `UITextView` (`smartQuotesType = .no`, `smartDashesType = .no`) with debounced stats and POSIX permission/creation-date preservation on save.
  - Fixed symlink path normalization across Storage review, breadcrumbs and subfolder search; extended folder-grant lifetimes through SHA-256 hashing; hardened SMB/local tree copies and ZIP creation against symlinks, `.NX-` staging files, and nested undownloaded iCloud stubs.
  - Protected active viewer, share, OpenSCAD export and Inbox archive temp workspaces from **Clear temporary transfer files**, cleaned up Inbox archive temp folders when closed, deduplicated subfolder search results by canonical path, skipped unreadable SMB subfolders during search/Info, deduplicated Files favorites and saved shares cleanly without overwriting **Reopen**, matched **Delete selected…** to visible filtered items, enabled audio playback with the silent switch on, deduplicated/cancelled viewer downloads, made **ⓘ Info** hashing and Photos export genuinely cancellable, and tightened single-line rename / New folder inputs.
- **OpenSCAD, CAD Inspector, 3D models & DXF fixes**:
  - Eliminated the `SCADEnv` closure retain cycle on every `.scad` evaluation, fixed `for(...)` / `{ ... }` grouping inside `difference()` and `intersection()`, propagated dynamic `$`-variables into `children()`, fixed `-2^2` precedence, `cylinder(h, r, center)`, `linear_extrude` positional args, `$preview = false` on STL export, STL/C++ cancellation, and Customizer continuation/deduplication/negative-slider input/save-conflict recovery.
  - Fixed concave `polyhedron` triangulation, overlapping variable-font glyph rendering (`NonZero` fill rule), Z-translated 2D shapes staying 2D, OCCT thread locking and mirrored 2D face orientation, CAD Inspector isolation/deselection, 3MF XML size limits, zero-overhead sequential 3D index buffers, and DXF `230`-only normals and CR-only line endings.

### 0.17.31 (build 31)

- **Fast pipelined SMB transfers (`Pipelined (Fast)` engine, Milestone 1 / Option A)**:
  - Replaces sequential 8 MiB stop-and-wait SMB reads and writes with credit-aware pipelining (`1 MiB` target chunks, up to 8 concurrent requests in flight / 8 MiB window, overlapped background disk I/O via POSIX `pread`/`pwrite`, and zero-copy scatter-gather SMB3 AES-128-CMAC signing using a reused CommonCrypto `CCCryptorRef` plus reused ECB cryptor for AES-128-CCM).
  - Introduces the `SMBBackend` protocol abstraction and a selectable **SMB engine** (`Pipelined (Fast)` default vs `Legacy (8 MiB)` for direct A/B comparison) in **⚙︎**, **Connect to Windows**, and **SMB speed test**, while keeping Build 29/30's session & timing diagnostics and read-size comparison intact.
  - Preserves `ShareRecovery` staging and cancellation semantics, draining in-flight chunks and closing remote handles cleanly on cancel, and appends average transfer speed to completion banners.

### 0.17.30 (build 30)

- In a Windows share, open the pane menu → **SMB speed test**, select **32 MiB**, enable **Compare SMB read sizes** and start. One upload stages a random file. Four downloads reuse it with two request sizes in balanced order. Compare elapsed seconds and the largest completed read in **Request timings**. The cap is 512 KiB or the negotiated maximum, whichever is smaller. The ordinary speed test and file copies continue to use the negotiated maximum.
- Each download has an independent SHA-256 check outside the timed interval. Read times include file opening, local writes and close. The server may serve cached data. One outstanding read per pass isolates the effect of request size.

### 0.17.29 (build 29)
- Ordinary file and folder Rename now uses a sheet. Both rename editors give the text room above and below its baseline and wrap long names.
- SMB speed test reports transfer call counts, session settings, local stream time, SMB call time and final flush. Request counts describe application calls. Wire-level limits may reduce a request.
- To compare raw TCP throughput on the same LAN, run `py -3 Scripts/lan_peer.py` on the Windows share host, then select **Test LAN connection** in the SMB speed test. The peer listens on TCP 49729 until Ctrl+C. It transfers memory buffers and accepts no file paths. Repeat at 32 and 128 MiB and compare whole-run speeds in each direction.

### 0.17.28 (build 28)

- Live effective transfer rate and rolling countdown for known-size copy/move operations; conflict, stall and finalization states.
- Bidirectional SMB benchmark using the same upload/download implementation, random temporary payload, SHA-256 verification and durable cleanup journal.
- Improved app-folder name lookup, optional aliases for unidentified Documents folders, larger rename sheet with contents preview and independent saved shortcut identities.

### 0.16.27 (build 27)

OpenSCAD previews accept grouped arithmetic in polygon coordinates and allow larger finite coordinate calculations. Loop and geometry limits still apply, and cancellation interrupts expression evaluation.

### 0.16.26 (build 26)

Includes build 24’s OpenSCAD viewer and exports. Editor and Customizer saves check the opened revision before atomically publishing new contents.

### 0.16.24 (build 24)

- **Fast Manifold + Clipper2 OpenSCAD engine & optimized STEP export**:
  - Opening `.scad` files, updating **Parameters** sliders, editing `.scad` code and exporting **`.stl`** now run on **Manifold 3.0.1 + Clipper2 1.5.2** with lazy module/union grouping instead of single-threaded Open CASCADE B-Rep booleans — cutting complex multi-hole/offset `.scad` 3D load times from ~1 minute to well under a second.
  - **Export STEP (`.step`)** and **Export STP (`.stp`)** evaluate Open CASCADE 7.9.3 B-Rep solids on demand with multi-threaded booleans (`SetRunParallel`), Clipper2-accelerated complex 2D offsets/projections, lazy tool-list flattening and single-pass leaf face unification.

### 0.16.23 (build 23)

- **OpenSCAD (`.scad`) 3D viewer, Customizer & CAD export**:
  - `.scad` files now open in a dedicated 3D B-Rep viewer powered by Open CASCADE Technology 7.9.3 with a **3D | Code** switch, in-place **Edit text** with live re-rendering, and **Inspect** (module assembly tree, X/Y/Z dimensions and two-point surface distance).
  - Supports OpenSCAD expressions, variables, list comprehensions, user `function` and `module` definitions with `children()`, `include <...>` / `use <...>` from the same folder, 3D primitives (`cube`, `sphere`, `cylinder`, `polyhedron`, `import` of STL/3MF/STEP/IGES), 2D primitives (`circle`, `square`, `polygon`, `text` via CoreText outlines), `linear_extrude` (including twist and scale), `rotate_extrude`, `offset` (analytic circular fillets and miters), `projection`, transforms (`translate`, `rotate`, `scale`, `mirror`, `multmatrix`), CSG (`union`, `difference`, `intersection`, `hull`, `minkowski`), colors, and `#`/`%`/`*`/`!` modifiers.
  - **Parameters (OpenSCAD Customizer)**: discovers top-level parameters (`/* [Section] */`, slider ranges `[min:step:max]`, dropdown choices, toggles, numbers, strings and vectors), updates the 3D model live, and optionally writes updated parameter defaults back into the `.scad` file.
  - **Export to `.step`, `.stp`, and `.stl`**: exports ISO-10303-21 AP214 B-Rep `.step`/`.stp` solids (preserving analytic surfaces, part names and colors) and binary `.stl` meshes either next to local `.scad` files (from the viewer **Export** menu or long-press **Export 3D model**) or via the iOS Share sheet for read-only sources.

### 0.15.22 (build 22)

- **Preview now & Browse archive** when opening files from other apps: inspect incoming STEP, DXF, 3D, text, PDF or media files in the viewer — or browse inside an incoming ZIP, RAR, TAR, TGZ or ISO — without saving a copy to a folder first.
- **Built-in plain-text, config and G-code viewer and editor**: view and edit `.txt`, `.md`, `.log`, `.cfg`, `.conf`, `.ini`, `.toml`, `.yaml`, `.json`, `.xml`, `.csv`, `.gcode`, `.nc` and source files up to 10 MB with Find, **New text file** in the ⋯ menu, **Edit text** in the viewer and row menu, line-ending and BOM/encoding preservation, and staged atomic saves.
- **Multi-root & batch-delete Storage review**: **Find duplicates and empty folders** now runs directly on **On My iPhone** and **iCloud Drive** roots (including added app folders, deduplicating overlapping grants and skipping undownloaded iCloud stubs) as well as local folders, lists the top 25 **Largest files**, supports **Select extra copies** (keeping one clean original per group) and **Select all empty folders**, previews files on tap, and removes all ticked items in a single **Delete selected…** pass.
- **SHA-256 and MD5 checksums in ⓘ Info**: single-pass streaming checksums with copyable hex digests (calculated automatically up to 64 MB and on demand for larger files).
- **Bug fixes**:
  - Case-only renames (`readme.txt` → `README.txt`) now work on local case-insensitive APFS volumes and Windows SMB shares (with crash-safe recovery on SMB disconnect).
  - Long-pressing a row and choosing **Delete…** targets only that row without overwriting existing multi-selection ticks.
  - Subfolder search (**Subfolders**) groups swipeable viewer neighbours by actual folder identity instead of display note text, **Send to** skips the same SMB folder when open in both panes, and archive/Photos → SMB copies count transfer progress bytes once instead of twice.

### 0.15.0 (build 21, superseded by build 22)

- **Preview now & Browse archive** for files opened from other apps, a plain-text, config and G-code viewer and editor, a Storage review you can act on (largest files, tap to preview, delete), and SHA-256 / MD5 checksums in ⓘ Info.
- Fixed: case-only renames on APFS and Windows shares, row **Delete…** no longer clears ticked rows, subfolder search viewer grouping, **Send to** the same Windows folder, and double-counted progress when copying from archives or Photos to a share.
- I tested these changes on my iPhone and they worked. Build 22 added support for the On My iPhone and iCloud Drive roots in Storage review, along with deleting multiple items at once.

### 0.14.0 (build 20)

- Fixed: opening, copying from or extracting RAR and other browsable archives containing non-ASCII UTF-8 entry names (such as `™` or `—`) failed on iPhone with `LibArchive.ArchiveError error 11`. Archive browsing, selective unpacking and extraction now read UTF-8 headers directly through `CArchive` in a single pass and check purgeable-aware APFS capacity for large archives.
- Use the pane location menu to add or open a favorite. In tab mode the Tabs menu opens additional independent folders and restores them on launch.
- Paste or Send while another transfer runs to queue work in order. Tap Queued to remove a waiting transfer. The active transfer has its own Cancel button. Waiting jobs are kept for this app session.
- Long-press a local 7z file and choose Extract here. Use Extract with password for encrypted 7z and ZIP files. Extraction publishes a new folder after the complete archive succeeds.
- Open Settings → SFTP connection to browse a server, download into App files or upload a file. Use password authentication and paste the server’s OpenSSH host public key from a trusted source.

### 0.14.0 (build 19, superseded by build 20)

- Favorites, extra tabs, a transfer queue for this app session, plain and encrypted 7z and ZIP extraction, and an SFTP browser.
- When I opened a RAR file with non-ASCII names (such as `™`) on my iPhone, I got `LibArchive.ArchiveError error 11`. Build 20 fixed this.

### 0.13.0 (build 18)

STEP files open with their assembly hierarchy, surface colors and individually selectable occurrences. Tap a part or choose **Inspect → Assembly tree**. Tap a branch to browse it, or use its info button to select the whole branch. **Hide selected**, **Isolate selected** and **Show all** control visibility.

The inspector shows model-axis X/Y/Z extents in millimetres. **Measure two surface points** reports straight-line distance between two taps on the displayed mesh. Curved surfaces and touch placement make this measurement approximate.

### 0.12.0 (build 17)

- STEP and IGES coordinates share storage with the renderer. Closing an unfinished model cancels native transfer, meshing and coordinate extraction. The file-read phase checks cancellation when Open CASCADE returns.
- Interrupted Windows uploads and replacements write a local recovery record. Reopen the same shared folder using the same host and account. If the destination is missing, the original regains its name. If publication was unacknowledged and both versions exist, the original is preserved alongside the destination as `Recovered-<UUID>`. Unfinished uploads restart through Paste. The clipboard lasts for the current app session.
- Folder selection and reopening now have their own blocking UI test. Simulator results are available as an Actions artifact. Shared roadmap, verification and device checks are in HANDOVER.md.

### 0.11.0 (build 16)

- **STEP and IGES**: `.step`, `.stp`, `.iges` and `.igs` files open in the 3D view, read with Open CASCADE Technology 7.9.3.
- IGES wireframes and loose curves show as lines.
- The README notes that a DXF drawing in 3D shows only its first 2,000 fills and 1,000 texts.

### 0.10.0 (build 15)

- **3D view**: STL, OBJ and 3MF models open in a 3D view. One finger turns the model, two fingers move it, pinch zooms, and double-tap fits it back.
- In the 3D view, swiping is off; the ‹ › buttons go to the previous and next file.
- DXF drawings get a **2D | 3D** switch for the main drawing. 3D faces and meshes show as surfaces.
- 3MF objects made of parts in other files, as slicers save them, with their moves and colors.

### 0.9.0 (build 14)

- **DXF viewer**: DXF drawings open in NewExplorer's own viewer, from every location. It handles text and binary files of every AutoCAD version, with lines, polylines, circles, arcs, ellipses, splines, blocks, dimensions, text, hatches, meshes and pictures.
- Layer and object colors, dashed and dotted line types, and line weights. Hidden and frozen layers are left out.
- A sheet button switches between the main drawing and its layouts, with their windows at scale.
- The drawing's size under it, in the file's units.
- DXF thumbnails in the file lists.

### 0.8.2 (build 13)

- Fixed: with the same Windows share open in both panes, cutting a file, pasting it into its own folder and choosing Replace deleted it. Moving a folder into one of its own subfolders on a share deleted the folder. Two connections to the same PC and share now count as one place.
- A move within one Windows share is a rename on the PC: instant, with no download and upload.
- Replace on a Windows share keeps the old item as a hidden backup until the new one has its name.
- After a failed, cancelled or stopped paste, the clipboard keeps only the unfinished items.

### 0.8.1 (build 12)

- Fixed: the Windows sheet stayed locked after tapping a saved share whose PC was offline. **Cancel** and swipe-down now work even while connecting.
- A computer that doesn't answer gives an error within 5 seconds instead of a 1-minute wait. This covers Connect, Show shared folders, saved shares opened from a pane's location menu, and reopening a share at launch.
- The location icon is a little bigger and has a border.
- The location menu lists On My iPhone, iCloud Drive, Open Photos and Connect to Windows first, above a divider.

### 0.8.0 (build 11)

- **Tab mode**: one pane over the whole screen, with a Chrome-style tab for each pane at the bottom. Switch with the button next to the gear.
- **Address bar** with the full path, such as `On My iPhone/Downloads/Documents`, `MSI/shared` or `Photos/Others`. Tap a part to go back to it, and the icon before it opens the location menu. It replaces the A and B pane letters.
- Rows show the date and time for files and photos, plus the size for files.
- **Send to** names the destination's address instead of the pane letter.
- Windows shares show the PC's name. The IP address appears only in Find devices.
- Build: the Files picker and Photos UI tests are reported but no longer block the build.
- Source: the bundle ID is a placeholder, and builds take yours from the `BUNDLE_ID` secret.

### 0.7.0 (build 10)

- Thumbnails for photos, videos and PDFs on this iPhone, and type icons for every other file.
- **Remember this share**: saved shares appear in the location menus and the Windows sheet, with the password in the Keychain. Swipe to forget one.
- Files on a Windows share open in the viewer after downloading and can be swiped.
- Search can include subfolders (first 500 matches). Results keep their folder for opening, Copy, Cut, Send, Share, Info and Show in folder.
- Files from other apps (Open in, Copy to) can be saved where you choose.
- Each pane reopens in the exact folder after a relaunch.
- **Find devices** (Bonjour, plus a port 445 scan of the Wi-Fi with NetBIOS names) and **Show shared folders**.
- Drag and drop between panes was tried and left out.

### 0.6.0 (build 9)

- Copies go straight into the destination: cloned on the same drive, streamed in 4 MB chunks elsewhere. Extract here and Create ZIP write next to the item without a temporary copy.
- **Cut** and Paste move items.
- Name conflicts ask Replace, Keep both or Skip, with "for all" choices, or Stop.
- A transfer bar shows MB and percent and has Cancel, and the panes stay usable.
- Only panes that show a changed location reload, in place.
- Long-press: Send to the other pane, Share and Info (folders show total size and item counts). Extract here works for every browsable archive type, also at the top of On My iPhone and iCloud Drive. **Compress selected items** makes one ZIP.
- Photos: the date order comes from Photos for the whole folder. Name and Kind sorting and search load the whole folder.
- Deleting a mixed selection at the top of On My iPhone or iCloud Drive deletes the top-level items and reports the skipped app folders.
- Selected files show their size and date. Lists are sorted once per change.

### 0.5.1 (build 8)

- **Pictures** holds camera shots, and the new **Others** folder holds every other image. Neither includes screenshots.
- **Show more photos** adds the next 150 and keeps your place.

### 0.5.0 (build 7)

- Photos opens to folders: All, Pictures, Videos, Screenshots and one per album. Pasting into an album folder adds the item to that album.
- The viewer swipes through the list and shows **Info**, with camera data for photos and details for videos.
- ZIP, RAR, TAR, TGZ and ISO archives open like read-only folders.

### 0.4.0 (build 6)

- Photos, videos and files open in NewExplorer's viewer, with Close, Share and **Send to** the other pane.
- Photos copy as Photos shows them: the edited version, and the still image of a Live Photo.
- **Sort by** Name, Date, Size or Kind, remembered per pane.
- The ✓ button shows or hides the selection circles.

### 0.3.0 (build 5)

- **On My iPhone** and **iCloud Drive** as combined lists: the top-level items plus app folders you add once. The lists are kept across relaunches and show real names. iCloud files that aren't downloaded still show and download when needed.
- After I matched the bundle ID to my signing profile, **Browse Files locations** opened original files again. Each additional app folder still needed its own grant. See [Signing and the bundle ID](README.md#signing-and-the-bundle-id).

### 0.2.0 to 0.2.2 (builds 2 to 4)

- 0.2.2: **Open a folder in this pane** and **Browse Files locations**. Each pane remembers its confirmed folder (**Reopen**). Later fixes on 0.2.2:
  - The Files app's own listing opens when a provider returns an empty folder.
  - Some selections failed with Cocoa error 257 when opening originals. I temporarily imported files as copies. Folder picks still opened in place. Version 0.3.0 restored opening original files.
- 0.2.1: empty panes offer the folder, Photos and Windows choices. Adds **Show hidden files**, and **Open Settings** when Photos access is limited.
- 0.2.0: New folder, Rename, Delete, Delete selected, selection controls and **Clear temporary transfer files**. Adds the app icon and the first unsigned IPA built by GitHub Actions.

### First builds

- Two panes with the app's own folder, a chosen folder, Photos and Windows shares.
- Copy and Paste between the panes, search, Create ZIP, and the review of duplicate files and empty folders.
- ZIP and RAR extraction.
