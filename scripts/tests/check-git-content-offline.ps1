#Requires -Version 7.5
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
. (Join-Path $PSScriptRoot 'test-helpers.ps1')

$sourceRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$ast = Get-CheckAst (Join-Path $sourceRoot 'scripts\check.ps1')
. (Import-AstFunction $ast 'Get-GitDiffCheckIssues')
$wsCheck = Get-CheckBlock $ast '空白字符与冲突标记（工作树 + index）'
$credCheck = Get-CheckBlock $ast '凭据扫描'

$scratch = New-TestScratchDir (Join-Path $sourceRoot '.checks') 'check-git-content-offline'
$fixtureCount = 0; $token = ('a1b2c3d4' * 4)
$gitCommand = (Get-Command git -CommandType Application | Select-Object -First 1).Source
$reviewedUrls = @(
    'https://developers.vivo.com/doc/d/7e7e3a6fe5c24a3cb175259e03ade6c9'
    'https://developers.vivo.com/doc/d/866218ac92f9437d86a7da059e6183bd'
    'https://developers.vivo.com/doc/d/a74d0ce7896bd3a9a143691aecfe2fa9'
    'https://developers.vivo.com/doc/d/b086bd7df65f408c8708d29d9500d678'
)

function Invoke-FGit([string[]]$A) { $null = & git -C $script:RepoRoot @A 2>&1; if ($LASTEXITCODE -ne 0) { throw "git $($A[0]) 失败。" } }
function Set-FFile([string]$P, [string]$V) { Set-Content -LiteralPath (Join-Path $script:RepoRoot $P) -Value $V -NoNewline -Encoding utf8 }
function Assert-Diff([bool]$Dirty, [switch]$Cached) {
    $a = @('diff') + $(if ($Cached) { @('--cached') } else { @() }) + @('--check')
    $null = & git -C $script:RepoRoot @a 2>&1
    if ($Dirty -and $LASTEXITCODE -eq 0) { throw '反例前提不符：预期 git diff --check 命中。' }
    if (-not $Dirty -and $LASTEXITCODE -ne 0) { throw '反例前提不符：预期 git diff --check 无命中。' }
}
function Assert-FailsWith([scriptblock]$Body, [string]$Exp, [string]$Abs = '') {
    $msg = $null; try { $null = & $Body } catch { $msg = $_.Exception.Message }
    if ($null -eq $msg -or -not $msg.Contains($Exp, [StringComparison]::Ordinal)) { throw '预期的路径与规则未报告。' }
    if ($Abs -and $msg.Contains($Abs, [StringComparison]::Ordinal)) { throw '检查混淆了工作树与 index。' }
    if ($msg.Contains($token, [StringComparison]::Ordinal) -or $msg -match '[0-9a-f]{32}') { throw '检查结果回显了疑似凭据。' }
}
function Run-RepoCase([string]$Name, [scriptblock]$Body) {
    $script:fixtureCount++; $script:RepoRoot = Join-Path $scratch "case-$script:fixtureCount"
    New-Item -ItemType Directory -Path $script:RepoRoot | Out-Null
    Invoke-FGit @('init','--quiet'); Invoke-FGit @('config','user.email','fixture@example.invalid')
    Invoke-FGit @('config','user.name','Offline Fixture'); Invoke-FGit @('config','core.autocrlf','false')
    Set-FFile '.gitignore' "configs/gateway-mcp.json`n"; Set-FFile 'tracked.txt' "clean`n"
    Invoke-FGit @('add','--','.gitignore','tracked.txt'); Invoke-FGit @('commit','--quiet','-m','fixture baseline')
    try { & $Body; $script:passed++ } catch {
        $r = $_.Exception.Message
        if ($r -notin @('预期的路径与规则未报告。','检查混淆了工作树与 index。','检查结果回显了疑似凭据。','反例前提不符：预期 git diff --check 无命中。','反例前提不符：预期 git diff --check 命中。')) { $r = '未分类异常，详情已隐藏。' }
        throw "用例 $Name 失败：$r"
    }
}

try {
    Run-RepoCase 'clean baseline' { $null = & $wsCheck; $null = & $credCheck }
    Run-RepoCase 'worktree whitespace' {
        Set-FFile 'tracked.txt' "${token}:1: trailing whitespace.  `n"
        Assert-Diff $true; Assert-Diff $false -Cached
        Assert-FailsWith $wsCheck '工作树：tracked.txt：trailing whitespace' 'index：'
    }
    Run-RepoCase 'conflict marker' { Set-FFile 'tracked.txt' "<<<<<<< HEAD`none`n=======`ntwo`n>>>>>>> branch`n"; Assert-Diff $true; Assert-FailsWith $wsCheck '工作树：tracked.txt：leftover conflict marker' }
    Run-RepoCase 'staged-only whitespace' {
        Set-FFile 'new.txt' "bad  `n"; Invoke-FGit @('add','--','new.txt'); Remove-Item -LiteralPath (Join-Path $script:RepoRoot 'new.txt')
        Assert-Diff $false; Assert-Diff $true -Cached; Assert-FailsWith $wsCheck 'index：new.txt：trailing whitespace' '工作树：'
    }
    Run-RepoCase 'partially staged whitespace' {
        Set-FFile 'tracked.txt' "bad  `n"; Invoke-FGit @('add','--','tracked.txt'); Set-FFile 'tracked.txt' "clean`n"
        Assert-Diff $false; Assert-Diff $true -Cached; Assert-FailsWith $wsCheck 'index：tracked.txt：trailing whitespace' '工作树：'
    }
    foreach ($c in @(
        @('worktree cred','tracked.txt',$false,$false,'工作树：tracked.txt：32 位裸 hex','index：'),
        @('untracked cred','new.txt',$false,$false,'工作树：new.txt：32 位裸 hex','index：'),
        @('staged-only cred','new.txt',$true,$true,'index：new.txt：32 位裸 hex','工作树：'),
        @('partially staged cred','tracked.txt',$true,$false,'index：tracked.txt：32 位裸 hex','工作树：')
    )) {
        Run-RepoCase $c[0] {
            Set-FFile $c[1] "$token`n"
            if ($c[2]) { Invoke-FGit @('add','--',$c[1]); if ($c[3]) { Remove-Item -LiteralPath (Join-Path $script:RepoRoot $c[1]) } else { Set-FFile $c[1] "clean`n" } }
            Assert-FailsWith $credCheck $c[4] $c[5]
        }
    }
    Run-RepoCase 'gateway config tracked blocked' {
        New-Item -ItemType Directory -Path (Join-Path $script:RepoRoot 'configs') | Out-Null
        Set-FFile 'configs/gateway-mcp.json' "{}`n"; Invoke-FGit @('add','-f','--','configs/gateway-mcp.json')
        Assert-FailsWith $credCheck 'configs/gateway-mcp.json 被 git 跟踪。'
    }
    foreach ($u in $reviewedUrls) {
        Run-RepoCase 'reviewed public URL' { Set-FFile 'tracked.txt' "[公开文档]($u)`n"; Invoke-FGit @('add','--','tracked.txt'); $null = & $credCheck }
    }
    $pu = $reviewedUrls[0]; $pid32 = $pu.Substring($pu.LastIndexOf('/') + 1)
    Run-RepoCase 'untracked reviewed URL' { Set-FFile 'new.txt' "<$pu>`n"; $null = & $credCheck }
    Run-RepoCase 'reviewed URL + 40-hex SHA + underscore' { Set-FFile 'tracked.txt' "$pu`n$('b'*40)`n_${token}_`n"; $null = & $credCheck }
    foreach ($sc in @(
        @('before URL',"$token $pu`n"), @('after URL',"$pu $token`n"), @('md label',"[$token]($pu)`n"),
        @('md title',"[文档]($pu `"$token`")`n"), @('other line',"$pu`n$token`n"), @('id outside',"$pu $pid32`n"),
        @('bare id',"$pid32`n"), @('other doc',"https://developers.vivo.com/doc/d/$token`n"),
        @('lookalike host',"$($pu.Replace('developers.vivo.com','developers.vivo.com.evil.invalid'))`n"),
        @('http',"$($pu.Replace('https:','http:'))`n"), @('diff path',"$($pu.Replace('/doc/d/','/doc/x/'))`n"),
        @('extra path',"$pu/other`n"), @('query',"${pu}?x=1`n"), @('fragment',"$pu#other`n"),
        @('token query',"${pu}?token=$token`n"), @('embedded',"https://example.invalid/?next=$pu`n"),
        @('CN adjacent',"中${token}文`n"), @('accent adjacent',"é${token}é`n")
    )) {
        Run-RepoCase $sc[0] { Set-FFile 'tracked.txt' $sc[1]; Assert-FailsWith $credCheck '工作树：tracked.txt：32 位裸 hex' 'index：' }
    }
    Run-RepoCase 'worktree URL cannot hide staged token' { Set-FFile 'tracked.txt' "$pu $token`n"; Invoke-FGit @('add','--','tracked.txt'); Set-FFile 'tracked.txt' "$pu`n"; Assert-FailsWith $credCheck 'index：tracked.txt：32 位裸 hex' '工作树：' }
    Run-RepoCase 'index URL cannot hide worktree token' { Set-FFile 'tracked.txt' "$pu`n"; Invoke-FGit @('add','--','tracked.txt'); Set-FFile 'tracked.txt' "$pu $token`n"; Assert-FailsWith $credCheck '工作树：tracked.txt：32 位裸 hex' 'index：' }
    Run-RepoCase 'invalid utf8 stays closed' { [IO.File]::WriteAllBytes((Join-Path $script:RepoRoot 'tracked.txt'), ([Text.Encoding]::ASCII.GetBytes("$pu`n") + [byte[]]@(255))); Assert-FailsWith $credCheck '工作树：tracked.txt：凭据候选读取失败。' }
    Run-RepoCase 'index blob read failure' { Set-FFile 'tracked.txt' "$pu`n"; Invoke-FGit @('add','--','tracked.txt'); function git { if ($args -contains 'show') { $global:LASTEXITCODE = 1; return }; & $gitCommand @args }; Assert-FailsWith $credCheck 'index：tracked.txt：凭据候选读取失败。' }
    Run-RepoCase 'git grep failure' { function git { if ($args -contains 'grep') { $global:LASTEXITCODE = 2; return }; & $gitCommand @args }; Assert-FailsWith $credCheck '工作树：git grep 执行失败。' }
    Run-RepoCase 'candidate parse mismatch' { function git { if ($args -contains 'grep') { $global:LASTEXITCODE = 0; return ('tracked.txt' + [char]0) }; & $gitCommand @args }; Assert-FailsWith $credCheck '工作树：tracked.txt：凭据候选读取失败。' }
    Write-Host "check git content offline: $passed passed, 0 failed"
} finally {
    $res = [IO.Path]::GetFullPath($scratch); $allow = [IO.Path]::GetFullPath((Join-Path $sourceRoot '.checks')) + [IO.Path]::DirectorySeparatorChar
    if ($res.StartsWith($allow, [StringComparison]::OrdinalIgnoreCase) -and (Split-Path $res -Leaf) -like 'check-git-content-offline-*') { Remove-Item -LiteralPath $res -Recurse -Force }
}
