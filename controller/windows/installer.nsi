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

!define PRODUCT "PolyformSlicer Companion"
!define LAUNCHER "PolyformSlicer Companion.exe"
!define DESTINATION "$LOCALAPPDATA\Programs\PolyformSlicer Companion"
!define SHORTCUT "$SMPROGRAMS\PolyformSlicer Companion.lnk"
!define UNINSTALL_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\PolyformSlicerCompanion"
!define RUN_KEY "Software\Microsoft\Windows\CurrentVersion\Run"
!define RUN_VALUE "PolyformSlicerCompanion"

Name "${PRODUCT} ${RELEASE_LABEL}"
OutFile "PolyformSlicer-Companion-Windows-x64-Setup.exe"
InstallDir "${DESTINATION}"
VIProductVersion "${PRODUCT_VERSION}"
VIAddVersionKey "ProductName" "${PRODUCT}"
VIAddVersionKey "FileDescription" "PolyformSlicer Companion Windows x64 Setup"
VIAddVersionKey "CompanyName" "Polyform"
VIAddVersionKey "LegalCopyright" "Copyright 2026 Polyform"
VIAddVersionKey "FileVersion" "${RELEASE_LABEL}"
VIAddVersionKey "ProductVersion" "${RELEASE_LABEL}"
VIAddVersionKey "OriginalFilename" "PolyformSlicer-Companion-Windows-x64-Setup.exe"

!define MUI_FINISHPAGE_TEXT "Use the PolyformSlicer Companion shortcut in the Start menu to open the app."
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"

Var StageDir
Var CompanionMutex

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
    MessageBox MB_OK|MB_ICONINFORMATION "PolyformSlicer Companion is running. Stop Companion from its window, close it, then run Setup again." /SD IDOK
    SetErrorLevel 2
    Abort
unavailable:
    MessageBox MB_OK|MB_ICONEXCLAMATION "Setup could not verify that PolyformSlicer Companion is closed." /SD IDOK
    SetErrorLevel 2
    Abort
FunctionEnd
!macroend
!insertmacro CompanionLock ""
!insertmacro CompanionLock "un."

Function RequireEmptyDestination
    ClearErrors
    ReadRegStr $0 HKCU "${UNINSTALL_KEY}" "InstallLocation"
    StrCmp $0 "" +2
    Goto occupied
    IfFileExists "${SHORTCUT}" occupied
    System::Call 'kernel32::GetFileAttributesW(w "$INSTDIR") i .r0 ?e'
    Pop $1
    StrCmp $0 -1 0 occupied
    StrCmp $1 2 clear
    StrCmp $1 3 clear
occupied:
    MessageBox MB_OK|MB_ICONINFORMATION "Setup found an existing installation or shortcut. Close and uninstall the existing installation before installing this preview. Your Companion data is kept when you uninstall." /SD IDOK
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
FunctionEnd

Section "Install"
    Call RequireEmptyDestination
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
    ; Rename publishes the entire fresh project only when the destination is unused.
    Rename "$StageDir" "$INSTDIR"
    IfErrors extractFailed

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
    IfErrors registrationFailed
    Goto installed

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
    MessageBox MB_OK|MB_ICONEXCLAMATION "Setup could not finish installing the app. Check that your Windows account can write to its Programs folder and try again." /SD IDOK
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
