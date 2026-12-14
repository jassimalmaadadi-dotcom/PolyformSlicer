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
$architecture = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
if ($architecture -notin 'X64', 'Arm64' -or $architecture -ne $env:RUNNER_ARCH) {
    throw "Unexpected Windows architecture $architecture for runner $env:RUNNER_ARCH"
}
$nativeX64 = $architecture -eq 'X64'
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
$expectedSource = 'https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.4-companion.12476/Polyform-Slicer-Companion-Windows-124.76-source.tar.gz'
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
    if ($version -ne '0.1.0.12476') { throw "Unexpected Windows file version $version for $binary" }
}
$dashboardTest = Join-Path $PSScriptRoot '../tests/test_device_rows.py'
$updateTest = Join-Path $PSScriptRoot '../tests/test_updates.py'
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
tests = SimpleNamespace(**runpy.run_path(sys.argv[3]))
suite = unittest.defaultTestLoader.loadTestsFromModule(tests)
result = unittest.TextTestRunner(verbosity=2).run(suite)
if not result.wasSuccessful() or result.skipped or result.testsRun < 19:
    raise SystemExit("Installed update transaction tests failed or skipped")
'@ | & $bundled -I -B - $app $dashboardTest $updateTest
if ($LASTEXITCODE -ne 0) { throw "Installed fleet dashboard tests returned $LASTEXITCODE" }
$check = Start-Process -FilePath $launcher -ArgumentList '--self-test' -Wait -PassThru
$report = Get-ChildItem (Join-Path $env:TEMP 'Polyform-Slicer-Companion-self-test-*.json') |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
if (!$report) { throw 'Packaged self-test did not write its report' }
Get-Content -Raw -LiteralPath $report.FullName
if ($check.ExitCode -ne 0) { throw "Packaged self-test returned $($check.ExitCode)" }
& $bundled -I -B "$PSScriptRoot\lifecycle.py" $app
if ($LASTEXITCODE -ne 0) { throw "Installed lifecycle test returned $LASTEXITCODE" }
function Uninstall-Checked {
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
if ($nativeX64) {
    Uninstall-Checked
    # Exercise the exact previously published installer and the current staged
    # installer with this runner's original DPAPI identity and synthetic data.
    $previousSetup = Join-Path $package 'previous-12469-Setup.exe'
    $previousUrl = 'https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.0-beta.12469/PolyformSlicer-Companion-Windows-x64-Setup.exe'
    Invoke-WebRequest -Uri $previousUrl -OutFile $previousSetup
    if ((Get-FileHash $previousSetup).Hash -ne '1891b4577fc2083444ccb8ce3f9c861a0f4fef81a55f144953327091827a8892') {
        throw 'Unexpected previous Windows release hash'
    }
    Run-Checked $previousSetup @('/S')
    $old = Join-Path $env:LOCALAPPDATA 'Programs\PolyformSlicer Companion'
    $oldShortcut = Join-Path ([Environment]::GetFolderPath('Programs')) 'PolyformSlicer Companion.lnk'
    $profileReceipt = Join-Path $package 'encrypted-record-hashes.json'
    & (Join-Path $old 'runtime\python.exe') -I -B "$PSScriptRoot\upgrade_profile.py" $old seed $profileReceipt
    if ($LASTEXITCODE -ne 0) { throw 'Previous release could not seed its synthetic DPAPI profile' }
    Write-Host "Installed prior uninstaller digest: $((Get-FileHash (Join-Path $old 'Uninstall.exe')).Hash)"
    Run-Checked $setup @('/S')
    if ((Test-Path $oldShortcut) -or (Test-Path (Join-Path $old 'PolyformSlicer Companion.exe'))) {
        throw 'Upgrade left a legacy shortcut or launcher'
    }
    $brandRegistration = Get-ItemProperty $key
    if ($brandRegistration.DisplayName -cne 'Polyform Slicer Companion' -or $brandRegistration.InstallLocation -cne $app) {
        throw 'The branded installation did not retain the existing registration identity'
    }
    $newShortcut = (New-Object -ComObject WScript.Shell).CreateShortcut($shortcut)
    if ($newShortcut.TargetPath -ine $launcher -or (Get-Item $runKey).GetValue('PolyformSlicerCompanion') -cne ('"' + $launcher + '" --startup')) {
        throw 'The previous login preference or Start shortcut does not launch the new executable'
    }
    & $bundled -I -B "$PSScriptRoot\upgrade_profile.py" $app verify $profileReceipt
    if ($LASTEXITCODE -ne 0) { throw 'Encrypted profile migration check failed' }
    Uninstall-Checked
    Write-Host '124.69 to 124.76 fixture upgrade, branding, registry, login, and DPAPI continuity passed'

    # Same-directory upgrade from the public installer. Keep the old-name case above.
    $predecessors = @(
        @{ Build = '124.73'; Tag = 'v1.1.2-companion.12473'; Hash = 'c8f702563c5de5afdef4350befa3dd4d76b13e4fd083acd9a70fbc5ea8390be1' },
        @{ Build = '124.74'; Tag = 'v1.1.3-companion.12474'; Hash = 'cc0fb01bece4d9a3071c598435354ed7addd8321dcdf6dd0c8501439d5af8070' }
    )
    foreach ($previous in $predecessors) {
        $build = $previous.Build
        $publicSetup = Join-Path $package "previous-$build-Setup.exe"
        $publicUrl = "https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/$($previous.Tag)/Polyform-Slicer-Companion-Windows-x64-Setup.exe"
        Invoke-WebRequest -Uri $publicUrl -OutFile $publicSetup
        if ((Get-FileHash $publicSetup -Algorithm SHA256).Hash -ne $previous.Hash) {
            throw "Unexpected public $build Setup hash"
        }
        foreach ($startAtLogin in @($false, $true)) {
            Run-Checked $publicSetup @('/S')
            if ((Get-ItemPropertyValue $key "DisplayVersion") -cne "v0.1 Beta ($build)") {
                throw "Previous installer did not register $build"
            }
            & $bundled -I -B "$PSScriptRoot\upgrade_profile.py" $app seed $profileReceipt
            if ($LASTEXITCODE -ne 0) { throw "$build profile seed failed" }
            if (!$startAtLogin) {
                # Use the installed application preference function, with its own launcher path.
                @'
from pathlib import Path
import sys
sys.path.insert(0, sys.argv[1])
sys.argv[0] = str(Path(sys.argv[1]) / "launch.pyw")
from controller.windows.app import startup
startup(False)
'@ | & $bundled -I -B - $app
                if ($LASTEXITCODE -ne 0) { throw "Could not disable $build sign-in launch" }
            }
            $expectedLogin = if ($startAtLogin) { '"' + $launcher + '" --startup' } else { $null }
            if ((Get-Item $runKey).GetValue('PolyformSlicerCompanion') -cne $expectedLogin) {
                throw "$build sign-in preference did not match the requested test"
            }
            Run-Checked $setup @('/S')
            $registration = Get-ItemProperty $key
            $newShortcut = (New-Object -ComObject WScript.Shell).CreateShortcut($shortcut)
            if ($registration.DisplayVersion -cne 'v0.1 Beta (124.76)' -or $registration.InstallLocation -cne $app -or
                $newShortcut.TargetPath -ine $launcher -or (Get-Item $runKey).GetValue('PolyformSlicerCompanion') -cne $expectedLogin) {
                throw 'Upgrade changed the sign-in preference or registered the wrong build or location'
            }
            & $bundled -I -B "$PSScriptRoot\upgrade_profile.py" $app verify $profileReceipt
            if ($LASTEXITCODE -ne 0) { throw "$build synthetic profile did not survive the upgrade" }
            # A second run must leave this version in place.
            Run-Checked $setup @('/S') 2
            & $bundled -I -B "$PSScriptRoot\upgrade_profile.py" $app verify $profileReceipt
            if ($LASTEXITCODE -ne 0) { throw 'Same-version refusal changed the profile' }
            Uninstall-Checked
            Write-Host "$build to 124.76 fixture upgrade and same-version refusal passed with startup $startAtLogin on $($os.Caption)"
        }
    }
}
