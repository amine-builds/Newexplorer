# CI only, after windows_screenshots.ps1 has installed the Companion. Build 80 (NX080-01): the engine starts as it does at
# sign-in, in the background with a console of its own, and its tray icon is asked to open NewExplorer five times. Each time
# NewExplorerCompanion.exe has to start. Up to Build 79 this could fail at random: the engine let go of its console but kept
# the console's handle numbers, and once Windows had given those to something else, no other program could be started.
param([string]$App = (Join-Path $env:ProgramFiles 'NewExplorer Companion'), [int]$Times = 5)
$ErrorActionPreference = 'Stop'
$engineExe = Join-Path $App 'newexplorer-companion.exe'
$settings = Join-Path $env:APPDATA 'NewExplorer'
$log = Join-Path $settings 'companion.log'
$failed = 'Window failed to start', "NewExplorerCompanion.exe isn't beside the engine"

function LogCount([string]$text) {
  if (-not (Test-Path $log)) { return 0 }
  @(Select-String -Path $log -SimpleMatch $text).Count
}

function WaitFor([scriptblock]$what, [int]$seconds) {
  for ($i = 0; $i -lt $seconds * 5; $i++) {
    if (& $what) { return $true }
    Start-Sleep -Milliseconds 200
  }
  $false
}

function EngineAnswers {
  $port = 8089
  $config = Join-Path $settings 'config.json'
  if (Test-Path $config) { $port = (Get-Content $config -Raw | ConvertFrom-Json).ui_port }
  try { [bool](Invoke-RestMethod "http://127.0.0.1:$port/_nx_ui/health" -TimeoutSec 2).ok } catch { $false }
}

$running = @(Get-Process newexplorer-companion, NewExplorerCompanion -ErrorAction SilentlyContinue)
if ($running.Count) {
  if (-not $env:GITHUB_ACTIONS) { throw 'NewExplorer Companion is running. This check is for the GitHub runner.' }
  # Left by the screenshots.
  $running | Stop-Process -Force
  Start-Sleep -Seconds 2
}
$badBefore = ($failed | ForEach-Object { LogCount $_ } | Measure-Object -Sum).Sum
$engine = Start-Process $engineExe -ArgumentList '--background' -PassThru
try {
  if (-not (WaitFor { EngineAnswers } 30)) { throw 'The engine did not start' }
  for ($n = 1; $n -le $Times; $n++) {
    $opened = LogCount 'Window launched'
    # A second start without a window of its own asks the running engine's tray icon to open NewExplorer.
    Start-Process $engineExe -Wait
    if (-not (WaitFor { Get-Process NewExplorerCompanion -ErrorAction SilentlyContinue } 20)) { throw "Time ${n}: the window did not open from the tray" }
    if (-not (WaitFor { (LogCount 'Window launched') -gt $opened } 10)) { throw "Time ${n}: the engine did not record the start of the window" }
    if ($engine.HasExited) { throw "Time ${n}: the engine stopped" }
    Start-Sleep -Seconds 3
    $window = @(Get-Process NewExplorerCompanion -ErrorAction SilentlyContinue)
    if (-not $window.Count) { throw "Time ${n}: the window closed by itself" }
    Write-Host "Time ${n}: NewExplorer opened from the tray"
    $window | Stop-Process -Force
    if (-not (WaitFor { -not (Get-Process NewExplorerCompanion -ErrorAction SilentlyContinue) } 10)) { throw "Time ${n}: the window did not close" }
  }
  $bad = ($failed | ForEach-Object { LogCount $_ } | Measure-Object -Sum).Sum - $badBefore
  if ($bad) { throw "The engine recorded $bad failed starts of the window" }
  if (LogCount '"stage":"panic"') { throw 'The engine recorded a crash' }
} finally {
  Get-Process NewExplorerCompanion -ErrorAction SilentlyContinue | Stop-Process -Force
  if (-not $engine.HasExited) { Stop-Process -Id $engine.Id -Force }
}
Write-Host "NewExplorer opened from the tray $Times of $Times times"
