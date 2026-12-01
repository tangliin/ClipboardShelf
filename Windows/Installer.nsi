Unicode true
RequestExecutionLevel user
Name "拾贴 1.6.2"
OutFile "${__FILEDIR__}\..\build\windows\ClipboardShelf-1.6.2-Windows-Setup.exe"
InstallDir "$LOCALAPPDATA\Programs\ClipboardShelf"
Icon "ClipboardShelf.ico"
UninstallIcon "ClipboardShelf.ico"
SetCompressor /SOLID lzma
VIProductVersion "1.6.2.0"
VIAddVersionKey "ProductName" "拾贴"
VIAddVersionKey "FileDescription" "拾贴 Windows 安装程序"
VIAddVersionKey "FileVersion" "1.6.2.0"
VIAddVersionKey "LegalCopyright" "ClipboardShelf contributors (MIT)"
!include "MUI2.nsh"
!define MUI_ABORTWARNING
!insertmacro MUI_PAGE_INSTFILES
!define MUI_FINISHPAGE_RUN "$INSTDIR\ClipboardShelf.exe"
!define MUI_FINISHPAGE_RUN_TEXT "打开拾贴"
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "SimpChinese"

!macro CheckClosed
  System::Call 'kernel32::OpenMutexW(i 0x100000, i 0, w "Local\ClipboardShelf.Windows") p.r0'
  StrCmp $0 0 done
  System::Call 'kernel32::CloseHandle(p r0)'
  MessageBox MB_OK|MB_ICONEXCLAMATION "请先右键点击任务栏通知区域的拾贴图标，选择「退出」，然后重试。" /SD IDOK
  SetErrorLevel 1
  Abort
  done:
!macroend

Function .onInit
  !insertmacro CheckClosed
FunctionEnd
Function un.onInit
  !insertmacro CheckClosed
FunctionEnd

Section "拾贴"
  SetShellVarContext current
  SetOutPath "$INSTDIR"
  File "${__FILEDIR__}\..\build\windows\ClipboardShelf.exe"
  File "${__FILEDIR__}\..\LICENSE"
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  CreateShortCut "$SMPROGRAMS\拾贴.lnk" "$INSTDIR\ClipboardShelf.exe"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\ClipboardShelf" "DisplayName" "拾贴"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\ClipboardShelf" "DisplayVersion" "1.6.2"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\ClipboardShelf" "DisplayIcon" "$INSTDIR\ClipboardShelf.exe"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\ClipboardShelf" "UninstallString" '"$INSTDIR\Uninstall.exe"'
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\ClipboardShelf" "NoModify" 1
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\ClipboardShelf" "NoRepair" 1
SectionEnd

Section "Uninstall"
  SetShellVarContext current
  Delete "$SMPROGRAMS\拾贴.lnk"
  DeleteRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\ClipboardShelf"
  Delete "$INSTDIR\ClipboardShelf.exe"
  Delete "$INSTDIR\LICENSE"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir "$INSTDIR"
SectionEnd
