[CmdletBinding()]
param([switch]$Test, [switch]$Package, [switch]$IsolatedDesktopTest)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$out = Join-Path $root 'build\windows'
New-Item -ItemType Directory -Force -Path $out | Out-Null
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
if (!(Test-Path $csc)) { throw 'Install .NET Framework 4.x with the C# compiler.' }
$wpf = Join-Path (Split-Path $csc) 'WPF'
$automation = @('UIAutomationClient.dll','UIAutomationTypes.dll','WindowsBase.dll') | ForEach-Object { "/reference:$(Join-Path $wpf $_)" }
$ocr = "/resource:$(Join-Path $PSScriptRoot 'OcrWorker.ps1'),ClipboardShelf.OcrWorker.ps1"
$exe = Join-Path $out 'ClipboardShelf.exe'
$sources = (Get-ChildItem "$PSScriptRoot\*.cs").FullName
& $csc /nologo /warnaserror+ /optimize+ /codepage:65001 /platform:anycpu /target:winexe "/out:$exe" "/win32icon:$PSScriptRoot\ClipboardShelf.ico" /reference:System.Windows.Forms.dll /reference:System.Drawing.dll $automation $ocr $sources
if ($LASTEXITCODE) { throw 'Windows application build failed.' }
if ($Test) {
    $check = Join-Path $out 'StoreCheck.exe'
    & $csc /nologo /warnaserror+ /codepage:65001 "/out:$check" /reference:System.Drawing.dll "$PSScriptRoot\ResultSearch.cs" "$PSScriptRoot\HistoryStore.cs" $ocr "$PSScriptRoot\ImageOcrIndexer.cs" "$PSScriptRoot\Tests\StoreCheck.cs"
    if ($LASTEXITCODE) { throw 'Store test build failed.' }
    & $check
    if ($LASTEXITCODE) { throw 'Store tests failed.' }
    $ui = Join-Path $out 'WindowCheck.exe'
    & $csc /nologo /warnaserror+ /codepage:65001 "/out:$ui" /reference:System.Windows.Forms.dll /reference:System.Drawing.dll "$PSScriptRoot\ResultSearch.cs" "$PSScriptRoot\HistoryStore.cs" "$PSScriptRoot\HistoryWindow.cs" "$PSScriptRoot\ImageThumbnails.cs" "$PSScriptRoot\StorageOptions.cs" "$PSScriptRoot\PasteQueue.cs" "$PSScriptRoot\Tests\WindowCheck.cs"
    if ($LASTEXITCODE) { throw 'Window test build failed.' }
    & $ui
    if ($LASTEXITCODE) { throw 'Window tests failed.' }
    $paste = Join-Path $out 'AutoPasteCheck.exe'
    & $csc /nologo /warnaserror+ /codepage:65001 "/out:$paste" /main:ClipboardShelf.AutoPasteCheck /reference:System.Windows.Forms.dll /reference:System.Drawing.dll $automation $ocr $sources "$PSScriptRoot\Tests\AutoPasteCheck.cs"
    if ($LASTEXITCODE) { throw 'Paste test build failed.' }
    & $paste
    if ($LASTEXITCODE) { throw 'Paste tests failed.' }
}
if ($IsolatedDesktopTest) {
    $desktop = Join-Path $out 'DesktopCheck.exe'
    & $csc /nologo /warnaserror+ /codepage:65001 "/out:$desktop" /main:ClipboardShelf.DesktopCheck /reference:System.Windows.Forms.dll /reference:System.Drawing.dll $automation $ocr $sources "$PSScriptRoot\Tests\DesktopCheck.cs"
    if ($LASTEXITCODE) { throw 'Desktop integration test build failed.' }
    & $desktop --isolated-desktop
    if ($LASTEXITCODE) { throw 'Desktop integration test failed.' }
}
if ($Package) {
    $cmd = Get-Command makensis.exe -ErrorAction SilentlyContinue
    if ($cmd) { $nsis = $cmd.Source } else { $nsis = Join-Path ${env:ProgramFiles(x86)} 'NSIS\makensis.exe' }
    if (!(Test-Path -LiteralPath $exe -PathType Leaf)) { throw "Application executable missing at $exe" }
    & $nsis /INPUTCHARSET UTF8 "$PSScriptRoot\Installer.nsi"
    if ($LASTEXITCODE) { throw 'Installer build failed.' }
}
Write-Output $exe
