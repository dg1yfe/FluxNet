; Test harness for flexapi-toml.nsh (run by flexapi-toml-test.sh, under wine on
; macOS/Linux or natively on Windows). Works on $EXEDIR\station.toml and writes
; FindFlexapi's result to $EXEDIR\found.txt.
!include "LogicLib.nsh"
!include "..\flexapi-toml.nsh"

!ifndef OUTFILE
  !define OUTFILE "flexapi-toml-test.exe"
!endif
Name "flexapi-toml test"
OutFile "${OUTFILE}"
RequestExecutionLevel user
SilentInstall silent

Section
  StrCpy $INSTDIR $EXEDIR
  Call FindFlexapi
  FileOpen $9 "$INSTDIR\found.txt" w
  FileWrite $9 "$4"
  FileClose $9
  Call FlexapiProfileToNt
SectionEnd
