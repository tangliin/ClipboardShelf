# The .NET Framework parent sends a text header, followed by bounded Base64 lines for PNG requests.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
function Reply([string]$kind, [string]$languageProfile, [string]$text) {
    [Console]::Out.WriteLine($kind)
    [Console]::Out.WriteLine([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($languageProfile)))
    [Console]::Out.WriteLine([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($text)))
}
function Failure([string]$stage, $errorRecord) {
    # Deliberately exclude exception messages, filenames and any recognized text from diagnostics.
    $exception = $errorRecord.Exception.GetBaseException()
    return ('{0}/{1}/0x{2:X8}' -f $stage, $exception.GetType().Name, $exception.HResult)
}
try {
    Add-Type -AssemblyName System.Runtime.WindowsRuntime
    $ocr = [Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType=WindowsRuntime]
    $decoderType = [Windows.Graphics.Imaging.BitmapDecoder, Windows.Foundation, ContentType=WindowsRuntime]
    $bitmapType = [Windows.Graphics.Imaging.SoftwareBitmap, Windows.Foundation, ContentType=WindowsRuntime]
    $resultType = [Windows.Media.Ocr.OcrResult, Windows.Foundation, ContentType=WindowsRuntime]
    $transformType = [Windows.Graphics.Imaging.BitmapTransform, Windows.Foundation, ContentType=WindowsRuntime]
    $selected = [ordered]@{}
    foreach ($lang in $ocr::AvailableRecognizerLanguages) {
        $tag = $lang.LanguageTag
        if ($tag -match '^en($|-)') { $group = 'en' }
        elseif ($tag -match '^zh($|-)') {
            $group = if ($tag -match 'Hant|TW|HK|MO') { 'zh-Hant' } else { 'zh-Hans' }
        } else { continue }
        if (!$selected.Contains($group)) { $selected.Add($group, $lang) }
    }
    if (!$selected.Count) { Reply 'UNAVAILABLE' '' 'language'; return }
    $languageProfile = ($selected.Values | ForEach-Object { $_.LanguageTag } | Sort-Object) -join ','
} catch { Reply 'UNAVAILABLE' '' 'system'; return }

try {
    $stage = 'header'
    $wire = [IO.StreamReader]::new([Console]::OpenStandardInput(), [Console]::InputEncoding, $true)
    $header = $wire.ReadLine()
    if ($null -eq $header) { throw [IO.InvalidDataException]::new('header') }
    $header = $header.TrimStart([char]0xFEFF)
    if ($header -ceq 'PROBE') { Reply 'OK' $languageProfile ''; return }
    if (!($header -cmatch '^PNG ([0-9]+)$')) { throw [IO.InvalidDataException]::new('header') }
    $expected = [int]$Matches[1]
    if ($expected -le 0 -or $expected -gt 20971520) { throw [IO.InvalidDataException]::new('length') }
    $stage = 'payload'
    $data = [IO.MemoryStream]::new($expected)
    while ($null -ne ($block = $wire.ReadLine())) {
        if ($block.Length -gt 65536) { throw [IO.InvalidDataException]::new('block') }
        $bytes = [Convert]::FromBase64String($block)
        if ($data.Length + $bytes.Length -gt $expected) { throw [IO.InvalidDataException]::new('length') }
        $data.Write($bytes, 0, $bytes.Length)
    }
    if ($data.Length -ne $expected) { throw [IO.InvalidDataException]::new('length') }
    $stage = 'decode'
    $asTask = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.IsGenericMethod -and $_.GetGenericArguments().Count -eq 1 -and
        $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
    } | Select-Object -First 1
    function Await($operation, [Type]$resultType) {
        $task = $asTask.MakeGenericMethod($resultType).Invoke($null, @($operation))
        $task.GetAwaiter().GetResult()
    }
    $data.Position = 0
    $stream = [System.IO.WindowsRuntimeStreamExtensions]::AsRandomAccessStream($data)
    $decoder = Await ($decoderType::CreateAsync($stream)) $decoderType
    $transform = [Activator]::CreateInstance($transformType)
    $longEdge = [Math]::Max($decoder.PixelWidth, $decoder.PixelHeight)
    if ($longEdge -gt $ocr::MaxImageDimension) {
        $scale = [double]$ocr::MaxImageDimension / $longEdge
        $transform.ScaledWidth = [uint32][Math]::Max(1, [Math]::Round($decoder.PixelWidth * $scale))
        $transform.ScaledHeight = [uint32][Math]::Max(1, [Math]::Round($decoder.PixelHeight * $scale))
    }
    $stage = 'pixels'
    $bitmap = Await ($decoder.GetSoftwareBitmapAsync('Bgra8', 'Premultiplied', $transform,
        'IgnoreExifOrientation', 'DoNotColorManage')) $bitmapType
    $stage = 'lines'
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $any = $false
    $recognitionFailure = 'recognition/no-engine'
    foreach ($group in @('zh-Hans','zh-Hant','en')) {
        if (!$selected.Contains($group)) { continue }
        $lang = $selected[$group]
        try {
            $engine = $ocr::TryCreateFromLanguage($lang)
            if (!$engine) { continue }
            $result = Await ($engine.RecognizeAsync($bitmap)) $resultType
        } catch { $recognitionFailure = Failure 'recognition' $_; continue }
        $any = $true
        foreach ($line in $result.Lines) {
            $clean = ($line.Text -replace '(?<=[\p{IsCJKUnifiedIdeographs}])\s+(?=[\p{IsCJKUnifiedIdeographs}])', '').Trim()
            if ($clean -and $seen.Add($clean)) { $lines.Add($clean) }
        }
    }
    if (!$any) { Reply 'ERROR' '' $recognitionFailure; return }
    $text = $lines -join [Environment]::NewLine
    Reply 'OK' $languageProfile $text
} catch { Reply 'ERROR' '' (Failure $stage $_) }
