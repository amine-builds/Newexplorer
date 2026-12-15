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
Stop-Process -Id $engine.Id -Force -ErrorAction SilentlyContinue
Stop-Process -Id $mock.Id -Force -ErrorAction SilentlyContinue
