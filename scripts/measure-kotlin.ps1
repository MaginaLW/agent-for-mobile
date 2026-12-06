#Requires -Version 7
<#
无设备 Kotlin 函数指标报告：./scripts/measure-kotlin.ps1 [-Offline] [-JavaPath <jdk-java>]
#>
[CmdletBinding()]
param([switch]$Offline, [string]$JavaPath)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
$RepoRoot = [IO.Path]::GetFullPath((Split-Path $PSScriptRoot -Parent))
$ToolDir = Join-Path $PSScriptRoot 'lib/kotlin-metrics'
$OutDir = Join-Path $RepoRoot '.checks/kotlin-metrics'
$ReportPath = Join-Path $OutDir 'summary.json'
$LogPath = Join-Path $OutDir 'analysis.log'
$Lock = Get-Content -LiteralPath (Join-Path $ToolDir 'tool-lock.json') -Raw | ConvertFrom-Json

function Assert-OrdinaryPath([string]$Path, [bool]$IsDir) {
    if (Test-Path -LiteralPath $Path) {
        $i = Get-Item -LiteralPath $Path -Force
        if (($i.PSIsContainer -ne $IsDir) -or ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "指标输出路径不是普通$(if ($IsDir) { '目录' } else { '文件' })：$Path"
        }
    } elseif ($IsDir) { New-Item -ItemType Directory -Path $Path | Out-Null }
}

function Get-MetricsInputs {
    $out = & git -C $RepoRoot -c core.quotepath=false ls-files -z --cached --others --exclude-standard -- '*.kt'
    if ($LASTEXITCODE -ne 0) { throw 'git ls-files 失败，无法界定测量范围。' }
    return @(($out -join "`n").Split([char]0, [StringSplitOptions]::RemoveEmptyEntries) | Sort-Object -Unique)
}

foreach ($d in @((Join-Path $RepoRoot '.checks'), $OutDir, (Join-Path $OutDir 'tools'))) { Assert-OrdinaryPath $d $true }
foreach ($f in @('summary.json','analysis.log','inputs.txt','input-hashes.csv','functions.csv','run.lock')) { Assert-OrdinaryPath (Join-Path $OutDir $f) $false }

$runLock = [IO.File]::Open((Join-Path $OutDir 'run.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
try {
    $jar = Join-Path $OutDir "tools/detekt-cli-$($Lock.version)-all.jar"
    Assert-OrdinaryPath $jar $false
    if (-not (Test-Path -LiteralPath $jar -PathType Leaf)) {
        if ($Offline) { throw '未缓存 detekt；首次运行请省略 -Offline 下载钉定版本。' }
        $dl = $jar + '.download-' + [guid]::NewGuid().ToString('N')
        try {
            Invoke-WebRequest -Uri $Lock.url -OutFile $dl
            if ((Get-FileHash -LiteralPath $dl -Algorithm SHA256).Hash -ine $Lock.sha256) { throw 'detekt 下载 SHA256 不匹配，拒绝执行。' }
            Move-Item -LiteralPath $dl -Destination $jar
        } finally { if (Test-Path -LiteralPath $dl) { Remove-Item -LiteralPath $dl -Force } }
    }
    if ((Get-FileHash -LiteralPath $jar -Algorithm SHA256).Hash -ine $Lock.sha256) { throw 'detekt 缓存 SHA256 不匹配，拒绝执行；检查缓存来源后再移除这一个 JAR。' }
    if ([string]::IsNullOrWhiteSpace($JavaPath)) {
        $JavaPath = if ($env:JAVA_HOME) { Join-Path $env:JAVA_HOME 'bin/java.exe' } else { (Get-Command java -CommandType Application -ErrorAction Stop).Source }
    }
    if (-not (Test-Path -LiteralPath $JavaPath -PathType Leaf)) { throw 'JavaPath 必须指向 JDK 的 java 可执行文件。' }

    $files = @(Get-MetricsInputs)
    if ($files.Count -eq 0) { throw '工作树中没有 Kotlin 源文件。' }
    $manifest = Join-Path $OutDir 'inputs.txt'; $hashManifest = Join-Path $OutDir 'input-hashes.csv'; $csv = Join-Path $OutDir 'functions.csv'
    $hashes = @(foreach ($rel in $files) {
        if ($rel.Contains("`n") -or $rel.Contains("`r")) { throw '输入清单不支持文件名内的换行符。' }
        [pscustomobject]@{ path = $rel; sha256 = (Get-FileHash -LiteralPath (Join-Path $RepoRoot $rel) -Algorithm SHA256).Hash.ToLowerInvariant() }
    })
    [IO.File]::WriteAllLines($manifest, [string[]]$files, [Text.UTF8Encoding]::new($false))
    $hashes | Export-Csv -LiteralPath $hashManifest -NoTypeInformation -Encoding utf8

    $extractor = Join-Path $ToolDir 'FunctionMetrics.java'
    $extHash = (Get-FileHash -LiteralPath $extractor -Algorithm SHA256).Hash.ToLowerInvariant()
    & $JavaPath '--source' '17' '--class-path' $jar $extractor $RepoRoot $manifest $csv *>&1 | Set-Content -LiteralPath $LogPath -Encoding utf8
    if ($LASTEXITCODE -ne 0) { throw "Kotlin PSI 测量或内置回归检查失败，见 .checks/kotlin-metrics/analysis.log（退出码 $LASTEXITCODE）。" }
    if ((Get-FileHash -LiteralPath $extractor -Algorithm SHA256).Hash -ine $extHash) { throw '分析期间分析器源码变化，请重跑。' }
    foreach ($e in $hashes) {
        if ((Get-FileHash -LiteralPath (Join-Path $RepoRoot $e.path) -Algorithm SHA256).Hash -ine $e.sha256) { throw "分析期间源码变化，请重跑：$($e.path)" }
    }
    if (Compare-Object $files @(Get-MetricsInputs) -CaseSensitive) { throw '分析期间 Kotlin 输入清单变化，请重跑。' }

    $rows = @(Import-Csv -LiteralPath $csv | ForEach-Object {
        [pscustomobject]@{
            path=$_.path; sourceSet=$_.sourceSet; name=$_.name; startLine=[int]$_.startLine; endLine=[int]$_.endLine
            physicalLines=[int]$_.physicalLines; codeLines=[int]$_.codeLines; cyclomatic=[int]$_.cyclomatic; cognitive=[int]$_.cognitive
        }
    })
    $main = @($rows | Where-Object { $_.sourceSet -eq 'main' })
    [ordered]@{
        schemaVersion = 1; status = 'passed'; detektVersion = $Lock.version; kotlinPsiVersion = $Lock.kotlinVersion
        detektSha256 = $Lock.sha256; inputSha256 = (Get-FileHash -LiteralPath $hashManifest -Algorithm SHA256).Hash.ToLowerInvariant()
        extractorSha256 = $extHash; fileCount = $files.Count; functionCount = $rows.Count; mainFunctionCount = $main.Count
        regressionChecks = 'passed'; scope = 'Git tracked and unignored untracked .kt files in the current working tree'
        longestAll = @($rows | Select-Object -First 20); longestMain = @($main | Select-Object -First 20)
        highestCyclomaticMain = @($main | Sort-Object -Property @{Expression='cyclomatic';Descending=$true}, path, startLine | Select-Object -First 20)
        highestCognitiveMain = @($main | Sort-Object -Property @{Expression='cognitive';Descending=$true}, path, startLine | Select-Object -First 20)
    } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ReportPath -Encoding utf8
    Write-Host "PASS: $($files.Count) 个 Kotlin 文件 / $($rows.Count) 个函数；main $($main.Count) 个。"
    $main | Select-Object -First 5 name, physicalLines, codeLines, cyclomatic, cognitive | Format-Table | Out-Host
    Write-Host '报告：.checks/kotlin-metrics/summary.json；完整明细：functions.csv；源码指纹：input-hashes.csv。'
} catch {
    [ordered]@{ schemaVersion = 1; status = 'failed'; error = $_.Exception.Message } | ConvertTo-Json | Set-Content -LiteralPath $ReportPath -Encoding utf8
    Write-Error $_; exit 1
} finally { $runLock.Dispose() }
