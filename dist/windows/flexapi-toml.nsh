; station.toml edits for the [flexapi] section, shared by fluxnet.nsi and its
; test (test/flexapi-toml-test.nsi). Needs LogicLib.nsh.

; Does $INSTDIR\station.toml have a [flexapi] section? $4 = "found" or "".
; (A line starting with "[flexapi]"; commented "# [flexapi]" lines do not count.)
; Clobbers $2, $3.
Function FindFlexapi
  StrCpy $4 ""
  ClearErrors
  FileOpen $2 "$INSTDIR\station.toml" r
  ${IfNot} ${Errors}
    ${Do}
      ClearErrors
      FileRead $2 $3
      ${If} ${Errors}
        ${ExitDo}
      ${EndIf}
      StrCpy $3 $3 9
      ${If} $3 == "[flexapi]"
        StrCpy $4 "found"
        ${ExitDo}
      ${EndIf}
    ${Loop}
    FileClose $2
  ${EndIf}
FunctionEnd

; The service runs in session 0, where the shim needs the "nt" profile (the
; Global\ names). A fresh service install writes profile = "nt"; an upgrade of a
; tray/desktop install keeps the user's [flexapi], usually profile = "legacy"
; (Sulu, release 42033047135, N2: it still works through the client's
; global-legacy fallback, but is inconsistent). So on a service install, set the
; [flexapi] table's profile key to "nt": replace a profile line that is not
; already "nt", or add one if the table has none, and log the old line.
; Everything else in station.toml is copied unchanged. Decided without asking:
; the choice follows from ticking the service, and it works the same for /S.
; (The reverse, a service install going back to the tray, is left alone.)
; Clobbers $0, $R0-$R9.
Function FlexapiProfileToNt
  ${IfNot} ${FileExists} "$INSTDIR\station.toml"
    Return
  ${EndIf}
  ClearErrors
  FileOpen $R1 "$INSTDIR\station.toml" r
  ${If} ${Errors}
    Return
  ${EndIf}
  ; The temp file goes next to station.toml, so the final Rename stays on one volume.
  GetTempFileName $R0 "$INSTDIR"
  FileOpen $R2 $R0 w
  StrCpy $R3 0   ; inside the [flexapi] table
  StrCpy $R4 0   ; that table has a profile key
  StrCpy $R5 0   ; something changed
  ${Do}
    ClearErrors
    FileRead $R1 $R7
    ${If} ${Errors}
      ${ExitDo}
    ${EndIf}
    ; $R8 = the line without leading blanks
    StrCpy $R8 $R7
    ${Do}
      StrCpy $R9 $R8 1
      ${If} $R9 == " "
      ${OrIf} $R9 == "$\t"
        StrCpy $R8 $R8 "" 1
      ${Else}
        ${ExitDo}
      ${EndIf}
    ${Loop}
    StrCpy $R9 $R8 1
    ${If} $R9 == "["
      ; A new table. Leaving [flexapi] without a profile key: add one there.
      ${If} $R3 == 1
      ${AndIf} $R4 == 0
        FileWrite $R2 'profile = "nt"$\r$\n'
        StrCpy $R5 1
        DetailPrint "station.toml: added profile = $\"nt$\" to [flexapi] (service install)."
      ${EndIf}
      StrCpy $R9 $R8 9
      ${If} $R9 == "[flexapi]"
        StrCpy $R3 1
      ${Else}
        StrCpy $R3 0
      ${EndIf}
    ${ElseIf} $R3 == 1
      ; A "profile" key: the word, then a blank or "=" (not e.g. "profiles").
      StrCpy $R9 $R8 7
      StrCpy $0 $R8 1 7
      StrCpy $R6 0
      ${If} $R9 == "profile"
        ${If} $0 == " "
        ${OrIf} $0 == "="
        ${OrIf} $0 == "$\t"
          StrCpy $R6 1
        ${EndIf}
      ${EndIf}
      ${If} $R6 == 1
        StrCpy $R4 1
        ; $R6 = the line without blanks, CR/LF or a trailing comment
        StrCpy $R6 ""
        StrCpy $R9 0
        ${Do}
          StrCpy $0 $R8 1 $R9
          ${If} $0 == ""
          ${OrIf} $0 == "#"
            ${ExitDo}
          ${EndIf}
          ${If} $0 != " "
          ${AndIf} $0 != "$\t"
          ${AndIf} $0 != "$\r"
          ${AndIf} $0 != "$\n"
            StrCpy $R6 "$R6$0"
          ${EndIf}
          IntOp $R9 $R9 + 1
        ${Loop}
        ${If} $R6 != 'profile="nt"'
        ${AndIf} $R6 != "profile='nt'"
          DetailPrint "station.toml: [flexapi] $R6 -> profile = $\"nt$\" (service install; the service runs in session 0)."
          StrCpy $R7 'profile = "nt"$\r$\n'
          StrCpy $R5 1
        ${EndIf}
      ${EndIf}
    ${EndIf}
    FileWrite $R2 $R7
    StrCpy $0 $R7 1 -1   ; the line's last character (LF if it was terminated)
  ${Loop}
  ; [flexapi] was the last table and had no profile key.
  ${If} $R3 == 1
  ${AndIf} $R4 == 0
    ${If} $0 != "$\n"
      FileWrite $R2 '$\r$\n'
    ${EndIf}
    FileWrite $R2 'profile = "nt"$\r$\n'
    StrCpy $R5 1
    DetailPrint "station.toml: added profile = $\"nt$\" to [flexapi] (service install)."
  ${EndIf}
  FileClose $R1
  FileClose $R2
  ${If} $R5 == 1
    Delete "$INSTDIR\station.toml"
    Rename $R0 "$INSTDIR\station.toml"
  ${Else}
    Delete $R0
  ${EndIf}
FunctionEnd

