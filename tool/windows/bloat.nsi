; Bloat per-user Windows setup and uninstaller.
;
; tool/package_windows.dart compiles this script with the NSIS release pinned
; by packages/bloat_matrix/flake.lock. Do not compile release builds by hand.
;
;   BLOAT_STAGE=uninstaller  Produces uninstall.exe through !uninstfinalize so
;                            its exact bytes can be listed in bloat-install.json.
;   BLOAT_STAGE=installer    Packs the audited candidate, including that
;                            uninstall.exe, into one setup executable.
;
; Neither executable copies application files or edits registrations itself.
; Both run the audited PowerShell transaction (install.ps1/uninstall.ps1 and
; install_lib.ps1), which owns staging, rollback, native registration and the
; Installed apps entry. Saved accounts and encrypted local data are untouched.

Unicode true
ManifestDPIAware true
RequestExecutionLevel user
SetCompressor /SOLID lzma
; File times would make identical candidates produce different installers.
SetDateSave off
ShowInstDetails show
ShowUninstDetails show

!macro BloatRequire NAME
  !ifndef ${NAME}
    !error "${NAME} is not defined. Build installers with tool/package_windows.dart."
  !endif
!macroend
!insertmacro BloatRequire BLOAT_STAGE
!insertmacro BloatRequire BLOAT_ARCH
!insertmacro BloatRequire BLOAT_VERSION
!insertmacro BloatRequire BLOAT_FILE_VERSION
!if "${BLOAT_ARCH}" != "x86_64"
  !if "${BLOAT_ARCH}" != "arm64"
    !error "BLOAT_ARCH must be x86_64 or arm64."
  !endif
!endif

!include MUI2.nsh
!include LogicLib.nsh
!include WinVer.nsh
!include x64.nsh

Name "Bloat"
BrandingText "Bloat ${BLOAT_VERSION} (${BLOAT_ARCH})"
!define MUI_ICON "app_icon.ico"
!define MUI_UNICON "app_icon.ico"
!define MUI_ABORTWARNING
!define MUI_UNABORTWARNING

; Runs Windows PowerShell 5.1 from the native System32 directory; the 32-bit
; NSIS process must not start the WOW64 copy. The execution policy override
; applies only to this PowerShell process. A failed transaction has already
; restored the previous installation, so retrying is always safe.
!macro BloatRunScript SCRIPT FAILURE
  ${Do}
    ${DisableX64FSRedirection}
    nsExec::ExecToLog '"$SYSDIR\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "${SCRIPT}"'
    Pop $0
    ${EnableX64FSRedirection}
    ${If} $0 == 0
      ${Break}
    ${EndIf}
    DetailPrint "PowerShell did not complete the transaction ($0)."
    ${IfNot} ${Cmd} `MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "${FAILURE}" /SD IDCANCEL IDRETRY`
      Abort "${FAILURE}"
    ${EndIf}
  ${Loop}
!macroend

!if "${BLOAT_STAGE}" == "uninstaller"

  ; This stage's installer is discarded. Only its uninstaller is shipped, as an
  ; ordinary payload file whose hash the packager records in the receipt.
  OutFile "uninstaller-stage.exe"
  !uninstfinalize 'cp -- "%1" uninstall.exe' = 0

  !define MUI_UNCONFIRMPAGE_TEXT_TOP "Bloat will be removed from this folder. Saved accounts and encrypted local data are kept."
  !insertmacro MUI_UNPAGE_CONFIRM
  !insertmacro MUI_UNPAGE_INSTFILES
  !insertmacro MUI_LANGUAGE "English"

  Section
    ; Required for makensis to generate the uninstaller; never executed.
    WriteUninstaller "$EXEDIR\uninstall.exe"
  SectionEnd

  Function un.onInit
    ${IfNot} ${FileExists} "$INSTDIR\uninstall.ps1"
      MessageBox MB_OK|MB_ICONSTOP "Run this uninstaller from the Bloat installation folder." /SD IDOK
      Abort
    ${EndIf}
  FunctionEnd

  Section "Uninstall"
    ; NSIS runs this from a temporary copy. Also release the installation
    ; directory as the working directory so the transaction can rename it.
    SetOutPath "$TEMP"
    !insertmacro BloatRunScript "$INSTDIR\uninstall.ps1" "Bloat could not be removed. The details above give the reason. If Bloat is running, close it and retry. Saved accounts and encrypted local data are kept."
  SectionEnd

  !define BLOAT_DESCRIPTION "Bloat Uninstaller"

!else if "${BLOAT_STAGE}" == "installer"

  ; The packager publishes this as bloat-windows-<arch>-setup.exe. A bare
  ; setup.exe name would match Windows compatibility shims.
  OutFile "installer-stage.exe"

  !define MUI_WELCOMEPAGE_TEXT "Setup will install Bloat ${BLOAT_VERSION} for the current Windows user.$\r$\n$\r$\nClose Bloat before continuing. An existing installation is upgraded in place; saved accounts and encrypted local data are kept."
  !insertmacro MUI_PAGE_WELCOME
  !insertmacro MUI_PAGE_INSTFILES
  !define MUI_FINISHPAGE_RUN
  !define MUI_FINISHPAGE_RUN_TEXT "Open Bloat"
  !define MUI_FINISHPAGE_RUN_FUNCTION BloatLaunch
  !insertmacro MUI_PAGE_FINISH
  !insertmacro MUI_LANGUAGE "English"

  Function .onInit
    ${IfNot} ${AtLeastWin10}
      MessageBox MB_OK|MB_ICONSTOP "Bloat requires Windows 10 or later." /SD IDOK
      Abort
    ${EndIf}
    ; Setup installs for the signed-in user. A full elevated token (Run as
    ; administrator, or an administrator's credentials) would install into
    ; that token's profile and start Bloat with administrator rights.
    System::Call 'kernel32::GetCurrentProcess() p .r0'
    System::Call 'advapi32::OpenProcessToken(p r0, i 0x8, *p .r1) i .r2'
    ${If} $2 != 0
      ; TokenElevationType (18); TokenElevationTypeFull is 2.
      System::Call 'advapi32::GetTokenInformation(p r1, i 18, *i .r3, i 4, *i .r4) i .r2'
      System::Call 'kernel32::CloseHandle(p r1)'
      ${If} $2 != 0
      ${AndIf} $3 == 2
        MessageBox MB_OK|MB_ICONSTOP "Run this setup without administrator rights. Bloat is installed for the signed-in Windows user, and an elevated setup would install it for the administrator account instead." /SD IDOK
        Abort
      ${EndIf}
    ${EndIf}
    !if "${BLOAT_ARCH}" == "arm64"
      ${IfNot} ${IsNativeARM64}
        MessageBox MB_OK|MB_ICONSTOP "This setup is for Windows on ARM64. Use the x86_64 Bloat setup on this PC." /SD IDOK
        Abort
      ${EndIf}
    !else
      ${If} ${IsNativeARM64}
        MessageBox MB_OK|MB_ICONSTOP "This setup is for x86_64 Windows. Use the ARM64 Bloat setup on this PC." /SD IDOK
        Abort
      ${ElseIfNot} ${IsNativeAMD64}
        MessageBox MB_OK|MB_ICONSTOP "Bloat requires 64-bit Windows." /SD IDOK
        Abort
      ${EndIf}
    !endif
  FunctionEnd

  Section
    ; Extract the audited candidate privately, then let install.ps1 verify it
    ; against its receipt and run the same transaction as the ZIP candidate.
    InitPluginsDir
    !include "payload.nsh"
    ; Leave the extracted tree, and do not hold $PLUGINSDIR as the working
    ; directory either: NSIS could not remove that directory on exit.
    SetOutPath "$TEMP"
    !insertmacro BloatRunScript "$PLUGINSDIR\candidate\Bloat\install.ps1" "Bloat could not be installed. The details above give the reason. If Bloat is running, close it and retry. Any previous installation and saved accounts were kept."
  SectionEnd

  Function BloatLaunch
    ; Do not leave Bloat holding the installation directory as its working
    ; directory; a later upgrade renames that directory.
    SetOutPath "$LOCALAPPDATA\Programs"
    Exec '"$LOCALAPPDATA\Programs\Bloat\bloat.exe"'
  FunctionEnd

  !define BLOAT_DESCRIPTION "Bloat Setup"

!else
  !error "BLOAT_STAGE must be uninstaller or installer."
!endif

VIProductVersion "${BLOAT_FILE_VERSION}"
VIFileVersion "${BLOAT_FILE_VERSION}"
VIAddVersionKey /LANG=${LANG_ENGLISH} "ProductName" "Bloat"
VIAddVersionKey /LANG=${LANG_ENGLISH} "ProductVersion" "${BLOAT_VERSION}"
VIAddVersionKey /LANG=${LANG_ENGLISH} "FileVersion" "${BLOAT_VERSION}"
VIAddVersionKey /LANG=${LANG_ENGLISH} "FileDescription" "${BLOAT_DESCRIPTION}"
VIAddVersionKey /LANG=${LANG_ENGLISH} "CompanyName" "dev.slopbot"
VIAddVersionKey /LANG=${LANG_ENGLISH} "LegalCopyright" "Copyright (C) 2026 dev.slopbot. All rights reserved."
