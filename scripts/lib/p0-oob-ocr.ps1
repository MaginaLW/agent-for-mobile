<#
带外 OCR（Windows PowerShell 5.1 独立进程，必须以 UTF-8 BOM 落盘）。
输出每词一行 `text|x|y|width|height`；退出码 0=完成 / 2=无可用 OCR 引擎 / 1=其他错误。
#>
param(
    [Parameter(Mandatory)][string]$Path
)

$ErrorActionPreference = 'Stop'

try {
    [Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime] | Out-Null
    [Windows.Graphics.Imaging.BitmapDecoder, Windows.Graphics, ContentType = WindowsRuntime] | Out-Null
    [Windows.Graphics.Imaging.SoftwareBitmap, Windows.Graphics, ContentType = WindowsRuntime] | Out-Null
    [Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType = WindowsRuntime] | Out-Null
    [Windows.Globalization.Language, Windows.Foundation, ContentType = WindowsRuntime] | Out-Null
    Add-Type -AssemblyName System.Runtime.WindowsRuntime
}
catch {
    [Console]::Error.WriteLine("WinRT OCR 类型加载失败：$($_.Exception.Message)")
    exit 2
}

$asTask = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and
    $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
})[0]
if ($null -eq $asTask) {
    [Console]::Error.WriteLine('找不到 IAsyncOperation 的 AsTask 投影。')
    exit 2
}

function Wait-WinRt($Operation, $ResultType) {
    $task = $asTask.MakeGenericMethod($ResultType).Invoke($null, @($Operation))
    $task.Wait()
    return $task.Result
}

try {
    if (-not (Test-Path -LiteralPath $Path)) { throw "截图不存在：$Path" }
    # 系统 OCR 只吃绝对路径。
    $full = (Resolve-Path -LiteralPath $Path).ProviderPath

    $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
    if ($null -eq $engine) {
        $available = @([Windows.Media.Ocr.OcrEngine]::AvailableRecognizerLanguages)
        if ($available.Count -eq 0) {
            [Console]::Error.WriteLine('本机没有安装任何 OCR 识别语言。')
            exit 2
        }
        $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage($available[0])
    }
    if ($null -eq $engine) {
        [Console]::Error.WriteLine('无法创建 OCR 引擎。')
        exit 2
    }

    $file = Wait-WinRt ([Windows.Storage.StorageFile]::GetFileFromPathAsync($full)) ([Windows.Storage.StorageFile])
    $stream = Wait-WinRt ($file.OpenAsync([Windows.Storage.FileAccessMode]::Read)) ([Windows.Storage.Streams.IRandomAccessStream])
    try {
        $decoder = Wait-WinRt ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
        $bitmap = Wait-WinRt ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
        $result = Wait-WinRt ($engine.RecognizeAsync($bitmap)) ([Windows.Media.Ocr.OcrResult])
        foreach ($line in $result.Lines) {
            foreach ($word in $line.Words) {
                $rect = $word.BoundingRect
                # 词里不可能出现 `|`，用它当分隔符是安全的；真出现了也只会让这一行解析不出来，
                # 而调用方对解析不出来的行按"读不到"处理，不会倒向任何一边。
                '{0}|{1}|{2}|{3}|{4}' -f $word.Text, [int]$rect.X, [int]$rect.Y, [int]$rect.Width, [int]$rect.Height
            }
        }
    }
    finally { if ($null -ne $stream) { $stream.Dispose() } }
    exit 0
}
catch {
    [Console]::Error.WriteLine("OCR 失败：$($_.Exception.Message)")
    exit 1
}
