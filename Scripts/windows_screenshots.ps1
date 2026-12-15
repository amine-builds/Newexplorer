# CI only: installs the Companion with its setup file, runs it against a stand-in iPhone
# (Scripts/mock_iphone.py) and saves pictures of each page to output-screenshots.
$ErrorActionPreference = 'Stop'
$out = Join-Path (Get-Location) 'output-screenshots'
New-Item -ItemType Directory -Force -Path $out | Out-Null

Add-Type -AssemblyName System.Drawing
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class Win {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
  [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr h, int a, out RECT r, int s);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindowW(string c, string t);
}
'@
[Win]::SetProcessDPIAware() | Out-Null

# The window by its title (the process also owns a small hidden helper window).
function Window {
  $h = [Win]::FindWindowW([NullString]::Value, 'NewExplorer Companion')
  if ($h -eq [IntPtr]::Zero) { throw 'The Companion window was not found' }
  $h
}

function Shot($name) {
  Start-Sleep -Seconds 3
  $h = Window
  [Win]::SetForegroundWindow($h) | Out-Null
  # WebView2 stops drawing while the window is covered; give it time to draw the current page.
  Start-Sleep -Seconds 2
  $r = New-Object Win+RECT
  [Win]::DwmGetWindowAttribute($h, 9, [ref]$r, 16) | Out-Null
  $w = $r.Right - $r.Left; $h = $r.Bottom - $r.Top
  $bmp = New-Object System.Drawing.Bitmap $w, $h
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen($r.Left, $r.Top, 0, 0, $bmp.Size)
  $bmp.Save((Join-Path $out "$name.png"), [System.Drawing.Imaging.ImageFormat]::Png)
  # Also print a JPEG copy in the log, so the pictures can be checked without downloading the artifact.
  $codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' }
  $params = New-Object System.Drawing.Imaging.EncoderParameters 1
  $params.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter ([System.Drawing.Imaging.Encoder]::Quality), 80L
  $ms = New-Object System.IO.MemoryStream
  $bmp.Save($ms, $codec, $params)
  $b64 = [Convert]::ToBase64String($ms.ToArray())
  $ms.Dispose()
  Write-Host "===SHOT $name==="
  for ($i = 0; $i -lt $b64.Length; $i += 3000) { Write-Host $b64.Substring($i, [Math]::Min(3000, $b64.Length - $i)) }
  Write-Host "===END $name==="
  $g.Dispose(); $bmp.Dispose()
  Write-Host "Saved $name.png ($w x $h)"
}

# 1. Install silently, without Start with Windows. Since build 57 it goes to Program Files (the runner
#    is an administrator, so there is no prompt). Run setup twice: the second run is an update.
$setup = Get-Item 'output-companion/NewExplorer-Companion-Setup.exe'
foreach ($run in 'install', 'update') {
  $p = Start-Process $setup.FullName -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/TASKS=""' -PassThru -Wait
  if ($p.ExitCode -ne 0) { throw "Setup ($run) failed with code $($p.ExitCode)" }
}
$app = Join-Path $env:ProgramFiles 'NewExplorer Companion'
foreach ($f in 'NewExplorerCompanion.exe', 'newexplorer-companion.exe') {
  if (-not (Test-Path (Join-Path $app $f))) { throw "$f was not installed" }
}
if (Test-Path (Join-Path $env:LOCALAPPDATA 'Programs\NewExplorer Companion')) { throw 'Setup left a copy in AppData' }
$run = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name NewExplorerCompanion -ErrorAction SilentlyContinue
if ($run) { throw 'Start with Windows was unticked, but its entry is there' }
Write-Host "Installed to $app"

# 2. A stand-in iPhone and the engine talking to it over loopback instead of USB.
python -m pip install --quiet pillow
$pin = '482913'
$mock = Start-Process python -ArgumentList 'Scripts/mock_iphone.py', '27991', $pin -PassThru -WindowStyle Hidden
$share = Join-Path $env:RUNNER_TEMP 'Shared'
New-Item -ItemType Directory -Force -Path $share | Out-Null
$engine = Start-Process (Join-Path $app 'newexplorer-companion.exe') -PassThru -WindowStyle Hidden -ArgumentList `
  '--root', $share, '--port', '8088', '--ui-port', '8089', '--token', 'DEMO-TOKEN',
  '--usb-loopback-host', '127.0.0.1', '--usb-iphone-port', '27991', '--usb-reverse-port', '27992'
for ($i = 0; $i -lt 50; $i++) {
  try { Invoke-RestMethod 'http://127.0.0.1:8089/_nx_ui/health' | Out-Null; break } catch { Start-Sleep -Milliseconds 200 }
}

# A folder with a few files for the This PC page: the left pane opens it, the right pane shows This PC.
$demo = Join-Path $env:RUNNER_TEMP 'Demo'
New-Item -ItemType Directory -Force -Path (Join-Path $demo 'Projects'), (Join-Path $demo 'Photos') | Out-Null
Set-Content -Path (Join-Path $demo 'notes.txt') -Value 'NewExplorer This PC demo'
$pic = New-Object System.Drawing.Bitmap 96, 96
$pg = [System.Drawing.Graphics]::FromImage($pic)
$pg.Clear([System.Drawing.Color]::SteelBlue)
$pg.FillEllipse([System.Drawing.Brushes]::Gold, 20, 20, 56, 56)
$pic.Save((Join-Path $demo 'picture.png'), [System.Drawing.Imaging.ImageFormat]::Png)
$pg.Dispose(); $pic.Dispose()
# Build 64: 3D files for the 3D view. nx-cad.exe makes a test box as STEP and IGES; a small STL is written here.
& (Join-Path $app 'nx-cad.exe') --self-test $demo
if ($LASTEXITCODE -ne 0) { throw "The installed nx-cad.exe failed its self-test ($LASTEXITCODE)" }
$stl = "solid t`nfacet normal 0 0 1`nouter loop`nvertex 0 0 0`nvertex 40 0 0`nvertex 0 25 0`nendloop`nendfacet`nendsolid t`n"
Set-Content -Path (Join-Path $demo 'wedge.stl') -Value $stl -NoNewline
Compress-Archive -Path (Join-Path $demo 'notes.txt') -DestinationPath (Join-Path $demo 'backup.zip') -Force
# Build 67: a one-page PDF, so the grid shows a PDF thumbnail beside the 3D thumbnails.
[IO.File]::WriteAllBytes((Join-Path $demo 'guide.pdf'), [Convert]::FromBase64String('JVBERi0xLjQKMSAwIG9iago8PCAvVHlwZSAvQ2F0YWxvZyAvUGFnZXMgMiAwIFIgPj4KZW5kb2JqCjIgMCBvYmoKPDwgL1R5cGUgL1BhZ2VzIC9LaWRzIFszIDAgUl0gL0NvdW50IDEgPj4KZW5kb2JqCjMgMCBvYmoKPDwgL1R5cGUgL1BhZ2UgL1BhcmVudCAyIDAgUiAvTWVkaWFCb3ggWzAgMCA2MTIgNzkyXSAvQ29udGVudHMgNCAwIFIgL1Jlc291cmNlcyA8PCAvRm9udCA8PCAvRjEgNSAwIFIgPj4gPj4gPj4KZW5kb2JqCjQgMCBvYmoKPDwgL0xlbmd0aCA4OSA+PgpzdHJlYW0KQlQgL0YxIDI4IFRmIDYwIDcwMCBUZCAoTmV3RXhwbG9yZXIgZGVtbyBQREYpIFRqIEVUCjAuMiAwLjU4IDAuNzIgcmcgNjAgNDAwIDQ4MCAyMDAgcmUgZgplbmRzdHJlYW0KZW5kb2JqCjUgMCBvYmoKPDwgL1R5cGUgL0ZvbnQgL1N1YnR5cGUgL1R5cGUxIC9CYXNlRm9udCAvSGVsdmV0aWNhID4+CmVuZG9iagp4cmVmCjAgNgowMDAwMDAwMDAwIDY1NTM1IGYgCjAwMDAwMDAwMDkgMDAwMDAgbiAKMDAwMDAwMDA1OCAwMDAwMCBuIAowMDAwMDAwMTE1IDAwMDAwIG4gCjAwMDAwMDAyNDEgMDAwMDAgbiAKMDAwMDAwMDM3OSAwMDAwMCBuIAp0cmFpbGVyCjw8IC9TaXplIDYgL1Jvb3QgMSAwIFIgPj4Kc3RhcnR4cmVmCjQ0OQolJUVPRgo='))
$cfg = Join-Path $env:APPDATA 'NewExplorer'
New-Item -ItemType Directory -Force -Path $cfg | Out-Null
# The window keeps its layout in ui-settings.json beside the engine's config.json: two panes, the demo folder on the left.
$panes = @(@{ path = $demo; kind = 'list' }, @{ path = ''; kind = 'list' })
@{ pc = @{ mode = 'two'; active = 0; panes = $panes } } | ConvertTo-Json -Depth 5 | Set-Content -Encoding utf8NoBOM -Path (Join-Path $cfg 'ui-settings.json')

# 3. The window, first waiting for the PIN, then unlocked on each page.
Start-Process (Join-Path $app 'NewExplorerCompanion.exe') -ArgumentList '--ui-url', 'http://127.0.0.1:8089/', '--page', 'home'
Start-Sleep -Seconds 6
Shot '1-home-pin'

$session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
Invoke-WebRequest 'http://127.0.0.1:8089/' -WebSession $session -UseBasicParsing | Out-Null
Invoke-RestMethod 'http://127.0.0.1:8089/_nx_ui/pin' -Method Post -WebSession $session -ContentType 'application/json' -Body "{`"pin`":`"$pin`"}" | Out-Null
Shot '2-home-connected'

# Build 64 (NXM2 since build 65): the installed engine reads each 3D file through /_nx_ui/pc/model (STEP and IGES through nx-cad.exe).
foreach ($f in 'box.step', 'box.igs', 'wedge.stl', 'asm.step') {
  $r = Invoke-WebRequest "http://127.0.0.1:8089/_nx_ui/pc/model?path=$([uri]::EscapeDataString((Join-Path $demo $f)))" -WebSession $session -UseBasicParsing
  $b = $r.Content
  if ($b -is [string]) { $b = [System.Text.Encoding]::Latin1.GetBytes($b) }
  $magic = [System.Text.Encoding]::ASCII.GetString($b, 0, 4)
  $tris = [BitConverter]::ToUInt32($b, 8) / 9
  Write-Host "3D view: $f -> $magic, $tris triangles, $($b.Length) bytes"
  if ($magic -ne 'NXM2' -or $tris -lt 1) { throw "The 3D view couldn't read $f" }
  # Build 65: the assembly the helper's self-test wrote comes with its three parts (assembly, plate, pin).
  $parts = [BitConverter]::ToUInt32($b, 24)
  Write-Host "3D view: $f -> $parts parts"
  if ($f -eq 'asm.step' -and $parts -ne 3) { throw "The 3D view lost the parts of $f" }
}

# Build 66: an OpenSCAD file. The engine draws it through nx-cad.exe and sends the Customizer's parameters with
# it (flag 2 and a JSON block after the floats); export writes STL and STEP beside it; presets go in plate.json.
$scad = @'
/* [Size] */
// Plate width
width = 60; // [20:5:120]
depth = 30; // [10:60]
/* [Holes] */
holes = 3; // [1, 2, 3, 4]
round_holes = true;
difference() {
  cube([width, depth, 4]);
  for (i = [1:holes]) translate([i * width / (holes + 1), depth / 2, -1]) cylinder(d = 5, h = 6, $fn = round_holes ? 32 : 6);
}
echo(total = width * depth);
'@
Set-Content -Path (Join-Path $demo 'plate.scad') -Value $scad -NoNewline
$scadPath = Join-Path $demo 'plate.scad'
$set = [uri]::EscapeDataString('{"width":100}')
$r = Invoke-WebRequest "http://127.0.0.1:8089/_nx_ui/pc/model?path=$([uri]::EscapeDataString($scadPath))&set=$set" -WebSession $session -UseBasicParsing
$b = $r.Content
if ($b -is [string]) { $b = [System.Text.Encoding]::Latin1.GetBytes($b) }
$flags = [BitConverter]::ToUInt32($b, 4); $nt = [BitConverter]::ToUInt32($b, 8); $nl = [BitConverter]::ToUInt32($b, 12)
$ng = [BitConverter]::ToUInt32($b, 16); $nlg = [BitConverter]::ToUInt32($b, 20); $np = [BitConverter]::ToUInt32($b, 24)
$o = 28 + $ng * 16 + $nlg * 12
for ($i = 0; $i -lt $np; $i++) { $n = [BitConverter]::ToUInt32($b, $o + 4); $o += 8 + [Math]::Ceiling($n / 4) * 4 }
$o += ($nt + $nl) * 4
$infoLen = [BitConverter]::ToUInt32($b, $o)
$info = [System.Text.Encoding]::UTF8.GetString($b, $o + 4, $infoLen) | ConvertFrom-Json
Write-Host "OpenSCAD: plate.scad -> flags $flags, $($nt / 9) triangles, $($info.params.Count) parameters, console: $($info.console -join ' | '), error: '$($info.error)'"
if (($flags -band 2) -eq 0 -or $nt -lt 9 -or $info.params.Count -ne 4 -or $info.error) { throw "The 3D view couldn't draw plate.scad" }
if ($info.console[0] -ne 'ECHO: total = 3000') { throw "plate.scad didn't use the Customizer's width (console: $($info.console -join ' | '))" }
foreach ($fmt in 'stl', 'step') {
  $e = Invoke-RestMethod 'http://127.0.0.1:8089/_nx_ui/pc/scad/export' -Method Post -WebSession $session -ContentType 'application/json' `
    -Body (@{ path = $scadPath; format = $fmt; set = @{ width = 100 } } | ConvertTo-Json -Compress)
  $size = (Get-Item $e.path).Length
  Write-Host "OpenSCAD: exported $($e.name) ($size bytes)"
  if ($size -lt 100) { throw "The $fmt export of plate.scad is empty" }
}
$sets = @{ Wide = @{ width = 100; depth = 30; holes = 3; round_holes = $true } }
$pr = Invoke-RestMethod 'http://127.0.0.1:8089/_nx_ui/pc/scad/presets-save' -Method Post -WebSession $session -ContentType 'application/json' `
  -Body (@{ path = $scadPath; sets = $sets } | ConvertTo-Json -Compress -Depth 5)
if (-not (Test-Path (Join-Path $demo 'plate.json')) -or -not $pr.sets.Wide) { throw 'The preset for plate.scad was not saved' }
Write-Host "OpenSCAD: preset saved to plate.json"

# Build 67: ISO files open inside the app. Windows' own disc writer (IMAPI2) makes two discs from the Projects
# folder: ISO 9660 + Joliet (read by the engine) and UDF only (mounted by Windows with no drive letter).
Add-Type -TypeDefinition @'
using System; using System.IO; using System.Runtime.InteropServices; using System.Runtime.InteropServices.ComTypes;
public static class IsoOut {
  public static void Save(object stream, string path) {
    var s = (IStream)stream; var buf = new byte[65536]; IntPtr n = Marshal.AllocHGlobal(4);
    try { using (var f = File.Create(path)) { while (true) { s.Read(buf, buf.Length, n); int r = Marshal.ReadInt32(n); if (r <= 0) break; f.Write(buf, 0, r); } } }
    finally { Marshal.FreeHGlobal(n); }
  }
}
'@
$isoSrc = Join-Path $env:RUNNER_TEMP 'IsoSource'
New-Item -ItemType Directory -Force -Path (Join-Path $isoSrc 'Setup Files') | Out-Null
Set-Content -Path (Join-Path $isoSrc 'Read me first.txt') -Value 'NewExplorer ISO demo'
Copy-Item (Join-Path $demo 'wedge.stl') (Join-Path $isoSrc 'Setup Files')
foreach ($d in @(@{ name = 'disc.iso'; fs = 3 }, @{ name = 'udf-disc.iso'; fs = 4 })) {
  $fsi = New-Object -ComObject IMAPI2FS.MsftFileSystemImage
  $fsi.FileSystemsToCreate = $d.fs
  $fsi.VolumeName = 'NXDEMO'
  $fsi.Root.AddTree($isoSrc, $false)
  [IsoOut]::Save($fsi.CreateResultImage().ImageStream, (Join-Path $demo $d.name))
  $isoPath = Join-Path $demo $d.name
  $l = Invoke-RestMethod "http://127.0.0.1:8089/_nx_ui/pc/archive/list?path=$([uri]::EscapeDataString($isoPath))" -WebSession $session
  $names = $l.items | ForEach-Object { $_.inner }
  Write-Host "ISO: $($d.name) -> $($names -join ', '), mounted: $($l.mounted)"
  if (-not ($names -contains 'Read me first.txt') -or -not ($names -contains 'Setup Files/wedge.stl')) { throw "The app couldn't open $($d.name)" }
  if (($d.fs -eq 4) -ne [bool]$l.mounted) { throw "$($d.name) was read the wrong way (mounted: $($l.mounted))" }
  $v = Invoke-RestMethod "http://127.0.0.1:8089/_nx_ui/pc/archive/view?path=$([uri]::EscapeDataString($isoPath))&name=$([uri]::EscapeDataString('Read me first.txt'))" -WebSession $session
  if ((Get-Content $v.file -Raw).Trim() -ne 'NewExplorer ISO demo') { throw "Reading a file from $($d.name) gave the wrong text" }
  if ($l.mounted) {
    $letters = @(Get-DiskImage -ImagePath $isoPath | Get-Volume | Where-Object { $_.DriveLetter })
    if ($letters.Count) { throw "$($d.name) got a drive letter" }
    Invoke-RestMethod 'http://127.0.0.1:8089/_nx_ui/pc/iso/eject' -Method Post -WebSession $session -ContentType 'application/json' -Body (@{ path = $isoPath } | ConvertTo-Json -Compress) | Out-Null
    if ((Get-DiskImage -ImagePath $isoPath).Attached) { throw "$($d.name) is still mounted after Eject" }
  }
}
Remove-Item (Join-Path $demo 'udf-disc.iso')

# Build 69 (milestone 5): G-code and DXF for the viewer. A twisting tower printed in 30 layers, a sliced .gcode.3mf with
# two plates, a flat plan with layers, a block, a hatch, text and a layout sheet (Scripts/fixtures/plan.dxf), and a
# pyramid of 3D faces (Scripts/fixtures/pyramid.dxf).
function New-GCode([string]$shape, [int]$layers) {
  $inv = [Globalization.CultureInfo]::InvariantCulture
  $f = { param($v) ([double]$v).ToString('0.###', $inv) }
  $sb = [Text.StringBuilder]::new()
  foreach ($l in '; generated by PrusaSlicer 2.7.1', 'M140 S60', 'M104 S215', 'G21', 'G90', 'M82', 'G92 E0') { [void]$sb.AppendLine($l) }
  $e = 0.0
  for ($n = 1; $n -le $layers; $n++) {
    $z = 0.2 * $n
    [void]$sb.AppendLine(';LAYER_CHANGE'); [void]$sb.AppendLine(";Z:$(& $f $z)"); [void]$sb.AppendLine("G1 Z$(& $f $z) F600")
    $a = [Math]::PI / 180 * 1.5 * $n; $c = [Math]::Cos($a); $s = [Math]::Sin($a)
    $put = { param($x, $y) @((100 + $x * $c - $y * $s), (100 + $x * $s + $y * $c)) }
    if ($shape -eq 'square') { $outline = @(@(-20, -20), @(20, -20), @(20, 20), @(-20, 20), @(-20, -20)) }
    else { $outline = 0..48 | ForEach-Object { $t = 2 * [Math]::PI * $_ / 48; , @((25 * [Math]::Cos($t)), (25 * [Math]::Sin($t))) } }
    $p = & $put $outline[0][0] $outline[0][1]
    [void]$sb.AppendLine("G0 X$(& $f $p[0]) Y$(& $f $p[1])")
    for ($i = 1; $i -lt $outline.Count; $i++) { $p = & $put $outline[$i][0] $outline[$i][1]; $e += 0.4; [void]$sb.AppendLine("G1 X$(& $f $p[0]) Y$(& $f $p[1]) E$(& $f $e)") }
    if ($shape -eq 'square') {
      # Diagonal infill, turning 90 degrees every layer, with travel moves between the lines.
      $sign = if ($n % 2) { 1 } else { -1 }
      for ($k = -32; $k -le 32; $k += 4) {
        $ends = if ($k -ge 0) { @(@(($k - 18), 18), @(18, ($k - 18))) } else { @(@(-18, ($k + 18)), @(($k + 18), -18)) }
        $p = & $put $ends[0][0] ($sign * $ends[0][1]); $q = & $put $ends[1][0] ($sign * $ends[1][1]); $e += 0.6
        [void]$sb.AppendLine("G0 X$(& $f $p[0]) Y$(& $f $p[1])"); [void]$sb.AppendLine("G1 X$(& $f $q[0]) Y$(& $f $q[1]) E$(& $f $e)")
      }
    }
  }
  foreach ($l in '; filament used [mm] = 1834.2', '; filament used [g] = 5.47', '; estimated printing time (normal mode) = 42m 10s', '; layer_height = 0.2') { [void]$sb.AppendLine($l) }
  $sb.ToString()
}
Set-Content -Path (Join-Path $demo 'tower.gcode') -Value (New-GCode 'square' 30) -NoNewline
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$zip = [IO.Compression.ZipFile]::Open((Join-Path $demo 'two plates.gcode.3mf'), 'Create')
foreach ($plate in @(@(1, 'square', 12), @(2, 'round', 20))) {
  $w = [IO.StreamWriter]::new($zip.CreateEntry("Metadata/plate_$($plate[0]).gcode").Open())
  $w.Write((New-GCode $plate[1] $plate[2])); $w.Dispose()
}
$zip.Dispose()
Copy-Item (Join-Path $PSScriptRoot 'fixtures\plan.dxf'), (Join-Path $PSScriptRoot 'fixtures\pyramid.dxf') $demo
# Build 70: a Bambu-style project (print.3mf): a cube on plate 1 and a tower on plate 2, the printer and its settings,
# a picture of plate 1, and plate 2 sliced (print time and weight). The Print panel reads it through /_nx_ui/pc/3mf-info.
function Cube-Xml($id, $name, $sx, $sy, $sz) {
  $v = @(@(0,0,0), @($sx,0,0), @($sx,$sy,0), @(0,$sy,0), @(0,0,$sz), @($sx,0,$sz), @($sx,$sy,$sz), @(0,$sy,$sz)) | ForEach-Object { "<vertex x=`"$($_[0] - $sx / 2)`" y=`"$($_[1] - $sy / 2)`" z=`"$($_[2])`"/>" }
  $t = @(@(0,2,1), @(0,3,2), @(4,5,6), @(4,6,7), @(0,1,5), @(0,5,4), @(1,2,6), @(1,6,5), @(2,3,7), @(2,7,6), @(3,0,4), @(3,4,7)) | ForEach-Object { "<triangle v1=`"$($_[0])`" v2=`"$($_[1])`" v3=`"$($_[2])`"/>" }
  "<object id=`"$id`" name=`"$name`" type=`"model`"><mesh><vertices>$($v -join '')</vertices><triangles>$($t -join '')</triangles></mesh></object>"
}
$model = "<?xml version=`"1.0`" encoding=`"UTF-8`"?><model unit=`"millimeter`" xmlns=`"http://schemas.microsoft.com/3dmanufacturing/core/2015/02`"><resources>$(Cube-Xml 2 'Cube' 30 30 30)$(Cube-Xml 4 'Tower' 20 20 80)</resources><build><item objectid=`"2`" transform=`"1 0 0 0 1 0 0 0 1 128 128 0`"/><item objectid=`"4`" transform=`"1 0 0 0 1 0 0 0 1 435.2 128 0`"/></build></model>"
$project = '{"printer_model":"Bambu Lab A1","printer_settings_id":"Bambu Lab A1 0.4 nozzle","nozzle_diameter":["0.4"],"printable_area":["0x0","256x0","256x256","0x256"],"printable_height":"256","layer_height":"0.2","initial_layer_print_height":"0.2","wall_loops":"2","top_shell_layers":"5","bottom_shell_layers":"3","sparse_infill_density":"15%","sparse_infill_pattern":"grid","enable_support":"0","brim_type":"auto_brim","nozzle_temperature":["220","250"],"curr_bed_type":"Textured PEI Plate","textured_plate_temp":["65","70"],"filament_colour":["#2F6FDE","#F2A33A"],"filament_type":["PLA","PETG"],"filament_settings_id":["Bambu PLA Basic @BBL A1","Generic PETG"],"print_settings_id":"0.20mm Standard @BBL A1"}'
$settingsXml = '<?xml version="1.0" encoding="UTF-8"?><config><object id="2"><metadata key="name" value="Cube"/></object><object id="4"><metadata key="name" value="Tower"/></object><plate><metadata key="plater_id" value="1"/><metadata key="plater_name" value="Cube"/><model_instance><metadata key="object_id" value="2"/><metadata key="instance_id" value="0"/></model_instance></plate><plate><metadata key="plater_id" value="2"/><metadata key="plater_name" value="Tower"/><model_instance><metadata key="object_id" value="4"/><metadata key="instance_id" value="0"/></model_instance></plate></config>'
$sliceXml = '<?xml version="1.0" encoding="UTF-8"?><config><plate><metadata key="index" value="2"/><metadata key="prediction" value="5520"/><metadata key="weight" value="18.40"/><object identify_id="7" name="Tower" skipped="false"/><filament id="2" type="PETG" color="#F2A33A" used_m="6.02" used_g="18.40"/></plate></config>'
$zip = [IO.Compression.ZipFile]::Open((Join-Path $demo 'print.3mf'), 'Create')
foreach ($e in @(@('3D/3dmodel.model', $model), @('Metadata/project_settings.config', $project), @('Metadata/model_settings.config', $settingsXml), @('Metadata/slice_info.config', $sliceXml))) {
  $w = [IO.StreamWriter]::new($zip.CreateEntry($e[0]).Open()); $w.Write($e[1]); $w.Dispose()
}
[IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, (Join-Path $demo 'picture.png'), 'Metadata/plate_1.png') | Out-Null
$zip.Dispose()
$pinfo = Invoke-RestMethod "http://127.0.0.1:8089/_nx_ui/pc/3mf-info?path=$([uri]::EscapeDataString((Join-Path $demo 'print.3mf')))" -WebSession $session
Write-Host "3MF print info: $($pinfo.printer.model), bed $($pinfo.printer.bed.w) x $($pinfo.printer.bed.d), plates $(@($pinfo.plates).Count), plate 2 $($pinfo.plates[1].timeText) $($pinfo.plates[1].weight) g, $(@($pinfo.settings).Count) settings"
if ($pinfo.printer.model -ne 'Bambu Lab A1' -or @($pinfo.plates).Count -ne 2 -or $pinfo.plates[1].time -ne 5520 -or -not $pinfo.plates[0].picture -or @($pinfo.plates[1].items)[0] -ne 1) { throw "The Print panel couldn't read print.3mf" }
foreach ($g in @(@('tower.gcode', 30, 0), @('two plates.gcode.3mf', 12, 2))) {
  $r = Invoke-WebRequest "http://127.0.0.1:8089/_nx_ui/pc/gcode?path=$([uri]::EscapeDataString((Join-Path $demo $g[0])))" -WebSession $session -UseBasicParsing
  $b = $r.Content
  if ($b -is [string]) { $b = [System.Text.Encoding]::Latin1.GetBytes($b) }
  $n = [BitConverter]::ToUInt32($b, 0); $head = [Text.Encoding]::UTF8.GetString($b, 4, $n) | ConvertFrom-Json
  Write-Host "G-code: $($g[0]) -> $($head.layers.Count) layers, $($head.slicer), $($head.time), plates: $($head.plates -join ',')"
  if ($head.layers.Count -ne $g[1] -or $head.slicer -ne 'PrusaSlicer' -or @($head.plates).Count -ne $g[2]) { throw "The viewer couldn't read $($g[0])" }
}
$code = Invoke-WebRequest "http://127.0.0.1:8089/_nx_ui/pc/gcode-code?path=$([uri]::EscapeDataString((Join-Path $demo 'two plates.gcode.3mf')))&plate=2" -WebSession $session -UseBasicParsing
if ([Text.Encoding]::UTF8.GetString([byte[]]$code.Content) -notmatch 'PrusaSlicer') { throw "The Code tab got no G-code for plate 2" }
foreach ($x in @(@('plan.dxf', 2, $false), @('pyramid.dxf', 1, $true))) {
  $d = Invoke-RestMethod "http://127.0.0.1:8089/_nx_ui/pc/dxf?path=$([uri]::EscapeDataString((Join-Path $demo $x[0])))" -WebSession $session
  Write-Host "DXF: $($x[0]) -> sheets $(($d.sheets | ForEach-Object { $_.name }) -join ', '), unit $($d.unit), 3D $($d.has3d), $(@($d.sheets[0].scene.paths).Count) lines, $(@($d.sheets[0].scene.labels).Count) texts"
  if (@($d.sheets).Count -ne $x[1] -or $d.unit -ne 'mm' -or [bool]$d.has3d -ne $x[2]) { throw "The viewer couldn't read $($x[0])" }
}

# Build 67: thumbnails made by the engine for a picture, a PDF (Windows' PDF reader) and 3D files (drawn like the iPhone's).
foreach ($f in 'picture.png', 'guide.pdf', 'wedge.stl', 'box.step', 'plate.scad') {
  $r = Invoke-WebRequest "http://127.0.0.1:8089/_nx_ui/pc/thumb?px=96&path=$([uri]::EscapeDataString((Join-Path $demo $f)))" -WebSession $session -UseBasicParsing
  $b = $r.Content
  if ($b -is [string]) { $b = [System.Text.Encoding]::Latin1.GetBytes($b) }
  Write-Host "Thumbnail: $f -> $($r.Headers['Content-Type']), $($b.Length) bytes"
  if ($b.Length -lt 200 -or $b[0] -ne 0xFF -or $b[1] -ne 0xD8) { throw "No thumbnail for $f" }
}

foreach ($page in 'thispc', 'photos', 'files', 'settings') {
  [Win]::SetForegroundWindow((Window)) | Out-Null
  Start-Process (Join-Path $app 'NewExplorerCompanion.exe') -ArgumentList '--page', $page
  Shot "3-$page"
}

$running = Get-Process NewExplorerCompanion -ErrorAction SilentlyContinue
if (-not $running) { throw 'The Companion window closed by itself' }
$running | Stop-Process -Force

# Build 64: the window again, opening a STEP file (read by nx-cad.exe) in the 3D view at start; since build 65 the
# two-part assembly, so the shot shows the 3D tools and the Parts button.
@{ pc = @{ mode = 'two'; active = 0; panes = $panes }; openOnStart = (Join-Path $demo 'asm.step') } | ConvertTo-Json -Depth 5 | Set-Content -Encoding utf8NoBOM -Path (Join-Path $cfg 'ui-settings.json')
Start-Process (Join-Path $app 'NewExplorerCompanion.exe') -ArgumentList '--ui-url', 'http://127.0.0.1:8089/', '--page', 'thispc'
Start-Sleep -Seconds 12
Shot '4-3d-view-step'
Get-Process NewExplorerCompanion -ErrorAction SilentlyContinue | Stop-Process -Force

# Build 66: the window opening plate.scad, with the Customizer open beside the model.
@{ pc = @{ mode = 'two'; active = 0; panes = $panes }; openOnStart = $scadPath } | ConvertTo-Json -Depth 5 | Set-Content -Encoding utf8NoBOM -Path (Join-Path $cfg 'ui-settings.json')
Start-Process (Join-Path $app 'NewExplorerCompanion.exe') -ArgumentList '--ui-url', 'http://127.0.0.1:8089/', '--page', 'thispc'
Start-Sleep -Seconds 12
Shot '5-3d-view-scad'
Get-Process NewExplorerCompanion -ErrorAction SilentlyContinue | Stop-Process -Force

# Build 67: the demo folder as a grid, so the shot shows the iPhone-style icons and the picture, PDF and 3D thumbnails.
$gridPanes = @(@{ path = $demo; kind = 'grid' }, @{ path = $demo; kind = 'list' })
@{ pc = @{ mode = 'two'; active = 0; panes = $gridPanes } } | ConvertTo-Json -Depth 5 | Set-Content -Encoding utf8NoBOM -Path (Join-Path $cfg 'ui-settings.json')
Start-Process (Join-Path $app 'NewExplorerCompanion.exe') -ArgumentList '--ui-url', 'http://127.0.0.1:8089/', '--page', 'thispc'
Start-Sleep -Seconds 12
Shot '6-icons-and-thumbnails'
Get-Process NewExplorerCompanion -ErrorAction SilentlyContinue | Stop-Process -Force

# Build 68: section cuts with filled cut faces. plate.scad cut along Y through its three holes (the cut face is solid,
# the holes stay open); then asm.step with only the Pin cut along X while the base plate stays whole.
@{ pc = @{ mode = 'two'; active = 0; panes = $panes }; openOnStart = $scadPath; openCut = @{ axis = 1; t = 0.5; az = 1.25; el = 0.55 } } | ConvertTo-Json -Depth 5 | Set-Content -Encoding utf8NoBOM -Path (Join-Path $cfg 'ui-settings.json')
Start-Process (Join-Path $app 'NewExplorerCompanion.exe') -ArgumentList '--ui-url', 'http://127.0.0.1:8089/', '--page', 'thispc'
Start-Sleep -Seconds 12
Shot '7-cut-solid-with-holes'
Get-Process NewExplorerCompanion -ErrorAction SilentlyContinue | Stop-Process -Force
@{ pc = @{ mode = 'two'; active = 0; panes = $panes }; openOnStart = (Join-Path $demo 'asm.step'); openCut = @{ axis = 0; t = 0.5; part = 2; az = 0.45; el = 0.5 } } | ConvertTo-Json -Depth 5 | Set-Content -Encoding utf8NoBOM -Path (Join-Path $cfg 'ui-settings.json')
Start-Process (Join-Path $app 'NewExplorerCompanion.exe') -ArgumentList '--ui-url', 'http://127.0.0.1:8089/', '--page', 'thispc'
Start-Sleep -Seconds 12
Shot '8-cut-selected-part'
Get-Process NewExplorerCompanion -ErrorAction SilentlyContinue | Stop-Process -Force

# Build 69: the G-code and DXF viewers. The tower at layer 18 with travel moves; the sliced 3MF's plate menu; the plan
# with its Layers list; its layout sheet with the window onto the plan and a measurement; the pyramid in 3D.
foreach ($v in @(
    @('tower.gcode', @{ layer = 17; travel = $true }, '9-gcode-layers'),
    @('two plates.gcode.3mf', @{ layer = 11 }, '10-gcode-3mf-plates'),
    @('plan.dxf', @{ layers = $true }, '11-dxf-layers'),
    @('plan.dxf', @{ sheet = 1; measure = $true }, '12-dxf-layout-measure'),
    @('pyramid.dxf', @{ three = $true }, '13-dxf-3d'))) {
  @{ pc = @{ mode = 'two'; active = 0; panes = $panes }; openOnStart = (Join-Path $demo $v[0]); openPlan = $v[1] } | ConvertTo-Json -Depth 5 | Set-Content -Encoding utf8NoBOM -Path (Join-Path $cfg 'ui-settings.json')
  Start-Process (Join-Path $app 'NewExplorerCompanion.exe') -ArgumentList '--ui-url', 'http://127.0.0.1:8089/', '--page', 'thispc'
  Start-Sleep -Seconds 12
  Shot $v[2]
  Get-Process NewExplorerCompanion -ErrorAction SilentlyContinue | Stop-Process -Force
}
# Build 70: the 3MF Print panel (all plates with their beds; plate 1 on an A1 mini's bed), and the globe dragged
# up past the top (free turning, like the iPhone).
foreach ($v in @(
    @('print.3mf', @{ openPrint = @{ plate = -1 } }, '14-3mf-print-all-plates'),
    @('print.3mf', @{ openPrint = @{ plate = 0; bed = 'a1mini' } }, '15-3mf-plate-on-other-bed'),
    @('wedge.stl', @{ openGlobe = @{ dx = 0; dy = -110 } }, '16-globe-over-the-top'))) {
  $set = @{ pc = @{ mode = 'two'; active = 0; panes = $panes }; openOnStart = (Join-Path $demo $v[0]) }
  foreach ($k in $v[1].Keys) { $set[$k] = $v[1][$k] }
  $set | ConvertTo-Json -Depth 5 | Set-Content -Encoding utf8NoBOM -Path (Join-Path $cfg 'ui-settings.json')
  Start-Process (Join-Path $app 'NewExplorerCompanion.exe') -ArgumentList '--ui-url', 'http://127.0.0.1:8089/', '--page', 'thispc'
  Start-Sleep -Seconds 12
  Shot $v[2]
  Get-Process NewExplorerCompanion -ErrorAction SilentlyContinue | Stop-Process -Force
}

# Build 70: the Compact layout on each page (Settings > Appearance > Layout, or the button beside the window buttons).
@{ pc = @{ mode = 'two'; active = 0; panes = $panes }; appear = @{ compact = $true } } | ConvertTo-Json -Depth 5 | Set-Content -Encoding utf8NoBOM -Path (Join-Path $cfg 'ui-settings.json')
Start-Process (Join-Path $app 'NewExplorerCompanion.exe') -ArgumentList '--ui-url', 'http://127.0.0.1:8089/', '--page', 'home'
Start-Sleep -Seconds 10
Shot '17-compact-home'
foreach ($page in 'thispc', 'photos', 'files', 'settings') {
  [Win]::SetForegroundWindow((Window)) | Out-Null
  Start-Process (Join-Path $app 'NewExplorerCompanion.exe') -ArgumentList '--page', $page
  Shot "17-compact-$page"
}
Get-Process NewExplorerCompanion -ErrorAction SilentlyContinue | Stop-Process -Force
Stop-Process -Id $engine.Id -Force -ErrorAction SilentlyContinue
Stop-Process -Id $mock.Id -Force -ErrorAction SilentlyContinue
