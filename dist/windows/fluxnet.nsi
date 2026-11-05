; FluxNet Windows installer (NSIS / "Nullsoft").
;
; Packages the staged Windows bundle (dist\out\fluxnet-<ver>-windows-<arch>\,
; produced by dist\build.ps1) into a single FluxNet-Setup-<arch>.exe.
;
; Build (makensis runs on Windows or Linux):
;   makensis -DVERSION=0.1.0 -DARCH=x64 \
;            -DSRCDIR="..\out\fluxnet-0.1.0-windows-x64" \
;            -DLICENSE="..\..\LICENSE" fluxnet.nsi
;
; Ships UNSIGNED: SmartScreen shows "unknown publisher" (click More info -> Run).
; Sign later with a code-signing cert (free for OSS via SignPath / Azure Trusted
; Signing) to remove the warning.

Unicode true
!include "MUI2.nsh"
!include "LogicLib.nsh"
!include "FileFunc.nsh"
!include "Sections.nsh"
!include "WinMessages.nsh"

; ---- parameters (override with -D on the makensis command line) --------------
!ifndef VERSION
  !define VERSION "0.1.0"
!endif
!ifndef ARCH
  !define ARCH "x64"
!endif
!ifndef SRCDIR
  !define SRCDIR "..\out\fluxnet-${VERSION}-windows-${ARCH}"
!endif
!ifndef OUTFILE
  !define OUTFILE "FluxNet-Setup-${ARCH}.exe"
!endif

!define APPNAME "FluxNet"
!define PUBLISHER "FluxNet (dg1yfe)"
!define FLUXBAT "$INSTDIR\fluxnet\bin\fluxnet.bat"
!define UNINSTKEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\${APPNAME}"
!define ENVKEY "SYSTEM\CurrentControlSet\Control\Session Manager\Environment"

Name "${APPNAME} ${VERSION}"
OutFile "${OUTFILE}"
InstallDir "$PROGRAMFILES64\${APPNAME}"
InstallDirRegKey HKLM "Software\${APPNAME}" "InstallDir"
RequestExecutionLevel admin
SetCompressor /SOLID lzma

VIProductVersion "${VERSION}.0"
VIAddVersionKey "ProductName" "${APPNAME}"
VIAddVersionKey "FileDescription" "FluxNet packet-radio station installer"
VIAddVersionKey "FileVersion" "${VERSION}"
VIAddVersionKey "ProductVersion" "${VERSION}"
VIAddVersionKey "LegalCopyright" "BSD-3-Clause"
VIAddVersionKey "CompanyName" "${PUBLISHER}"

; ---- UI ----------------------------------------------------------------------
!define MUI_ABORTWARNING
!define MUI_FINISHPAGE_SHOWREADME "$INSTDIR\README.txt"
!define MUI_FINISHPAGE_SHOWREADME_TEXT "Open the Quick-Start (README.txt)"
; No auto-run: the installer is elevated, and the tray app should run at the
; user's normal privilege (launch it from the Start Menu shortcut).

!insertmacro MUI_PAGE_WELCOME
!ifdef LICENSE
  !insertmacro MUI_PAGE_LICENSE "${LICENSE}"
!endif
!insertmacro MUI_PAGE_COMPONENTS
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH

!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES

!insertmacro MUI_LANGUAGE "English"

; Force-kill every running process whose executable path is under `dir`. Path-scoped
; via PowerShell/CIM so an unrelated Erlang or epmd elsewhere on the machine is left
; alone; catches detached erl.exe/epmd.exe that taskkill /T (parent tree) misses.
; `$$_` renders as PowerShell's `$_`; the whole command is one back-quoted string.
!macro KillUnder dir
  nsExec::ExecToLog `powershell -NoProfile -ExecutionPolicy Bypass -Command "Get-CimInstance Win32_Process | Where-Object { $$_.ExecutablePath -like '${dir}\*' } | ForEach-Object { Stop-Process -Id $$_.ProcessId -Force -ErrorAction SilentlyContinue }"`
!macroend

; ---- sections ----------------------------------------------------------------
Section "FluxNet (required)" SEC_CORE
  SectionIn RO

  ; A previous FluxNet may still be running — the tray launcher, the shim, the
  ; service, or (however it was started) the BEAM node and its lingering epmd.exe.
  ; Any of them locks files under $INSTDIR — including the bundled VCRUNTIME140.dll
  ; in erts\bin (epmd.exe loads it) — and fails the copy below. Stop everything first
  ; (all no-ops on a clean install): the service gracefully, then force-kill EVERY
  ; process whose image lives under $INSTDIR. Path-scoped via PowerShell, so an
  ; unrelated Erlang/epmd elsewhere on the machine is left alone. taskkill handles
  ; the launcher tree fast; the PowerShell sweep is the catch-all for detached nodes.
  ${If} ${FileExists} "$INSTDIR\fluxnet\bin\fluxnet.bat"
    nsExec::ExecToLog 'cmd.exe /c ""$INSTDIR\fluxnet\bin\fluxnet.bat" stop"'
  ${EndIf}
  nsExec::ExecToLog 'taskkill /F /T /IM flux_launcher.exe'
  nsExec::ExecToLog 'taskkill /F /IM flux_flexapi.exe'
  !insertmacro KillUnder "$INSTDIR"
  Sleep 1500

  SetOutPath "$INSTDIR"

  ; Everything except station.toml (preserve the user's config across upgrades).
  File /r /x "station.toml" "${SRCDIR}\*"

  ; Always lay down the starter config as a template. The final station.toml is
  ; materialised after all sections run (Function .onInstSuccess): the imported
  ; FlexNet config if SEC_IMPORT wrote one, otherwise a copy of this template.
  ; This keeps SEC_CORE from having to know whether SEC_IMPORT ran.
  File /oname=station.toml.example "${SRCDIR}\station.toml"

  ; Registry: install location + Add/Remove Programs entry.
  WriteRegStr HKLM "Software\${APPNAME}" "InstallDir" "$INSTDIR"

  ; FlexNet client apps (Paxon, flextalk, FLEXCTL) locate flxapi32.dll via
  ; HKLM\Software\FlexNet value "Home": they load "<Home>\flxapi32.dll". Point it at
  ; our dir so they load OUR clean-room flxapi32.dll -> the FluxNet core. Write it
  ; only when absent, so we never clobber a real FlexNet install's own pointer
  ; (tracked with a flag so the uninstaller removes only what we added).
  ReadRegStr $0 HKLM "Software\FlexNet" "Home"
  ${If} $0 == ""
    WriteRegStr HKLM "Software\FlexNet" "Home" "$INSTDIR"
    WriteRegStr HKLM "Software\${APPNAME}" "WroteFlexNetHome" "1"
  ${EndIf}
  WriteRegStr HKLM "${UNINSTKEY}" "DisplayName" "${APPNAME} ${VERSION}"
  WriteRegStr HKLM "${UNINSTKEY}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKLM "${UNINSTKEY}" "Publisher" "${PUBLISHER}"
  WriteRegStr HKLM "${UNINSTKEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKLM "${UNINSTKEY}" "DisplayIcon" "$INSTDIR\flux_launcher.exe"
  WriteRegStr HKLM "${UNINSTKEY}" "UninstallString" '"$INSTDIR\uninstall.exe"'
  WriteRegStr HKLM "${UNINSTKEY}" "QuietUninstallString" '"$INSTDIR\uninstall.exe" /S'
  WriteRegDWORD HKLM "${UNINSTKEY}" "NoModify" 1
  WriteRegDWORD HKLM "${UNINSTKEY}" "NoRepair" 1
  ${GetSize} "$INSTDIR" "/S=0K" $0 $1 $2
  IntFmt $0 "0x%08X" $0
  WriteRegDWORD HKLM "${UNINSTKEY}" "EstimatedSize" "$0"

  WriteUninstaller "$INSTDIR\uninstall.exe"
SectionEnd

Section /o "Import my existing FlexNet config" SEC_IMPORT
  ; Read this PC's FlexNet channels from the registry (HKLM\SOFTWARE\WOW6432Node\
  ; FlexNet\Drv32, else HKLM\SOFTWARE\FlexNet\Drv32) and translate them into
  ; station.toml. The release 'eval' runs the pure importer
  ; (FluxCore.FlexNetImport) WITHOUT starting the station -- :win32reg does the read,
  ; the mapping is pure. The target path is passed via FLUXNET_CONFIG so nothing has
  ; to be quote-escaped through cmd -> .bat -> BEAM. cli_import() never overwrites an
  ; existing station.toml; if no FlexNet config is present it reports so and no-ops,
  ; and .onInstSuccess then seeds the template instead.
  DetailPrint "Importing FlexNet config from the Windows registry..."
  System::Call 'Kernel32::SetEnvironmentVariable(t "FLUXNET_CONFIG", t "$INSTDIR\station.toml")i'
  nsExec::ExecToLog 'cmd.exe /c ""${FLUXBAT}" eval FluxCore.FlexNetImport.cli_import()"'
SectionEnd

Section "Start Menu & Desktop shortcuts" SEC_SHORTCUTS
  CreateDirectory "$SMPROGRAMS\${APPNAME}"
  CreateShortcut "$SMPROGRAMS\${APPNAME}\FluxNet (tray launcher).lnk" "$INSTDIR\flux_launcher.exe"
  WriteINIStr "$SMPROGRAMS\${APPNAME}\FluxNet Console.url" "InternetShortcut" "URL" "http://localhost:8080"
  CreateShortcut "$SMPROGRAMS\${APPNAME}\Edit station.toml.lnk" "notepad.exe" '"$INSTDIR\station.toml"'
  CreateShortcut "$SMPROGRAMS\${APPNAME}\Uninstall FluxNet.lnk" "$INSTDIR\uninstall.exe"
  CreateShortcut "$DESKTOP\FluxNet.lnk" "$INSTDIR\flux_launcher.exe"
SectionEnd

Section /o "Run as a Windows service (start at boot)" SEC_SERVICE
  CreateDirectory "$INSTDIR\data"

  ; erlsrv captures the environment of the install process, so set it here first,
  ; then persist it machine-wide for later restarts.
  System::Call 'Kernel32::SetEnvironmentVariable(t "FLUXNET_CONFIG", t "$INSTDIR\station.toml")i'
  System::Call 'Kernel32::SetEnvironmentVariable(t "FLUXNET_DATA", t "$INSTDIR\data")i'
  WriteRegExpandStr HKLM "${ENVKEY}" "FLUXNET_CONFIG" "$INSTDIR\station.toml"
  WriteRegExpandStr HKLM "${ENVKEY}" "FLUXNET_DATA" "$INSTDIR\data"
  SendMessage ${HWND_BROADCAST} ${WM_SETTINGCHANGE} 0 "STR:Environment" /TIMEOUT=5000

  nsExec::ExecToLog 'cmd.exe /c ""${FLUXBAT}" install"'
  nsExec::ExecToLog 'cmd.exe /c ""${FLUXBAT}" start"'
SectionEnd

Section /o "Start the tray launcher at login" SEC_STARTUP
  CreateShortcut "$SMSTARTUP\FluxNet.lnk" "$INSTDIR\flux_launcher.exe"
SectionEnd

!insertmacro MUI_FUNCTION_DESCRIPTION_BEGIN
  !insertmacro MUI_DESCRIPTION_TEXT ${SEC_CORE} "The station (bundled Erlang runtime + native NIF), the tray launcher, the FlexNet-API shim, and your config."
  !insertmacro MUI_DESCRIPTION_TEXT ${SEC_IMPORT} "Migrate an existing FlexNet install: read its channels from the registry (HKLM\Software\FlexNet\Drv32) and translate them into your station.toml. Pre-selected when FlexNet is detected. Never overwrites an existing config."
  !insertmacro MUI_DESCRIPTION_TEXT ${SEC_SHORTCUTS} "Start Menu + Desktop shortcuts: the tray launcher, the web console, and 'edit station.toml'."
  !insertmacro MUI_DESCRIPTION_TEXT ${SEC_SERVICE} "Tier 1: register FluxNet as a Windows service (erlsrv) that starts at boot and runs headless."
  !insertmacro MUI_DESCRIPTION_TEXT ${SEC_STARTUP} "Tier 2: launch the tray app automatically when you log in."
!insertmacro MUI_FUNCTION_DESCRIPTION_END

; ---- install-time callbacks --------------------------------------------------
Function .onInit
  ; Pre-select "Import my FlexNet config" when this PC has a FlexNet install: the
  ; kernel reads HKLM\Software\FlexNet\Drv32\Channel N at boot, so Channel 0's DLL
  ; value is the tell-tale. Left unchecked otherwise (the user can still tick it;
  ; with no FlexNet config it just reports so and no-ops).
  ; Check both registry views, like the importer (FluxCore.FlexNetImport): this
  ; 32-bit installer reads the 32-bit view (WOW6432Node) by default, which is where
  ; 32-bit FlexNet/32 writes on 64-bit Windows; a 64-bit regedit import lands in the
  ; 64-bit view. SetRegView 64 is ignored on 32-bit Windows.
  ReadRegStr $0 HKLM "Software\FlexNet\Drv32\Channel 0" "DLL"
  ${If} $0 == ""
    SetRegView 64
    ReadRegStr $0 HKLM "Software\FlexNet\Drv32\Channel 0" "DLL"
    SetRegView default
  ${EndIf}
  ${If} $0 != ""
    !insertmacro SelectSection ${SEC_IMPORT}
  ${EndIf}
FunctionEnd

Function .onInstSuccess
  ; Guarantee a station.toml exists after install: keep an imported/existing one,
  ; otherwise seed it from the template SEC_CORE laid down. Runs after every section.
  ${IfNot} ${FileExists} "$INSTDIR\station.toml"
    CopyFiles /SILENT "$INSTDIR\station.toml.example" "$INSTDIR\station.toml"
  ${EndIf}
FunctionEnd

; ---- uninstaller -------------------------------------------------------------
Section "Uninstall"
  ; Stop + remove the service, and kill a running tray launcher / shim (with the
  ; launcher's child BEAM), else the running files block removal. All harmless no-ops.
  nsExec::ExecToLog 'cmd.exe /c ""$INSTDIR\fluxnet\bin\fluxnet.bat" stop"'
  nsExec::ExecToLog 'cmd.exe /c ""$INSTDIR\fluxnet\bin\fluxnet.bat" remove"'
  nsExec::ExecToLog 'taskkill /F /T /IM flux_launcher.exe'
  nsExec::ExecToLog 'taskkill /F /IM flux_flexapi.exe'
  !insertmacro KillUnder "$INSTDIR"
  Sleep 1500

  Delete "$DESKTOP\FluxNet.lnk"
  Delete "$SMSTARTUP\FluxNet.lnk"
  RMDir /r "$SMPROGRAMS\${APPNAME}"

  ; Program files — but KEEP the user's station.toml and data\.
  ; SEC_CORE installs the whole bundle (File /r "${SRCDIR}\*"), so this list must
  ; name every top-level entry of the staged bundle; dist/windows/check-uninstall.sh
  ; enforces that in the release build.
  RMDir /r "$INSTDIR\fluxnet"
  RMDir /r "$INSTDIR\service"
  Delete "$INSTDIR\flux_launcher.exe"
  Delete "$INSTDIR\flux_flexapi.exe"
  Delete "$INSTDIR\flxapi32.dll"
  Delete "$INSTDIR\start.bat"
  Delete "$INSTDIR\stop.bat"
  Delete "$INSTDIR\console.bat"
  Delete "$INSTDIR\README.txt"
  Delete "$INSTDIR\VERSION"
  Delete "$INSTDIR\station.toml.example"
  Delete "$INSTDIR\uninstall.exe"

  DeleteRegValue HKLM "${ENVKEY}" "FLUXNET_CONFIG"
  DeleteRegValue HKLM "${ENVKEY}" "FLUXNET_DATA"
  SendMessage ${HWND_BROADCAST} ${WM_SETTINGCHANGE} 0 "STR:Environment" /TIMEOUT=5000

  ; Undo the FlexNet "Home" pointer only if WE set it (leave a real FlexNet's alone).
  ReadRegStr $0 HKLM "Software\${APPNAME}" "WroteFlexNetHome"
  ${If} $0 == "1"
    DeleteRegValue HKLM "Software\FlexNet" "Home"
    DeleteRegKey /ifempty HKLM "Software\FlexNet"
  ${EndIf}

  DeleteRegKey HKLM "${UNINSTKEY}"
  DeleteRegKey HKLM "Software\${APPNAME}"

  ; Remove the folder only if now empty (i.e. config/data were already gone).
  RMDir "$INSTDIR"
  ${IfNot} ${Silent}
    ${If} ${FileExists} "$INSTDIR\station.toml"
      MessageBox MB_OK "Kept your config + data in:$\n$INSTDIR$\n$\nDelete that folder by hand if you no longer need them."
    ${EndIf}
  ${EndIf}
SectionEnd
