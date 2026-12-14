# Builds the parts of Open CASCADE Technology (OCCT) that read STEP and IGES files, as static libraries for
# Windows (x64, static C runtime), into Vendor/occt-windows, where Windows/CADHelper links nx-cad.exe from.
# GitHub Actions runs this on Windows when its cache has no copy yet; a change to this file builds a new copy.
# Same OCCT version and toolkits as Scripts/build_occt.sh (the iPhone app), plus TKPrim for nx-cad's self-test.
$ErrorActionPreference = 'Stop'

$Version = 'V7_9_3'
$Root = Split-Path -Parent $PSScriptRoot
$Work = Join-Path $Root 'build/occt-windows'
$Out = Join-Path $Root 'Vendor/occt-windows'

cmake --version | Select-Object -First 1
if (Test-Path $Work) { Remove-Item -Recurse -Force $Work }
if (Test-Path $Out) { Remove-Item -Recurse -Force $Out }
New-Item -ItemType Directory -Force -Path $Work, $Out | Out-Null
git clone --quiet --depth 1 --branch $Version https://github.com/Open-Cascade-SAS/OCCT.git "$Work/source"
if ($LASTEXITCODE -ne 0) { throw 'OCCT download failed' }

cmake -S "$Work/source" -B "$Work/build" -A x64 `
  -D CMAKE_POLICY_DEFAULT_CMP0091=NEW `
  -D CMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded `
  -D BUILD_LIBRARY_TYPE=Static `
  -D BUILD_MODULE_FoundationClasses=OFF `
  -D BUILD_MODULE_ModelingData=OFF `
  -D BUILD_MODULE_ModelingAlgorithms=OFF `
  -D BUILD_MODULE_Visualization=OFF `
  -D BUILD_MODULE_ApplicationFramework=OFF `
  -D BUILD_MODULE_DataExchange=OFF `
  -D BUILD_MODULE_DETools=OFF `
  -D BUILD_MODULE_Draw=OFF `
  -D "BUILD_ADDITIONAL_TOOLKITS=TKDESTEP;TKDEIGES;TKMesh;TKPrim" `
  -D BUILD_RELEASE_DISABLE_EXCEPTIONS=OFF `
  -D BUILD_DOC_Overview=OFF `
  -D USE_FREETYPE=OFF `
  -D USE_FREEIMAGE=OFF `
  -D USE_RAPIDJSON=OFF `
  -D USE_DRACO=OFF `
  -D USE_TBB=OFF `
  -D USE_TK=OFF `
  -D USE_OPENGL=OFF `
  -D USE_D3D=OFF `
  -D "INSTALL_DIR=$Work/install" `
  -D INSTALL_DIR_INCLUDE=include `
  -D INSTALL_DIR_LIB=lib `
  -D INSTALL_DIR_CMAKE=cmake
if ($LASTEXITCODE -ne 0) { throw 'OCCT configure failed' }
cmake --build "$Work/build" --config Release --parallel -- /m /v:minimal
if ($LASTEXITCODE -ne 0) { throw 'OCCT build failed' }
cmake --install "$Work/build" --config Release
if ($LASTEXITCODE -ne 0) { throw 'OCCT install failed' }

Copy-Item -Recurse "$Work/install/*" $Out
Copy-Item "$Work/source/LICENSE_LGPL_21.txt", "$Work/source/OCCT_LGPL_EXCEPTION.txt" $Out
# The build folder takes several GB; only the installed libraries are kept.
Remove-Item -Recurse -Force $Work
Get-ChildItem -Recurse $Out -Filter *.lib | Measure-Object -Property Length -Sum | ForEach-Object { 'Libraries: {0} files, {1:N0} MB' -f $_.Count, ($_.Sum / 1MB) }
