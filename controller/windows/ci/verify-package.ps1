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
$launcher = Join-Path $app 'PolyformSlicer Companion.exe'
$bundled = Join-Path $app 'runtime\python.exe'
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
