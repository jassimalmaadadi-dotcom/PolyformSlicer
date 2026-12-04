$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'This test requires a disposable GitHub-hosted Windows account.'
}
function Run-Checked($file, [string[]]$arguments, [int]$expected = 0) {
    $process = Start-Process -FilePath $file -ArgumentList $arguments -Wait -PassThru
    if ($process.ExitCode -ne $expected) { throw "$file returned $($process.ExitCode); expected $expected" }
}
$package = Join-Path $env:RUNNER_TEMP 'companion-package'
$setup = Join-Path $package 'Setup.exe'
$installed = Join-Path $env:LOCALAPPDATA 'Programs\PolyformSlicer Companion'
$vault = Join-Path $env:LOCALAPPDATA 'PolyformSlicer Companion'
$shortcut = Join-Path ([Environment]::GetFolderPath('Programs')) 'PolyformSlicer Companion.lnk'
$key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\PolyformSlicerCompanion'
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
if ((Test-Path $installed) -or (Test-Path $vault) -or (Test-Path $shortcut) -or (Test-Path $key)) {
    throw 'The runner profile already has Companion data.'
}
$os = Get-CimInstance Win32_OperatingSystem
Write-Host "$($os.Caption), build $($os.BuildNumber), runner $env:RUNNER_ARCH"
$nativeX64 = $env:RUNNER_ARCH -eq 'X64'
if ($nativeX64) {
    Run-Checked $setup @('/S')
    if (!(Test-Path $shortcut) -or (Get-ItemPropertyValue $key 'InstallLocation') -ne $installed) {
        throw 'Missing Start menu shortcut or install registration'
    }
    $app = $installed
    Write-Host 'Per-user x64 installer passed'
} else {
    # The installer targets native x64. Exercise the same x64 payload through Windows 11 emulation.
    Run-Checked $setup @('/S') 2
    Expand-Archive -Path (Join-Path $package 'companion.zip') -DestinationPath $package
    $app = Join-Path $package 'PolyformSlicer Companion'
    Write-Host 'Windows 11 ARM64 installer guard passed; using portable x64 package'
}
foreach ($file in @('LICENSE', 'THIRD_PARTY_NOTICES.md', 'RUNTIME-NOTICES.md', 'CORRESPONDING-SOURCE.md',
                    'notices/PROJECT-THIRD-PARTY-NOTICES.md', 'notices/NSIS-COPYING.txt',
                    'notices/mingw-w64/COPYING', 'notices/cpython/LICENSE.cpython.txt',
                    'notices/cryptography-Rust-NOTICES.txt', 'notices/cryptography-OpenSSL-LICENSE.txt')) {
    if (!(Test-Path -LiteralPath (Join-Path $app $file) -PathType Leaf)) { throw "Missing distribution notice: $file" }
}
if ((Get-FileHash (Join-Path $app 'LICENSE')).Hash -ne (Get-FileHash 'LICENSE').Hash -or
    (Get-FileHash (Join-Path $app 'notices/PROJECT-THIRD-PARTY-NOTICES.md')).Hash -ne (Get-FileHash 'THIRD_PARTY_NOTICES.md').Hash) {
    # Git may check out text as CRLF on Windows; compare the installed text to the committed source.
    foreach ($pair in @(@('LICENSE','LICENSE'), @('THIRD_PARTY_NOTICES.md','notices/PROJECT-THIRD-PARTY-NOTICES.md'))) {
        $source = [string]::Join("`n", (Get-Content -LiteralPath $pair[0]))
        $packed = [string]::Join("`n", (Get-Content -LiteralPath (Join-Path $app $pair[1])))
        if ($source -cne $packed) { throw "Project notice does not match the checkout: $($pair[0])" }
    }
}
$expectedSource = 'https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.0-beta.12468/PolyformSlicer-Companion-Windows-124.68-source.tar.gz'
if (!(Get-Content -Raw -LiteralPath (Join-Path $app 'CORRESPONDING-SOURCE.md')).Contains($expectedSource)) {
    throw 'Missing corresponding project source URL'
}
$zeroconf = Get-FileHash (Join-Path $app 'notices/zeroconf-0.154.0.tar.gz')
if ($zeroconf.Hash -ne '830315497af9bbd75924c2218cd3b64f0bde0e808ee316aabb5d9288836c0c43') {
    throw 'Bundled zeroconf source digest differs from the pinned source'
}
Write-Host 'Installed license, dependency notices and corresponding sources passed'
$launcher = Join-Path $app 'PolyformSlicer Companion.exe'
$bundled = Join-Path $app 'runtime\python.exe'
foreach ($binary in @($setup, $launcher)) {
    $info = (Get-Item -LiteralPath $binary).VersionInfo
    $version = @($info.FileMajorPart, $info.FileMinorPart, $info.FileBuildPart, $info.FilePrivatePart) -join '.'
    if ($version -ne '0.1.0.12468') { throw "Unexpected Windows file version $version for $binary" }
}
$dashboardTest = Join-Path $PSScriptRoot '../tests/test_device_rows.py'
@'
import runpy
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace

installed = Path(sys.argv[1]).resolve()
sys.path.insert(0, str(installed))
from controller.windows import app
if Path(app.__file__).resolve() != installed / "controller/windows/app.py":
    raise SystemExit("Fleet tests must exercise the installed dashboard")
tests = SimpleNamespace(**runpy.run_path(sys.argv[2]))
suite = unittest.defaultTestLoader.loadTestsFromModule(tests)
result = unittest.TextTestRunner(verbosity=2).run(suite)
if not result.wasSuccessful() or result.skipped or result.testsRun < 5:
    raise SystemExit("Installed fleet dashboard scenarios failed or skipped")
'@ | & $bundled -I -B - $app $dashboardTest
if ($LASTEXITCODE -ne 0) { throw "Installed fleet dashboard tests returned $LASTEXITCODE" }
$check = Start-Process -FilePath $launcher -ArgumentList '--self-test' -Wait -PassThru
$report = Get-ChildItem (Join-Path $env:TEMP 'PolyformSlicer-Companion-self-test-*.json') |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
if (!$report) { throw 'Packaged self-test did not write its report' }
Get-Content -Raw -LiteralPath $report.FullName
if ($check.ExitCode -ne 0) { throw "Packaged self-test returned $($check.ExitCode)" }
& $bundled -I -B "$PSScriptRoot\lifecycle.py" $app
if ($LASTEXITCODE -ne 0) { throw "Installed lifecycle test returned $LASTEXITCODE" }
if ($nativeX64) {
    Run-Checked (Join-Path $app 'Uninstall.exe') @('/S')
    $deadline = (Get-Date).AddSeconds(30)
    while ((Test-Path $app) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
    if ((Test-Path $app) -or (Test-Path $shortcut) -or (Test-Path $key)) { throw 'Uninstall left registered payload' }
    if ((Test-Path $runKey) -and ((Get-Item $runKey).GetValueNames() -contains 'PolyformSlicerCompanion')) {
        throw 'Uninstall left the launch-at-sign-in entry'
    }
    if (!(Test-Path (Join-Path $vault 'installation.dpapi'))) { throw 'Uninstall removed the user setup' }
    Write-Host 'Per-user uninstall and preservation of encrypted paired state passed'
}
