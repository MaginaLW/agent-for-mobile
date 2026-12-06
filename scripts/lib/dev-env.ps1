#Requires -Version 7

$DevEnvFixturePatterns = @(
    'agent-mobile-p0-runner-*', 'agent-mobile-p0-tmpl-*',
    'agent-mobile-dispatch-offline-*', 'agent-mobile-failreason-*'
)
$DevEnvDefaultStaleMinutes = 30

function Get-DevEnvStaleFixture {
    param([int]$OlderThanMinutes = 0)
    $cutoff = [DateTime]::Now.AddMinutes(-$OlderThanMinutes)
    $temp = [IO.Path]::GetTempPath()
    foreach ($p in $DevEnvFixturePatterns) {
        Get-ChildItem -LiteralPath $temp -Directory -Filter $p -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt $cutoff }
    }
}

function Clear-DevEnvStaleFixture {
    param([int]$OlderThanMinutes = 0, [int]$RetryCount = 3, [int]$RetryDelayMs = 400)
    $removed = 0; $failed = [Collections.Generic.List[string]]::new()
    foreach ($dir in @(Get-DevEnvStaleFixture -OlderThanMinutes $OlderThanMinutes)) {
        $ok = $false
        for ($i = 1; $i -le $RetryCount; $i++) {
            try { Remove-Item -LiteralPath $dir.FullName -Recurse -Force -ErrorAction Stop; $ok = $true; break }
            catch { if ($i -lt $RetryCount) { Start-Sleep -Milliseconds $RetryDelayMs } }
        }
        if ($ok) { $removed++ } else { [void]$failed.Add($dir.Name) }
    }
    return [pscustomobject]@{ Removed = $removed; Failed = [string[]]$failed }
}

function Get-DevEnvBuildDaemon {
    Get-CimInstance Win32_Process -Filter "Name='java.exe'" -ErrorAction Stop |
        Where-Object { $_.CommandLine -match 'GradleDaemon|KotlinCompileDaemon|kotlin-daemon-embeddable' }
}

function Stop-DevEnvGradleDaemon {
    param([Parameter(Mandatory)][string]$RepoRoot, [switch]$Aggressive)
    $before = @(Get-DevEnvBuildDaemon).Count
    $gradlew = Join-Path $RepoRoot 'app\gradlew.bat'
    if (Test-Path -LiteralPath $gradlew -PathType Leaf) { & $gradlew --stop *>&1 | Out-Null }
    Start-Sleep -Seconds 2
    if ($Aggressive) {
        foreach ($p in @(Get-DevEnvBuildDaemon)) { try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop } catch {} }
        Start-Sleep -Milliseconds 500
    }
    $after = @(Get-DevEnvBuildDaemon).Count
    return "$(if ($Aggressive) { '本机全部构建 daemon' } else { '同用户目录与版本的 gradle daemon' }) $before → $after"
}

function Get-DevEnvSnapshot {
    $free = $null
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        if ($null -ne $os -and $null -ne $os.FreePhysicalMemory) { $free = [int]($os.FreePhysicalMemory / 1024) }
    } catch {}
    $stale = @(Get-DevEnvStaleFixture).Count
    $daemons = $null; try { $daemons = @(Get-DevEnvBuildDaemon).Count } catch {}
    $memTxt = if ($null -eq $free) { '未知（CIM 不可用）' } else { "${free}MB" }
    $dmTxt = if ($null -eq $daemons) { '未知（CIM 不可用）' } else { "$daemons" }
    return [pscustomobject]@{
        FreeMemoryMb = $free; StaleFixtures = $stale; BuildDaemons = $daemons
        Text = "可用内存 $memTxt · 残留跑测目录 $stale · 构建 daemon $dmTxt"
        Healthy = ($null -ne $free -and $free -ge 4096 -and $stale -le 5)
    }
}
