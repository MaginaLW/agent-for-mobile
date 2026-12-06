#Requires -Version 7
# 主机级跨 worktree 设备租约：LocalApplicationData 下的 device-v1.lock + .gate 临界区 + FileStream 共享/独占句柄。

$script:DispatchLockLeaseEnvironmentVariable = 'AGENT_MOBILE_DEVICE_LOCK_LEASE'
$script:DispatchLockSchemaVersion = 1

function Initialize-DispatchLockNative {
    $t = 'AgentMobileDispatchLockFile' -as [type]
    if ($null -ne $t) { return $t }
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public static class AgentMobileDispatchLockFile {
    [StructLayout(LayoutKind.Sequential)]
    private struct BY_HANDLE_FILE_INFORMATION {
        public uint FileAttributes;
        public System.Runtime.InteropServices.ComTypes.FILETIME CreationTime, LastAccessTime, LastWriteTime;
        public uint VolumeSerialNumber, FileSizeHigh, FileSizeLow, NumberOfLinks, FileIndexHigh, FileIndexLow;
    }
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandle(SafeFileHandle h, out BY_HANDLE_FILE_INFORMATION info);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFile(string p, uint access, uint share, IntPtr sa, uint disp, uint flags, IntPtr tmpl);

    public static bool IsOrdinarySingleLink(SafeFileHandle h) {
        if (!GetFileInformationByHandle(h, out var info)) throw new Win32Exception(Marshal.GetLastWin32Error());
        return (info.FileAttributes & 0x410u) == 0 && info.NumberOfLinks == 1;
    }
    public static SafeFileHandle OpenOrdinaryDirectoryGuard(string path) {
        var h = CreateFile(path, 0, 3u, IntPtr.Zero, 3u, 0x02200000u, IntPtr.Zero);
        if (h.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
        if (!GetFileInformationByHandle(h, out var info)) {
            int err = Marshal.GetLastWin32Error(); h.Dispose(); throw new Win32Exception(err);
        }
        if ((info.FileAttributes & 0x10u) == 0 || (info.FileAttributes & 0x400u) != 0) {
            h.Dispose(); throw new InvalidOperationException("dispatch lock directory is not ordinary");
        }
        return h;
    }
}
'@ -ErrorAction Stop
    return ('AgentMobileDispatchLockFile' -as [type])
}

function Get-DispatchSha256 {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
    try { return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant() }
    finally { if ($bytes.Length -gt 0) { [Array]::Clear($bytes, 0, $bytes.Length) } }
}

function Initialize-DispatchLockParent {
    param([Parameter(Mandatory)][string]$Path)
    if (-not [IO.Path]::IsPathFullyQualified($Path)) { throw '设备锁路径必须是绝对路径。' }
    $full = [IO.Path]::GetFullPath($Path)
    $parent = [IO.Path]::GetDirectoryName($full)
    if ([string]::IsNullOrWhiteSpace($parent)) { throw '设备锁路径缺少父目录。' }
    $root = [IO.Path]::GetPathRoot($parent)
    $cur = $root.TrimEnd('\', '/'); if (-not $cur) { $cur = $root }
    foreach ($seg in $parent.Substring($root.Length).Split([char[]]@('\', '/'), [StringSplitOptions]::RemoveEmptyEntries)) {
        $cur = Join-Path $cur $seg
        try {
            if (-not (Test-Path -LiteralPath $cur)) { [void][IO.Directory]::CreateDirectory($cur) }
            $di = Get-Item -LiteralPath $cur -Force -ErrorAction Stop
        } catch { throw '无法创建或验证主机级设备锁目录。' }
        if (-not $di.PSIsContainer -or ($di.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or
            -not [string]::IsNullOrWhiteSpace([string]$di.LinkType)) {
            throw "主机级设备锁路径含非普通目录：$cur"
        }
    }
    if (Test-Path -LiteralPath $full -PathType Container) { throw '设备锁路径被目录占用。' }
    return $full
}

function Open-DispatchLockDirectoryGuards {
    param([Parameter(Mandatory)][string]$Path)
    $native = Initialize-DispatchLockNative
    $parent = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Path))
    $agentDir = [IO.Path]::GetDirectoryName($parent)
    $baseDir = if ($agentDir) { [IO.Path]::GetDirectoryName($agentDir) } else { '' }
    $dirs = if ([IO.Path]::GetFileName($Path) -ceq 'device-v1.lock' -and [IO.Path]::GetFileName($parent) -ceq 'locks' -and
        [IO.Path]::GetFileName($agentDir) -ceq 'agent-for-mobile' -and $baseDir) {
        @($baseDir, $agentDir, $parent)
    } else { @($parent) }
    $guards = [Collections.Generic.List[object]]::new()
    try {
        foreach ($d in $dirs) { $guards.Add($native::OpenOrdinaryDirectoryGuard($d)) }
        return [object[]]$guards.ToArray()
    } catch {
        foreach ($g in $guards) { $g.Dispose() }
        throw '主机级设备锁目录链不可固定；拒绝触碰设备。'
    }
}

function Get-DispatchGlobalLockPath {
    param([AllowEmptyString()][string]$TestOnlyLocalAppDataPath)
    $root = if ($PSBoundParameters.ContainsKey('TestOnlyLocalAppDataPath')) { $TestOnlyLocalAppDataPath }
        else { [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData) }
    if ([string]::IsNullOrWhiteSpace($root) -or -not [IO.Path]::IsPathFullyQualified($root)) {
        throw 'LocalApplicationData 缺失或非绝对路径；拒绝退回 worktree 创建设备锁。'
    }
    return Initialize-DispatchLockParent -Path (Join-Path ([IO.Path]::GetFullPath($root)) 'agent-for-mobile\locks\device-v1.lock')
}

function Read-DispatchLockMetadata {
    param([Parameter(Mandatory)][IO.FileStream]$Stream)
    if ($Stream.Length -le 0 -or $Stream.Length -gt 4096) { return $null }
    $pos = $Stream.Position
    try {
        $Stream.Position = 0
        $buf = [byte[]]::new([int]$Stream.Length)
        $off = 0
        while ($off -lt $buf.Length) {
            $n = $Stream.Read($buf, $off, $buf.Length - $off)
            if ($n -le 0) { return $null }
            $off += $n
        }
        try { return ([Text.Encoding]::UTF8.GetString($buf) | ConvertFrom-Json) }
        catch { return $null }
        finally { if ($buf.Length -gt 0) { [Array]::Clear($buf, 0, $buf.Length) } }
    } finally { $Stream.Position = $pos }
}

function Open-DispatchLockGate {
    param([Parameter(Mandatory)][string]$Path)
    $gatePath = "$Path.gate"
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    while ($true) {
        try { return [IO.File]::Open($gatePath, 'CreateNew', 'ReadWrite', 'None') }
        catch [IO.IOException] {
            if (Test-Path -LiteralPath $gatePath -PathType Container) { throw '设备锁 gate 路径被目录占用。' }
            $probe = $null
            try {
                $probe = [IO.File]::Open($gatePath, 'Open', 'ReadWrite', 'None')
                $probe.Dispose(); $probe = $null
                Remove-Item -LiteralPath $gatePath -Force -ErrorAction Stop
                continue
            } catch [IO.FileNotFoundException] { continue }
            catch {
                if ($null -ne $probe) { $probe.Dispose() }
                if ([DateTime]::UtcNow -ge $deadline) { throw '设备锁 gate 持续被占用；为避免并发操作手机，本次拒绝继续。' }
                Start-Sleep -Milliseconds 50
            }
        }
    }
}

function New-DispatchLockLeaseObject {
    param([string]$Path, [string]$LeaseToken, [IO.FileStream]$Stream, [bool]$Joined, [object[]]$DirectoryGuards)
    $lease = [pscustomobject]@{
        Path = $Path; LeaseToken = $LeaseToken; LeaseHash = (Get-DispatchSha256 -Text $LeaseToken)
        Stream = $Stream; Joined = $Joined; DirectoryGuards = $DirectoryGuards
    }
    $disposeBody = {
        if ($null -ne $this.Stream) { $this.Stream.Dispose(); $this.Stream = $null }
        foreach ($g in @($this.DirectoryGuards)) { if ($null -ne $g) { $g.Dispose() } }
        $this.DirectoryGuards = @()
    }
    $lease | Add-Member -MemberType ScriptMethod -Name Close -Value $disposeBody
    $lease | Add-Member -MemberType ScriptMethod -Name Dispose -Value $disposeBody
    return $lease
}

function Get-DispatchLockHolder {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [pscustomobject]@{ Present = $false; Active = $false; Detail = '锁文件已不存在' }
    }
    $stream = $null
    try { $stream = [IO.File]::Open($Path, 'Open', 'ReadWrite', 'None') }
    catch [IO.FileNotFoundException] { return [pscustomobject]@{ Present = $false; Active = $false; Detail = '锁文件已不存在' } }
    catch { return [pscustomobject]@{ Present = $true; Active = $true; Detail = '另一个进程树仍持有设备租约' } }
    try {
        $meta = Read-DispatchLockMetadata -Stream $stream
        return [pscustomobject]@{ Present = $true; Active = $false; Detail = $(if ($null -eq $meta) { '无法解析的残锁' } else { '已无进程持有的残锁' }) }
    } finally { $stream.Dispose() }
}

function Open-DispatchLock {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Owner, [AllowEmptyString()][string]$LeaseToken)
    if (-not $PSBoundParameters.ContainsKey('LeaseToken')) {
        $LeaseToken = [Environment]::GetEnvironmentVariable($script:DispatchLockLeaseEnvironmentVariable, 'Process')
        [Environment]::SetEnvironmentVariable($script:DispatchLockLeaseEnvironmentVariable, $null, 'Process')
    }
    $Path = Initialize-DispatchLockParent -Path $Path
    $native = Initialize-DispatchLockNative
    $guards = @(); $gate = $null
    try {
        $guards = @(Open-DispatchLockDirectoryGuards -Path $Path)
        $gate = Open-DispatchLockGate -Path $Path
        if (-not [string]::IsNullOrWhiteSpace($LeaseToken)) {
            $expectedHash = Get-DispatchSha256 -Text $LeaseToken
            if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw '父进程设备租约已不存在；子进程拒绝触碰设备。' }
            try { $stream = [IO.File]::Open($Path, 'Open', 'ReadWrite', 'ReadWrite') }
            catch { throw '父进程设备租约不可加入；子进程拒绝触碰设备。' }
            try {
                if (-not $native::IsOrdinarySingleLink($stream.SafeFileHandle)) { throw "设备锁必须是单链接普通文件：$Path" }
                $meta = Read-DispatchLockMetadata -Stream $stream
                if ($null -eq $meta -or [int]$meta.schema_version -ne $script:DispatchLockSchemaVersion -or [string]$meta.lease_hash -cne $expectedHash) {
                    throw '设备租约已更换或损坏；子进程拒绝触碰设备。'
                }
                $lease = New-DispatchLockLeaseObject $Path $LeaseToken $stream $true $guards
                $guards = @(); return $lease
            } catch { $stream.Dispose(); throw }
        }
        if (Test-Path -LiteralPath $Path) {
            if (Test-Path -LiteralPath $Path -PathType Container) { throw '设备锁路径被目录占用；为避免并发操作手机，本次拒绝继续。' }
            $probe = $null
            try {
                $probe = [IO.File]::Open($Path, 'Open', 'ReadWrite', 'None')
                if (-not $native::IsOrdinarySingleLink($probe.SafeFileHandle)) { throw "设备锁必须是单链接普通文件：$Path" }
            } catch { throw '疑似另一次设备任务进行中；任一 worktree 都必须等待当前任务结束。' }
            finally { if ($null -ne $probe) { $probe.Dispose() } }
            Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
            Write-Host '清理上次进程树退出后留下的设备残锁。'
        }
        $token = [guid]::NewGuid().ToString('N')
        $stream = $null
        try {
            $stream = [IO.File]::Open($Path, 'CreateNew', 'ReadWrite', 'ReadWrite')
            if (-not $native::IsOrdinarySingleLink($stream.SafeFileHandle)) { throw "设备锁必须是单链接普通文件：$Path" }
            $proc = Get-Process -Id $PID -ErrorAction Stop
            $json = [ordered]@{
                schema_version = $script:DispatchLockSchemaVersion; lease_hash = (Get-DispatchSha256 -Text $token)
                owner_fingerprint = (Get-DispatchSha256 -Text $Owner).Substring(0, 16); pid = $PID
                process_start_ticks = $proc.StartTime.ToUniversalTime().Ticks; created_at = [DateTime]::UtcNow.ToString('o')
            } | ConvertTo-Json -Compress
            $bytes = [Text.UTF8Encoding]::new($false).GetBytes($json)
            try { $stream.Position = 0; $stream.SetLength(0); $stream.Write($bytes, 0, $bytes.Length); $stream.Flush($true); $stream.Position = 0 }
            finally { if ($bytes.Length -gt 0) { [Array]::Clear($bytes, 0, $bytes.Length) } }
            $lease = New-DispatchLockLeaseObject $Path $token $stream $false $guards
            $guards = @(); return $lease
        } catch {
            if ($null -ne $stream) { $stream.Dispose() }
            throw '无法建立主机级设备租约；为避免并发操作手机，本次拒绝继续。'
        }
    } finally {
        if ($null -ne $gate) { $gate.Dispose(); Remove-Item -LiteralPath "$Path.gate" -Force -ErrorAction SilentlyContinue }
        foreach ($g in $guards) { if ($null -ne $g) { $g.Dispose() } }
    }
}

function Set-DispatchLockLeaseEnvironment {
    param([Parameter(Mandatory)][Diagnostics.ProcessStartInfo]$StartInfo, [Parameter(Mandatory)]$Lease)
    if ($null -eq $Lease.Stream -or [string]::IsNullOrWhiteSpace([string]$Lease.LeaseToken)) {
        throw '不能把已释放或无效的设备租约传给子进程。'
    }
    $StartInfo.Environment[$script:DispatchLockLeaseEnvironmentVariable] = [string]$Lease.LeaseToken
}

function Close-DispatchLockLease {
    param([Parameter(Mandatory)]$Lease)
    if ($null -ne $Lease.Stream) { $Lease.Stream.Dispose(); $Lease.Stream = $null }
    try {
        $path = [string]$Lease.Path
        if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { return $true }
        $gate = Open-DispatchLockGate -Path $path
        try {
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $true }
            $probe = $null
            try { $probe = [IO.File]::Open($path, 'Open', 'ReadWrite', 'None') }
            catch { return $false }
            try {
                $meta = Read-DispatchLockMetadata -Stream $probe
                if ($null -eq $meta -or [string]$meta.lease_hash -cne [string]$Lease.LeaseHash) { return $false }
            } finally { $probe.Dispose() }
            Remove-Item -LiteralPath $path -Force -ErrorAction Stop
            return $true
        } finally { $gate.Dispose(); Remove-Item -LiteralPath "$path.gate" -Force -ErrorAction SilentlyContinue }
    } finally {
        foreach ($g in @($Lease.DirectoryGuards)) { if ($null -ne $g) { $g.Dispose() } }
        $Lease.DirectoryGuards = @()
    }
}
