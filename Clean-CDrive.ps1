<#
.SYNOPSIS
    C盘深度空间分析与清理工具
.DESCRIPTION
    Windows PowerShell 5.1 兼容。提供常规安全清理、目录占用分析、大文件扫描、
    已安装软件扫描、交互式删除和卸载辅助。深度清理均需用户手动选择并二次确认。
#>

param(
    [ValidateSet('Menu', 'SafeClean', 'FolderScan', 'LargeFileScan', 'AppsScan', 'Report', 'DeleteFolder', 'DeleteFile', 'Uninstall', 'System')]
    [string]$Mode = 'Menu',

    [switch]$Yes,

    [switch]$NoExpand,

    [string]$FolderReport,

    [int]$LogRetentionDays = 30
)

$Script:LogFile = $null
$Script:ReportDir = $null
$Script:LogDir = $null
$Script:DeletedCount = 0
$Script:SkippedCount = 0
$Script:FailedCount = 0
$Script:ErrorCount = 0
$Script:LastFolderScan = @()
$Script:LastLargeFiles = @()
$Script:LastInstalledApps = @()
$Script:LastFolderReport = $null

function Initialize-Environment {
    $Script:LogDir = Join-Path $PSScriptRoot 'logs'
    $Script:ReportDir = Join-Path $PSScriptRoot 'reports'
    foreach ($dir in @($Script:LogDir, $Script:ReportDir)) {
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
    }

    $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $Script:LogFile = Join-Path $Script:LogDir ("clean-cdrive-{0}.log" -f $timestamp)
    Write-Log ("=== C盘深度空间分析与清理工具启动 {0} ===" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    Write-Log ("运行用户: {0}" -f $env:USERNAME)
    Write-Log ("PowerShell 版本: {0}" -f $PSVersionTable.PSVersion)
    Remove-OldLogs -RetentionDays $LogRetentionDays
}

function Remove-OldLogs {
    param([int]$RetentionDays)
    if ($RetentionDays -le 0 -or -not $Script:LogDir) { return }
    $cutoff = (Get-Date).AddDays(-$RetentionDays)
    try {
        Get-ChildItem -LiteralPath $Script:LogDir -Filter 'clean-cdrive-*.log' -File -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt $cutoff -and $_.FullName -ne $Script:LogFile } |
            ForEach-Object {
                try {
                    Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop
                    Write-Log ("已删除过期日志: {0}" -f $_.FullName)
                } catch {
                    Write-Log ("删除过期日志失败: {0} - {1}" -f $_.FullName, $_.Exception.Message) 'WARN'
                }
            }
    } catch {
        Write-Log ("清理过期日志失败: {0}" -f $_.Exception.Message) 'WARN'
    }
}

function Write-Log {
    param(
        [Parameter(Mandatory)][string]$Message,
        [string]$Level = 'INFO'
    )
    $line = "[{0}] [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    if ($Script:LogFile) {
        try { Add-Content -LiteralPath $Script:LogFile -Value $line -Encoding UTF8 -ErrorAction Stop } catch { }
    }
}

function Write-Info { param([string]$Message) Write-Host $Message -ForegroundColor Cyan; Write-Log $Message 'INFO' }
function Write-Ok { param([string]$Message) Write-Host $Message -ForegroundColor Green; Write-Log $Message 'OK' }
function Write-Warn2 { param([string]$Message) Write-Host $Message -ForegroundColor Yellow; Write-Log $Message 'WARN' }
function Write-Err2 { param([string]$Message) Write-Host $Message -ForegroundColor Red; Write-Log $Message 'ERROR'; $Script:ErrorCount++ }

function Format-Size {
    param([Nullable[long]]$Bytes)
    if ($null -eq $Bytes -or $Bytes -lt 0) { return '未知' }
    if ($Bytes -ge 1GB) { return "{0:N2} GB" -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return "{0:N2} MB" -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return "{0:N2} KB" -f ($Bytes / 1KB) }
    return "{0} B" -f $Bytes
}

function Get-Timestamp { return (Get-Date -Format 'yyyyMMdd-HHmmss') }

function Read-MenuChoice {
    param(
        [string]$Prompt,
        [string[]]$Allowed
    )
    while ($true) {
        $choice = Read-UserInput $Prompt
        if ($null -ne $choice) { $choice = $choice.Trim() }
        if ($Allowed -contains $choice) { return $choice }
        Write-Warn2 '输入无效，请重新输入。'
    }
}

function Read-UserInput {
    param([string]$Prompt)
    if (-not [string]::IsNullOrWhiteSpace($Prompt)) {
        Write-Host $Prompt -ForegroundColor Magenta
    }
    return (Read-Host)
}

function Read-YesNo {
    param(
        [string]$Prompt,
        [bool]$DefaultNo = $true
    )
    while ($true) {
        $suffix = if ($DefaultNo) { ' [y/N]' } else { ' [Y/n]' }
        $answer = Read-UserInput ($Prompt + $suffix)
        if ($null -ne $answer) { $answer = $answer.Trim() }
        if ([string]::IsNullOrWhiteSpace($answer)) { return (-not $DefaultNo) }
        if ($answer -ieq 'Y') { return $true }
        if ($answer -ieq 'N') { return $false }
        Write-Warn2 '请输入 Y 或 N。'
    }
}

function Pause-IfInteractive {
    if (-not $env:CLEAN_CDRIVE_NO_PAUSE) {
        Write-Host ''
        [void](Read-UserInput '按回车返回或关闭窗口')
    }
}

function Test-IsAdmin {
    try {
        $id = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object System.Security.Principal.WindowsPrincipal($id)
        return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Test-IsReparsePoint {
    param([System.IO.FileSystemInfo]$Item)
    if ($null -eq $Item) { return $false }
    return (($Item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
}

function Resolve-FullPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    try {
        $resolved = Resolve-Path -LiteralPath $Path -ErrorAction Stop | Select-Object -First 1
        if ($resolved) { return [System.IO.Path]::GetFullPath($resolved.ProviderPath) }
    } catch {
        Write-Log ("路径解析失败: {0} - {1}" -f $Path, $_.Exception.Message) 'WARN'
    }
    return $null
}

function Test-ContainsWildcard {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    return ($Path.IndexOfAny([char[]]'*?[]') -ge 0)
}

function Get-ProtectedDeleteRoots {
    $roots = @(
        'C:\',
        'C:\Windows',
        'C:\Program Files',
        'C:\Program Files (x86)',
        'C:\ProgramData',
        'C:\Users',
        $env:USERPROFILE,
        'C:\Users\Default',
        'C:\Users\Public',
        'C:\Recovery',
        'C:\System Volume Information',
        'C:\Boot',
        'C:\EFI'
    )
    return $roots | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') } | Select-Object -Unique
}

function Test-IsUnderPath {
    param(
        [string]$Path,
        [string]$Parent
    )
    if ([string]::IsNullOrWhiteSpace($Path) -or [string]::IsNullOrWhiteSpace($Parent)) { return $false }
    $p = $Path.TrimEnd('\')
    $root = $Parent.TrimEnd('\')
    return ($p -ieq $root -or $p.StartsWith($root + '\', [System.StringComparison]::OrdinalIgnoreCase))
}

function Get-FolderDeleteAdvice {
    param([string]$Path)
    $full = $Path
    try { $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\') } catch { }

    $advice = [pscustomobject]@{
        Risk = '人工确认'
        Action = '先打开查看'
        Reason = '未命中明确缓存规则，删除前需要确认用途'
        AllowDelete = $true
    }

    if ([string]::IsNullOrWhiteSpace($full)) {
        $advice.Risk = '禁止删除'; $advice.Action = '禁止'; $advice.Reason = '路径为空'; $advice.AllowDelete = $false; return $advice
    }

    foreach ($root in (Get-ProtectedDeleteRoots)) {
        if ($full -ieq $root) {
            $advice.Risk = '禁止删除'; $advice.Action = '禁止'; $advice.Reason = '系统保护目录或用户根目录'; $advice.AllowDelete = $false; return $advice
        }
        if (Test-IsUnderPath -Path $root -Parent $full) {
            $advice.Risk = '禁止删除'; $advice.Action = '禁止'; $advice.Reason = '系统保护目录的父级'; $advice.AllowDelete = $false; return $advice
        }
    }

    foreach ($appRoot in @($env:APPDATA, $env:LOCALAPPDATA, (Join-Path $env:USERPROFILE 'AppData'))) {
        if ($appRoot) {
            try {
                $appRootFull = [System.IO.Path]::GetFullPath($appRoot).TrimEnd('\')
                if ($full -ieq $appRootFull) {
                    $advice.Risk = '禁止删除'; $advice.Action = '禁止'; $advice.Reason = 'AppData 根目录，包含大量软件配置和账号数据'; $advice.AllowDelete = $false; return $advice
                }
            } catch { }
        }
    }

    foreach ($systemRoot in @('C:\Windows', 'C:\Recovery', 'C:\System Volume Information', 'C:\Boot', 'C:\EFI')) {
        if (Test-IsUnderPath -Path $full -Parent $systemRoot) {
            $advice.Risk = '禁止删除'; $advice.Action = '禁止'; $advice.Reason = '系统目录下内容不建议手动删除'; $advice.AllowDelete = $false; return $advice
        }
    }

    foreach ($programRoot in @('C:\Program Files', 'C:\Program Files (x86)')) {
        if (Test-IsUnderPath -Path $full -Parent $programRoot) {
            $advice.Risk = '禁止删除'; $advice.Action = '改用软件卸载'; $advice.Reason = 'Program Files 下应通过卸载程序处理'; $advice.AllowDelete = $false; return $advice
        }
    }

    $leaf = Split-Path -Path $full -Leaf
    $cacheNamePattern = '(?i)(^temp$|temp$|cache|caches|log|logs|crash|dump|dumps|shadercache|gpucache|dxcache|glcache|code cache|thumbcache)'
    if ($leaf -match $cacheNamePattern -or
        (Test-IsUnderPath -Path $full -Parent $env:TEMP) -or
        (Test-IsUnderPath -Path $full -Parent 'C:\Windows\Temp') -or
        (Test-IsUnderPath -Path $full -Parent 'C:\Windows\SoftwareDistribution\Download')) {
        $advice.Risk = '低风险'
        $advice.Action = '可优先清理'
        $advice.Reason = '目录名或路径显示为缓存/临时/日志类内容'
        $advice.AllowDelete = $true
        return $advice
    }

    foreach ($userDataRoot in @(
        (Join-Path $env:USERPROFILE 'Downloads'),
        (Join-Path $env:USERPROFILE 'Desktop'),
        (Join-Path $env:USERPROFILE 'Documents')
    )) {
        if (Test-IsUnderPath -Path $full -Parent $userDataRoot) {
            $advice.Risk = '人工确认'
            $advice.Action = '先打开查看'
            $advice.Reason = '位于下载/桌面/文档，可能是个人文件'
            $advice.AllowDelete = $true
            return $advice
        }
    }

    foreach ($dataRoot in @($env:LOCALAPPDATA, $env:APPDATA, 'C:\ProgramData')) {
        if ($dataRoot -and (Test-IsUnderPath -Path $full -Parent $dataRoot)) {
            if ($leaf -match $cacheNamePattern) {
                $advice.Risk = '低风险'
                $advice.Action = '可清理'
                $advice.Reason = 'AppData/ProgramData 下的缓存或日志目录'
                $advice.AllowDelete = $true
            } else {
                $advice.Risk = '中风险'
                $advice.Action = '建议先卸载软件或打开查看'
                $advice.Reason = 'AppData/ProgramData 可能包含软件配置、数据库或授权数据'
                $advice.AllowDelete = $true
            }
            return $advice
        }
    }

    return $advice
}

function Test-SafeDeletePath {
    param([string]$Path)
    $result = [pscustomobject]@{ Safe = $false; Reason = ''; FullPath = $null; Risk = 'Normal' }

    if ([string]::IsNullOrWhiteSpace($Path)) { $result.Reason = '路径为空'; return $result }
    if (Test-ContainsWildcard $Path) { $result.Reason = '路径包含通配符'; return $result }
    if ($Path.Length -gt 240) { $result.Reason = '路径过长，默认禁止'; return $result }

    $full = Resolve-FullPath $Path
    if (-not $full) { $result.Reason = '路径不存在或无法解析'; return $result }
    $result.FullPath = $full

    if (-not $full.StartsWith('C:\', [System.StringComparison]::OrdinalIgnoreCase)) {
        $result.Reason = '只允许处理 C 盘路径'
        return $result
    }
    if ($full -match '^[A-Za-z]:\\?$') { $result.Reason = '禁止删除驱动器根目录'; return $result }

    try {
        $item = Get-Item -LiteralPath $full -Force -ErrorAction Stop
        if (-not $item.PSIsContainer) { $result.Reason = '目标不是文件夹'; return $result }
        if (Test-IsReparsePoint $item) { $result.Reason = '目标是符号链接或重解析点，默认禁止删除'; return $result }
    } catch {
        $result.Reason = "读取目标失败: $($_.Exception.Message)"
        return $result
    }

    $protected = Get-ProtectedDeleteRoots
    foreach ($root in $protected) {
        if ($full.TrimEnd('\') -ieq $root) {
            $result.Reason = '目标是系统保护目录或用户根目录'
            return $result
        }
        if (Test-IsUnderPath -Path $root -Parent $full) {
            $result.Reason = '目标是系统保护目录的父级'
            return $result
        }
    }

    foreach ($systemRoot in @('C:\Windows', 'C:\Recovery', 'C:\System Volume Information', 'C:\Boot', 'C:\EFI')) {
        if (Test-IsUnderPath -Path $full -Parent $systemRoot) {
            $result.Reason = '目标位于系统保护目录下'
            return $result
        }
    }

    foreach ($programRoot in @('C:\Program Files', 'C:\Program Files (x86)')) {
        if (Test-IsUnderPath -Path $full -Parent $programRoot) {
            $result.Reason = '目标位于 Program Files 下，请使用软件卸载功能，不要直接删除软件目录'
            return $result
        }
    }

    foreach ($riskyRoot in @(
        (Join-Path $env:USERPROFILE 'Downloads'),
        (Join-Path $env:USERPROFILE 'Desktop'),
        (Join-Path $env:USERPROFILE 'Documents'),
        (Join-Path $env:LOCALAPPDATA ''),
        'C:\ProgramData'
    )) {
        if ($riskyRoot -and (Test-IsUnderPath -Path $full -Parent $riskyRoot)) {
            $result.Risk = 'High'
            break
        }
    }

    $result.Safe = $true
    $result.Reason = '通过'
    return $result
}

function Test-SafeDeleteFile {
    param([string]$Path)
    $result = [pscustomobject]@{ Safe = $false; Reason = ''; FullPath = $null; Risk = 'Normal' }

    if ([string]::IsNullOrWhiteSpace($Path)) { $result.Reason = '路径为空'; return $result }
    if (Test-ContainsWildcard $Path) { $result.Reason = '路径包含通配符'; return $result }
    if ($Path.Length -gt 240) { $result.Reason = '路径过长，默认禁止'; return $result }

    $full = Resolve-FullPath $Path
    if (-not $full) { $result.Reason = '文件不存在或无法解析'; return $result }
    $result.FullPath = $full

    if (-not $full.StartsWith('C:\', [System.StringComparison]::OrdinalIgnoreCase)) {
        $result.Reason = '只允许处理 C 盘文件'
        return $result
    }

    foreach ($systemRoot in @('C:\Windows', 'C:\Recovery', 'C:\System Volume Information', 'C:\Boot', 'C:\EFI')) {
        if (Test-IsUnderPath -Path $full -Parent $systemRoot) {
            $result.Reason = '文件位于系统保护目录下'
            return $result
        }
    }

    try {
        $item = Get-Item -LiteralPath $full -Force -ErrorAction Stop
        if ($item.PSIsContainer) { $result.Reason = '目标不是文件'; return $result }
        if (Test-IsReparsePoint $item) { $result.Reason = '目标是符号链接或重解析点，默认禁止删除'; return $result }
    } catch {
        $result.Reason = "读取文件失败: $($_.Exception.Message)"
        return $result
    }

    $result.Safe = $true
    $result.Reason = '通过'
    return $result
}

function Get-FolderStats {
    param([string]$Path)
    $size = 0L
    $fileCount = 0L
    $latest = $null

    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{ Size = 0L; FileCount = 0L; LastWriteTime = $null }
    }

    try {
        $root = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if (Test-IsReparsePoint $root) {
            Write-Log ("跳过重解析点目录统计: {0}" -f $Path) 'WARN'
            return [pscustomobject]@{ Size = 0L; FileCount = 0L; LastWriteTime = $root.LastWriteTime }
        }
        $latest = $root.LastWriteTime
    } catch {
        Write-Log ("读取目录失败: {0} - {1}" -f $Path, $_.Exception.Message) 'WARN'
        return [pscustomobject]@{ Size = 0L; FileCount = 0L; LastWriteTime = $null }
    }

    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($Path)

    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        try {
            $items = Get-ChildItem -LiteralPath $dir -Force -ErrorAction Stop
        } catch {
            Write-Log ("目录无权限或无法枚举，已跳过: {0} - {1}" -f $dir, $_.Exception.Message) 'WARN'
            continue
        }

        foreach ($item in $items) {
            try {
                if (Test-IsReparsePoint $item) {
                    Write-Log ("统计跳过重解析点: {0}" -f $item.FullName) 'WARN'
                    continue
                }
                if ($item.PSIsContainer) {
                    if ($null -eq $latest -or $item.LastWriteTime -gt $latest) { $latest = $item.LastWriteTime }
                    $stack.Push($item.FullName)
                } else {
                    $size += [long]$item.Length
                    $fileCount++
                    if ($null -eq $latest -or $item.LastWriteTime -gt $latest) { $latest = $item.LastWriteTime }
                }
            } catch {
                Write-Log ("统计项目失败: {0} - {1}" -f $item.FullName, $_.Exception.Message) 'WARN'
            }
        }
    }

    return [pscustomobject]@{ Size = $size; FileCount = $fileCount; LastWriteTime = $latest }
}

function Get-FolderSize {
    param([string]$Path)
    return [long](Get-FolderStats -Path $Path).Size
}

function Export-TableReport {
    param(
        [object[]]$Rows,
        [string]$BaseName,
        [string[]]$TextLines
    )
    $timestamp = Get-Timestamp
    $txt = Join-Path $Script:ReportDir ("{0}-{1}.txt" -f $BaseName, $timestamp)
    try {
        $TextLines | Set-Content -LiteralPath $txt -Encoding UTF8 -ErrorAction Stop
        Write-Ok ("报告已保存: {0}" -f $txt)
        Write-Log ("导出报告: {0}" -f $txt)
    } catch {
        Write-Err2 ("导出报告失败: {0}" -f $_.Exception.Message)
    }
    return [pscustomobject]@{ Text = $txt }
}

function Get-CleanupAllowedPrefixes {
    $prefixes = @(
        'C:\Windows\Temp',
        'C:\Windows\SoftwareDistribution\Download',
        'C:\ProgramData\Microsoft\Windows\WER'
    )
    foreach ($envPath in @($env:TEMP, $env:TMP)) {
        if ($envPath) { $prefixes += $envPath }
    }
    $prefixes += Get-ThumbCachePath
    $prefixes += Get-BrowserCacheDirs -UserDataPath (Get-EdgeUserData)
    $prefixes += Get-BrowserCacheDirs -UserDataPath (Get-ChromeUserData)
    $prefixes += Get-WERPaths
    $prefixes += Get-ShaderCachePaths

    $normalized = @()
    foreach ($path in $prefixes) {
        if (-not $path) { continue }
        try { $normalized += [System.IO.Path]::GetFullPath($path).TrimEnd('\') } catch { }
    }
    return $normalized | Select-Object -Unique
}

function Test-SafeCleanupPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or (Test-ContainsWildcard $Path)) { return $false }
    $full = $null
    try { $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\') } catch { return $false }
    if ($full -match '^[A-Za-z]:\\?$') { return $false }
    foreach ($protected in (Get-ProtectedDeleteRoots)) {
        if ($full -ieq $protected.TrimEnd('\')) { return $false }
    }
    foreach ($prefix in (Get-CleanupAllowedPrefixes)) {
        if ($full -ieq $prefix -or $full.StartsWith($prefix + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}

function Clear-FolderContents {
    param(
        [string]$Path,
        [string]$Description
    )
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return 0L }
    if (-not (Test-SafeCleanupPath $Path)) {
        $Script:SkippedCount++
        Write-Warn2 ("  [跳过] 非常规清理白名单路径: {0}" -f $Path)
        return 0L
    }

    try {
        $root = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if (Test-IsReparsePoint $root) {
            $Script:SkippedCount++
            Write-Warn2 ("  [跳过] 重解析点目录: {0}" -f $Path)
            return 0L
        }
    } catch {
        Write-Log ("读取目录失败: {0} - {1}" -f $Path, $_.Exception.Message) 'WARN'
        return 0L
    }

    $before = Get-FolderSize -Path $Path
    $deleted = 0
    $failed = 0

    try {
        $items = Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    } catch {
        Write-Log ("枚举目录失败: {0} - {1}" -f $Path, $_.Exception.Message) 'WARN'
        return 0L
    }

    foreach ($item in $items) {
        try {
            if (-not (Test-SafeCleanupPath $item.FullName)) {
                $Script:SkippedCount++
                Write-Log ("常规清理跳过非白名单子项: {0}" -f $item.FullName) 'WARN'
                continue
            }
            if (Test-IsReparsePoint $item) {
                $Script:SkippedCount++
                Write-Log ("常规清理跳过重解析点: {0}" -f $item.FullName) 'WARN'
                continue
            }
            Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction Stop
            $deleted++
            $Script:DeletedCount++
        } catch {
            $failed++
            $Script:FailedCount++
            Write-Log ("删除失败: {0} - {1}" -f $item.FullName, $_.Exception.Message) 'WARN'
        }
    }

    $after = Get-FolderSize -Path $Path
    $freed = [long]($before - $after)
    if ($freed -lt 0) { $freed = 0L }
    $message = "  [{0}] 释放 {1}，删除 {2} 项，失败 {3} 项，路径: {4}" -f $Description, (Format-Size $freed), $deleted, $failed, $Path
    if ($freed -gt 0) { Write-Ok $message } else { Write-Log $message }
    return $freed
}

function Get-UserTempPaths {
    return @($env:TEMP, $env:TMP) | Where-Object { $_ } | Select-Object -Unique
}

function Get-ThumbCachePath { return (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Explorer') }
function Get-EdgeUserData { return (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\User Data') }
function Get-ChromeUserData { return (Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data') }

function Get-BrowserCacheDirs {
    param([string]$UserDataPath)
    $dirs = @()
    if ([string]::IsNullOrWhiteSpace($UserDataPath) -or -not (Test-Path -LiteralPath $UserDataPath)) { return $dirs }

    $profiles = @('Default')
    try {
        Get-ChildItem -LiteralPath $UserDataPath -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like 'Profile *' } |
            ForEach-Object { $profiles += $_.Name }
    } catch { }

    foreach ($profile in ($profiles | Select-Object -Unique)) {
        $profileDir = Join-Path $UserDataPath $profile
        if (-not (Test-Path -LiteralPath $profileDir)) { continue }
        foreach ($sub in @('Cache', 'Code Cache', 'GPUCache')) {
            $target = Join-Path $profileDir $sub
            if (Test-Path -LiteralPath $target) { $dirs += $target }
        }
    }

    foreach ($sub in @('GPUCache', 'ShaderCache')) {
        $target = Join-Path $UserDataPath $sub
        if (Test-Path -LiteralPath $target) { $dirs += $target }
    }
    return $dirs | Select-Object -Unique
}

function Get-WERPaths {
    return @(
        'C:\ProgramData\Microsoft\Windows\WER\ReportQueue',
        'C:\ProgramData\Microsoft\Windows\WER\ReportArchive',
        'C:\ProgramData\Microsoft\Windows\WER\Temp',
        (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\WER\ReportQueue'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\WER\ReportArchive'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\WER\Temp')
    )
}

function Get-ShaderCachePaths {
    return @(
        (Join-Path $env:LOCALAPPDATA 'D3DSCache'),
        (Join-Path $env:LOCALAPPDATA 'NVIDIA\DXCache'),
        (Join-Path $env:LOCALAPPDATA 'NVIDIA\GLCache'),
        (Join-Path $env:LOCALAPPDATA 'AMD\DxCache'),
        (Join-Path $env:LOCALAPPDATA 'AMD\GLCache')
    )
}

function Invoke-SafeClean {
    Write-Host ''
    Write-Info '开始常规安全清理。该功能只清理白名单缓存目录，不删除个人文件。'
    if (-not $Yes) {
        if (-not (Read-YesNo -Prompt '确认执行常规安全清理？' -DefaultNo $true)) {
            Write-Warn2 '已取消常规清理。'
            return
        }
    }

    $freeBefore = Get-CDriveFree
    $total = 0L
    $targets = @()
    $targets += [pscustomobject]@{ Path = 'C:\Windows\Temp'; Name = 'Windows 临时目录' }
    foreach ($path in (Get-UserTempPaths)) { $targets += [pscustomobject]@{ Path = $path; Name = '用户临时目录' } }
    $targets += [pscustomobject]@{ Path = 'C:\Windows\SoftwareDistribution\Download'; Name = 'Windows 更新缓存' }
    foreach ($path in (Get-WERPaths)) { $targets += [pscustomobject]@{ Path = $path; Name = 'Windows 错误报告缓存' } }
    foreach ($path in (Get-ShaderCachePaths)) { $targets += [pscustomobject]@{ Path = $path; Name = 'DirectX/GPU Shader 缓存' } }
    foreach ($path in (Get-BrowserCacheDirs -UserDataPath (Get-EdgeUserData))) { $targets += [pscustomobject]@{ Path = $path; Name = 'Microsoft Edge 缓存' } }
    foreach ($path in (Get-BrowserCacheDirs -UserDataPath (Get-ChromeUserData))) { $targets += [pscustomobject]@{ Path = $path; Name = 'Google Chrome 缓存' } }

    $thumbPath = Get-ThumbCachePath
    if (Test-Path -LiteralPath $thumbPath) {
        foreach ($pattern in @('thumbcache_*.db', 'iconcache_*.db')) {
            try {
                Get-ChildItem -LiteralPath $thumbPath -Filter $pattern -File -Force -ErrorAction SilentlyContinue |
                    ForEach-Object {
                        try {
                            if ((Test-SafeCleanupPath $_.FullName) -and -not (Test-IsReparsePoint $_)) {
                                Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop
                                $Script:DeletedCount++
                            }
                        } catch {
                            $Script:FailedCount++
                            Write-Log ("缩略图缓存删除失败: {0} - {1}" -f $_.FullName, $_.Exception.Message) 'WARN'
                        }
                    }
            } catch { }
        }
    }

    foreach ($target in $targets) {
        Write-Info (">> 清理: {0}" -f $target.Name)
        $total += Clear-FolderContents -Path $target.Path -Description $target.Name
    }

    $freeAfter = Get-CDriveFree
    Write-Host ''
    Write-Host '================ 常规清理报告 ================' -ForegroundColor Green
    Write-Host ("  累计释放:      {0}" -f (Format-Size $total))
    Write-Host ("  C盘空闲变化:   {0}" -f (Format-Size ([long]($freeAfter - $freeBefore))))
    Write-Host ("  删除项数:      {0}" -f $Script:DeletedCount)
    Write-Host ("  跳过项数:      {0}" -f $Script:SkippedCount)
    Write-Host ("  删除失败项数:  {0}" -f $Script:FailedCount)
    Write-Host ("  日志文件:      {0}" -f $Script:LogFile)
    Write-Host '==============================================' -ForegroundColor Green
}

function Get-CDriveInfo {
    try {
        $drive = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='C:'" -ErrorAction Stop
        return [pscustomobject]@{
            Size = [long]$drive.Size
            Free = [long]$drive.FreeSpace
            Used = [long]($drive.Size - $drive.FreeSpace)
        }
    } catch {
        Write-Log ("读取 C盘容量失败: {0}" -f $_.Exception.Message) 'WARN'
        $psDrive = Get-PSDrive -Name C -ErrorAction SilentlyContinue
        return [pscustomobject]@{ Size = 0L; Free = [long]$psDrive.Free; Used = [long]$psDrive.Used }
    }
}

function Get-CDriveFree {
    return [long](Get-CDriveInfo).Free
}

function Get-DefaultFolderScanRoots {
    $roots = @(
        'C:\',
        'C:\Users',
        'C:\Program Files',
        'C:\Program Files (x86)',
        'C:\ProgramData',
        'C:\Windows',
        $env:USERPROFILE,
        $env:LOCALAPPDATA,
        $env:APPDATA
    )
    return $roots | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -Unique
}

function Get-ChildFolderSizeRows {
    param(
        [string[]]$Roots,
        [int]$Top = 50
    )
    $rows = @()
    $index = 0
    foreach ($root in $Roots) {
        $index++
        Write-Progress -Activity '扫描目录占用排行' -Status ("正在枚举: {0}" -f $root) -PercentComplete (($index / [Math]::Max($Roots.Count, 1)) * 100)
        Write-Info ("正在扫描目录: {0}" -f $root)
        try {
            $rootItem = Get-Item -LiteralPath $root -Force -ErrorAction Stop
            if (Test-IsReparsePoint $rootItem) {
                Write-Log ("跳过重解析点根目录: {0}" -f $root) 'WARN'
                continue
            }
            $children = Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction Stop
        } catch {
            Write-Log ("无法枚举目录: {0} - {1}" -f $root, $_.Exception.Message) 'WARN'
            continue
        }

        $childList = @($children)
        $childIndex = 0
        $childTotal = $childList.Count
        foreach ($child in $childList) {
            $childIndex++
            if (Test-IsReparsePoint $child) {
                Write-Log ("目录排行跳过重解析点: {0}" -f $child.FullName) 'WARN'
                continue
            }
            Write-Progress -Activity '扫描目录占用排行' -Status ("正在统计: {0}" -f $child.FullName)
            Write-Host ("  根目录 {0}/{1}，子目录 {2}/{3}: {4}" -f $index, $Roots.Count, $childIndex, $childTotal, $child.FullName) -ForegroundColor Gray
            $stats = Get-FolderStats -Path $child.FullName
            $advice = Get-FolderDeleteAdvice -Path $child.FullName
            $rows += [pscustomobject]@{
                SizeBytes = [long]$stats.Size
                Size = Format-Size ([long]$stats.Size)
                FileCount = [long]$stats.FileCount
                LastWriteTime = $stats.LastWriteTime
                Risk = $advice.Risk
                Action = $advice.Action
                Reason = $advice.Reason
                AllowDelete = $advice.AllowDelete
                Path = $child.FullName
            }
        }
    }
    Write-Progress -Activity '扫描目录占用排行' -Completed
    return $rows | Sort-Object SizeBytes -Descending | Select-Object -First $Top
}

function Show-FolderRows {
    param([object[]]$Rows)
    Write-Host ''
    Write-Host '序号    大小          风险等级      建议动作              原因                      路径' -ForegroundColor Cyan
    $i = 1
    foreach ($row in $Rows) {
        $reason = if ($row.Reason -and $row.Reason.Length -gt 22) { $row.Reason.Substring(0, 20) + '...' } else { $row.Reason }
        Write-Host ("{0,-7} {1,-13} {2,-11} {3,-19} {4,-25} {5}" -f $i, $row.Size, $row.Risk, $row.Action, $reason, $row.Path)
        $i++
    }
}

function Save-FolderScanReport {
    param([object[]]$Rows)
    $lines = @()
    $lines += 'C盘目录占用排行'
    $lines += ('生成时间: {0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    $lines += ''
    $lines += '序号    大小          文件数        最近修改时间          风险等级      建议动作              原因                      路径'
    $i = 1
    foreach ($row in $Rows) {
        $time = if ($row.LastWriteTime) { Get-Date $row.LastWriteTime -Format 'yyyy-MM-dd HH:mm' } else { '未知' }
        $lines += ("{0,-7} {1,-13} {2,-12} {3,-19} {4,-11} {5,-19} {6,-25} {7}" -f $i, $row.Size, $row.FileCount, $time, $row.Risk, $row.Action, $row.Reason, $row.Path)
        $i++
    }
    $report = Export-TableReport -Rows $Rows -BaseName 'folder-size' -TextLines $lines
    $Script:LastFolderReport = $report.Text
}

function Write-FolderScanReportFile {
    param(
        [object[]]$Rows,
        [string]$ReportPath
    )
    if ([string]::IsNullOrWhiteSpace($ReportPath)) { return }
    $lines = @()
    $lines += 'C盘目录占用排行'
    $lines += ('生成时间: {0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    $lines += ''
    $lines += '序号    大小          文件数        最近修改时间          风险等级      建议动作              原因                      路径'
    $i = 1
    foreach ($row in $Rows) {
        $time = if ($row.LastWriteTime) { Get-Date $row.LastWriteTime -Format 'yyyy-MM-dd HH:mm' } else { '未知' }
        $lines += ("{0,-7} {1,-13} {2,-12} {3,-19} {4,-11} {5,-19} {6,-25} {7}" -f $i, $row.Size, $row.FileCount, $time, $row.Risk, $row.Action, $row.Reason, $row.Path)
        $i++
    }
    try {
        $lines | Set-Content -LiteralPath $ReportPath -Encoding UTF8 -ErrorAction Stop
        Write-Log ("已更新目录扫描报告: {0}" -f $ReportPath)
    } catch {
        Write-Log ("更新目录扫描报告失败: {0} - {1}" -f $ReportPath, $_.Exception.Message) 'WARN'
    }
}

function Update-FolderReportAfterDelete {
    param(
        [string]$DeletedPath,
        [string]$ReportPath
    )
    if ([string]::IsNullOrWhiteSpace($DeletedPath)) { return }
    $deletedFull = $DeletedPath.TrimEnd('\')

    if ($Script:LastFolderScan -and $Script:LastFolderScan.Count -gt 0) {
        $Script:LastFolderScan = @(
            $Script:LastFolderScan | Where-Object {
                $p = [string]$_.Path
                -not ($p.TrimEnd('\') -ieq $deletedFull -or $p.StartsWith($deletedFull + '\', [System.StringComparison]::OrdinalIgnoreCase))
            }
        )

        foreach ($row in $Script:LastFolderScan) {
            $rowPath = ([string]$row.Path).TrimEnd('\')
            if ($deletedFull.StartsWith($rowPath + '\', [System.StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $rowPath)) {
                Write-Log ("重新统计受影响父目录: {0}" -f $rowPath)
                $stats = Get-FolderStats -Path $rowPath
                $row.SizeBytes = [long]$stats.Size
                $row.Size = Format-Size ([long]$stats.Size)
                $row.FileCount = [long]$stats.FileCount
                $row.LastWriteTime = $stats.LastWriteTime
                $advice = Get-FolderDeleteAdvice -Path $rowPath
                $row.Risk = $advice.Risk
                $row.Action = $advice.Action
                $row.Reason = $advice.Reason
                $row.AllowDelete = $advice.AllowDelete
            }
        }

        $Script:LastFolderScan = @($Script:LastFolderScan | Sort-Object SizeBytes -Descending)
    }

    if (-not [string]::IsNullOrWhiteSpace($ReportPath) -and (Test-Path -LiteralPath $ReportPath)) {
        Write-FolderScanReportFile -Rows $Script:LastFolderScan -ReportPath $ReportPath
        Write-Ok ("已同步更新目录报告，移除已删除目录: {0}" -f $ReportPath)
    }
}

function Import-FolderScanReport {
    param([string]$ReportPath)
    $rows = @()
    if ([string]::IsNullOrWhiteSpace($ReportPath) -or -not (Test-Path -LiteralPath $ReportPath)) {
        Write-Warn2 ("目录报告不存在，无法复用: {0}" -f $ReportPath)
        return $rows
    }

    Write-Info ("复用目录扫描报告: {0}" -f $ReportPath)
    $Script:LastFolderReport = $ReportPath
    try {
        $lines = Get-Content -LiteralPath $ReportPath -Encoding UTF8 -ErrorAction Stop
        foreach ($line in $lines) {
            if ($line -match '^\s*(\d+)\s+(.+?)\s+(\d+)\s+([0-9]{4}-[0-9]{2}-[0-9]{2}\s+[0-9]{2}:[0-9]{2}|未知)\s+(低风险|人工确认|中风险|禁止删除)\s+(.+?)\s{2,}(.+?)\s{2,}(.+)$') {
                $sizeText = $matches[2].Trim()
                $fileCount = [long]$matches[3]
                $timeText = $matches[4].Trim()
                $risk = $matches[5].Trim()
                $action = $matches[6].Trim()
                $reason = $matches[7].Trim()
                $path = $matches[8].Trim()
                if (-not (Test-Path -LiteralPath $path)) { continue }
                $lastWrite = $null
                if ($timeText -ne '未知') {
                    try { $lastWrite = [datetime]::ParseExact($timeText, 'yyyy-MM-dd HH:mm', $null) } catch { }
                }
                $advice = Get-FolderDeleteAdvice -Path $path
                if ([string]::IsNullOrWhiteSpace($risk)) { $risk = $advice.Risk }
                if ([string]::IsNullOrWhiteSpace($action)) { $action = $advice.Action }
                if ([string]::IsNullOrWhiteSpace($reason)) { $reason = $advice.Reason }
                $rows += [pscustomobject]@{
                    SizeBytes = 0L
                    Size = $sizeText
                    FileCount = $fileCount
                    LastWriteTime = $lastWrite
                    Risk = $risk
                    Action = $action
                    Reason = $reason
                    AllowDelete = $advice.AllowDelete
                    Path = $path
                }
            } elseif ($line -match '^\s*(\d+)\s+(.+?)\s+(\d+)\s+([0-9]{4}-[0-9]{2}-[0-9]{2}\s+[0-9]{2}:[0-9]{2}|未知)\s+(.+)$') {
                $sizeText = $matches[2].Trim()
                $fileCount = [long]$matches[3]
                $timeText = $matches[4].Trim()
                $path = $matches[5].Trim()
                if (-not (Test-Path -LiteralPath $path)) { continue }
                $lastWrite = $null
                if ($timeText -ne '未知') {
                    try { $lastWrite = [datetime]::ParseExact($timeText, 'yyyy-MM-dd HH:mm', $null) } catch { }
                }
                $advice = Get-FolderDeleteAdvice -Path $path
                $rows += [pscustomobject]@{
                    SizeBytes = 0L
                    Size = $sizeText
                    FileCount = $fileCount
                    LastWriteTime = $lastWrite
                    Risk = $advice.Risk
                    Action = $advice.Action
                    Reason = $advice.Reason
                    AllowDelete = $advice.AllowDelete
                    Path = $path
                }
            }
        }
    } catch {
        Write-Err2 ("读取目录报告失败: {0}" -f $_.Exception.Message)
    }
    return $rows
}

function Invoke-FolderSizeScan {
    param([string[]]$Roots)
    if (-not $Roots -or $Roots.Count -eq 0) { $Roots = Get-DefaultFolderScanRoots }
    Write-Warn2 '目录扫描可能较慢；遇到无权限目录会跳过并写入日志。可按 Ctrl+C 中断。'
    $rows = @(Get-ChildFolderSizeRows -Roots $Roots -Top 50)
    $Script:LastFolderScan = $rows
    Show-FolderRows -Rows $rows
    Save-FolderScanReport -Rows $rows

    while ((-not $NoExpand) -and $rows.Count -gt 0) {
        Write-Host ''
        $answer = Read-UserInput '输入目录序号可展开下一级；直接回车返回菜单'
        if ([string]::IsNullOrWhiteSpace($answer)) { break }
        $n = 0
        if (-not [int]::TryParse($answer.Trim(), [ref]$n) -or $n -lt 1 -or $n -gt $rows.Count) {
            Write-Warn2 '序号无效。'
            continue
        }
        $selected = $rows[$n - 1]
        Write-Info ("展开扫描: {0}" -f $selected.Path)
        $rows = @(Get-ChildFolderSizeRows -Roots @($selected.Path) -Top 50)
        $Script:LastFolderScan = $rows
        Show-FolderRows -Rows $rows
        Save-FolderScanReport -Rows $rows
    }
}

function Get-LargeFileScanRoots {
    $roots = @('C:\Users', 'C:\ProgramData', 'C:\Downloads')
    return $roots | Where-Object { Test-Path -LiteralPath $_ }
}

function Get-LargeFileThreshold {
    Write-Host ''
    Write-Host '请选择大文件阈值:' -ForegroundColor Cyan
    Write-Host '1. 100 MB'
    Write-Host '2. 500 MB（默认）'
    Write-Host '3. 1 GB'
    Write-Host '4. 自定义 MB'
    $choice = Read-MenuChoice -Prompt '请输入选项 (1-4)' -Allowed @('1','2','3','4')
    switch ($choice) {
        '1' { return 100MB }
        '2' { return 500MB }
        '3' { return 1GB }
        '4' {
            while ($true) {
                $value = Read-UserInput '请输入自定义阈值(MB)'
                $mb = 0
                if ([int]::TryParse($value, [ref]$mb) -and $mb -gt 0) { return ([long]$mb * 1MB) }
                Write-Warn2 '请输入大于 0 的整数。'
            }
        }
    }
}

function Test-SkipLargeFileDirectory {
    param([string]$Path)
    foreach ($skip in @('C:\Windows\WinSxS', 'C:\Windows\System32', 'C:\Windows\servicing', 'C:\System Volume Information', 'C:\Recovery')) {
        if (Test-IsUnderPath -Path $Path -Parent $skip) { return $true }
    }
    return $false
}

function Find-LargeFiles {
    param(
        [string[]]$Roots,
        [long]$ThresholdBytes,
        [int]$Top = 100
    )
    $rows = @()
    $stack = New-Object System.Collections.Generic.Stack[string]
    $scannedDirCount = 0
    $scannedFileCount = 0
    $skippedDirCount = 0
    $matchedFileCount = 0
    $startedAt = Get-Date
    foreach ($root in $Roots) {
        if (Test-Path -LiteralPath $root) { $stack.Push($root) }
    }

    Write-Host ("  大文件阈值: {0}" -f (Format-Size $ThresholdBytes)) -ForegroundColor Cyan
    Write-Host ("  扫描范围: {0}" -f (($Roots | Where-Object { $_ }) -join '; ')) -ForegroundColor Cyan

    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        if (Test-SkipLargeFileDirectory -Path $dir) {
            $skippedDirCount++
            Write-Log ("大文件扫描跳过目录: {0}" -f $dir) 'WARN'
            continue
        }
        $scannedDirCount++
        Write-Progress -Activity '扫描 C盘大文件排行' -Status ("正在扫描: {0}" -f $dir)
        if (($scannedDirCount % 200) -eq 1) {
            $elapsed = New-TimeSpan -Start $startedAt -End (Get-Date)
            Write-Host ("  进度: 已扫描目录 {0}，已检查文件 {1}，已找到大文件 {2}，跳过目录 {3}，耗时 {4:mm\:ss}" -f $scannedDirCount, $scannedFileCount, $matchedFileCount, $skippedDirCount, $elapsed) -ForegroundColor Gray
            Write-Host ("  当前目录: {0}" -f $dir) -ForegroundColor DarkGray
        }
        try {
            $items = Get-ChildItem -LiteralPath $dir -Force -ErrorAction Stop
        } catch {
            $skippedDirCount++
            Write-Log ("大文件扫描无法枚举目录: {0} - {1}" -f $dir, $_.Exception.Message) 'WARN'
            continue
        }

        foreach ($item in $items) {
            try {
                if (Test-IsReparsePoint $item) {
                    Write-Log ("大文件扫描跳过重解析点: {0}" -f $item.FullName) 'WARN'
                    continue
                }
                if ($item.PSIsContainer) {
                    $stack.Push($item.FullName)
                } elseif ([long]$item.Length -ge $ThresholdBytes) {
                    $scannedFileCount++
                    $matchedFileCount++
                    Write-Host ("  发现大文件: {0}  {1}" -f (Format-Size ([long]$item.Length)), $item.FullName) -ForegroundColor Yellow
                    $rows += [pscustomobject]@{
                        SizeBytes = [long]$item.Length
                        Size = Format-Size ([long]$item.Length)
                        LastWriteTime = $item.LastWriteTime
                        Path = $item.FullName
                    }
                } else {
                    $scannedFileCount++
                }
            } catch {
                Write-Log ("大文件扫描项目失败: {0} - {1}" -f $item.FullName, $_.Exception.Message) 'WARN'
            }
        }
    }
    Write-Progress -Activity '扫描 C盘大文件排行' -Completed
    $totalElapsed = New-TimeSpan -Start $startedAt -End (Get-Date)
    Write-Host ("  扫描完成: 已扫描目录 {0}，已检查文件 {1}，已找到大文件 {2}，跳过目录 {3}，总耗时 {4:mm\:ss}" -f $scannedDirCount, $scannedFileCount, $matchedFileCount, $skippedDirCount, $totalElapsed) -ForegroundColor Cyan
    return $rows | Sort-Object SizeBytes -Descending | Select-Object -First $Top
}

function Show-LargeFileRows {
    param([object[]]$Rows)
    Write-Host ''
    Write-Host '序号    大小          修改时间              路径' -ForegroundColor Cyan
    $i = 1
    foreach ($row in $Rows) {
        $time = if ($row.LastWriteTime) { Get-Date $row.LastWriteTime -Format 'yyyy-MM-dd HH:mm' } else { '未知' }
        Write-Host ("{0,-7} {1,-13} {2,-19} {3}" -f $i, $row.Size, $time, $row.Path)
        $i++
    }
}

function Save-LargeFilesReport {
    param([object[]]$Rows)
    $lines = @()
    $lines += 'C盘大文件排行'
    $lines += ('生成时间: {0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    $lines += ''
    $lines += '序号    大小          修改时间              路径'
    $i = 1
    foreach ($row in $Rows) {
        $time = if ($row.LastWriteTime) { Get-Date $row.LastWriteTime -Format 'yyyy-MM-dd HH:mm' } else { '未知' }
        $lines += ("{0,-7} {1,-13} {2,-19} {3}" -f $i, $row.Size, $time, $row.Path)
        $i++
    }
    [void](Export-TableReport -Rows $Rows -BaseName 'large-files' -TextLines $lines)
}

function Invoke-LargeFileScan {
    param([Nullable[long]]$ThresholdBytes)
    if ($null -eq $ThresholdBytes) { $ThresholdBytes = Get-LargeFileThreshold }
    Write-Warn2 '大文件扫描默认不扫描 C:\Windows，且会跳过关键系统目录。可按 Ctrl+C 中断。'
    $rows = @(Find-LargeFiles -Roots (Get-LargeFileScanRoots) -ThresholdBytes ([long]$ThresholdBytes) -Top 100)
    $Script:LastLargeFiles = $rows
    Show-LargeFileRows -Rows $rows
    Save-LargeFilesReport -Rows $rows
}

function Get-InstalledApps {
    param([string]$Keyword)
    $paths = @(
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $apps = @()
    foreach ($path in $paths) {
        try {
            Get-ItemProperty -Path $path -ErrorAction SilentlyContinue | ForEach-Object {
                if (-not [string]::IsNullOrWhiteSpace($_.DisplayName)) {
                    $sizeBytes = $null
                    if ($_.EstimatedSize) { $sizeBytes = [long]$_.EstimatedSize * 1KB }
                    $app = [pscustomobject]@{
                        SizeBytes = $sizeBytes
                        EstimatedSize = if ($null -ne $sizeBytes) { Format-Size $sizeBytes } else { '未知' }
                        DisplayName = $_.DisplayName
                        DisplayVersion = $_.DisplayVersion
                        Publisher = $_.Publisher
                        InstallDate = $_.InstallDate
                        InstallLocation = $_.InstallLocation
                        UninstallString = $_.UninstallString
                        QuietUninstallString = $_.QuietUninstallString
                        RegistryPath = $_.PSPath
                    }
                    $include = $true
                    if (-not [string]::IsNullOrWhiteSpace($Keyword)) {
                        $haystack = @($app.DisplayName, $app.Publisher, $app.DisplayVersion, $app.InstallLocation) -join ' '
                        $include = ($haystack -match [regex]::Escape($Keyword))
                    }
                    if ($include) { $apps += $app }
                }
            }
        } catch {
            Write-Log ("读取软件列表失败: {0} - {1}" -f $path, $_.Exception.Message) 'WARN'
        }
    }

    return $apps |
        Sort-Object @{ Expression = { if ($null -eq $_.SizeBytes) { -1 } else { $_.SizeBytes } }; Descending = $true }, DisplayName |
        Select-Object -Unique
}

function Show-InstalledApps {
    param([object[]]$Apps)
    Write-Host ''
    Write-Host '序号    估算大小      软件名称                                版本             发布者' -ForegroundColor Cyan
    $i = 1
    foreach ($app in $Apps) {
        $name = if ($app.DisplayName.Length -gt 36) { $app.DisplayName.Substring(0, 33) + '...' } else { $app.DisplayName }
        $version = if ($app.DisplayVersion) { $app.DisplayVersion } else { '' }
        $publisher = if ($app.Publisher) { $app.Publisher } else { '' }
        if ($publisher.Length -gt 24) { $publisher = $publisher.Substring(0, 21) + '...' }
        Write-Host ("{0,-7} {1,-13} {2,-39} {3,-16} {4}" -f $i, $app.EstimatedSize, $name, $version, $publisher)
        $i++
    }
}

function Save-InstalledAppsReport {
    param([object[]]$Apps)
    $lines = @()
    $lines += '已安装软件列表'
    $lines += ('生成时间: {0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    $lines += ''
    $lines += '序号    估算大小      软件名称                                版本             发布者'
    $i = 1
    foreach ($app in $Apps) {
        $lines += ("{0,-7} {1,-13} {2,-39} {3,-16} {4}" -f $i, $app.EstimatedSize, $app.DisplayName, $app.DisplayVersion, $app.Publisher)
        $i++
    }
    [void](Export-TableReport -Rows $Apps -BaseName 'installed-apps' -TextLines $lines)
}

function Invoke-InstalledAppsScan {
    param([string]$Keyword)
    if ($null -eq $Keyword) {
        $Keyword = Read-UserInput '请输入过滤关键词（可直接回车显示全部，例如 Autodesk/Adobe/Microsoft/Python/Node/Game/CAD）'
    }
    $apps = @(Get-InstalledApps -Keyword $Keyword)
    $Script:LastInstalledApps = $apps
    Show-InstalledApps -Apps $apps
    Save-InstalledAppsReport -Apps $apps
}

function Parse-Selection {
    param(
        [string]$Text,
        [int]$Max
    )
    $result = New-Object System.Collections.Generic.List[int]
    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }
    foreach ($part in ($Text -split ',')) {
        $token = $part.Trim()
        if ($token -match '^(\d+)-(\d+)$') {
            $start = [int]$matches[1]
            $end = [int]$matches[2]
            if ($start -gt $end) { $tmp = $start; $start = $end; $end = $tmp }
            for ($i = $start; $i -le $end; $i++) {
                if ($i -ge 1 -and $i -le $Max -and -not $result.Contains($i)) { $result.Add($i) }
            }
        } elseif ($token -match '^\d+$') {
            $n = [int]$token
            if ($n -ge 1 -and $n -le $Max -and -not $result.Contains($n)) { $result.Add($n) }
        }
    }
    return $result.ToArray()
}

function Remove-FileToRecycleBin {
    param([string]$Path)
    try {
        Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop
        [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile(
            $Path,
            [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs,
            [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin
        )
        return $true
    } catch {
        Write-Log ("移动文件到回收站失败: {0} - {1}" -f $Path, $_.Exception.Message) 'WARN'
        return $false
    }
}

function Remove-DirectoryToRecycleBin {
    param([string]$Path)
    try {
        Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop
        [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory(
            $Path,
            [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs,
            [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin
        )
        return $true
    } catch {
        Write-Log ("移动文件夹到回收站失败: {0} - {1}" -f $Path, $_.Exception.Message) 'WARN'
        return $false
    }
}

function Invoke-InteractiveDeleteFile {
    if (-not $Script:LastLargeFiles -or $Script:LastLargeFiles.Count -eq 0) {
        Invoke-LargeFileScan -ThresholdBytes $null
    } else {
        Show-LargeFileRows -Rows $Script:LastLargeFiles
    }
    if (-not $Script:LastLargeFiles -or $Script:LastLargeFiles.Count -eq 0) {
        Write-Warn2 '没有可选择的大文件。'
        return
    }

    $inputText = Read-UserInput '请输入要删除的大文件序号（支持 3,5,8 或 10-15；回车取消）'
    $indexes = Parse-Selection -Text $inputText -Max $Script:LastLargeFiles.Count
    if ($indexes.Count -eq 0) { Write-Warn2 '未选择文件。'; return }

    foreach ($index in $indexes) {
        $file = $Script:LastLargeFiles[$index - 1]
        $safe = Test-SafeDeleteFile -Path $file.Path
        if (-not $safe.Safe) {
            Write-Warn2 ("跳过: {0}，原因: {1}" -f $file.Path, $safe.Reason)
            continue
        }
        $item = Get-Item -LiteralPath $safe.FullPath -Force -ErrorAction SilentlyContinue
        Write-Host ''
        Write-Host '即将删除文件:' -ForegroundColor Yellow
        Write-Host ("  完整路径: {0}" -f $safe.FullPath)
        Write-Host ("  大小:     {0}" -f (Format-Size ([long]$item.Length)))
        Write-Host ("  修改时间: {0}" -f (Get-Date $item.LastWriteTime -Format 'yyyy-MM-dd HH:mm:ss'))
        $confirm = Read-UserInput '必须输入 DELETE 才会删除'
        if ($confirm -cne 'DELETE') {
            Write-Warn2 '确认词不匹配，已跳过。'
            continue
        }
        if (Remove-FileToRecycleBin -Path $safe.FullPath) {
            $Script:DeletedCount++
            Write-Ok ("已移动到回收站: {0}" -f $safe.FullPath)
            Write-Log ("删除文件到回收站: {0}" -f $safe.FullPath)
        } else {
            if (Read-YesNo -Prompt '移动到回收站失败，是否永久删除该文件？' -DefaultNo $true) {
                $confirm2 = Read-UserInput '永久删除不可撤销，再次输入 DELETE'
                if ($confirm2 -cne 'DELETE') { Write-Warn2 '确认词不匹配，已跳过。'; continue }
                try {
                    Remove-Item -LiteralPath $safe.FullPath -Force -ErrorAction Stop
                    $Script:DeletedCount++
                    Write-Ok ("已永久删除文件: {0}" -f $safe.FullPath)
                    Write-Log ("永久删除文件: {0}" -f $safe.FullPath)
                } catch {
                    $Script:FailedCount++
                    Write-Err2 ("删除失败: {0}" -f $_.Exception.Message)
                }
            }
        }
    }
}

function Invoke-InteractiveDeleteFolder {
    if (-not [string]::IsNullOrWhiteSpace($FolderReport)) {
        $Script:LastFolderScan = @(Import-FolderScanReport -ReportPath $FolderReport)
    }

    if (-not $Script:LastFolderScan -or $Script:LastFolderScan.Count -eq 0) {
        Invoke-FolderSizeScan -Roots $null
    }

    if (-not $Script:LastFolderScan -or $Script:LastFolderScan.Count -eq 0) {
        Write-Warn2 '没有可选择的目录。'
        return
    }

    Show-FolderRows -Rows $Script:LastFolderScan
    $inputText = Read-UserInput '请输入要删除的文件夹序号（支持 3,5,8 或 10-15；回车取消）'
    $indexes = Parse-Selection -Text $inputText -Max $Script:LastFolderScan.Count
    if ($indexes.Count -eq 0) { Write-Warn2 '未选择文件夹。'; return }

    foreach ($index in $indexes) {
        $folder = $Script:LastFolderScan[$index - 1]
        $advice = Get-FolderDeleteAdvice -Path $folder.Path
        if ($folder.Risk) { $advice.Risk = $folder.Risk }
        if ($folder.Action) { $advice.Action = $folder.Action }
        if ($folder.Reason) { $advice.Reason = $folder.Reason }

        if ($advice.Risk -eq '禁止删除' -or -not $advice.AllowDelete) {
            Write-Warn2 ("禁止删除: {0}" -f $folder.Path)
            Write-Warn2 ("原因: {0}" -f $advice.Reason)
            continue
        }

        $safe = Test-SafeDeletePath -Path $folder.Path
        if (-not $safe.Safe) {
            Write-Warn2 ("跳过: {0}，原因: {1}" -f $folder.Path, $safe.Reason)
            continue
        }

        $stats = Get-FolderStats -Path $safe.FullPath
        $item = Get-Item -LiteralPath $safe.FullPath -Force -ErrorAction SilentlyContinue
        Write-Host ''
        Write-Host '即将删除文件夹:' -ForegroundColor Yellow
        Write-Host ("  风险等级:   {0}" -f $advice.Risk) -ForegroundColor Yellow
        Write-Host ("  建议动作:   {0}" -f $advice.Action)
        Write-Host ("  判断原因:   {0}" -f $advice.Reason)
        if ($safe.Risk -eq 'High') {
            Write-Host '高风险提示: 该目录位于用户目录、AppData 或 ProgramData 下，可能包含个人文件或软件配置。' -ForegroundColor Red
        }
        if ($advice.Risk -eq '中风险') {
            Write-Host '中风险提示: 该目录可能包含软件配置、数据库、授权或运行数据。建议优先卸载软件或打开查看。' -ForegroundColor Red
            $riskConfirm = Read-UserInput '如仍要继续，必须先输入 RISK'
            if ($riskConfirm -cne 'RISK') {
                Write-Warn2 '未输入 RISK，已跳过。'
                continue
            }
        }
        Write-Host ("  完整路径:   {0}" -f $safe.FullPath)
        Write-Host ("  预计大小:   {0}" -f (Format-Size ([long]$stats.Size)))
        Write-Host ("  文件数量:   {0}" -f $stats.FileCount)
        $statsTime = if ($stats.LastWriteTime) { Get-Date $stats.LastWriteTime -Format 'yyyy-MM-dd HH:mm:ss' } else { '未知' }
        $itemTime = if ($item) { Get-Date $item.LastWriteTime -Format 'yyyy-MM-dd HH:mm:ss' } else { '未知' }
        Write-Host ("  最近修改:   {0}" -f $statsTime)
        Write-Host ("  目录修改:   {0}" -f $itemTime)
        $confirm = Read-UserInput '必须输入 DELETE 才会继续'
        if ($confirm -cne 'DELETE') {
            Write-Warn2 '确认词不匹配，已跳过。'
            continue
        }

        if (Remove-DirectoryToRecycleBin -Path $safe.FullPath) {
            $Script:DeletedCount++
            Write-Ok ("已移动到回收站: {0}" -f $safe.FullPath)
            Write-Log ("删除文件夹到回收站: {0}" -f $safe.FullPath)
            $reportToUpdate = if (-not [string]::IsNullOrWhiteSpace($FolderReport)) { $FolderReport } else { $Script:LastFolderReport }
            Update-FolderReportAfterDelete -DeletedPath $safe.FullPath -ReportPath $reportToUpdate
        } else {
            if (Read-YesNo -Prompt '移动到回收站失败，是否永久删除该文件夹？' -DefaultNo $true) {
                $confirm2 = Read-UserInput '永久删除不可撤销，再次输入 DELETE'
                if ($confirm2 -cne 'DELETE') { Write-Warn2 '确认词不匹配，已跳过。'; continue }
                $safeAgain = Test-SafeDeletePath -Path $safe.FullPath
                if (-not $safeAgain.Safe) {
                    Write-Warn2 ("最终安全检查未通过: {0}" -f $safeAgain.Reason)
                    continue
                }
                try {
                    Remove-Item -LiteralPath $safeAgain.FullPath -Recurse -Force -ErrorAction Stop
                    $Script:DeletedCount++
                    Write-Ok ("已永久删除文件夹: {0}" -f $safeAgain.FullPath)
                    Write-Log ("永久删除文件夹: {0}" -f $safeAgain.FullPath)
                    $reportToUpdate = if (-not [string]::IsNullOrWhiteSpace($FolderReport)) { $FolderReport } else { $Script:LastFolderReport }
                    Update-FolderReportAfterDelete -DeletedPath $safeAgain.FullPath -ReportPath $reportToUpdate
                } catch {
                    $Script:FailedCount++
                    Write-Err2 ("删除失败: {0}" -f $_.Exception.Message)
                }
            }
        }
    }
}

function Split-CommandLine {
    param([string]$CommandLine)
    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return $null }
    $text = $CommandLine.Trim()
    if ($text.StartsWith('"')) {
        $end = $text.IndexOf('"', 1)
        if ($end -gt 1) {
            return [pscustomobject]@{ File = $text.Substring(1, $end - 1); Args = $text.Substring($end + 1).Trim() }
        }
    }
    $firstSpace = $text.IndexOf(' ')
    if ($firstSpace -lt 0) { return [pscustomobject]@{ File = $text; Args = '' } }
    return [pscustomobject]@{ File = $text.Substring(0, $firstSpace); Args = $text.Substring($firstSpace + 1).Trim() }
}

function Convert-MsiUninstallCommand {
    param([string]$CommandLine)
    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return $CommandLine }
    if ($CommandLine -match '\{[0-9A-Fa-f-]{36}\}') {
        $guid = $matches[0]
        return ("msiexec.exe /x {0}" -f $guid)
    }
    return $CommandLine
}

function Start-UninstallCommand {
    param([string]$CommandLine)
    $cmd = Convert-MsiUninstallCommand -CommandLine $CommandLine
    $parsed = Split-CommandLine -CommandLine $cmd
    if (-not $parsed) { throw '卸载命令为空' }
    Write-Log ("执行卸载命令: {0} {1}" -f $parsed.File, $parsed.Args)
    Start-Process -FilePath $parsed.File -ArgumentList $parsed.Args -Wait
}

function Invoke-InteractiveUninstall {
    Invoke-InstalledAppsScan -Keyword ''
    if (-not $Script:LastInstalledApps -or $Script:LastInstalledApps.Count -eq 0) {
        Write-Warn2 '未找到可卸载软件。'
        return
    }

    $inputText = Read-UserInput '请输入要卸载的软件序号（支持 3,5,8 或 10-15；回车取消）'
    $indexes = Parse-Selection -Text $inputText -Max $Script:LastInstalledApps.Count
    if ($indexes.Count -eq 0) { Write-Warn2 '未选择软件。'; return }

    foreach ($index in $indexes) {
        $app = $Script:LastInstalledApps[$index - 1]
        Write-Host ''
        Write-Host '软件卸载确认:' -ForegroundColor Yellow
        Write-Host ("  软件名称:   {0}" -f $app.DisplayName)
        Write-Host ("  发布者:     {0}" -f $app.Publisher)
        Write-Host ("  版本:       {0}" -f $app.DisplayVersion)
        Write-Host ("  估算大小:   {0}" -f $app.EstimatedSize)
        Write-Host ("  安装位置:   {0}" -f $app.InstallLocation)
        Write-Host ("  普通卸载:   {0}" -f $app.UninstallString)
        Write-Host ("  静默卸载:   {0}" -f $app.QuietUninstallString)

        if ([string]::IsNullOrWhiteSpace($app.UninstallString) -and [string]::IsNullOrWhiteSpace($app.QuietUninstallString)) {
            Write-Warn2 '该软件没有可用卸载命令，已跳过。'
            continue
        }

        if (-not (Read-YesNo -Prompt '输入 Y 进入卸载，输入 N 跳过' -DefaultNo $true)) {
            Write-Warn2 '已跳过。'
            continue
        }

        $command = $app.UninstallString
        if (-not [string]::IsNullOrWhiteSpace($app.QuietUninstallString)) {
            if (Read-YesNo -Prompt '检测到静默卸载命令，是否使用静默卸载？默认使用普通卸载' -DefaultNo $true) {
                $command = $app.QuietUninstallString
            }
        }
        if ([string]::IsNullOrWhiteSpace($command)) { $command = $app.QuietUninstallString }

        try {
            Start-UninstallCommand -CommandLine $command
            Write-Ok ("卸载命令已执行: {0}" -f $app.DisplayName)
            Write-Warn2 '卸载完成后系统或软件可能需要重启。'
            Write-Log ("卸载命令执行完成: {0}" -f $app.DisplayName)
        } catch {
            Write-Err2 ("卸载命令执行失败: {0}" -f $_.Exception.Message)
        }
    }
}

function ConvertTo-HtmlTable {
    param(
        [object[]]$Rows,
        [string[]]$Columns
    )
    $html = '<table><thead><tr>'
    foreach ($col in $Columns) { $html += "<th>$([System.Web.HttpUtility]::HtmlEncode($col))</th>" }
    $html += '</tr></thead><tbody>'
    foreach ($row in $Rows) {
        $html += '<tr>'
        foreach ($col in $Columns) {
            $value = $row.$col
            $html += "<td>$([System.Web.HttpUtility]::HtmlEncode([string]$value))</td>"
        }
        $html += '</tr>'
    }
    $html += '</tbody></table>'
    return $html
}

function Invoke-FullReport {
    Write-Warn2 '完整报告会执行目录、大文件和软件扫描，可能耗时较长。可按 Ctrl+C 中断。'
    $timestamp = Get-Timestamp
    $txt = Join-Path $Script:ReportDir ("cdrive-report-{0}.txt" -f $timestamp)
    $html = Join-Path $Script:ReportDir ("cdrive-report-{0}.html" -f $timestamp)

    $drive = Get-CDriveInfo
    $summaryPaths = @(
        [pscustomobject]@{ Name = '当前用户目录'; Path = $env:USERPROFILE },
        [pscustomobject]@{ Name = 'AppData\Local'; Path = $env:LOCALAPPDATA },
        [pscustomobject]@{ Name = 'AppData\Roaming'; Path = $env:APPDATA },
        [pscustomobject]@{ Name = 'Program Files'; Path = 'C:\Program Files' },
        [pscustomobject]@{ Name = 'Program Files (x86)'; Path = 'C:\Program Files (x86)' },
        [pscustomobject]@{ Name = 'ProgramData'; Path = 'C:\ProgramData' },
        [pscustomobject]@{ Name = 'Windows\Temp'; Path = 'C:\Windows\Temp' },
        [pscustomobject]@{ Name = '用户 Temp'; Path = $env:TEMP },
        [pscustomobject]@{ Name = 'SoftwareDistribution\Download'; Path = 'C:\Windows\SoftwareDistribution\Download' }
    )
    $summary = @()
    foreach ($entry in $summaryPaths) {
        Write-Info ("报告统计: {0}" -f $entry.Name)
        $size = if (Test-Path -LiteralPath $entry.Path) { Get-FolderSize -Path $entry.Path } else { 0L }
        $summary += [pscustomobject]@{ 名称 = $entry.Name; 大小 = Format-Size $size; 路径 = $entry.Path }
    }

    $folders = @(Get-ChildFolderSizeRows -Roots (Get-DefaultFolderScanRoots) -Top 50)
    $files = @(Find-LargeFiles -Roots (Get-LargeFileScanRoots) -ThresholdBytes 500MB -Top 100)
    $apps = @(Get-InstalledApps -Keyword '')

    $lines = @()
    $lines += 'C盘完整空间分析报告'
    $lines += ('生成时间: {0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    $lines += ''
    $lines += ('C盘总容量: {0}' -f (Format-Size $drive.Size))
    $lines += ('C盘已用容量: {0}' -f (Format-Size $drive.Used))
    $lines += ('C盘剩余容量: {0}' -f (Format-Size $drive.Free))
    $lines += ''
    $lines += '关键目录大小:'
    foreach ($row in $summary) { $lines += ("  {0,-32} {1,-12} {2}" -f $row.名称, $row.大小, $row.路径) }
    $lines += ''
    $lines += '最大的 50 个目录:'
    $i = 1
    foreach ($row in $folders) { $lines += ("  {0,-5} {1,-12} {2}" -f $i, $row.Size, $row.Path); $i++ }
    $lines += ''
    $lines += '最大的 100 个文件:'
    $i = 1
    foreach ($row in $files) { $lines += ("  {0,-5} {1,-12} {2}  {3}" -f $i, $row.Size, (Get-Date $row.LastWriteTime -Format 'yyyy-MM-dd HH:mm'), $row.Path); $i++ }
    $lines += ''
    $lines += '已安装软件列表:'
    $i = 1
    foreach ($app in $apps) { $lines += ("  {0,-5} {1,-12} {2}  {3}" -f $i, $app.EstimatedSize, $app.DisplayName, $app.Publisher); $i++ }
    $lines += ''
    $lines += '初步清理建议:'
    $lines += '  1. 优先查看大文件排行，确认不需要后再手动删除。'
    $lines += '  2. 对不再使用的大型软件，优先走交互式卸载。'
    $lines += '  3. AppData 和 ProgramData 可能包含软件配置，不确定用途不要删除。'
    $lines += '  4. 最后运行常规安全清理释放缓存。'

    try {
        $lines | Set-Content -LiteralPath $txt -Encoding UTF8 -ErrorAction Stop
        Add-Type -AssemblyName System.Web -ErrorAction SilentlyContinue
        $style = 'body{font-family:Segoe UI,Microsoft YaHei,sans-serif;margin:24px;color:#1f2933}table{border-collapse:collapse;width:100%;margin:12px 0 28px}th,td{border:1px solid #d0d7de;padding:6px 8px;text-align:left}th{background:#eef3f8}h1,h2{color:#0f4c81}.warn{background:#fff4d6;padding:10px;border-left:4px solid #d19a00}'
        $htmlLines = @()
        $htmlLines += '<!doctype html><html><head><meta charset="utf-8"><title>C盘完整空间分析报告</title>'
        $htmlLines += "<style>$style</style></head><body>"
        $htmlLines += '<h1>C盘完整空间分析报告</h1>'
        $htmlLines += ("<p>生成时间: {0}</p>" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
        $htmlLines += '<h2>C盘容量</h2>'
        $htmlLines += '<table><tr><th>总容量</th><th>已用容量</th><th>剩余容量</th></tr>'
        $htmlLines += ("<tr><td>{0}</td><td>{1}</td><td>{2}</td></tr></table>" -f (Format-Size $drive.Size), (Format-Size $drive.Used), (Format-Size $drive.Free))
        $htmlLines += '<h2>关键目录大小</h2>'
        $htmlLines += (ConvertTo-HtmlTable -Rows $summary -Columns @('名称','大小','路径'))
        $htmlLines += '<h2>最大的 50 个目录</h2>'
        $htmlLines += (ConvertTo-HtmlTable -Rows $folders -Columns @('Size','Risk','Action','Reason','FileCount','LastWriteTime','Path'))
        $htmlLines += '<h2>最大的 100 个文件</h2>'
        $htmlLines += (ConvertTo-HtmlTable -Rows $files -Columns @('Size','LastWriteTime','Path'))
        $htmlLines += '<h2>已安装软件列表</h2>'
        $htmlLines += (ConvertTo-HtmlTable -Rows $apps -Columns @('EstimatedSize','DisplayName','DisplayVersion','Publisher','InstallLocation'))
        $htmlLines += '<h2>初步清理建议</h2><div class="warn">先卸载不用的软件，再手动删除确认不需要的大文件或文件夹；不确定用途的 AppData/ProgramData 内容不要删除。</div>'
        $htmlLines += '</body></html>'
        $htmlLines | Set-Content -LiteralPath $html -Encoding UTF8 -ErrorAction Stop
        Write-Ok ("完整 TXT 报告已保存: {0}" -f $txt)
        Write-Ok ("完整 HTML 报告已保存: {0}" -f $html)
        Write-Log ("完整报告已生成: {0}; {1}" -f $txt, $html)
    } catch {
        Write-Err2 ("生成完整报告失败: {0}" -f $_.Exception.Message)
    }
}

function Invoke-SystemCleanupEntry {
    while ($true) {
        Write-Host ''
        Write-Host '========== 系统清理入口 ==========' -ForegroundColor Cyan
        Write-Host '1. 打开 Windows 设置里的应用卸载页面'
        Write-Host '2. 打开 Windows 存储设置'
        Write-Host '3. 打开磁盘清理 cleanmgr'
        Write-Host '4. 打开临时文件设置页面'
        Write-Host '5. 打开系统还原点设置页面'
        Write-Host '0. 返回主菜单'
        $choice = Read-MenuChoice -Prompt '请输入选项 (0-5)' -Allowed @('0','1','2','3','4','5')
        try {
            switch ($choice) {
                '1' { Start-Process 'ms-settings:appsfeatures' }
                '2' { Start-Process 'ms-settings:storagesense' }
                '3' { Start-Process 'cleanmgr.exe' }
                '4' { Start-Process 'ms-settings:storagesense' }
                '5' { Start-Process 'SystemPropertiesProtection.exe' }
                '0' { return }
            }
            Write-Log ("打开系统入口: {0}" -f $choice)
        } catch {
            Write-Err2 ("打开系统入口失败: {0}" -f $_.Exception.Message)
        }
    }
}

function Show-MainMenu {
    Write-Host ''
    Write-Host '========================================' -ForegroundColor Cyan
    Write-Host 'C盘深度空间分析与清理工具' -ForegroundColor Cyan
    Write-Host '========================================' -ForegroundColor Cyan
    Write-Host '1. 常规安全清理'
    Write-Host '2. 扫描 C盘目录占用排行'
    Write-Host '3. 扫描 C盘大文件排行'
    Write-Host '4. 扫描已安装软件列表'
    Write-Host '5. 交互式删除指定文件夹'
    Write-Host '6. 交互式删除指定大文件'
    Write-Host '7. 交互式卸载指定软件'
    Write-Host '8. 生成完整空间分析报告'
    Write-Host '9. 打开系统清理入口'
    Write-Host '0. 退出'
    Write-Host '========================================' -ForegroundColor Cyan
}

function Invoke-Menu {
    while ($true) {
        Show-MainMenu
        $choice = Read-MenuChoice -Prompt '请输入选项 (0-9)' -Allowed @('0','1','2','3','4','5','6','7','8','9')
        try {
            switch ($choice) {
                '1' { Invoke-SafeClean; Pause-IfInteractive }
                '2' { Invoke-FolderSizeScan -Roots $null; Pause-IfInteractive }
                '3' { Invoke-LargeFileScan -ThresholdBytes $null; Pause-IfInteractive }
                '4' { Invoke-InstalledAppsScan -Keyword $null; Pause-IfInteractive }
                '5' { Invoke-InteractiveDeleteFolder; Pause-IfInteractive }
                '6' { Invoke-InteractiveDeleteFile; Pause-IfInteractive }
                '7' { Invoke-InteractiveUninstall; Pause-IfInteractive }
                '8' { Invoke-FullReport; Pause-IfInteractive }
                '9' { Invoke-SystemCleanupEntry }
                '0' { Write-Ok '已退出。'; return }
            }
        } catch {
            Write-Err2 ("操作失败: {0}" -f $_.Exception.Message)
            Pause-IfInteractive
        }
    }
}

function Main {
    $savedConsoleOut = $null
    $savedPSOut = $null
    try { $savedConsoleOut = [Console]::OutputEncoding } catch { }
    try { $savedPSOut = $OutputEncoding } catch { }
    try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
    try { $OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

    try {
        Initialize-Environment
        Write-Host ''
        Write-Host 'C盘深度空间分析与清理工具 (Windows PowerShell 5.1+)' -ForegroundColor Green
        Write-Host ("日志文件: {0}" -f $Script:LogFile) -ForegroundColor Gray
        Write-Host ("报告目录: {0}" -f $Script:ReportDir) -ForegroundColor Gray
        Write-Warn2 '深度删除和卸载不会自动执行，必须选择序号并完成二次确认。'
        Write-Warn2 '长时间扫描时可按 Ctrl+C 中断。'

        if (-not (Test-IsAdmin)) {
            Write-Warn2 '当前非管理员权限，部分系统目录或软件信息可能无法访问。建议通过 bat 提权运行。'
        } else {
            Write-Host '已以管理员权限运行。' -ForegroundColor Gray
        }

        switch ($Mode) {
            'SafeClean' { Invoke-SafeClean }
            'FolderScan' { Invoke-FolderSizeScan -Roots $null }
            'LargeFileScan' { Invoke-LargeFileScan -ThresholdBytes 500MB }
            'AppsScan' { Invoke-InstalledAppsScan -Keyword '' }
            'Report' { Invoke-FullReport }
            'DeleteFolder' { Invoke-InteractiveDeleteFolder }
            'DeleteFile' { Invoke-InteractiveDeleteFile }
            'Uninstall' { Invoke-InteractiveUninstall }
            'System' { Invoke-SystemCleanupEntry }
            default { Invoke-Menu }
        }
    } catch {
        Write-Err2 ("程序异常: {0}" -f $_.Exception.Message)
    } finally {
        Write-Log ("=== 程序结束，删除 {0}，跳过 {1}，失败 {2}，错误 {3} ===" -f $Script:DeletedCount, $Script:SkippedCount, $Script:FailedCount, $Script:ErrorCount)
        if ($savedConsoleOut) { try { [Console]::OutputEncoding = $savedConsoleOut } catch { } }
        if ($savedPSOut) { try { $OutputEncoding = $savedPSOut } catch { } }
    }
}

if (-not $env:CLEAN_CDRIVE_NO_MAIN) {
    Main
}
