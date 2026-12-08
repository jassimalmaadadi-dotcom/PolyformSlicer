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
$installed = Join-Path $env:LOCALAPPDATA 'Programs\Polyform Slicer Companion'
$vault = Join-Path $env:LOCALAPPDATA 'PolyformSlicer Companion'
$shortcut = Join-Path ([Environment]::GetFolderPath('Programs')) 'Polyform Slicer Companion.lnk'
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
    $app = Join-Path $package 'Polyform Slicer Companion'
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
$expectedSource = 'https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.1-beta.12471/Polyform-Slicer-Companion-Windows-124.71-source.tar.gz'
if (!(Get-Content -Raw -LiteralPath (Join-Path $app 'CORRESPONDING-SOURCE.md')).Contains($expectedSource)) {
    throw 'Missing corresponding project source URL'
}
$zeroconf = Get-FileHash (Join-Path $app 'notices/zeroconf-0.154.0.tar.gz')
if ($zeroconf.Hash -ne '830315497af9bbd75924c2218cd3b64f0bde0e808ee316aabb5d9288836c0c43') {
    throw 'Bundled zeroconf source digest differs from the pinned source'
}
Write-Host 'Installed license, dependency notices and corresponding sources passed'
$launcher = Join-Path $app 'Polyform Slicer Companion.exe'
$bundled = Join-Path $app 'runtime\python.exe'
foreach ($binary in @($setup, $launcher)) {
    $info = (Get-Item -LiteralPath $binary).VersionInfo
    $version = @($info.FileMajorPart, $info.FileMinorPart, $info.FileBuildPart, $info.FilePrivatePart) -join '.'
    if ($info.ProductName -cne 'Polyform Slicer Companion') { throw "Incorrect product branding on $binary" }
    if ($version -ne '0.1.0.12471') { throw "Unexpected Windows file version $version for $binary" }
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
if not result.wasSuccessful() or result.skipped or result.testsRun < 7:
    raise SystemExit("Installed fleet dashboard scenarios failed or skipped")
'@ | & $bundled -I -B - $app $dashboardTest
if ($LASTEXITCODE -ne 0) { throw "Installed fleet dashboard tests returned $LASTEXITCODE" }
$check = Start-Process -FilePath $launcher -ArgumentList '--self-test' -Wait -PassThru
$report = Get-ChildItem (Join-Path $env:TEMP 'Polyform-Slicer-Companion-self-test-*.json') |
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

    # Exercise the exact previously published installer and the current staged
    # installer with this runner's original DPAPI identity and synthetic data.
    $versions = @(
        @{ Build = '124.69'; Tag = '12469'; Name = 'PolyformSlicer Companion'; Asset = 'PolyformSlicer-Companion-Windows-x64-Setup.exe'; Hash = '1891b4577fc2083444ccb8ce3f9c861a0f4fef81a55f144953327091827a8892' }
        @{ Build = '124.70'; Tag = '12470'; Name = 'Polyform Slicer Companion'; Asset = 'Polyform-Slicer-Companion-Windows-x64-Setup.exe'; Hash = 'e93c26ef841682488c8a40fec14372d40b69510f4f5d9a260fe75518862a654d' }
    )
    foreach ($prior in $versions) {
        $previousSetup = Join-Path $package ("previous-" + $prior.Build + "-Setup.exe")
        $previousUrl = "https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.0-beta.$($prior.Tag)/$($prior.Asset)"
        Invoke-WebRequest -Uri $previousUrl -OutFile $previousSetup
        if ((Get-FileHash $previousSetup).Hash -ne $prior.Hash) {
            throw 'Unexpected previous Windows release hash'
        }
        Run-Checked $previousSetup @('/S')
        $old = Join-Path (Join-Path $env:LOCALAPPDATA Programs) $prior.Name
        $oldShortcut = Join-Path ([Environment]::GetFolderPath('Programs')) ($prior.Name + '.lnk')
        $profileReceipt = Join-Path $package 'encrypted-record-hashes.json'
        & (Join-Path $old 'runtime\python.exe') -I -B "$PSScriptRoot\upgrade_profile.py" $old seed $profileReceipt
        if ($LASTEXITCODE -ne 0) { throw 'Previous release could not seed its synthetic DPAPI profile' }
        Write-Host "Installed prior uninstaller digest: $((Get-FileHash (Join-Path $old 'Uninstall.exe')).Hash)"
        if ($prior.Build -eq '124.70') {
            $unknown = Join-Path $old 'preserve-this-file.txt'
            Set-Content -LiteralPath $unknown 'synthetic user file'
            Run-Checked $setup @('/S') 2
            if ((Get-ItemPropertyValue $key 'DisplayVersion') -cne 'v0.1 Beta (124.70)' -or !(Test-Path $unknown)) {
                throw 'Setup modified an unrecognized installation'
            }
            Remove-Item -LiteralPath $unknown
        }
        Run-Checked $setup @('/S')
        if ($old -ine $app -and ((Test-Path $oldShortcut) -or (Test-Path (Join-Path $old 'PolyformSlicer Companion.exe')))) {
            throw 'Upgrade left a legacy shortcut or launcher'
        }
        $brandRegistration = Get-ItemProperty $key
        if ($brandRegistration.DisplayName -cne 'Polyform Slicer Companion' -or $brandRegistration.InstallLocation -cne $app -or $brandRegistration.DisplayVersion -cne 'v0.1 Beta (124.71)') {
            throw 'The branded installation did not retain the existing registration identity'
        }
        $newShortcut = (New-Object -ComObject WScript.Shell).CreateShortcut($shortcut)
        if ($newShortcut.TargetPath -ine $launcher -or (Get-Item $runKey).GetValue('PolyformSlicerCompanion') -cne ('"' + $launcher + '" --startup')) {
            throw 'The previous login preference or Start shortcut does not launch the new executable'
        }
        & $bundled -I -B "$PSScriptRoot\upgrade_profile.py" $app verify $profileReceipt
        if ($LASTEXITCODE -ne 0) { throw 'Encrypted profile migration check failed' }
        Run-Checked (Join-Path $app 'Uninstall.exe') @('/S')
        $deadline = (Get-Date).AddSeconds(30)
        while ((Test-Path $app) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
        Write-Host "$($prior.Build) to 124.71 installation, shortcut, login and DPAPI continuity passed"
    }

}
