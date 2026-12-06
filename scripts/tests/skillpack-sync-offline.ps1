#Requires -Version 7.5
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)
. (Join-Path $PSScriptRoot 'test-helpers.ps1')

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$pwshPath = (Get-Process -Id $PID).Path

function Get-DeeplinkMarkdownSchemes([string]$Section) {
    $map = @{ '小红书'='com.xingin.xhs'; '京东'='com.jingdong.app.mall'; '淘宝'='com.taobao.taobao'; '天猫'='com.tmall.wireless' }
    $out = [Collections.Generic.List[object]]::new()
    foreach ($line in ($Section -split "`r?`n")) {
        if ($line -notmatch '^\|') { continue }
        $cols = @($line.Split('|') | ForEach-Object { $_.Trim() })
        if ($cols.Count -lt 5 -or -not $map.ContainsKey($cols[1])) { continue }
        foreach ($m in [regex]::Matches($cols[2], '`([^`]+)`')) {
            if ($m.Groups[1].Value -match '^([a-z][a-z0-9+.-]*://[^\s?`<]*)') {
                $out.Add([pscustomobject]@{ App=$cols[1]; ExpectPackage=$map[$cols[1]]; Prefix=$Matches[1] })
            }
        }
    }
    return @($out)
}

function Assert-SkillPackSync($AppsJson, $DeeplinksJson, $SafetyJson, [string]$DeeplinksMd, [xml]$ManifestXml) {
    $entries = @($DeeplinksJson.entries); $prefixes = @($entries | ForEach-Object { [string]$_.prefix })
    Assert-True ($prefixes.Count -eq @($prefixes | Sort-Object -Unique).Count) 'deeplinks.json 存在重复 prefix。'
    $blocked = @($SafetyJson.blocked_app_prefixes)
    $regPkgs = @($AppsJson.aliases.PSObject.Properties | ForEach-Object { [string]$_.Value })
    Assert-True ($regPkgs.Count -eq @($regPkgs | Sort-Object -Unique).Count) 'apps.json aliases 存在重复包名映射。'
    $byPrefix = @{}
    foreach ($e in $entries) {
        $pkg = [string]$e.expect_package
        Assert-True ($pkg -in $regPkgs) "expect_package=$pkg 未在 aliases 注册。"
        foreach ($bp in $blocked) { Assert-True (-not $pkg.StartsWith([string]$bp, [StringComparison]::Ordinal)) "黑名单包名：$pkg" }
        Assert-True ([string]$e.verified -ceq '' -or [string]$e.verified -match '^\d{4}-\d{2}-\d{2}$') "verified 格式非法：$($e.prefix)"
        $byPrefix[[string]$e.prefix] = $e
    }

    $ci = $DeeplinksMd.IndexOf('## 云端查阅候选', [StringComparison]::Ordinal)
    $pi = $DeeplinksMd.IndexOf('## 使用原则', [StringComparison]::Ordinal)
    Assert-True ($ci -gt 0 -and $pi -gt $ci) 'deeplinks.md 缺少章节边界。'
    $main = Get-DeeplinkMarkdownSchemes $DeeplinksMd.Substring(0, $ci)
    $cand = Get-DeeplinkMarkdownSchemes $DeeplinksMd.Substring($ci, $pi - $ci)
    Assert-True ($main.Count -ge 1 -and $cand.Count -ge 4) 'deeplinks.md 解析数量不足。'
    foreach ($it in $main) {
        Assert-True ($byPrefix.ContainsKey($it.Prefix) -and [string]$byPrefix[$it.Prefix].expect_package -ceq $it.ExpectPackage -and [string]$byPrefix[$it.Prefix].verified -match '^\d{4}-\d{2}-\d{2}$') "正表深链同步失败：$($it.Prefix)"
    }
    foreach ($it in $cand) {
        Assert-True ($byPrefix.ContainsKey($it.Prefix) -and [string]$byPrefix[$it.Prefix].expect_package -ceq $it.ExpectPackage) "候选深链不匹配：$($it.Prefix)"
        Assert-True ([string]$byPrefix[$it.Prefix].verified -ceq '') "未实测候选深链不得倒挂：$($it.Prefix)"
    }
    Assert-True ($DeeplinksMd -match 'android\.settings\.BLUETOOTH_SETTINGS[^\r\n]*❌' -and $DeeplinksMd -match 'android\.settings\.ACCESSIBILITY_SETTINGS[^\r\n]*✅') 'deeplinks.md 系统设置记录缺失。'
    $unrel = @($AppsJson.unreliable_settings_actions | ForEach-Object { [string]$_.action })
    Assert-True ('android.settings.BLUETOOTH_SETTINGS' -in $unrel -and 'android.settings.ACCESSIBILITY_SETTINGS' -notin $unrel) 'unreliable_settings_actions 不一致。'

    $ns = [Xml.XmlNamespaceManager]::new($ManifestXml.NameTable); $ns.AddNamespace('android', 'http://schemas.android.com/apk/res/android')
    Assert-True ('android.permission.QUERY_ALL_PACKAGES' -notin @($ManifestXml.SelectNodes('//uses-permission/@android:name', $ns) | ForEach-Object Value)) '不得包含 QUERY_ALL_PACKAGES。'
    $queriedRaw = @($ManifestXml.SelectNodes('//queries/package/@android:name', $ns) | ForEach-Object Value)
    $queried = @($queriedRaw | Sort-Object -Unique)
    Assert-True ($queriedRaw.Count -eq $queried.Count) 'AndroidManifest.xml <queries> 存在重复包声明。'
    Assert-True (($queried -join ',') -ceq ((@($regPkgs | Sort-Object -Unique)) -join ',')) 'AndroidManifest.xml <queries> 不一致。'

    $gKeys = @($AppsJson.app_guides.PSObject.Properties | ForEach-Object Name)
    $requiredGuides = @(
        'com.xingin.xhs','com.jingdong.app.mall','com.taobao.taobao','com.android.settings','com.vivo.gallery',
        'tv.danmaku.bili','com.android.BBKClock','com.bbk.calendar','com.android.notes','com.android.filemanager',
        'com.android.bbkcalculator','com.vivo.weather','com.android.bbksoundrecorder','com.vivo.browser',
        'com.android.bbkmusic','com.ss.android.ugc.aweme',
        'com.youku.phone','com.netease.cloudmusic','air.tv.douyu.android','com.google.android.youtube',
        'com.dragon.read','com.chaozh.iReader','com.phoenix.read','com.android.chrome','com.quark.browser',
        'com.google.android.googlequicksearchbox','com.autonavi.minimap','com.google.android.apps.maps',
        'com.vivo.translator','com.reddit.frontpage','com.github.android','com.bbk.appstore',
        'com.android.vending','com.twitter.android','com.ss.android.ugc.trill',
        'com.midea.ai.appliances','com.vivo.vhome'
    )
    foreach ($req in $requiredGuides) {
        Assert-True ($req -in $gKeys) "app_guides 缺少 $req。"
    }
    foreach ($gk in $gKeys) {
        Assert-True ($gk -in $regPkgs) "app_guides 键 $gk 未注册。"
        $gv = $AppsJson.app_guides.PSObject.Properties[$gk].Value
        $verProp = $gv.PSObject.Properties['verified']
        $verVal = if ($null -ne $verProp -and $null -ne $verProp.Value) { [string]$verProp.Value } else { '' }
        Assert-True ($verVal -ceq '' -or $verVal -match '^\d{4}-\d{2}-\d{2}$') "app_guides[$gk] verified 非法：$verVal"
    }
    foreach ($blkPkg in @('com.google.android.apps.authenticator2','com.v2ray.ang','com.netease.uuremote','com.vivo.remotecontrol','com.valvesoftware.android.steam.community')) {
        Assert-True ($blkPkg -in $blocked) "safety.json blocked_app_prefixes 缺少高危禁区：$blkPkg"
        Assert-True ($blkPkg -notin $regPkgs -and $blkPkg -notin $gKeys) "高危禁区不得写入 aliases/app_guides：$blkPkg"
        Assert-True ($blkPkg -notin $queried) "高危禁区不得写入 <queries>：$blkPkg"
    }

    $slaProp = $AppsJson.PSObject.Properties['share_landing_activities']
    Assert-True ($null -ne $slaProp -and $null -ne $slaProp.Value -and $slaProp.Value -isnot [Array] -and ($slaProp.Value -is [Management.Automation.PSCustomObject] -or $slaProp.Value -is [Collections.IDictionary])) 'share_landing_activities 必须是对象。'
    $slaEntries = if ($slaProp.Value -is [Collections.IDictionary]) { @($slaProp.Value.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Name=[string]$_.Key; Value=$_.Value } }) } else { @($slaProp.Value.PSObject.Properties) }
    foreach ($e in $slaEntries) {
        $pkg = [string]$e.Name
        Assert-True ($pkg -in $regPkgs) "share_landing_activities[$pkg] 未注册。"
        foreach ($bp in $blocked) { Assert-True (-not $pkg.StartsWith([string]$bp, [StringComparison]::Ordinal)) "share_landing_activities 命中黑名单：$pkg" }
        Assert-True (($e.Value -is [Array] -or $e.Value -is [Collections.IList]) -and @($e.Value).Count -ge 1) "share_landing_activities[$pkg] 不得为空数组。"
        foreach ($act in @($e.Value)) {
            Assert-True ($act -is [string] -and $act.Trim() -ceq $act -and $act.Contains('.') -and -not $act.StartsWith('.') -and -not $act.EndsWith('.') -and $act -notmatch '\s') "share_landing_activities[$pkg] 须为 FQCN：$act"
        }
    }
}

function Assert-MacroAssetsSync($AppsJson, $SafetyJson, [string]$MacroDir) {
    $idxPath = Join-Path $MacroDir 'index.json'
    Assert-True (Test-Path -LiteralPath $idxPath -PathType Leaf) '缺少 macros/index.json。'
    $files = @((Get-Content -LiteralPath $idxPath -Raw -Encoding utf8 | ConvertFrom-Json).files)
    Assert-True ($files.Count -ge 1) 'macros/index.json files 为空。'
    $blocked = @($SafetyJson.blocked_app_prefixes)
    $regPkgs = @($AppsJson.aliases.PSObject.Properties | ForEach-Object { [string]$_.Value })
    Assert-True ($regPkgs.Count -eq @($regPkgs | Sort-Object -Unique).Count) 'apps.json aliases 存在重复包名映射。'
    $allowedTools = @('foreground_app','system_get_state','skillpack_lookup','notifications_list','app_launch','open_uri','wait_for','ui_snapshot','ui_find','ui_action','type_text','press_key')
    $seenIds = @{}
    foreach ($fn in $files) {
        $mp = Join-Path $MacroDir ([string]$fn)
        Assert-True (Test-Path -LiteralPath $mp -PathType Leaf) "宏不存在：$fn"
        $m = Get-Content -LiteralPath $mp -Raw -Encoding utf8 | ConvertFrom-Json
        $id = [string]$m.id; $pkg = [string]$m.expect_package
        Assert-True (-not [string]::IsNullOrWhiteSpace($id) -and -not $seenIds.ContainsKey($id)) "宏 id 缺失或重复：$fn"
        $seenIds[$id] = $true
        Assert-True ($pkg -in $regPkgs) "宏 $id expect_package 未注册：$pkg"
        foreach ($bp in $blocked) { Assert-True (-not $pkg.StartsWith([string]$bp, [StringComparison]::Ordinal)) "宏 $id 命中黑名单：$pkg" }
        Assert-True ([string]$m.verified -ceq '' -or [string]$m.verified -match '^\d{4}-\d{2}-\d{2}$') "宏 $id verified 非法"
        Assert-True (@($m.steps).Count -ge 1) "宏 $id steps 为空"
        $refs = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($st in @($m.steps)) {
            $tool = [string]$st.tool
            Assert-True ($tool -in $allowedTools) "宏 $id 非法/嵌套工具：$tool"
            $slots = @([regex]::Matches(($st.args | ConvertTo-Json -Depth 10 -Compress), '\{\{\s*ref:([a-zA-Z0-9_]+)\s*\}\}') | ForEach-Object { $_.Groups[1].Value })
            foreach ($s in $slots) { Assert-True ($refs.Contains($s)) "宏 $id 引用未声明槽位：$s" }
            if ($null -ne $st.PSObject.Properties['skip_if_ref_missing'] -and [bool]$st.skip_if_ref_missing) { Assert-True ($slots.Count -ge 1) "宏 $id skip_if_ref_missing 未引用 ref" }
            if ($null -ne $st.PSObject.Properties['save_ref'] -and -not [string]::IsNullOrWhiteSpace([string]$st.save_ref)) { Assert-True ($tool -ceq 'ui_find') "仅 ui_find 允许 save_ref"; [void]$refs.Add(([string]$st.save_ref).Trim()) }
            if ($tool -ceq 'app_launch') { $an = @($st.args.PSObject.Properties.Name); Assert-True ('name' -in $an -and -not [string]::IsNullOrWhiteSpace([string]$st.args.name) -and 'app' -notin $an) "app_launch 须用 name" }
            if ($id -ceq 'wechat_readonly_prepare') { Assert-True ($tool -notin @('ui_action','type_text','press_key','open_uri')) "wechat_readonly_prepare 禁止写工具：$tool" }
            if ($null -ne $st.PSObject.Properties['optional'] -and [bool]$st.optional) {
                Assert-True (-not ($null -ne $st.PSObject.Properties['capture_as_final_snapshot'] -and [bool]$st.capture_as_final_snapshot)) "不得同时启用 optional 与 capture_as_final_snapshot"
                if ($tool -ceq 'wait_for') {
                    $cond = if ($null -ne $st.args -and $null -ne $st.args.PSObject.Properties['condition']) { ([string]$st.args.condition).Trim() } else { '' }
                    Assert-True ($cond -cin @('idle','text_appears')) "wait_for 仅 idle/text_appears 允许 optional=true"
                } elseif ($tool -cne 'ui_find') { throw "工具 $tool 不允许 optional=true" }
            }
        }
    }
}

$spRoot = Join-Path $repoRoot 'app\gateway\src\main\assets\skillpack'
$appsJson = Get-Content -LiteralPath (Join-Path $spRoot 'apps.json') -Raw -Encoding utf8 | ConvertFrom-Json
$deeplinksJson = Get-Content -LiteralPath (Join-Path $spRoot 'deeplinks.json') -Raw -Encoding utf8 | ConvertFrom-Json
$safetyJson = Get-Content -LiteralPath (Join-Path $spRoot 'safety.json') -Raw -Encoding utf8 | ConvertFrom-Json
$macroDir = Join-Path $spRoot 'macros'
$deeplinksMd = Get-Content -LiteralPath (Join-Path $repoRoot 'docs\knowledge\apps\deeplinks.md') -Raw -Encoding utf8
$manifestPath = Join-Path $repoRoot 'app\gateway\src\main\AndroidManifest.xml'
[xml]$manifestXml = Get-Content -LiteralPath $manifestPath -Raw -Encoding utf8

Test-Case 'deeplinks_md_and_skillpack_assets_and_manifest_sync' {
    Assert-SkillPackSync $appsJson $deeplinksJson $safetyJson $deeplinksMd $manifestXml
    Assert-MacroAssetsSync $appsJson $safetyJson $macroDir
    $mFiles = @((Get-Content -LiteralPath (Join-Path $macroDir 'index.json') -Raw -Encoding utf8 | ConvertFrom-Json).files)
    $expected = [ordered]@{
        'xhs_search_prepare.json'='2026-11-25'; 'taobao_readonly_prepare.json'='2026-11-25'; 'wechat_readonly_prepare.json'='2026-11-25'
        'jd_readonly_prepare.json'=''; 'bili_readonly_prepare.json'='2026-11-25'; 'bili_readonly_feed_prepare.json'='2026-12-05'
        'taobao_orders_prepare.json'='2026-11-26'; 'settings_state_readonly_check.json'='2026-11-27'; 'gallery_readonly_prepare.json'='2026-11-27'
        'clock_readonly_prepare.json'='2026-11-27'; 'calendar_readonly_prepare.json'='2026-11-27'; 'notes_readonly_prepare.json'='2026-11-27'
        'filemanager_readonly_prepare.json'='2026-11-27'; 'calculator_readonly_prepare.json'='2026-11-27'; 'notifications_readonly_digest.json'='2026-11-29'
        'weather_readonly_prepare.json'='2026-11-29'; 'recorder_readonly_prepare.json'='2026-11-29'; 'browser_readonly_prepare.json'='2026-11-29'
        'music_readonly_prepare.json'='2026-11-29'; 'douyin_readonly_prepare.json'='2026-11-29'; 'bili_search_prepare.json'='2026-12-06'; 'taobao_search_prepare.json'='2026-12-05'
    }
    Assert-True ($mFiles.Count -eq $expected.Count) "宏总数应为 $($expected.Count)，实际 $($mFiles.Count)"
    foreach ($k in $expected.Keys) {
        Assert-True ($k -in $mFiles) "index.json 缺少 $k"
        $mo = Get-Content -LiteralPath (Join-Path $macroDir $k) -Raw -Encoding utf8 | ConvertFrom-Json
        Assert-True ([string]$mo.verified -ceq $expected[$k] -and $mo.readonly -eq $true) "宏 $k verified/readonly 漂移"
    }
    $verifiedTabletPkgs = @(
        'com.youku.phone','air.tv.douyu.android','com.android.chrome','com.bbk.appstore',
        'com.google.android.youtube','com.android.vending','com.reddit.frontpage',
        'com.github.android','com.twitter.android','com.midea.ai.appliances',
        'com.google.android.googlequicksearchbox','com.google.android.apps.maps',
        'com.ss.android.ugc.trill','com.quark.browser','com.dragon.read',
        'com.vivo.translator','com.phoenix.read','com.vivo.vhome',
        'com.autonavi.minimap','com.chaozh.iReader'
    )
    $unverifiedTabletPkgs = @(
        'com.netease.cloudmusic'
    )
    Assert-True ($verifiedTabletPkgs.Count -eq 20) "已转正平板 App 应为 20 项，实际 $($verifiedTabletPkgs.Count)"
    Assert-True ($unverifiedTabletPkgs.Count -eq 1) "未转正平板 App 应为 1 项，实际 $($unverifiedTabletPkgs.Count)"
    Assert-True (@($verifiedTabletPkgs + $unverifiedTabletPkgs | Sort-Object -Unique).Count -eq 21) "平板扩容 App 去重总数应为 21"
    foreach ($pkg in $verifiedTabletPkgs) {
        $guideProp = $appsJson.app_guides.PSObject.Properties[$pkg]
        Assert-True ($null -ne $guideProp -and $guideProp.Name -ceq $pkg -and $null -ne $guideProp.Value) "app_guides 缺少 $pkg"
        $verProp = $guideProp.Value.PSObject.Properties['verified']
        Assert-True ($null -ne $verProp -and $verProp.Name -ceq 'verified' -and $verProp.Value -is [string]) "app_guides[$pkg].verified 缺失或非字符串"
        Assert-True ($verProp.Value -ceq '2026-12-06') "app_guides[$pkg] verified 应为 2026-12-06，实际 '$($verProp.Value)'"
    }
    foreach ($pkg in $unverifiedTabletPkgs) {
        $guideProp = $appsJson.app_guides.PSObject.Properties[$pkg]
        Assert-True ($null -ne $guideProp -and $guideProp.Name -ceq $pkg -and $null -ne $guideProp.Value) "app_guides 缺少 $pkg"
        $verProp = $guideProp.Value.PSObject.Properties['verified']
        Assert-True ($null -ne $verProp -and $verProp.Name -ceq 'verified' -and $verProp.Value -is [string]) "app_guides[$pkg].verified 缺失或非字符串"
        Assert-True ($verProp.Value -ceq '') "app_guides[$pkg] verified 应为空，实际 '$($verProp.Value)'"
    }
}

Test-Case 'knowledge_readme_index_covers_all_app_docs' {
    $readme = Get-Content -LiteralPath (Join-Path $repoRoot 'docs\knowledge\README.md') -Raw -Encoding utf8
    foreach ($rel in @('apps/taobao.md','apps/jd.md','apps/xiaohongshu.md','apps/bilibili.md','apps/douyin.md','apps/系统内置App.md','apps/deeplinks.md')) {
        Assert-Contains $readme $rel "README 未索引 $rel"
        Assert-True (Test-Path -LiteralPath (Join-Path $repoRoot ("docs\knowledge\" + $rel.Replace('/','\'))) -PathType Leaf) "文件不存在：$rel"
    }
}

Test-Case 'preamble_is_device_agnostic_and_tasks_dryrun_clean' {
    $preamble = Get-Content -LiteralPath (Join-Path $repoRoot 'scripts\prompts\gateway-executor-preamble.md') -Raw -Encoding utf8
    Assert-True ($preamble -notmatch 'vivo X100|OriginOS|PA2553|Android 16|1260[×x]2800|360[×x]800|横屏应用多窗|文件传输助手') 'preamble 含设备特定词。'
    foreach ($kw in @('skillpack_lookup','skill_macro_list','skill_macro_exec','system_get_state','data.final_snapshot')) { Assert-Contains $preamble $kw }
    $taskMap = [ordered]@{
        'm0-1-bluetooth-off.md'=''; 'check-bluetooth.md'=''; 'm0-3-xhs-summary.md'='xhs_search_prepare'; 'm0-5-jd-order.md'='jd_readonly_prepare'
        'taobao-order-readonly.md'='taobao_readonly_prepare'; 'wechat-readonly-prepare.md'='wechat_readonly_prepare'; 'bili-readonly-browse.md'='bili_readonly_feed_prepare'
        'settings-state-check.md'='settings_state_readonly_check'; 'gallery-readonly-check.md'='gallery_readonly_prepare'; 'clock-readonly-prepare.md'='clock_readonly_prepare'
        'calendar-readonly-prepare.md'='calendar_readonly_prepare'; 'notes-readonly-prepare.md'='notes_readonly_prepare'; 'filemanager-readonly-prepare.md'='filemanager_readonly_prepare'
        'calculator-readonly-prepare.md'='calculator_readonly_prepare'; 'weather-readonly-check.md'='weather_readonly_prepare'; 'recorder-readonly-prepare.md'='recorder_readonly_prepare'
        'browser-readonly-prepare.md'='browser_readonly_prepare'; 'music-readonly-prepare.md'='music_readonly_prepare'; 'notifications-readonly-digest.md'='notifications_readonly_digest'
        'douyin-readonly-browse.md'='douyin_readonly_prepare'; 'bili-search-summary.md'='bili_search_prepare'; 'taobao-search-summary.md'='taobao_search_prepare'
    }
    $dp = Join-Path $repoRoot 'scripts\dispatch.ps1'
    foreach ($name in $taskMap.Keys) {
        $tf = Join-Path $repoRoot "scripts\tasks\$name"
        Assert-True (Test-Path -LiteralPath $tf -PathType Leaf) "缺少任务卡：$name"
        $txt = (& $pwshPath -NoProfile -File $dp -TaskFile $tf -DryRun 2>&1) | Out-String
        Assert-True ($LASTEXITCODE -eq 0 -and $txt.Contains('skillpack_lookup') -and $txt.Contains('skill_macro_exec') -and $txt -notmatch '绕过确认卡|自动代登录|自动过验证码|open_uri 打开对应系统设置页') "DryRun 异常：$name"
        if ($taskMap[$name]) { Assert-Contains $txt $taskMap[$name] "DryRun 缺少宏：$name" }
    }
}

Test-Case 'negative_selftest_rejects_drift_and_invalid_macros' {
    $clone = { param($o) $o | ConvertTo-Json -Depth 10 | ConvertFrom-Json }
    $p1 = & $clone $deeplinksJson; ($p1.entries | Where-Object prefix -ceq 'taobao://')[0].verified = '2026-11-22'
    Assert-Throws { Assert-SkillPackSync $appsJson $p1 $safetyJson $deeplinksMd $manifestXml } '未实测候选深链不得倒挂'
    $p2 = & $clone $deeplinksJson; $p2.entries += $p2.entries[0]
    Assert-Throws { Assert-SkillPackSync $appsJson $p2 $safetyJson $deeplinksMd $manifestXml } '重复 prefix'
    $badXml = [xml]((Get-Content -LiteralPath $manifestPath -Raw -Encoding utf8).Replace('<package android:name="com.tmall.wireless" />', ''))
    Assert-Throws { Assert-SkillPackSync $appsJson $deeplinksJson $safetyJson $deeplinksMd $badXml } 'AndroidManifest\.xml <queries> 不一致'
    $a1 = & $clone $appsJson; $a1.share_landing_activities | Add-Member -NotePropertyName 'com.tencent.mm' -NotePropertyValue @() -Force
    Assert-Throws { Assert-SkillPackSync $a1 $deeplinksJson $safetyJson $deeplinksMd $manifestXml } '不得为空数组'
    $a2 = & $clone $appsJson; $a2.share_landing_activities | Add-Member -NotePropertyName 'com.tencent.mm' -NotePropertyValue @('ShareImgUI') -Force
    Assert-Throws { Assert-SkillPackSync $a2 $deeplinksJson $safetyJson $deeplinksMd $manifestXml } 'FQCN'

    $badDir = New-TestScratchDir (Join-Path $repoRoot '.checks') 'skillpack-macro-neg'
    try {
        '{"files":["bad.json"]}' | Set-Content -LiteralPath (Join-Path $badDir 'index.json') -Encoding utf8
        foreach ($mc in @(
            @('{"id":"b1","version":1,"app":"a","expect_package":"com.eg.android.AlipayGphone","readonly":true,"verified":"","steps":[{"id":"s1","tool":"skill_macro_exec","args":{}}]}', '未注册|黑名单|非法/嵌套工具'),
            @('{"id":"b2","version":1,"app":"a","expect_package":"com.taobao.taobao","readonly":true,"verified":"","steps":[{"id":"s1","tool":"ui_action","args":{"ref":"e1","action":"click"},"skip_if_ref_missing":true}]}', 'skip_if_ref_missing'),
            @('{"id":"b3","version":1,"app":"a","expect_package":"tv.danmaku.bili","readonly":true,"verified":"","steps":[{"id":"s1","tool":"wait_for","args":{"condition":"app_foreground"},"optional":true}]}', 'idle/text_appears 允许 optional=true'),
            @('{"id":"b4","version":1,"app":"a","expect_package":"com.taobao.taobao","readonly":true,"verified":"","steps":[{"id":"s1","tool":"ui_action","args":{"ref":"e1","action":"click"},"optional":true}]}', '不允许 optional=true'),
            @('{"id":"b5","version":1,"app":"a","expect_package":"com.taobao.taobao","readonly":true,"verified":"","steps":[{"id":"s1","tool":"ui_find","args":{"text":"首页"},"optional":true,"capture_as_final_snapshot":true}]}', 'capture_as_final_snapshot')
        )) {
            $mc[0] | Set-Content -LiteralPath (Join-Path $badDir 'bad.json') -Encoding utf8
            Assert-Throws { Assert-MacroAssetsSync $appsJson $safetyJson $badDir } $mc[1]
        }
        '{"id":"ok","version":2,"app":"b","expect_package":"tv.danmaku.bili","readonly":true,"verified":"","steps":[{"id":"s1","tool":"wait_for","args":{"condition":"idle"},"optional":true},{"id":"s2","tool":"wait_for","args":{"condition":"text_appears","text":"暂不开启"},"optional":true},{"id":"s3","tool":"ui_find","args":{"text":"暂不开启"},"optional":true,"save_ref":"d"}]}' | Set-Content -LiteralPath (Join-Path $badDir 'bad.json') -Encoding utf8
        Assert-MacroAssetsSync $appsJson $safetyJson $badDir
    } finally { Remove-Item -LiteralPath $badDir -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host "skillpack sync offline: $passed passed, 0 failed"
