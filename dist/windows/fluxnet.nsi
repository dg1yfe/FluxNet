; FluxNet Windows installer (NSIS / "Nullsoft").
;
; Packages the staged Windows bundle (dist\out\fluxnet-<ver>-windows-<arch>\,
; produced by dist\build.ps1) into a single FluxNet-Setup-<arch>.exe.
;
; Build (makensis runs on Windows or Linux):
;   makensis -DVERSION=26-12-01-rc.1 -DARCH=x64 \
;            -DSRCDIR="..\out\fluxnet-26-12-01-rc.1-windows-x64" \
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
!include "WordFunc.nsh"
; FindFlexapi, FlexapiProfileToNt (station.toml edits; tested by
; dist/windows/test/flexapi-toml-test.sh under wine).
!include "flexapi-toml.nsh"

; ---- parameters (override with -D on the makensis command line) --------------
; The version as users see it (YY-MM-NN[-pre], e.g. 26-12-01-rc.1): from the
; umbrella's VERSION file unless given with -DVERSION.
!ifndef VERSION
  !define /file VERSION "..\..\VERSION"
!endif
; VIProductVersion takes four numbers only: YY.MM.NN.0 without leading zeros
; (26-12-01-rc.1 -> 26.12.1.0). Zeros are cut as text: !define /math would
; read 08 and 09 as octal. The pre-release suffix stays in the display strings
; and file names.
!searchparse "${VERSION}-" "" _V_YY "-" _V_MM "-" _V_NN "-"
!macro _VNUM out in
  !searchparse /noerrors "#${in}" "#0" _VNUM_T
  !ifdef _VNUM_T
    !define ${out} "${_VNUM_T}"
    !undef _VNUM_T
  !else
    !define ${out} "${in}"
  !endif
!macroend
!insertmacro _VNUM _V_Y ${_V_YY}
!insertmacro _VNUM _V_M ${_V_MM}
!insertmacro _VNUM _V_N ${_V_NN}
!define VERSION_NUM "${_V_Y}.${_V_M}.${_V_N}.0"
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
; The per-user UAC VirtualStore copy of the (32-bit view's) FlexNet key, where a
; non-elevated FLEXCTL's HKLM writes land (FluxCore.FlexNetImport moduledoc).
!define VSTORE_FLEXNET "Software\Classes\VirtualStore\MACHINE\SOFTWARE\WOW6432Node\FlexNet"
; The same on a 32-bit Windows (no WOW6432Node). _inferred_ path, not measured.
!define VSTORE_FLEXNET_NATIVE "Software\Classes\VirtualStore\MACHINE\SOFTWARE\FlexNet"
!define ENVKEY "SYSTEM\CurrentControlSet\Control\Session Manager\Environment"
; The installer and uninstaller run with administrator rights: they start every
; program by its full path, never by name, which Windows would look for next to
; the setup program and in the current folder first (anyone can write to a
; Downloads or Temp folder). dist/windows/check-elevated-paths.sh checks it.
!define POWERSHELL "$SYSDIR\WindowsPowerShell\v1.0\powershell.exe"
; Keeps cmd.exe, and what the .bat files run through it, from looking into the
; current folder first.
!macro NoCurrentFolderSearch
  System::Call 'Kernel32::SetEnvironmentVariable(t "NoDefaultCurrentDirectoryInExePath", t "1")i'
!macroend
; The Windows service. `fluxnet.bat install` (Elixir's release script) registers
; it with `erlsrv add "<release>_<release>"`, so the erlsrv name (= the service's
; display name) is fluxnet_fluxnet. The Windows (SCM) service name is erlsrv's
; *internal* name: the display name without its trailing "_..." part plus the
; creation time as 16 hex digits (e.g. fluxnet01dd6d7cd4e3e3e0), generated at
; `add` time and stored as InternalServiceName under the key below. So it cannot
; be computed; everything here goes through erlsrv by the erlsrv name, which
; maps to it, and the internal name is read from the registry where needed.
; erlsrv (64-bit) keeps its options under this key, in the 64-bit registry view.
!define SERVICE "fluxnet_fluxnet"
!define ERLSRVKEY "SOFTWARE\Ericsson\Erlang\ErlSrv\1.1\${SERVICE}"

Name "${APPNAME} ${VERSION}"
OutFile "${OUTFILE}"
InstallDir "$PROGRAMFILES64\${APPNAME}"
InstallDirRegKey HKLM "Software\${APPNAME}" "InstallDir"
RequestExecutionLevel admin
SetCompressor /SOLID lzma

VIProductVersion "${VERSION_NUM}"
VIAddVersionKey "ProductName" "${APPNAME}"
VIAddVersionKey "FileDescription" "FluxNet packet-radio station installer"
VIAddVersionKey "FileVersion" "${VERSION}"
VIAddVersionKey "ProductVersion" "${VERSION}"
VIAddVersionKey "LegalCopyright" "BSD-3-Clause"
VIAddVersionKey "CompanyName" "${PUBLISHER}"

; ---- UI ----------------------------------------------------------------------
!define MUI_ABORTWARNING
; The description under the list instead of beside it: beside it the list is so
; narrow that the component names are cut off.
!define MUI_COMPONENTSPAGE_SMALLDESC
; Notepad by its path: opening the file by its type would start whatever the
; user has registered for .txt, with the installer's rights.
!define MUI_FINISHPAGE_SHOWREADME ""
!define MUI_FINISHPAGE_SHOWREADME_TEXT "Open the Quick-Start (README.txt)"
!define MUI_FINISHPAGE_SHOWREADME_FUNCTION ShowReadme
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

; Delete the registry key HKLM\<key> if it holds neither values nor subkeys
; (NSIS has no single flag for both). Clobbers $R6, $R7.
!macro DeleteIfEmpty key
  ClearErrors
  EnumRegValue $R6 HKLM "${key}" 0
  ${If} ${Errors}
    EnumRegKey $R7 HKLM "${key}" 0
    ${If} $R7 == ""
      DeleteRegKey /ifnosubkeys HKLM "${key}"
    ${EndIf}
  ${EndIf}
!macroend

; Force-kill every running process whose executable path is under `dir`. Path-scoped
; via PowerShell/CIM so an unrelated Erlang or epmd elsewhere on the machine is left
; alone; catches detached erl.exe/epmd.exe that taskkill /T (parent tree) misses.
; `$$_` renders as PowerShell's `$_`; the whole command is one back-quoted string.
!macro KillUnder dir
  nsExec::ExecToLog `"${POWERSHELL}" -NoProfile -ExecutionPolicy Bypass -Command "Get-CimInstance Win32_Process | Where-Object { $$_.ExecutablePath -like '${dir}\*' } | ForEach-Object { Stop-Process -Id $$_.ProcessId -Force -ErrorAction SilentlyContinue }"`
!macroend

; Path of the INSTALLED release's erlsrv.exe, or "" if there is none. The erts
; version comes from releases\start_erl.data ("<erts-vsn> <rel-vsn>"), which is
; the erts the release boots, so a leftover erts-* dir from an older version is
; never picked. Clobbers $R7/$R8.
!macro FindErlsrv OUT
  StrCpy ${OUT} ""
  ClearErrors
  FileOpen $R8 "$INSTDIR\fluxnet\releases\start_erl.data" r
  ${IfNot} ${Errors}
    FileRead $R8 $R7
    FileClose $R8
    ${WordFind} "$R7" " " "+1" $R7
    ${If} ${FileExists} "$INSTDIR\fluxnet\erts-$R7\bin\erlsrv.exe"
      StrCpy ${OUT} "$INSTDIR\fluxnet\erts-$R7\bin\erlsrv.exe"
    ${EndIf}
  ${EndIf}
!macroend

; Is the FluxNet service registered with erlsrv? Sets OUT to "1" or "".
!macro ServiceRegistered OUT
  SetRegView 64
  ClearErrors
  EnumRegValue ${OUT} HKLM "${ERLSRVKEY}" 0
  SetRegView default
  ${If} ${OUT} != ""
    StrCpy ${OUT} "1"
  ${EndIf}
!macroend

; Stop and unregister the FluxNet service, if registered. `erlsrv remove` stops
; it first (waiting up to 60 s), then deletes it with all its options. This also
; covers a service from an older install, e.g. one registered with -sname. A
; no-op when nothing is registered. Clobbers $R6..$R9.
!macro RemoveService
  !insertmacro ServiceRegistered $R6
  ${If} $R6 == "1"
    ; The SCM name erlsrv generated for it (see SERVICE above).
    SetRegView 64
    ReadRegStr $R5 HKLM "${ERLSRVKEY}" "InternalServiceName"
    SetRegView default
    !insertmacro FindErlsrv $R9
    ${If} $R9 != ""
      DetailPrint "Stopping and removing the ${SERVICE} service (Windows service name $R5)..."
      nsExec::ExecToLog '"$R9" remove ${SERVICE}'
      Pop $R6
    ${Else}
      DetailPrint "The ${SERVICE} service is registered, but no erlsrv.exe was found under $INSTDIR."
    ${EndIf}
    ; If the Windows service is still there (erlsrv missing or failed), stop and
    ; delete it by its real name with the system's sc.exe.
    ${If} $R5 != ""
      nsExec::Exec '"$SYSDIR\sc.exe" query "$R5"'
      Pop $R6
      ${If} $R6 == "0"
        DetailPrint "Windows service $R5 still present; removing it with sc.exe."
        nsExec::ExecToLog '"$SYSDIR\sc.exe" stop "$R5"'
        Pop $R6
        Sleep 2000
        nsExec::ExecToLog '"$SYSDIR\sc.exe" delete "$R5"'
        Pop $R6
      ${EndIf}
    ${EndIf}
  ${EndIf}
!macroend

; Set by SEC_SERVICE once the service is registered and configured; the hidden
; last section starts it, after every section that edits station.toml has run.
Var ServiceReady

; Append a [flexapi] section to $INSTDIR\station.toml unless it already has one.
; $1 = profile ("legacy" | "nt"). An existing [flexapi] is the user's and is kept
; (except its profile on a service install: FlexapiProfileToNt).
Function EnableFlexapi
  Call FindFlexapi
  ${If} $4 == "found"
    DetailPrint "station.toml already has a [flexapi] section; left as is."
  ${Else}
    DetailPrint "Enabling the FlexNet-API shim in station.toml ($1 profile)."
    FileOpen $2 "$INSTDIR\station.toml" a
    FileSeek $2 0 END
    FileWrite $2 "$\r$\n# Added by the FluxNet installer ($\"Support FlexNet apps$\"): run the FlexNet-API$\r$\n"
    FileWrite $2 "# shim so unmodified FlexNet apps (Paxon, flextalk, ...) can use this station.$\r$\n"
    FileWrite $2 "# profile: $\"legacy$\" for the tray/desktop station, $\"nt$\" for the Windows service.$\r$\n"
    FileWrite $2 "[flexapi]$\r$\n"
    FileWrite $2 "executable = '$INSTDIR\flux_flexapi.exe'$\r$\n"
    FileWrite $2 "profile = $\"$1$\"$\r$\n"
    FileClose $2
  ${EndIf}
FunctionEnd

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
  ; The service is unregistered too (with the OLD install's erlsrv, before its files
  ; are replaced): its registration names that erts path, and SEC_SERVICE
  ; re-registers it if selected (.onInit pre-selects it when one exists).
  !insertmacro RemoveService
  ${If} ${FileExists} "$INSTDIR\fluxnet\bin\fluxnet.bat"
    nsExec::ExecToLog '"$SYSDIR\cmd.exe" /c ""$INSTDIR\fluxnet\bin\fluxnet.bat" stop"'
  ${EndIf}
  nsExec::ExecToLog '"$SYSDIR\taskkill.exe" /F /T /IM flux_launcher.exe'
  nsExec::ExecToLog '"$SYSDIR\taskkill.exe" /F /IM flux_flexapi.exe'
  nsExec::ExecToLog '"$SYSDIR\taskkill.exe" /F /IM flux_as296.exe'
  nsExec::ExecToLog '"$SYSDIR\taskkill.exe" /F /IM flux_tun.exe'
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

  ; HKLM\Software\FlexNet\Home (where FlexNet apps load flxapi32.dll from) is
  ; set by SEC_FLEXAPPS, not here.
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
  ; (FluxCore.FlexNetImport) WITHOUT starting the station -- :win32reg does the
  ; read, the mapping is pure. cli_import() never overwrites an existing
  ; station.toml. If no FlexNet config is present it says so and does nothing,
  ; and .onInstSuccess (or SEC_SERVICE, which runs after this) seeds the template.
  ;
  ; The target goes in FLUXNET_IMPORT_TARGET, so nothing has to be quote-escaped
  ; through cmd -> .bat -> BEAM. FLUXNET_CONFIG is cleared for the eval. It used
  ; to point here, at a file that does not exist yet, and config/runtime.exs
  ; aborted the boot on it (:enoent, erl_crash.dump), so every fresh-install
  ; import silently fell back to the template. runtime.exs now also tolerates an
  ; unloadable config for `eval` (FluxCore.Config.from_env/1); clearing it here
  ; also drops a stale machine-wide value from an older installer.
  DetailPrint "Importing FlexNet config from the Windows registry..."
  System::Call 'Kernel32::SetEnvironmentVariable(t "FLUXNET_IMPORT_TARGET", t "$INSTDIR\station.toml")i'
  System::Call 'Kernel32::SetEnvironmentVariable(t "FLUXNET_CONFIG", p 0)i'
  nsExec::ExecToLog '"$SYSDIR\cmd.exe" /c ""${FLUXBAT}" eval FluxCore.FlexNetImport.cli_import()"'
  Pop $0
  System::Call 'Kernel32::SetEnvironmentVariable(t "FLUXNET_IMPORT_TARGET", p 0)i'
  ${If} $0 != 0
    DetailPrint "The FlexNet import failed (exit code $0); station.toml will be the starter template."
    MessageBox MB_OK|MB_ICONEXCLAMATION "Importing your FlexNet configuration failed (exit code $0).$\nstation.toml will be the starter template; see the installer's details log." /SD IDOK
  ${EndIf}
SectionEnd

Section "Start Menu & Desktop shortcuts" SEC_SHORTCUTS
  CreateDirectory "$SMPROGRAMS\${APPNAME}"
  CreateShortcut "$SMPROGRAMS\${APPNAME}\FluxNet (tray launcher).lnk" "$INSTDIR\flux_launcher.exe"
  WriteINIStr "$SMPROGRAMS\${APPNAME}\FluxNet Console.url" "InternetShortcut" "URL" "http://localhost:8080"
  ; Through the launcher, which asks for administrator rights: without them
  ; nothing under Program Files can be saved. (station.toml stays writable for
  ; administrators only: it names programs that the service, running as
  ; LocalSystem, starts.)
  CreateShortcut "$SMPROGRAMS\${APPNAME}\Edit station.toml.lnk" "$INSTDIR\flux_launcher.exe" "--edit-config" "$SYSDIR\notepad.exe"
  CreateShortcut "$SMPROGRAMS\${APPNAME}\Uninstall FluxNet.lnk" "$INSTDIR\uninstall.exe"
  CreateShortcut "$DESKTOP\FluxNet.lnk" "$INSTDIR\flux_launcher.exe"
SectionEnd

Section /o "Run as a Windows service (start at boot)" SEC_SERVICE
  CreateDirectory "$INSTDIR\data"

  ; The service starts at once, so it needs its config now. .onInstSuccess only
  ; seeds station.toml after all sections. SEC_IMPORT, if ticked, has already
  ; run and written one.
  ${IfNot} ${FileExists} "$INSTDIR\station.toml"
    CopyFiles /SILENT "$INSTDIR\station.toml.example" "$INSTDIR\station.toml"
  ${EndIf}

  ; Register through the release script: `erlsrv add fluxnet_fluxnet` with
  ; -name fluxnet@127.0.0.1 (rel/env.bat.eex), the RELEASE_* env and
  ; -args_file vm.args (loopback epmd/dist). `add` refuses an existing name, so
  ; drop any old registration first (SEC_CORE already did; this is idempotent).
  !insertmacro RemoveService
  nsExec::ExecToLog '"$SYSDIR\cmd.exe" /c ""${FLUXBAT}" install"'
  Pop $0
  !insertmacro ServiceRegistered $1
  !insertmacro FindErlsrv $R9
  ${If} $1 != "1"
  ${OrIf} $R9 == ""
    DetailPrint "Registering the ${SERVICE} service failed (fluxnet.bat install exit code $0)."
    MessageBox MB_OK|MB_ICONEXCLAMATION "FluxNet could not be registered as a Windows service.$\nThe rest of the installation is complete; you can start the station with start.bat or the tray launcher." /SD IDOK
  ${Else}
    ; Pass the config and data paths in the service's own environment.
    ; `erlsrv set -env` edits only the listed variables and keeps the RELEASE_*
    ; ones (erlsrv_interactive.c: edit_env). The service merges them into its
    ; environment at start, so nothing depends on a machine-wide variable and
    ; no reboot is needed.
    ; StopAction: stop with init:stop() (graceful) instead of erlsrv's default
    ; TerminateProcess. WorkDir: data\, so an erl_crash.dump lands there and not
    ; in System32.
    nsExec::ExecToLog '"$R9" set ${SERVICE} -env "FLUXNET_CONFIG=$INSTDIR\station.toml" -env "FLUXNET_DATA=$INSTDIR\data" -workdir "$INSTDIR\data" -stopaction "init:stop()." -comment "FluxNet packet-radio station"'
    Pop $0
    ${If} $0 != 0
      DetailPrint "erlsrv set ${SERVICE} failed (exit code $0)."
    ${EndIf}
    ; How Windows starts it, under its own (SCM) name. Right after boot Windows
    ; hands out a service's internal name as its display name for some seconds
    ; (measured on Windows 11: about 20 s), and erlsrv finds its settings by
    ; the display name, so an ordinary automatic start fails ("Could not get
    ; registry keys"). Delayed automatic start comes after that; should it still
    ; fail, or the station stop at once, Windows tries again three times
    ; (failureflag: also for a service that stops with an error, not only one
    ; that crashes).
    SetRegView 64
    ReadRegStr $R5 HKLM "${ERLSRVKEY}" "InternalServiceName"
    SetRegView default
    nsExec::ExecToLog '"$SYSDIR\sc.exe" config "$R5" start= delayed-auto'
    Pop $0
    ${If} $0 != 0
      DetailPrint "sc config (delayed start) failed (exit code $0)."
    ${EndIf}
    nsExec::ExecToLog '"$SYSDIR\sc.exe" failure "$R5" reset= 86400 actions= restart/15000/restart/30000/restart/60000//0'
    Pop $0
    ${If} $0 != 0
      DetailPrint "sc failure (restart on failure) failed (exit code $0)."
    ${EndIf}
    nsExec::ExecToLog '"$SYSDIR\sc.exe" failureflag "$R5" 1'
    Pop $0
    ; Started by the hidden last section, once station.toml is final.
    StrCpy $ServiceReady "1"
  ${EndIf}

  ; An existing [flexapi] (upgrade from a tray install) gets the service's profile.
  Call FlexapiProfileToNt
SectionEnd

Section /o "Start the tray launcher at login" SEC_STARTUP
  CreateShortcut "$SMSTARTUP\FluxNet.lnk" "$INSTDIR\flux_launcher.exe"
SectionEnd

Section /o "Support FlexNet apps (Paxon, flextalk, ...)" SEC_FLEXAPPS
  ; Enable [flexapi] so the station runs flux_flexapi, the server half of the
  ; FlexNet API. Without it Paxon finds no server ("Kernel nicht geladen"). The
  ; profile follows where the station runs (sidecar/flux_flexapi/README.md,
  ; "Object names and sessions"): "nt" (Global\ names) for the service in
  ; session 0, "legacy" (session-local names) for the tray/desktop station,
  ; which a normal user can't run as "nt" (no SeCreateGlobalPrivilege).
  ; Pre-selected when an existing FlexNet install is detected (.onInit).
  ${IfNot} ${FileExists} "$INSTDIR\station.toml"
    CopyFiles /SILENT "$INSTDIR\station.toml.example" "$INSTDIR\station.toml"
  ${EndIf}
  StrCpy $1 "legacy"
  ${If} ${SectionIsSelected} ${SEC_SERVICE}
    StrCpy $1 "nt"
  ${EndIf}
  Call EnableFlexapi

  ; FlexNet apps load exactly "<Home>\flxapi32.dll", with Home from
  ; HKLM\Software\FlexNet. They are 32-bit, so they read the 32-bit view
  ; (WOW6432Node), which is this 32-bit installer's default view (measured:
  ; Paxon loads the DLL named there, and a Home in the 64-bit view only
  ; gives "DLL nicht gefunden"). Point it at our clean-room flxapi32.dll. A
  ; leftover FlexNet Home would otherwise win and load the old DLL. The value
  ; found at the first takeover is kept in Software\FluxNet\PrevFlexNetHome, and
  ; the uninstaller restores it (or deletes Home if there was none).
  ReadRegStr $0 HKLM "Software\FlexNet" "Home"
  ${If} $0 != "$INSTDIR"
    ReadRegStr $5 HKLM "Software\${APPNAME}" "WroteFlexNetHome"
    ${If} $5 != "1"
      ${If} $0 != ""
        WriteRegStr HKLM "Software\${APPNAME}" "PrevFlexNetHome" "$0"
        DetailPrint "FlexNet Home was $0; saved, restored on uninstall."
      ${EndIf}
      WriteRegStr HKLM "Software\${APPNAME}" "WroteFlexNetHome" "1"
    ${EndIf}
    WriteRegStr HKLM "Software\FlexNet" "Home" "$INSTDIR"
  ${EndIf}

  ; A per-user UAC VirtualStore copy of Home, left by an earlier NON-elevated
  ; FLEXCTL, overrides HKLM for that user's non-elevated programs: Paxon then
  ; loads the old <VirtualStore Home>\flxapi32.dll (measured,
  ; Windows 11). This installer runs elevated; in admin-approval mode that is the
  ; installing user's HKCU (with another admin's credentials it is that admin's).
  ; Elevated processes are not virtualized, and HKCU\Software\Classes\VirtualStore
  ; is shared, not redirected, for 32-bit processes (Microsoft, "Registry Keys
  ; Affected by WOW64"), so the key is read as is. Save the value next to PrevFlexNetHome, then remove
  ; it; the uninstaller puts it back. Other users' VirtualStores are out of
  ; reach (dist/README.md has the one-line fix).
  ReadRegStr $6 HKCU "${VSTORE_FLEXNET}" "Home"
  ${If} $6 != ""
    ReadRegStr $5 HKLM "Software\${APPNAME}" "WroteVirtualStoreHome"
    ${If} $5 != "1"
      WriteRegStr HKLM "Software\${APPNAME}" "PrevVirtualStoreHome" "$6"
      WriteRegStr HKLM "Software\${APPNAME}" "WroteVirtualStoreHome" "1"
      DetailPrint "Your VirtualStore FlexNet Home was $6; saved, restored on uninstall."
    ${EndIf}
    DeleteRegValue HKCU "${VSTORE_FLEXNET}" "Home"
  ${EndIf}
SectionEnd

; Hidden, always last: start the service registered by SEC_SERVICE, now that
; SEC_IMPORT / SEC_FLEXAPPS have written station.toml. Never `fluxnet.bat start`:
; that runs a foreground node and nsExec would wait on it forever.
; `erlsrv start` waits at most 60 s for the running state.
Section "-Start the service"
  ${If} $ServiceReady == "1"
    !insertmacro FindErlsrv $R9
    nsExec::ExecToLog '"$R9" start ${SERVICE}'
    Pop $0
    ${If} $0 != 0
      DetailPrint "erlsrv start ${SERVICE} failed (exit code $0); it starts at the next boot, or run: $\"$R9$\" start ${SERVICE}"
    ${EndIf}
  ${EndIf}
SectionEnd

!insertmacro MUI_FUNCTION_DESCRIPTION_BEGIN
  !insertmacro MUI_DESCRIPTION_TEXT ${SEC_CORE} "The station, the tray launcher, the server for FlexNet programs and your config."
  !insertmacro MUI_DESCRIPTION_TEXT ${SEC_IMPORT} "Read an installed FlexNet's channels into a new station.toml. Never overwrites one."
  !insertmacro MUI_DESCRIPTION_TEXT ${SEC_SHORTCUTS} "Start Menu and Desktop shortcuts: the tray launcher, the web console, Edit station.toml."
  !insertmacro MUI_DESCRIPTION_TEXT ${SEC_SERVICE} "A Windows service: runs without a window, starts now and a few minutes after each boot."
  !insertmacro MUI_DESCRIPTION_TEXT ${SEC_STARTUP} "Start the tray launcher when you log in."
  !insertmacro MUI_DESCRIPTION_TEXT ${SEC_FLEXAPPS} "Paxon, flextalk and other FlexNet programs use FluxNet. The old FlexNet registry entry is restored on uninstall."
!insertmacro MUI_FUNCTION_DESCRIPTION_END

; ---- install-time callbacks --------------------------------------------------
Function ShowReadme
  Exec '"$SYSDIR\notepad.exe" "$INSTDIR\README.txt"'
FunctionEnd

Function un.onInit
  !insertmacro NoCurrentFolderSearch
FunctionEnd

Function .onInit
  !insertmacro NoCurrentFolderSearch

  ; Pre-select "Import my FlexNet config" when this PC has a FlexNet install: the
  ; kernel reads HKLM\Software\FlexNet\Drv32\Channel N at boot, so Channel 0's DLL
  ; value is the tell-tale. Left unchecked otherwise (the user can still tick it;
  ; with no FlexNet config it just reports so and no-ops).
  ; Check both registry views, like the importer (FluxCore.FlexNetImport): this
  ; 32-bit installer reads the 32-bit view (WOW6432Node) by default, which is where
  ; 32-bit FlexNet/32 writes on 64-bit Windows; a 64-bit regedit import lands in the
  ; 64-bit view. SetRegView 64 is ignored on 32-bit Windows.
  ; A FlexNet that was only ever configured by a NON-elevated FLEXCTL has no HKLM
  ; key at all: its writes went to the installing user's UAC VirtualStore
  ; (measured on Windows 11). The importer reads that copy first, so
  ; detection checks it too, in the importer's order (FluxCore.FlexNetImport):
  ; VirtualStore of the 32-bit view, 32-bit view, 64-bit view, and the
  ; VirtualStore of a 32-bit Windows (_inferred_ path, not measured). As in
  ; SEC_FLEXAPPS, this elevated installer sees the installing user's HKCU, and
  ; HKCU\Software\Classes\VirtualStore is not WOW64-redirected.
  ReadRegStr $0 HKCU "${VSTORE_FLEXNET}\Drv32\Channel 0" "DLL"
  ${If} $0 == ""
    ReadRegStr $0 HKLM "Software\FlexNet\Drv32\Channel 0" "DLL"
  ${EndIf}
  ${If} $0 == ""
    SetRegView 64
    ReadRegStr $0 HKLM "Software\FlexNet\Drv32\Channel 0" "DLL"
    SetRegView default
  ${EndIf}
  ${If} $0 == ""
    ReadRegStr $0 HKCU "${VSTORE_FLEXNET_NATIVE}\Drv32\Channel 0" "DLL"
  ${EndIf}
  ${If} $0 != ""
    !insertmacro SelectSection ${SEC_IMPORT}
    !insertmacro SelectSection ${SEC_FLEXAPPS}
  ${EndIf}

  ; A FlexNet Home pointing somewhere else (a FlexNet install, 32-bit view where
  ; FlexNet apps read it) also means FlexNet apps are in use. Check the user's
  ; VirtualStore copy too: for that user's non-elevated apps it overrides HKLM
  ; (SEC_FLEXAPPS removes it for exactly that reason).
  ReadRegStr $1 HKCU "${VSTORE_FLEXNET}" "Home"
  ${If} $1 == ""
    ReadRegStr $1 HKLM "Software\FlexNet" "Home"
  ${EndIf}
  ${If} $1 != ""
  ${AndIf} $1 != "$INSTDIR"
    !insertmacro SelectSection ${SEC_FLEXAPPS}
  ${EndIf}

  ; An earlier install already enabled the shim ([flexapi] in its station.toml;
  ; $INSTDIR comes from InstallDirRegKey here): keep "Support FlexNet apps" on,
  ; so an upgrade shows what is configured.
  Call FindFlexapi
  ${If} $4 == "found"
    !insertmacro SelectSection ${SEC_FLEXAPPS}
  ${EndIf}

  ; Keep an existing service across an upgrade: SEC_CORE unregisters it before
  ; replacing the files, and SEC_SERVICE re-registers it with the new release.
  !insertmacro ServiceRegistered $1
  ${If} $1 == "1"
    !insertmacro SelectSection ${SEC_SERVICE}
  ${EndIf}

  ; Command line (dist/README.md, "Command-line options"): /FLEXAPPS selects
  ; "Support FlexNet apps", /NOFLEXAPPS deselects it. Last, so it overrides the
  ; detection above. A silent install (/S) has no components page, so on a PC
  ; without FlexNet this is the only way to get [flexapi] and FlexNet\Home.
  ; GetOptions matches case-insensitively; "/FLEXAPPS" is not a substring of
  ; "/NOFLEXAPPS".
  ${GetParameters} $R0
  ClearErrors
  ${GetOptions} $R0 "/FLEXAPPS" $R1
  ${IfNot} ${Errors}
    !insertmacro SelectSection ${SEC_FLEXAPPS}
  ${EndIf}
  ClearErrors
  ${GetOptions} $R0 "/NOFLEXAPPS" $R1
  ${IfNot} ${Errors}
    !insertmacro UnselectSection ${SEC_FLEXAPPS}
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
  ; Stop + remove the service (erlsrv, while its files still exist), stop a node
  ; started by hand, and kill a running tray launcher / shim (with the launcher's
  ; child BEAM), else the running files block removal. All harmless no-ops.
  ; (Elixir's fluxnet.bat has no `remove` command; erlsrv does it.)
  !insertmacro RemoveService
  nsExec::ExecToLog '"$SYSDIR\cmd.exe" /c ""$INSTDIR\fluxnet\bin\fluxnet.bat" stop"'
  nsExec::ExecToLog '"$SYSDIR\taskkill.exe" /F /T /IM flux_launcher.exe'
  nsExec::ExecToLog '"$SYSDIR\taskkill.exe" /F /IM flux_flexapi.exe'
  !insertmacro KillUnder "$INSTDIR"
  Sleep 1500

  ; The rules Windows made when it asked about "Erlang" (the program that takes
  ; AXUDP from the network): all firewall rules for the release's programs, which
  ; are in fluxnet\. Not the whole folder: it may hold programs that are not ours.
  DetailPrint "Removing firewall rules for programs in $INSTDIR\fluxnet..."
  nsExec::ExecToLog `"${POWERSHELL}" -NoProfile -ExecutionPolicy Bypass -Command "Get-NetFirewallApplicationFilter | Where-Object { $$_.Program -like '$INSTDIR\fluxnet\*' } | Get-NetFirewallRule | Remove-NetFirewallRule"`
  Pop $0

  ; erlsrv leaves its keys behind, empty. Another Erlang's entries stay.
  SetRegView 64
  !insertmacro DeleteIfEmpty "${ERLSRVKEY}"
  !insertmacro DeleteIfEmpty "SOFTWARE\Ericsson\Erlang\ErlSrv\1.1"
  !insertmacro DeleteIfEmpty "SOFTWARE\Ericsson\Erlang\ErlSrv"
  !insertmacro DeleteIfEmpty "SOFTWARE\Ericsson\Erlang"
  !insertmacro DeleteIfEmpty "SOFTWARE\Ericsson"
  SetRegView default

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
  Delete "$INSTDIR\flux_as296.exe"
  Delete "$INSTDIR\flux_tun.exe"
  Delete "$INSTDIR\wintun.dll"
  Delete "$INSTDIR\wintun-LICENSE.txt"
  Delete "$INSTDIR\flxapi32.dll"
  Delete "$INSTDIR\start.bat"
  Delete "$INSTDIR\stop.bat"
  Delete "$INSTDIR\console.bat"
  Delete "$INSTDIR\README.txt"
  Delete "$INSTDIR\THIRD-PARTY-NOTICES.md"
  Delete "$INSTDIR\VERSION"
  Delete "$INSTDIR\station.toml.example"
  Delete "$INSTDIR\uninstall.exe"
  ; why a start failed (written by the station, not by the installer)
  Delete "$INSTDIR\last-error.txt"
  Delete "$LOCALAPPDATA\FluxNet\last-error.txt"
  RMDir "$LOCALAPPDATA\FluxNet"

  ; Machine-wide FLUXNET_* were written by older installers (the service now
  ; carries them in its own erlsrv -env); remove them if present.
  DeleteRegValue HKLM "${ENVKEY}" "FLUXNET_CONFIG"
  DeleteRegValue HKLM "${ENVKEY}" "FLUXNET_DATA"
  SendMessage ${HWND_BROADCAST} ${WM_SETTINGCHANGE} 0 "STR:Environment" /TIMEOUT=5000

  ; Undo the FlexNet "Home" pointer only if WE set it and it still points at us
  ; (if something repointed it since, leave that alone): restore the value saved
  ; at the takeover, or delete it (and the then-empty key) if there was none.
  ReadRegStr $0 HKLM "Software\${APPNAME}" "WroteFlexNetHome"
  ReadRegStr $1 HKLM "Software\FlexNet" "Home"
  ReadRegStr $2 HKLM "Software\${APPNAME}" "PrevFlexNetHome"
  ${If} $0 == "1"
  ${AndIf} $1 == "$INSTDIR"
    ${If} $2 != ""
      WriteRegStr HKLM "Software\FlexNet" "Home" "$2"
    ${Else}
      DeleteRegValue HKLM "Software\FlexNet" "Home"
      DeleteRegKey /ifempty HKLM "Software\FlexNet"
    ${EndIf}
  ${EndIf}

  ; Put back the uninstalling user's VirtualStore Home if the installer removed
  ; one, unless something wrote a new one since. (If another user uninstalls,
  ; it lands in that user's VirtualStore: the value is not per user here.)
  ReadRegStr $0 HKLM "Software\${APPNAME}" "WroteVirtualStoreHome"
  ReadRegStr $2 HKLM "Software\${APPNAME}" "PrevVirtualStoreHome"
  ReadRegStr $1 HKCU "${VSTORE_FLEXNET}" "Home"
  ${If} $0 == "1"
  ${AndIf} $2 != ""
  ${AndIf} $1 == ""
    WriteRegStr HKCU "${VSTORE_FLEXNET}" "Home" "$2"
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
