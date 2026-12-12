; Per-user NSIS installer built from the verified, unchanged Windows ZIP.
Unicode true
RequestExecutionLevel user
CRCCheck force
SetDateSave off
SetCompressor /SOLID lzma

!include "MUI2.nsh"
!include "x64.nsh"
!include "WinVer.nsh"
!include "payload.nsh"

!define PRODUCT "Polyform Slicer Companion"
!define LAUNCHER "Polyform Slicer Companion.exe"
!define DESTINATION "$LOCALAPPDATA\Programs\Polyform Slicer Companion"
!define SHORTCUT "$SMPROGRAMS\Polyform Slicer Companion.lnk"
!define UNINSTALL_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\PolyformSlicerCompanion"
!define RUN_KEY "Software\Microsoft\Windows\CurrentVersion\Run"
!define RUN_VALUE "PolyformSlicerCompanion"
; The prior build owns these historical paths. Its vault, uninstall key and
; login value remain compatible across the product-label correction.
!define PREVIOUS_DESTINATION "$LOCALAPPDATA\Programs\PolyformSlicer Companion"
!define PREVIOUS_LAUNCHER "PolyformSlicer Companion.exe"
!define PREVIOUS_VERSION "v0.1 Beta (124.69)"

Name "${PRODUCT} ${RELEASE_LABEL}"
OutFile "Polyform-Slicer-Companion-Windows-x64-Setup.exe"
InstallDir "${DESTINATION}"
VIProductVersion "${PRODUCT_VERSION}"
VIAddVersionKey "ProductName" "${PRODUCT}"
VIAddVersionKey "FileDescription" "Polyform Slicer Companion Windows x64 Setup"
VIAddVersionKey "CompanyName" "Polyform"
VIAddVersionKey "LegalCopyright" "Copyright 2026 Polyform"
VIAddVersionKey "FileVersion" "${RELEASE_LABEL}"
VIAddVersionKey "ProductVersion" "${RELEASE_LABEL}"
VIAddVersionKey "OriginalFilename" "Polyform-Slicer-Companion-Windows-x64-Setup.exe"

Var WelcomeText
Var FinishText
Var SetupFailure
!define MUI_WELCOMEPAGE_TEXT "$WelcomeText"
!define MUI_FINISHPAGE_TEXT "$FinishText"
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"

Var StageDir
Var CompanionMutex
Var PreviousInstall
Var PreviousLauncher
Var PreviousBuild
Var RestoreStartup

; The app holds this exact SID-scoped mutex from process startup. Holding it
; blocks another launcher for this user session until Setup or uninstall exits.
!macro CompanionLock Prefix
Function ${Prefix}LockCompanion
    StrCpy $1 0
    StrCpy $3 0
    StrCpy $6 0
    StrCpy $8 ""
    System::Call 'advapi32::OpenProcessToken(p -1, i 0x0008, *p .r1) i .r0'
    StrCmp $0 0 cleanup
    System::Call 'advapi32::GetTokenInformation(p r1, i 1, p 0, i 0, *i .r2) i .r0'
    IntCmp $2 0 cleanup cleanup
    System::Alloc $2
    Pop $3
    StrCmp $3 0 cleanup
    System::Call 'advapi32::GetTokenInformation(p r1, i 1, p r3, i r2, *i .r4) i .r0'
    StrCmp $0 0 cleanup
    System::Call '*$3(p .r5)'
    System::Call 'advapi32::ConvertSidToStringSidW(p r5, *p .r6) i .r0'
    StrCmp $0 0 cleanup
    System::Call 'kernel32::lstrcpynW(w .r8, p r6, i ${NSIS_MAX_STRLEN}) p'

cleanup:
    StrCmp $6 0 +2
    System::Call 'kernel32::LocalFree(p r6)'
    StrCmp $3 0 +2
    System::Free $3
    StrCmp $1 0 +2
    System::Call 'kernel32::CloseHandle(p r1)'
    StrCmp $8 "" unavailable
    System::Call 'kernel32::CreateMutexW(p 0, i 0, w "Local\PolyformSlicerCompanion-$8") p .r9'
    StrCmp $9 0 unavailable
    System::Call 'kernel32::WaitForSingleObject(p r9, i 0) i .r0'
    StrCmp $0 0 acquired
    StrCmp $0 128 acquired
    System::Call 'kernel32::CloseHandle(p r9)'
    StrCmp $0 258 running unavailable
acquired:
    StrCpy $CompanionMutex "$9"
    Return
running:
    MessageBox MB_OK|MB_ICONINFORMATION "Companion is still running. Open it from the taskbar, choose Stop Companion and wait until it stops. Close its window, then try again." /SD IDOK
    SetErrorLevel 2
    Abort
unavailable:
    MessageBox MB_OK|MB_ICONEXCLAMATION "Setup could not verify that Polyform Slicer Companion is closed." /SD IDOK
    SetErrorLevel 2
    Abort
FunctionEnd
!macroend
!insertmacro CompanionLock ""
!insertmacro CompanionLock "un."

Function RequireEmptyDestination
    ClearErrors
    ReadRegStr $0 HKCU "${UNINSTALL_KEY}" "InstallLocation"
    StrCpy $PreviousInstall ""
    StrCmp $0 "" checkDestination
    StrCmp $0 "$INSTDIR" currentLocation
    StrCmp $0 "${PREVIOUS_DESTINATION}" 0 occupied
    StrCpy $PreviousBuild "124.69"
    StrCpy $PreviousLauncher "${PREVIOUS_LAUNCHER}"
    ReadRegStr $1 HKCU "${UNINSTALL_KEY}" "DisplayVersion"
    StrCmp $1 "${PREVIOUS_VERSION}" 0 occupied
    IfFileExists "$0\${PREVIOUS_LAUNCHER}" 0 occupied
    IfFileExists "$0\Uninstall.exe" 0 occupied
    StrCpy $PreviousInstall "$0"
    Goto checkDestination
currentLocation:
    ReadRegStr $1 HKCU "${UNINSTALL_KEY}" "DisplayVersion"
    StrCpy $PreviousBuild "124.70"
    StrCmp $1 "v0.1 Beta (124.70)" supportedCurrentLocation
    StrCpy $PreviousBuild "124.71"
    StrCmp $1 "v0.1 Beta (124.71)" supportedCurrentLocation
    ; Admit the published .73 payload only to a later build. The staged
    ; verifier still checks both pinned hashes and every installed path.
!if ${CANDIDATE_BUILD} > 12473
    StrCpy $PreviousBuild "124.73"
    StrCmp $1 "v0.1 Beta (124.73)" supportedCurrentLocation
!endif
    Goto occupied
supportedCurrentLocation:
    IfFileExists "$INSTDIR\${LAUNCHER}" 0 occupied
    IfFileExists "$INSTDIR\Uninstall.exe" 0 occupied
    StrCpy $PreviousLauncher "${LAUNCHER}"
    StrCpy $PreviousInstall "$INSTDIR"
    Goto clear
checkDestination:
    IfFileExists "${SHORTCUT}" occupied
    System::Call 'kernel32::GetFileAttributesW(w "$INSTDIR") i .r0 ?e'
    Pop $1
    StrCmp $0 -1 0 occupied
    StrCmp $1 2 clear
    StrCmp $1 3 clear
occupied:
    MessageBox MB_OK|MB_ICONINFORMATION "Setup cannot update the existing app or shortcut. Check the installed version in Settings > Apps > Installed apps. If you already have this version, open Companion from Start. Otherwise use a supported update. No files were replaced." /SD IDOK
    SetErrorLevel 2
    Abort
clear:
FunctionEnd

Function .onInit
    SetShellVarContext current
    SetRegView 64
    StrCpy $INSTDIR "${DESTINATION}"
    ${IfNot} ${IsNativeAMD64}
    ${OrIfNot} ${AtLeastWin11}
        MessageBox MB_OK|MB_ICONEXCLAMATION "This package requires Windows 11 on an x64 PC." /SD IDOK
        SetErrorLevel 2
        Abort
    ${EndIf}
    Call LockCompanion
    Call RequireEmptyDestination
    StrCpy $WelcomeText "Install Companion for this Windows account to use Polyform Slicer away from home.$\r$\n$\r$\nFor same-network access or USB export on iPad, you can skip this installation."
    StrCpy $FinishText "Open Polyform Slicer Companion from Start.$\r$\n$\r$\nFor the first pairing, keep your iPad or iPhone on the same network as this PC and the printer. Choose Pair iPad or Pair iPhone on this PC."
    StrCmp $PreviousInstall "" done
    StrCpy $WelcomeText "Update Companion from build $PreviousBuild for this account.$\r$\n$\r$\nSetup checks the previous installation before replacing it. Your saved printers, device pairings and sign-in preference stay with this account."
    StrCpy $FinishText "Open Polyform Slicer Companion from Start. Check your printers and open Polyform Slicer on each paired device to reconnect.$\r$\n$\r$\nKeep the PC awake and Companion running for access away from home."
done:
FunctionEnd

Section "Install"
    Call RequireEmptyDestination
    StrCpy $SetupFailure "Setup could not finish installing the app. Check that your Windows account can write to its Programs folder and try again."
    ClearErrors
    CreateDirectory "$LOCALAPPDATA\Programs"
    GetTempFileName $StageDir "$LOCALAPPDATA\Programs"
    IfErrors stageFailed
    Delete "$StageDir"
    IfErrors stageFailed
    CreateDirectory "$StageDir"
    IfErrors stageFailed

    !insertmacro InstallPayload
    IfErrors extractFailed
    WriteUninstaller "$StageDir\Uninstall.exe"
    IfErrors extractFailed
    SetOutPath "$LOCALAPPDATA\Programs"
    ; Keep the staged app separate until the authenticated predecessor exits.
    ; A restart after removal can resume from a clean install and keeps the vault.
    ReadRegDWORD $RestoreStartup HKCU "Software\PolyformSlicerCompanion\Setup" "RestoreStartup12471"
    StrCmp $PreviousInstall "" installStaged
    ; Verify the copy we will execute against the prior published installer.
    InitPluginsDir
    System::Call 'kernel32::CopyFileW(w "$PreviousInstall\Uninstall.exe", w "$PLUGINSDIR\previous-uninstall.exe", i 1) i .r0'
    StrCmp $0 0 previousFailed
    nsExec::ExecToStack '"$StageDir\runtime\python.exe" -I -B "$StageDir\controller\windows\verify_previous.py" "$PreviousBuild" "$PLUGINSDIR\previous-uninstall.exe" "$PreviousInstall\package-checksums.csv"'
    Pop $0
    Pop $1
    StrCmp $0 0 0 previousFailed
    StrCpy $RestoreStartup 0
    ReadRegStr $0 HKCU "${RUN_KEY}" "${RUN_VALUE}"
    StrCmp $0 '$\"$PreviousInstall\$PreviousLauncher$\" --startup' 0 +2
    StrCpy $RestoreStartup 1
    ClearErrors
    WriteRegDWORD HKCU "Software\PolyformSlicerCompanion\Setup" "RestoreStartup12471" $RestoreStartup
    IfErrors previousFailed
    ; The old uninstaller owns the same session mutex. Run its authenticated
    ; temp copy synchronously and let it remove only its registered files.
    System::Call 'kernel32::ReleaseMutex(p $CompanionMutex)'
    System::Call 'kernel32::CloseHandle(p $CompanionMutex)'
    ExecWait '"$PLUGINSDIR\previous-uninstall.exe" /S _?=$PreviousInstall' $0
    IfErrors previousFailed
    StrCmp $0 0 0 previousFailed
    Call LockCompanion
    ReadRegStr $0 HKCU "${UNINSTALL_KEY}" "InstallLocation"
    StrCmp $0 "" 0 previousFailed
installStaged:
    ; Recheck the fixed path and the shortcut after reacquiring the mutex.
    ; No existing or unrelated destination is replaced.
    IfFileExists "${SHORTCUT}" previousFailed
    ClearErrors
    Rename "$StageDir" "$INSTDIR"
    IfErrors extractFailed
    StrCpy $StageDir "$INSTDIR"
    ClearErrors
    SetOutPath "$INSTDIR"
    CreateShortCut "${SHORTCUT}" "$INSTDIR\${LAUNCHER}"
    IfErrors registrationFailed
    WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayName" "${PRODUCT}"
    WriteRegStr HKCU "${UNINSTALL_KEY}" "Publisher" "Polyform"
    WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayVersion" "${RELEASE_LABEL}"
    WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayIcon" "$INSTDIR\${LAUNCHER}"
    WriteRegStr HKCU "${UNINSTALL_KEY}" "InstallLocation" "$INSTDIR"
    WriteRegStr HKCU "${UNINSTALL_KEY}" "UninstallString" '$\"$INSTDIR\Uninstall.exe$\"'
    WriteRegDWORD HKCU "${UNINSTALL_KEY}" "NoModify" 1
    WriteRegDWORD HKCU "${UNINSTALL_KEY}" "NoRepair" 1
    StrCmp $RestoreStartup 1 0 +2
    WriteRegStr HKCU "${RUN_KEY}" "${RUN_VALUE}" '$\"$INSTDIR\${LAUNCHER}$\" --startup'
    IfErrors registrationFailed
    DeleteRegValue HKCU "Software\PolyformSlicerCompanion\Setup" "RestoreStartup12471"
    DeleteRegKey /ifempty HKCU "Software\PolyformSlicerCompanion\Setup"
    Goto installed

previousFailed:
    StrCpy $SetupFailure "Setup could not verify or replace the previous app. Close Companion in every session and try the official update again. Your saved printers and pairing data remain in your account."
    Goto extractFailed
registrationFailed:
    Delete "${SHORTCUT}"
    DeleteRegKey HKCU "${UNINSTALL_KEY}"
    StrCpy $StageDir "$INSTDIR"
extractFailed:
    SetOutPath "$LOCALAPPDATA\Programs"
    !insertmacro RemovePayload "$StageDir"
    !insertmacro RemovePayloadDirectories "$StageDir"
    Delete "$StageDir\Uninstall.exe"
    RMDir "$StageDir"
stageFailed:
    MessageBox MB_OK|MB_ICONEXCLAMATION "$SetupFailure" /SD IDOK
    SetErrorLevel 2
    Abort
installed:
SectionEnd

; Uninstall only the registered fixed location. A modified path or junction
; cannot redirect the generated exact file list into other folders.
Function un.CheckDirectory
    Pop $0
    System::Call 'kernel32::GetFileAttributesW(w r0) i .r1 ?e'
    Pop $2
    StrCmp $1 -1 missing
    IntOp $1 $1 & 0x410
    StrCmp $1 16 safe
    Goto unsafe
missing:
    StrCmp $2 2 safe
    StrCmp $2 3 safe
unsafe:
    MessageBox MB_OK|MB_ICONEXCLAMATION "The installed app folder has changed. Uninstall stopped to protect your files." /SD IDOK
    SetErrorLevel 2
    Abort
safe:
FunctionEnd

; The named mutex covers this logon session. A process in another session
; can still hold a loaded image, so preflight the installed executables too.
Function un.CheckImage
    Pop $0
    System::Call 'kernel32::CreateFileW(w r0, i 0x10000, i 7, p 0, i 3, i 0x200000, p 0) p .r1 ?e'
    Pop $2
    StrCmp $1 -1 error
    System::Call 'kernel32::CloseHandle(p r1)'
    Return
error:
    StrCmp $2 2 safe
    StrCmp $2 3 safe
    MessageBox MB_OK|MB_ICONINFORMATION "Windows is using the installed Companion. Close it in every Windows session and try again." /SD IDOK
    SetErrorLevel 2
    Abort
safe:
FunctionEnd

Function un.onInit
    SetShellVarContext current
    SetRegView 64
    StrCmp "$INSTDIR" "${DESTINATION}" checkRegistry invalid
checkRegistry:
    ReadRegStr $0 HKCU "${UNINSTALL_KEY}" "InstallLocation"
    StrCmp "$0" "$INSTDIR" verified invalid
verified:
    Call un.LockCompanion
    Push "$INSTDIR"
    Call un.CheckDirectory
    !insertmacro CheckPayloadDirs
    Push "$INSTDIR\${LAUNCHER}"
    Call un.CheckImage
    Push "$INSTDIR\runtime\pythonw.exe"
    Call un.CheckImage
    Push "$INSTDIR\runtime\python.exe"
    Call un.CheckImage
    Return
invalid:
    MessageBox MB_OK|MB_ICONEXCLAMATION "Uninstall could not verify this installation." /SD IDOK
    SetErrorLevel 2
    Abort
FunctionEnd

Section "Uninstall"
    SetOutPath "$TEMP"
    ClearErrors
    !insertmacro RemovePayload "$INSTDIR"
    IfErrors filesLocked
    !insertmacro RemovePayloadDirectories "$INSTDIR"
    Delete "${SHORTCUT}"
    ReadRegStr $0 HKCU "${RUN_KEY}" "${RUN_VALUE}"
    StrCmp "$0" '$\"$INSTDIR\${LAUNCHER}$\" --startup' 0 +2
    DeleteRegValue HKCU "${RUN_KEY}" "${RUN_VALUE}"
    DeleteRegKey HKCU "${UNINSTALL_KEY}"
    Delete "$INSTDIR\Uninstall.exe"
    RMDir "$INSTDIR"
    Goto uninstalled
filesLocked:
    MessageBox MB_OK|MB_ICONEXCLAMATION "Windows is still using some Companion files. Close Companion in every Windows session, then run uninstall again." /SD IDOK
    SetErrorLevel 2
    Abort
uninstalled:
SectionEnd
