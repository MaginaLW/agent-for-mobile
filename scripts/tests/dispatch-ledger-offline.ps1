#Requires -Version 7
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)
. (Join-Path $PSScriptRoot 'test-helpers.ps1')

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$library = Join-Path $repoRoot 'scripts\lib\dispatch-ledger.ps1'
$writer = Join-Path $PSScriptRoot 'fixtures\dispatch-ledger-writer.ps1'
. $library

$tempRoot = New-TestScratchDir ([IO.Path]::GetTempPath()) 'agent-mobile-ledger'
$cov = [Collections.Generic.List[string]]::new()
function Pass([string]$Name, [scriptblock]$Body) { & $Body; $cov.Add($Name) }

try {
    Pass 'csv_roundtrip_and_formula_neutralization' {
        $ledger = Join-Path $tempRoot 'roundtrip.csv'
        $model = "model,`"quoted`"`nsecond line"; $note = "line one`r`nline two"; $uf = "$([char]0x200B)=HIDDEN()"
        Add-P0LedgerRow -LedgerPath $ledger -Slug '=SUM(1,1)' -Leg 1 -Brain codex -Model $model -Result fail -SessionId '+cmd' -TraceFile 'trace,one.jsonl' -Note $note -FailReason $uf
        $rows = @(Import-Csv -LiteralPath $ledger)
        Assert-True ($rows.Count -eq 1 -and $rows[0].slug -ceq "'=SUM(1,1)" -and $rows[0].model -ceq $model -and $rows[0].session_id -ceq "'+cmd" -and
            $rows[0].trace_file -ceq 'trace,one.jsonl' -and $rows[0].note -ceq $note -and $rows[0].fail_reason -ceq "'$uf" -and
            ($rows[0].PSObject.Properties.Name -join ',') -ceq $P0LedgerHeader) 'CSV 往返或公式中和漂移'
    }

    $utf8NoBom = [Text.UTF8Encoding]::new($false)
    $badCases = @(
        @('header_mismatch_fails_closed', 'bad-header.csv', { param($p) [IO.File]::WriteAllText($p, "wrong,header`n", $utf8NoBom) }, '表头'),
        @('utf16_bom_fails_closed_without_rewrite', 'utf16.csv', { param($p) [IO.File]::WriteAllText($p, $P0LedgerHeader + "`r`n", [Text.UnicodeEncoding]::new($false, $true)) }, 'BOM'),
        @('invalid_utf8_fails_closed_without_rewrite', 'invalid-utf8.csv', { param($p) [IO.File]::WriteAllBytes($p, ($utf8NoBom.GetBytes($P0LedgerHeader + "`n") + [byte[]]@(0xE2, 0x28, 0xA1))) }, '严格 UTF-8'),
        @('truncated_tail_fails_closed_without_rewrite', 'truncated.csv', { param($p) [IO.File]::WriteAllText($p, $P0LedgerHeader + "`n2026-08-28T00:00:00,`"unterminated", $utf8NoBom) }, '尾部|尾行'),
        @('legacy_columns_cannot_reappear_after_current_schema', 'schema-reg.csv', { param($p) [IO.File]::WriteAllText($p, "$P0LedgerHeader`n$((1..17 | ForEach-Object { "v$_" }) -join ',')`n$((1..16 | ForEach-Object { "v$_" }) -join ',')`n", $utf8NoBom) }, '再次出现')
    )
    foreach ($c in $badCases) {
        Pass $c[0] {
            $ledger = Join-Path $tempRoot $c[1]; & $c[2] $ledger
            $before = [Convert]::ToHexString([IO.File]::ReadAllBytes($ledger))
            Assert-Throws { Add-P0LedgerRow -LedgerPath $ledger -Slug test -Leg 1 -Brain codex -Model m -Result fail } $c[3]
            Assert-True ([Convert]::ToHexString([IO.File]::ReadAllBytes($ledger)) -ceq $before) "$($c[0]) 拒绝后仍改写台账"
        }
    }

    Pass 'concurrent_process_writes_are_complete' {
        $ledger = Join-Path $tempRoot 'concurrent.csv'; $pwsh = (Get-Process -Id $PID).Path
        $procs = foreach ($i in 1..12) {
            $si = [Diagnostics.ProcessStartInfo]::new($pwsh); $si.UseShellExecute = $false; $si.CreateNoWindow = $true
            foreach ($a in @('-NoProfile','-File',$writer,'-LibraryPath',$library,'-LedgerPath',$ledger,'-Index',"$i")) { $si.ArgumentList.Add($a) }
            [Diagnostics.Process]::Start($si)
        }
        foreach ($p in $procs) { $p.WaitForExit(); $ec = $p.ExitCode; $p.Dispose(); Assert-True ($ec -eq 0) "并发 writer exit=$ec" }
        $rows = @(Import-Csv -LiteralPath $ledger)
        Assert-True ($rows.Count -eq 12 -and (@($rows.slug | Sort-Object -Unique).Count) -eq 12 -and (Get-Content -LiteralPath $ledger -TotalCount 1) -ceq $P0LedgerHeader -and
            @(Get-ChildItem -LiteralPath $tempRoot -Filter 'concurrent.csv.tmp.*').Count -eq 0) '并发台账一致性失败'
    }

    [pscustomobject][ordered]@{ schema='dispatch-ledger-offline-summary/v1'; status='passed'; test_case_count=$cov.Count; coverage=$cov.ToArray() } | ConvertTo-Json -Compress
} finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}
