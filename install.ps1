param(
    [string]$AppsPath = '',
    [string]$RepoOwner = 'SthNoWork',
    [string]$RepoName = 'win-setup',
    [string]$Branch = 'main',
    [string[]]$Categories = @(),
    [switch]$Upgrade,
    [string]$DotfilesRepo = '',
    [string]$LudusaviBackupPath = '',
    [switch]$SkipTasks,
    [switch]$SkipChezmoiTask,
    [switch]$SkipLudusaviTask,
    [switch]$CreateDotfilesRepo,
    [string]$NewDotfilesRepoName = '',
    [switch]$WinUtil,
    [switch]$NoGui,
    [switch]$Unattended,
    [string]$ProfilePath = ''
)

$ErrorActionPreference = 'Stop'
$ScriptVersion = '1.3.0'

function Test-IsAdministrator {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($id)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Get-RemoteScriptVersion {
    param(
        [string]$Owner = 'SthNoWork',
        [string]$Name = 'win-setup',
        [string]$BranchName = 'main'
    )
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $url = "https://raw.githubusercontent.com/$Owner/$Name/$BranchName/install.ps1"
        $req = [System.Net.WebRequest]::Create($url)
        $req.Timeout = 4000
        $resp = $req.GetResponse()
        try {
            $stream = $resp.GetResponseStream()
            $reader = New-Object System.IO.StreamReader($stream)
            $buf = New-Object char[] 2048
            $readCount = $reader.Read($buf, 0, 2048)
            $head = New-Object string ($buf, 0, $readCount)
            if ($head -match "\`$ScriptVersion\s*=\s*'([^']+)'") {
                return $Matches[1]
            }
        } finally {
            $resp.Close()
        }
    } catch {
        return ''
    }
    return ''
}

function Get-AppsConfig {
    param(
        [string]$CustomPath,
        [string]$Owner,
        [string]$Name,
        [string]$BranchName,
        [string]$ScriptDir
    )

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    $rawContent = $null
    $sourceLabel = ''

    if (-not [string]::IsNullOrWhiteSpace($CustomPath)) {
        if ($CustomPath -match '^https?://') {
            $rawContent = Invoke-RestMethod -Uri $CustomPath -UseBasicParsing
            $sourceLabel = "Remote: $CustomPath"
        } elseif (Test-Path -LiteralPath $CustomPath) {
            $rawContent = Get-Content -LiteralPath $CustomPath -Raw -Encoding UTF8
            $sourceLabel = "Local: $CustomPath"
        } else {
            throw "AppsPath not found: $CustomPath"
        }
    } elseif (-not [string]::IsNullOrWhiteSpace($ScriptDir) -and (Test-Path -LiteralPath (Join-Path $ScriptDir 'apps.json'))) {
        $localFile = Join-Path $ScriptDir 'apps.json'
        $rawContent = Get-Content -LiteralPath $localFile -Raw -Encoding UTF8
        $sourceLabel = 'Local: apps.json'
    } elseif (Test-Path -LiteralPath (Join-Path (Get-Location).Path 'apps.json')) {
        $localFile = Join-Path (Get-Location).Path 'apps.json'
        $rawContent = Get-Content -LiteralPath $localFile -Raw -Encoding UTF8
        $sourceLabel = 'Local: apps.json'
    } else {
        $rawUrl = "https://raw.githubusercontent.com/$Owner/$Name/$BranchName/apps.json"
        $rawContent = Invoke-RestMethod -Uri $rawUrl -UseBasicParsing
        $sourceLabel = "Remote: $Owner/$Name@$BranchName"
    }

    if ($rawContent -is [string]) {
        $parsed = $rawContent | ConvertFrom-Json
    } else {
        $parsed = $rawContent
    }

    if ($null -eq $parsed -or $null -eq $parsed.categories) {
        throw 'Invalid apps.json format: missing "categories" object.'
    }

    return @($parsed, $sourceLabel)
}

function Update-SessionPath {
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $combined = @($machinePath, $userPath) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    $env:PATH = ($combined -join ';')
}

function Resolve-ExecutablePath {
    param([string]$CommandName)

    $cmd = Get-Command $CommandName -ErrorAction SilentlyContinue
    if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) {
        return $cmd.Source
    }

    $candidates = @(
        (Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Links\$CommandName.exe"),
        (Join-Path $env:ProgramFiles "$CommandName\$CommandName.exe")
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) {
            return $candidate
        }
    }
    return $null
}

function Get-TotalNetworkBytesReceived {
    $total = [int64]0
    try {
        $nics = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()
        foreach ($nic in $nics) {
            if ($nic.OperationalStatus -eq [System.Net.NetworkInformation.OperationalStatus]::Up -and
                $nic.NetworkInterfaceType -ne [System.Net.NetworkInformation.NetworkInterfaceType]::Loopback) {
                try {
                    $stats = $nic.GetIPv4Statistics()
                    if ($null -ne $stats) {
                        $total += [int64]$stats.BytesReceived
                    }
                } catch {}
            }
        }
    } catch {
        return [int64]0
    }
    return $total
}

function Format-ByteRate {
    param([double]$BytesPerSec)

    if ($BytesPerSec -le 0) {
        return '0 KB/s'
    }
    $kbps = $BytesPerSec / 1024.0
    if ($kbps -lt 1024.0) {
        return ('{0:N0} KB/s' -f $kbps)
    }
    $mbps = $kbps / 1024.0
    return ('{0:N1} MB/s' -f $mbps)
}

function Test-InternetAvailable {
    param([int]$TimeoutMs = 2500)

    $endpoints = @(
        @{ Host = '1.1.1.1'; Port = 443 },
        @{ Host = 'winget.azureedge.net'; Port = 443 }
    )
    foreach ($ep in $endpoints) {
        $client = $null
        try {
            $client = New-Object System.Net.Sockets.TcpClient
            $iar = $client.BeginConnect($ep.Host, $ep.Port, $null, $null)
            $ok = $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)
            if ($ok -and $client.Connected) {
                $client.EndConnect($iar)
                return $true
            }
        } catch {
        } finally {
            if ($null -ne $client) {
                try { $client.Close() } catch {}
                try { $client.Dispose() } catch {}
            }
        }
    }
    return $false
}

function Format-ProcessArguments {
    param([string[]]$ArgsList)

    $quoted = New-Object System.Collections.Generic.List[string]
    foreach ($arg in $ArgsList) {
        if ($null -eq $arg) { continue }
        $s = [string]$arg
        if ($s -eq '') {
            $quoted.Add('""')
        } elseif ($s -match '[\s"]') {
            $escaped = $s -replace '(\\*)"', '$1$1\"'
            $escaped = $escaped -replace '(\\+)$', '$1$1'
            $quoted.Add('"' + $escaped + '"')
        } else {
            $quoted.Add($s)
        }
    }
    return ($quoted -join ' ')
}

function Invoke-WingetStreaming {
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [scriptblock]$OnLine = {},
        [scriptblock]$OnPhase = {},
        [scriptblock]$OnAppProgress = {},
        [scriptblock]$CancelCheck = { $false },
        [scriptblock]$RetryCheck = { $false }
    )

    $wingetExe = Resolve-ExecutablePath -CommandName 'winget'
    if ($null -eq $wingetExe) {
        $wingetExe = 'winget.exe'
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $wingetExe
    $psi.Arguments = Format-ProcessArguments -ArgsList $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()

    $collected = New-Object System.Collections.Generic.List[string]
    $cancelled = $false
    $retryReq = $false
    $outSb = New-Object System.Text.StringBuilder
    $charBuf = New-Object char[] 512

    $outTask = $proc.StandardOutput.ReadAsync($charBuf, 0, $charBuf.Length)
    $errTask = $proc.StandardError.ReadLineAsync()

    $toKb = {
        param([double]$val, [string]$unit)
        switch ($unit.ToUpperInvariant()) {
            'GB' { return $val * 1024.0 * 1024.0 }
            'MB' { return $val * 1024.0 }
            default { return $val }
        }
    }

    $handleSegment = {
        param([string]$rawSeg, [bool]$isErr)
        if ($null -eq $rawSeg) { return }
        $clean = $rawSeg.Trim()
        if ([string]::IsNullOrWhiteSpace($clean)) { return }
        if ($clean -match '^[\s\\\|/\-\r\u2588\u2592\u2591]+$') { return }

        $isProgressBar = $false

        if ($clean -match '(?i)(\d+(?:\.\d+)?)\s*(KB|MB|GB)\s*/\s*(\d+(?:\.\d+)?)\s*(KB|MB|GB)') {
            $curVal = [double]$Matches[1]
            $curUnit = $Matches[2]
            $totVal = [double]$Matches[3]
            $totUnit = $Matches[4]
            $curKb = & $toKb $curVal $curUnit
            $totKb = & $toKb $totVal $totUnit
            $pct = if ($totKb -gt 0) { [Math]::Min(100, [Math]::Max(0, [int](($curKb / $totKb) * 100))) } else { 0 }
            & $OnPhase 'Downloading'
            & $OnAppProgress $pct "$curVal $curUnit / $totVal $totUnit ($pct%)" $false
            $isProgressBar = $true
        } elseif ($clean -match '(?<!\d)(\d{1,3})\s*%') {
            $pct = [Math]::Min(100, [Math]::Max(0, [int]$Matches[1]))
            & $OnAppProgress $pct "$pct%" $false
            $isProgressBar = $true
        } elseif ($clean -match '(?i)Downloading') {
            & $OnPhase 'Downloading'
            & $OnAppProgress 0 'Downloading...' $true
        } elseif ($clean -match '(?i)hash|Verifying') {
            & $OnPhase 'Verifying'
            & $OnAppProgress 0 'Verifying installer hash...' $true
        } elseif ($clean -match '(?i)Extract|Unpack') {
            & $OnPhase 'Extracting'
            & $OnAppProgress 0 'Extracting files...' $true
        } elseif ($clean -match '(?i)Starting package install|Installing') {
            & $OnPhase 'Installing'
            & $OnAppProgress 0 'Running installer...' $true
        }

        if (-not $isProgressBar) {
            $collected.Add($clean)
            & $OnLine $clean
        }
    }

    try {
        while ((-not $proc.HasExited) -or ($null -ne $outTask) -or ($null -ne $errTask)) {
            if (& $CancelCheck) {
                $cancelled = $true
                try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
                break
            }
            if (& $RetryCheck) {
                $retryReq = $true
                try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
                break
            }

            $didWork = $false
            if ($null -ne $outTask -and $outTask.IsCompleted) {
                $didWork = $true
                $count = 0
                try { $count = $outTask.Result } catch { $count = 0 }
                if ($count -le 0) {
                    if ($outSb.Length -gt 0) {
                        & $handleSegment $outSb.ToString() $false
                        [void]$outSb.Clear()
                    }
                    $outTask = $null
                } else {
                    for ($idx = 0; $idx -lt $count; $idx++) {
                        $ch = $charBuf[$idx]
                        if ($ch -eq "`r" -or $ch -eq "`n") {
                            if ($outSb.Length -gt 0) {
                                & $handleSegment $outSb.ToString() $false
                                [void]$outSb.Clear()
                            }
                        } else {
                            [void]$outSb.Append($ch)
                        }
                    }
                    $outTask = $proc.StandardOutput.ReadAsync($charBuf, 0, $charBuf.Length)
                }
            }

            if ($null -ne $errTask -and $errTask.IsCompleted) {
                $didWork = $true
                $line = $null
                try { $line = $errTask.Result } catch {}
                if ($null -eq $line) {
                    $errTask = $null
                } else {
                    & $handleSegment $line $true
                    $errTask = $proc.StandardError.ReadLineAsync()
                }
            }

            if (-not $didWork) {
                Start-Sleep -Milliseconds 35
            }
        }

        if (-not $cancelled -and -not $retryReq) {
            $proc.WaitForExit()
        }
    } finally {
        $exitCode = if ($cancelled -or $retryReq) { -1 } else { $proc.ExitCode }
        try { $proc.Dispose() } catch {}
    }

    return [PSCustomObject]@{
        ExitCode       = $exitCode
        Output         = ($collected -join "`n")
        Cancelled      = $cancelled
        RetryRequested = $retryReq
    }
}

function ConvertTo-PortablePath {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return ''
    }
    $trimmed = $Path.Trim()
    $userProfile = $env:USERPROFILE
    if (-not [string]::IsNullOrWhiteSpace($userProfile)) {
        if ($trimmed.Equals($userProfile, [System.StringComparison]::OrdinalIgnoreCase)) {
            return '%USERPROFILE%'
        }
        $prefix = $userProfile.TrimEnd('\') + '\'
        if ($trimmed.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            return '%USERPROFILE%\' + $trimmed.Substring($prefix.Length)
        }
    }
    return $trimmed
}

function Expand-PortablePath {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return ''
    }
    return [Environment]::ExpandEnvironmentVariables($Path.Trim())
}

function Remove-GitUrlCredentials {
    param([string]$Url)

    if ([string]::IsNullOrWhiteSpace($Url)) {
        return ''
    }
    return ($Url.Trim() -replace '^(https?://)[^/@\s]+@', '$1')
}

function Get-CloudSyncRoot {
    $candidates = @(
        @{ Name = 'OneDrive'; Path = $env:OneDrive },
        @{ Name = 'OneDrive'; Path = $env:OneDriveConsumer },
        @{ Name = 'OneDrive'; Path = $env:OneDriveCommercial },
        @{ Name = 'OneDrive'; Path = (Join-Path $env:USERPROFILE 'OneDrive') },
        @{ Name = 'Google Drive'; Path = (Join-Path $env:USERPROFILE 'Google Drive') },
        @{ Name = 'Dropbox'; Path = (Join-Path $env:USERPROFILE 'Dropbox') }
    )
    foreach ($c in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($c.Path) -and (Test-Path -LiteralPath $c.Path)) {
            return [PSCustomObject]@{
                Name = $c.Name
                Path = $c.Path
            }
        }
    }
    return $null
}

function Get-LudusaviConfigPath {
    $cfgPath = Join-Path $env:APPDATA 'ludusavi\config.yaml'
    if (-not (Test-Path -LiteralPath $cfgPath)) {
        return ''
    }
    try {
        $lines = Get-Content -LiteralPath $cfgPath -Encoding UTF8
        $inBackup = $false
        foreach ($line in $lines) {
            if ($line -match '^backup:\s*$') {
                $inBackup = $true
                continue
            }
            if ($inBackup -and $line -match '^\S') {
                break
            }
            if ($inBackup -and $line -match '^\s+path:\s*(.+?)\s*$') {
                $val = $Matches[1].Trim()
                if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
                    if ($val.Length -ge 2) {
                        $val = $val.Substring(1, $val.Length - 2)
                    }
                }
                return $val
            }
        }
    } catch {
        return ''
    }
    return ''
}

function Set-LudusaviConfigPath {
    param(
        [string]$BackupPath,
        [scriptblock]$Log = { param($msg) Write-Host $msg }
    )

    if ([string]::IsNullOrWhiteSpace($BackupPath)) {
        return
    }
    $cfgPath = Join-Path $env:APPDATA 'ludusavi\config.yaml'
    if (-not (Test-Path -LiteralPath $cfgPath)) {
        & $Log '[LUDUSAVI] config.yaml not found yet; backup path will be passed via --path in the scheduled task.'
        return
    }

    $yamlPath = ($BackupPath.Trim() -replace '\\', '/')
    $lines = @(Get-Content -LiteralPath $cfgPath -Encoding UTF8)
    $section = ''
    $updated = $false

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '^([A-Za-z0-9_-]+):\s*$') {
            $section = $Matches[1]
            continue
        }
        if (($section -eq 'backup' -or $section -eq 'restore') -and ($line -match '^(\s+)path:\s*.*$')) {
            $indent = $Matches[1]
            $lines[$i] = "${indent}path: `"$yamlPath`""
            $updated = $true
        }
    }

    if ($updated) {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($cfgPath, ($lines -join "`r`n") + "`r`n", $utf8NoBom)
        & $Log "[LUDUSAVI] Updated config.yaml backup/restore path to $yamlPath"
    }
}

function Get-ExistingPcSetup {
    $wingetMap = Get-InstalledWingetMap

    $chezmoiRepo = ''
    $chezmoiExe = Resolve-ExecutablePath -CommandName 'chezmoi'
    if ($null -ne $chezmoiExe) {
        try {
            $srcOut = & $chezmoiExe source-path 2>$null
            if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($srcOut)) {
                $srcDir = ([string]$srcOut).Trim()
                if (Test-Path -LiteralPath (Join-Path $srcDir '.git')) {
                    $gitExe = Resolve-ExecutablePath -CommandName 'git'
                    if ($null -ne $gitExe) {
                        $remoteUrl = & $gitExe -C $srcDir remote get-url origin 2>$null
                        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($remoteUrl)) {
                            $chezmoiRepo = Remove-GitUrlCredentials -Url ([string]$remoteUrl)
                        }
                    }
                }
            }
        } catch {
            $chezmoiRepo = ''
        }
    }

    $candidatePaths = @(
        @{ Label = 'Gemini / Antigravity (~/.gemini)'; Path = (Join-Path $env:USERPROFILE '.gemini') },
        @{ Label = 'Agent Skills (~/.agents)'; Path = (Join-Path $env:USERPROFILE '.agents') },
        @{ Label = 'Claude Code (~/.claude)'; Path = (Join-Path $env:USERPROFILE '.claude') },
        @{ Label = 'Cursor (~/.cursor)'; Path = (Join-Path $env:USERPROFILE '.cursor') },
        @{ Label = 'Codex (~/.codex)'; Path = (Join-Path $env:USERPROFILE '.codex') },
        @{ Label = 'VS Code User Config (Code/User)'; Path = (Join-Path $env:APPDATA 'Code\User') },
        @{ Label = 'PowerShell 7 Config (Documents/PowerShell)'; Path = (Join-Path $env:USERPROFILE 'Documents\PowerShell') },
        @{ Label = 'Windows PowerShell Config (Documents/WindowsPowerShell)'; Path = (Join-Path $env:USERPROFILE 'Documents\WindowsPowerShell') },
        @{ Label = 'Git Config (~/.gitconfig)'; Path = (Join-Path $env:USERPROFILE '.gitconfig') },
        @{ Label = 'SSH Config (~/.ssh/config)'; Path = (Join-Path $env:USERPROFILE '.ssh\config') },
        @{ Label = 'Windows Terminal Settings'; Path = (Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json') }
    )

    $detectedPaths = New-Object System.Collections.Generic.List[object]
    foreach ($item in $candidatePaths) {
        if (-not [string]::IsNullOrWhiteSpace($item.Path) -and (Test-Path -LiteralPath $item.Path)) {
            $detectedPaths.Add([PSCustomObject]@{
                Label        = $item.Label
                Path         = $item.Path
                PortablePath = (ConvertTo-PortablePath -Path $item.Path)
            })
        }
    }

    $ludusaviPath = Get-LudusaviConfigPath
    $cloudSync = Get-CloudSyncRoot

    $hasChezmoiTask = $false
    $hasLudusaviTask = $false
    try {
        $hasChezmoiTask = ($null -ne (Get-ScheduledTask -TaskName 'SyncChezmoiDotfiles' -ErrorAction SilentlyContinue))
        $hasLudusaviTask = ($null -ne (Get-ScheduledTask -TaskName 'LudusaviAutoBackup' -ErrorAction SilentlyContinue))
    } catch {
        $hasChezmoiTask = $false
        $hasLudusaviTask = $false
    }

    return [PSCustomObject]@{
        WingetMap       = $wingetMap
        ChezmoiRepo     = $chezmoiRepo
        DetectedPaths   = $detectedPaths
        LudusaviPath    = $ludusaviPath
        CloudSync       = $cloudSync
        HasChezmoiTask  = $hasChezmoiTask
        HasLudusaviTask = $hasLudusaviTask
    }
}

function Import-SetupProfile {
    param([Parameter(Mandatory = $true)][string]$PathOrUrl)

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $raw = $null
    if ($PathOrUrl -match '^https?://') {
        $raw = Invoke-RestMethod -Uri $PathOrUrl -UseBasicParsing
    } elseif (Test-Path -LiteralPath $PathOrUrl) {
        $raw = Get-Content -LiteralPath $PathOrUrl -Raw -Encoding UTF8
    } else {
        throw "Profile not found: $PathOrUrl"
    }

    $parsed = if ($raw -is [string]) { $raw | ConvertFrom-Json } else { $raw }
    if ($null -eq $parsed) {
        throw 'Invalid profile JSON: empty document.'
    }

    $hasSection = ($null -ne $parsed.PSObject.Properties['apps']) -or
        ($null -ne $parsed.PSObject.Properties['chezmoi']) -or
        ($null -ne $parsed.PSObject.Properties['ludusavi']) -or
        ($null -ne $parsed.PSObject.Properties['winUtil'])

    if (-not $hasSection) {
        throw 'Invalid profile JSON: expected at least one of apps, chezmoi, ludusavi, or winUtil.'
    }

    return $parsed
}

function Build-SetupProfileJson {
    param(
        [string[]]$SelectedIds = @(),
        [bool]$UpgradeApps = $false,
        [hashtable]$InstallLocations = @{},
        [string]$ChezmoiRepo = '',
        [string[]]$TrackedPaths = @(),
        [string]$LudusaviBackupPath = '',
        [bool]$ChezmoiAutoSync = $true,
        [bool]$LudusaviAutoBackup = $true,
        [bool]$LaunchWinUtil = $false
    )

    $portableTracked = @($TrackedPaths | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { ConvertTo-PortablePath -Path $_ })

    $portableLocations = [ordered]@{}
    if ($null -ne $InstallLocations) {
        foreach ($k in $InstallLocations.Keys) {
            $v = [string]$InstallLocations[$k]
            if (-not [string]::IsNullOrWhiteSpace($k) -and -not [string]::IsNullOrWhiteSpace($v)) {
                $portableLocations[[string]$k] = ConvertTo-PortablePath -Path $v
            }
        }
    }

    $profileObj = [ordered]@{
        schemaVersion = 1
        apps = [ordered]@{
            selectedIds      = @($SelectedIds)
            upgrade          = $UpgradeApps
            installLocations = $portableLocations
        }
        chezmoi = [ordered]@{
            repo         = (Remove-GitUrlCredentials -Url $ChezmoiRepo)
            trackedPaths = $portableTracked
            autoSyncTask = $ChezmoiAutoSync
            delaySeconds = 20
        }
        ludusavi = [ordered]@{
            backupPath     = (ConvertTo-PortablePath -Path $LudusaviBackupPath)
            configureYaml  = $true
            autoBackupTask = $LudusaviAutoBackup
            delaySeconds   = 30
        }
        winUtil = [ordered]@{
            launchAfterSetup = $LaunchWinUtil
        }
    }

    return ($profileObj | ConvertTo-Json -Depth 6)
}

function New-ChezmoiStarterRepo {
    param(
        [string]$RepoName = '',
        [string[]]$TrackedPaths = @(),
        [bool]$InteractiveWindowForAuth = $true,
        [scriptblock]$Log = { param($msg) Write-Host $msg }
    )

    $finalName = if ([string]::IsNullOrWhiteSpace($RepoName)) { 'dotfiles' } else { $RepoName.Trim() }
    if ($finalName -notmatch '^[A-Za-z0-9._-]+$') {
        throw "Invalid repository name '$finalName'. Use only letters, numbers, '.', '_', or '-'."
    }

    $chezmoiExe = Resolve-ExecutablePath -CommandName 'chezmoi'
    if ($null -eq $chezmoiExe) {
        & $Log '[CHEZMOI] Installing Chezmoi via WinGet...'
        & winget install --id 'twpayne.chezmoi' --exact --silent --accept-package-agreements --accept-source-agreements 2>&1 | Out-Null
        Update-SessionPath
        $chezmoiExe = Resolve-ExecutablePath -CommandName 'chezmoi'
    }
    if ($null -eq $chezmoiExe) {
        throw 'chezmoi executable not found after install.'
    }

    $gitExe = Resolve-ExecutablePath -CommandName 'git'
    if ($null -eq $gitExe) {
        & $Log '[GIT] Installing Git via WinGet...'
        & winget install --id 'Git.Git' --exact --silent --accept-package-agreements --accept-source-agreements 2>&1 | Out-Null
        Update-SessionPath
        $gitExe = Resolve-ExecutablePath -CommandName 'git'
    }
    if ($null -eq $gitExe) {
        throw 'git executable not found after install.'
    }

    $ghExe = Resolve-ExecutablePath -CommandName 'gh'
    if ($null -eq $ghExe) {
        & $Log '[GH] Installing GitHub CLI (GitHub.cli) via WinGet...'
        & winget install --id 'GitHub.cli' --exact --silent --accept-package-agreements --accept-source-agreements 2>&1 | Out-Null
        Update-SessionPath
        $ghExe = Resolve-ExecutablePath -CommandName 'gh'
    }

    $srcDir = ''
    try {
        $srcOut = & $chezmoiExe source-path 2>$null
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($srcOut)) {
            $srcDir = ([string]$srcOut).Trim()
        }
    } catch {
        $srcDir = ''
    }

    if ([string]::IsNullOrWhiteSpace($srcDir) -or (-not (Test-Path -LiteralPath $srcDir))) {
        & $chezmoiExe init 2>&1 | Out-Null
        $srcOut = & $chezmoiExe source-path 2>$null
        if (-not [string]::IsNullOrWhiteSpace($srcOut)) {
            $srcDir = ([string]$srcOut).Trim()
        }
    }
    if ([string]::IsNullOrWhiteSpace($srcDir)) {
        $srcDir = Join-Path $env:USERPROFILE '.local\share\chezmoi'
    }
    if (-not (Test-Path -LiteralPath $srcDir)) {
        New-Item -ItemType Directory -Path $srcDir -Force | Out-Null
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    # Starter chezmoi.toml
    $chezmoiCfgDir = Join-Path $env:USERPROFILE '.config\chezmoi'
    $chezmoiCfgPath = Join-Path $chezmoiCfgDir 'chezmoi.toml'
    if (-not (Test-Path -LiteralPath $chezmoiCfgDir)) {
        New-Item -ItemType Directory -Path $chezmoiCfgDir -Force | Out-Null
    }
    $gitBlock = "[git]`r`n    autoCommit = true`r`n    autoPush = true`r`n"
    if (-not (Test-Path -LiteralPath $chezmoiCfgPath)) {
        [System.IO.File]::WriteAllText($chezmoiCfgPath, $gitBlock, $utf8NoBom)
        & $Log '[CHEZMOI] Configured autoCommit and autoPush in chezmoi.toml.'
    } else {
        $existingCfg = Get-Content -LiteralPath $chezmoiCfgPath -Raw -Encoding UTF8
        if ($existingCfg -notmatch '(?m)^\s*\[git\]') {
            $newCfg = $existingCfg.TrimEnd() + "`r`n`r`n" + $gitBlock
            [System.IO.File]::WriteAllText($chezmoiCfgPath, $newCfg, $utf8NoBom)
            & $Log '[CHEZMOI] Configured autoCommit and autoPush in chezmoi.toml.'
        }
    }

    # Starter .chezmoiignore
    $ignorePath = Join-Path $srcDir '.chezmoiignore'
    if (-not (Test-Path -LiteralPath $ignorePath)) {
        $ignoreContent = @(
            '# Secrets & VCS',
            '.env',
            '**/.env',
            '**/.env.*',
            '**/*.pem',
            '**/*.key',
            '**/.git/**',
            '',
            '# Repo helper files (kept in chezmoi source dir, not applied to $HOME)',
            'sync-chezmoi.ps1',
            'chezmoi-tracked.txt',
            '',
            '# Gemini / Antigravity runtime & local state',
            '.gemini/antigravity/**',
            '.gemini/antigravity-cli/**',
            '.gemini/logs/**',
            '.gemini/sandbox/**',
            '.gemini/bin/**',
            '.gemini/tmp/**',
            '.gemini/config/config.json',
            '.gemini/config/projects/**',
            '.gemini/config/.migrated',
            '.gemini/*creds*.json',
            '.gemini/*accounts*.json',
            '',
            '# Claude Code runtime & local state',
            '.claude/projects/**',
            '.claude/todos/**',
            '.claude/debug/**',
            '.claude/file-history/**',
            '.claude/shell-snapshots/**',
            '.claude/statsig/**',
            '.claude/history.jsonl',
            '.claude/.credentials.json',
            '',
            '# Cursor / Codex runtime & local state',
            '.cursor/extensions/**',
            '.cursor/projects/**',
            '.cursor/log/**',
            '.codex/sessions/**',
            '.codex/log/**',
            '.codex/auth.json',
            '.codex/history.jsonl',
            '',
            '# VS Code User runtime & local storage',
            'AppData/Roaming/Code/User/globalStorage/**',
            'AppData/Roaming/Code/User/workspaceStorage/**',
            'AppData/Roaming/Code/User/History/**',
            'AppData/Roaming/Code/User/sync/**',
            '',
            '# General build/cache/log noise',
            '**/node_modules/**',
            '**/__pycache__/**',
            '**/cache/**',
            '**/*.log'
        ) -join "`r`n"
        [System.IO.File]::WriteAllText($ignorePath, $ignoreContent + "`r`n", $utf8NoBom)
        & $Log '[CHEZMOI] Created starter .chezmoiignore.'
    }

    # Starter sync-chezmoi.ps1
    $syncScriptPath = Join-Path $srcDir 'sync-chezmoi.ps1'
    if (-not (Test-Path -LiteralPath $syncScriptPath)) {
        $syncContent = @'
$ErrorActionPreference = 'SilentlyContinue'
$chezmoi = Get-Command chezmoi -ErrorAction SilentlyContinue
if (-not $chezmoi) { exit 0 }

$src = (& $chezmoi.Source source-path 2>$null).Trim()
if ($src) {
    $trackedFile = Join-Path $src 'chezmoi-tracked.txt'
    if (Test-Path -LiteralPath $trackedFile) {
        foreach ($line in (Get-Content -LiteralPath $trackedFile -Encoding UTF8)) {
            $trimmed = $line.Trim()
            if ([string]::IsNullOrWhiteSpace($trimmed) -or $trimmed.StartsWith('#')) { continue }
            $expanded = [Environment]::ExpandEnvironmentVariables($trimmed)
            if (Test-Path -LiteralPath $expanded) {
                & $chezmoi.Source add --quiet $expanded 2>$null
            }
        }
    }
}

& $chezmoi.Source re-add 2>$null
if ($src -and (Test-Path -LiteralPath (Join-Path $src '.git'))) {
    $status = & git -C $src status --porcelain 2>$null
    if ($status) {
        & git -C $src add -A 2>$null
        & git -C $src commit -m "chore: auto-sync dotfiles" 2>$null
        & git -C $src push 2>$null
    }
}
& $chezmoi.Source update --force 2>$null
'@
        [System.IO.File]::WriteAllText($syncScriptPath, $syncContent + "`r`n", $utf8NoBom)
        & $Log '[CHEZMOI] Created starter sync-chezmoi.ps1.'
    }

    $addedPortablePaths = New-Object System.Collections.Generic.List[string]
    foreach ($tp in $TrackedPaths) {
        $expandedPath = Expand-PortablePath -Path $tp
        if (-not [string]::IsNullOrWhiteSpace($expandedPath) -and (Test-Path -LiteralPath $expandedPath)) {
            & $chezmoiExe add --quiet $expandedPath 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) {
                & $Log "[CHEZMOI] Tracked $expandedPath"
                $portableTp = $expandedPath
                if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
                    $upPrefix = $env:USERPROFILE.TrimEnd('\') + '\'
                    if ($portableTp.Equals($env:USERPROFILE, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $portableTp = '%USERPROFILE%'
                    } elseif ($portableTp.StartsWith($upPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $portableTp = '%USERPROFILE%\' + $portableTp.Substring($upPrefix.Length)
                    }
                }
                $addedPortablePaths.Add($portableTp)
            } else {
                & $Log "[WARN] Could not add $expandedPath to Chezmoi (exit code $LASTEXITCODE)."
            }
        }
    }
    if ($addedPortablePaths.Count -gt 0 -and (Test-Path -LiteralPath $srcDir)) {
        $trackedListPath = Join-Path $srcDir 'chezmoi-tracked.txt'
        $mergedTracked = New-Object System.Collections.Generic.List[string]
        $seenTracked = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        if (Test-Path -LiteralPath $trackedListPath) {
            foreach ($line in (Get-Content -LiteralPath $trackedListPath -Encoding UTF8)) {
                $tLine = $line.Trim()
                if (-not [string]::IsNullOrWhiteSpace($tLine) -and $seenTracked.Add($tLine)) {
                    $mergedTracked.Add($tLine)
                }
            }
        }
        foreach ($pPath in $addedPortablePaths) {
            if ($seenTracked.Add($pPath)) {
                $mergedTracked.Add($pPath)
            }
        }
        if ($mergedTracked.Count -gt 0) {
            [System.IO.File]::WriteAllText($trackedListPath, (($mergedTracked -join "`r`n") + "`r`n"), $utf8NoBom)
            & $Log '[CHEZMOI] Updated chezmoi-tracked.txt.'
        }
    }

    if (-not (Test-Path -LiteralPath (Join-Path $srcDir '.git'))) {
        & $gitExe -C $srcDir init -b main 2>&1 | Out-Null
    }

    $ghAuthed = $false
    if ($null -ne $ghExe) {
        & $ghExe auth status 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            & $Log '[GH] GitHub CLI is not signed in. Launching login...'
            if ($InteractiveWindowForAuth) {
                Start-Process -FilePath $ghExe -ArgumentList 'auth login --web --git-protocol https' -Wait
            } else {
                & $ghExe auth login --web --git-protocol https
            }
            & $ghExe auth status 2>&1 | Out-Null
        }
        $ghAuthed = ($LASTEXITCODE -eq 0)
    }

    $gitUserName = (& $gitExe -C $srcDir config user.name 2>$null)
    if ([string]::IsNullOrWhiteSpace($gitUserName)) {
        $ghLogin = ''
        if ($ghAuthed) {
            $ghLogin = (& $ghExe api user --jq '.login' 2>$null)
        }
        $authorName = if (-not [string]::IsNullOrWhiteSpace($ghLogin)) { ([string]$ghLogin).Trim() } else { $env:USERNAME }
        & $gitExe -C $srcDir config user.name $authorName 2>$null
        & $gitExe -C $srcDir config user.email "$authorName@users.noreply.github.com" 2>$null
    }

    & $gitExe -C $srcDir add -A 2>&1 | Out-Null
    $gitStatus = & $gitExe -C $srcDir status --porcelain 2>$null
    if (-not [string]::IsNullOrWhiteSpace(($gitStatus | Out-String))) {
        & $gitExe -C $srcDir commit -m 'chore: initial chezmoi dotfiles setup' 2>&1 | Out-Null
    }

    $existingOrigin = (& $gitExe -C $srcDir remote get-url origin 2>$null)
    if ([string]::IsNullOrWhiteSpace($existingOrigin) -and $ghAuthed) {
        & $ghExe auth setup-git 2>&1 | Out-Null
        $createOut = & $ghExe repo create $finalName --private --source $srcDir --remote origin --push 2>&1 | Out-String
        if ($LASTEXITCODE -eq 0) {
            $remoteUrl = (& $gitExe -C $srcDir remote get-url origin 2>$null)
            $cleanUrl = Remove-GitUrlCredentials -Url ([string]$remoteUrl)
            & $Log "[OK] Created private GitHub repo '$finalName' and pushed initial commit ($cleanUrl)."
            return $cleanUrl
        } else {
            & $Log "[WARN] gh repo create returned code $LASTEXITCODE. $($createOut.Trim())"
        }
    } elseif (-not [string]::IsNullOrWhiteSpace($existingOrigin)) {
        return (Remove-GitUrlCredentials -Url ([string]$existingOrigin))
    } else {
        & $Log '[WARN] GitHub CLI is not authenticated; local Chezmoi repo initialized without remote push.'
    }

    return ''
}

function Get-InstalledWingetMap {
    $items = New-Object System.Collections.Generic.List[object]
    $idSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    $wingetCmd = Get-Command 'winget' -ErrorAction SilentlyContinue
    if ($null -eq $wingetCmd) {
        return [PSCustomObject]@{
            Items = $items
            IdSet = $idSet
        }
    }

    $previousEncoding = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
        $lines = & winget list --source winget --accept-source-agreements 2>$null
    } finally {
        [Console]::OutputEncoding = $previousEncoding
    }

    if ($null -eq $lines) {
        return [PSCustomObject]@{
            Items = $items
            IdSet = $idSet
        }
    }

    $headerIdx = -1
    $idCol = -1
    $verCol = -1

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = [string]$lines[$i]
        if ($line -match '^Name\s+Id\s+Version') {
            $headerIdx = $i
            $idCol = $line.IndexOf('Id')
            $verCol = $line.IndexOf('Version')
            break
        }
    }

    if ($headerIdx -ge 0 -and $idCol -gt 0 -and $verCol -gt $idCol) {
        for ($i = $headerIdx + 2; $i -lt $lines.Count; $i++) {
            $line = [string]$lines[$i]
            if ([string]::IsNullOrWhiteSpace($line) -or $line -match '^-+$') {
                continue
            }
            $namePart = ''
            $idPart = ''
            if ($line.Length -gt $idCol) {
                $namePart = $line.Substring(0, $idCol).Trim()
                $endIdx = [Math]::Min($line.Length, $verCol)
                if ($endIdx -gt $idCol) {
                    $idPart = $line.Substring($idCol, $endIdx - $idCol).Trim()
                } else {
                    $idPart = $line.Substring($idCol).Trim()
                }
            }

            if ($idPart -match '^[\w\.\-]+$' -and $idPart.Contains('.')) {
                if ($idSet.Add($idPart)) {
                    $items.Add([PSCustomObject]@{
                        Name = if ([string]::IsNullOrWhiteSpace($namePart)) { $idPart } else { $namePart }
                        Id   = $idPart
                    })
                }
            } elseif ($line -match '^(?<name>.+?)\s{2,}(?<id>[A-Za-z0-9][A-Za-z0-9\.\-_]+\.[A-Za-z0-9\.\-_]+)\s+') {
                $rxName = $Matches['name'].Trim()
                $rxId = $Matches['id'].Trim()
                if ($idSet.Add($rxId)) {
                    $items.Add([PSCustomObject]@{
                        Name = $rxName
                        Id   = $rxId
                    })
                }
            }
        }
    } else {
        foreach ($lineObj in $lines) {
            $line = [string]$lineObj
            if ($line -match '^(?<name>.+?)\s{2,}(?<id>[A-Za-z0-9][A-Za-z0-9\.\-_]+\.[A-Za-z0-9\.\-_]+)\s+') {
                $rxName = $Matches['name'].Trim()
                $rxId = $Matches['id'].Trim()
                if ($idSet.Add($rxId)) {
                    $items.Add([PSCustomObject]@{
                        Name = $rxName
                        Id   = $rxId
                    })
                }
            }
        }
    }

    return [PSCustomObject]@{
        Items = $items
        IdSet = $idSet
    }
}

function Search-WingetPackages {
    param(
        [Parameter(Mandatory = $true)][string]$Query,
        [int]$MaxResults = 20
    )

    $results = New-Object System.Collections.Generic.List[object]
    $trimmed = $Query.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmed)) {
        return $results
    }

    $wingetCmd = Get-Command 'winget' -ErrorAction SilentlyContinue
    if ($null -eq $wingetCmd) {
        throw 'WinGet is not installed or not available in PATH.'
    }

    $previousEncoding = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
        $lines = & winget search $trimmed --source winget --accept-source-agreements 2>$null
    } finally {
        [Console]::OutputEncoding = $previousEncoding
    }

    if ($null -eq $lines) {
        return $results
    }

    $headerIdx = -1
    $idCol = -1
    $verCol = -1
    $matchCol = -1

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = [string]$lines[$i]
        if ($line -match '^Name\s+Id\s+Version') {
            $headerIdx = $i
            $idCol = $line.IndexOf('Id')
            $verCol = $line.IndexOf('Version')
            $matchCol = $line.IndexOf('Match')
            break
        }
    }

    $seenIds = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    $startIdx = if ($headerIdx -ge 0) { $headerIdx + 2 } else { 0 }
    for ($i = $startIdx; $i -lt $lines.Count; $i++) {
        if ($results.Count -ge $MaxResults) { break }
        $line = [string]$lines[$i]
        if ([string]::IsNullOrWhiteSpace($line) -or $line -match '^-+$') {
            continue
        }

        $namePart = ''
        $idPart = ''
        $verPart = ''

        if ($headerIdx -ge 0 -and $idCol -gt 0 -and $verCol -gt $idCol -and $line.Length -gt $idCol) {
            $namePart = $line.Substring(0, $idCol).Trim()
            $idEnd = [Math]::Min($line.Length, $verCol)
            if ($idEnd -gt $idCol) {
                $idPart = $line.Substring($idCol, $idEnd - $idCol).Trim()
            }
            if ($line.Length -gt $verCol) {
                if ($matchCol -gt $verCol) {
                    $verEnd = [Math]::Min($line.Length, $matchCol)
                    $verPart = $line.Substring($verCol, $verEnd - $verCol).Trim()
                } else {
                    $verPart = ($line.Substring($verCol).Trim() -split '\s+')[0]
                }
            }
        }

        if (-not ($idPart -match '^[\w\.\-]+$' -and $idPart.Contains('.'))) {
            if ($line -match '^(?<name>.+?)\s{2,}(?<id>[A-Za-z0-9][A-Za-z0-9\.\-_]+\.[A-Za-z0-9\.\-_]+)\s+(?<ver>\S+)') {
                $namePart = $Matches['name'].Trim()
                $idPart = $Matches['id'].Trim()
                $verPart = $Matches['ver'].Trim()
            }
        }

        if ($idPart -match '^[\w\.\-]+$' -and $idPart.Contains('.') -and $seenIds.Add($idPart)) {
            $results.Add([PSCustomObject]@{
                Name    = if ([string]::IsNullOrWhiteSpace($namePart)) { $idPart } else { $namePart }
                Id      = $idPart
                Version = $verPart
            })
        }
    }

    return $results
}

function Export-AppsJsonObject {
    param(
        [Parameter(Mandatory = $true)]$CurrentConfig,
        [Parameter(Mandatory = $true)]$WingetMap
    )

    $noisePattern = '^(Microsoft\.(AppInstaller|DotNet\.Native|Edge|GameInput|OneDrive|VCLibs|VCRedist|UI\.Xaml|WindowsAppRuntime)|EpicGames\.EpicOnlineServices)'

    $existingMeta = @{}
    $categoriesObj = [ordered]@{}
    foreach ($prop in $CurrentConfig.categories.PSObject.Properties) {
        $catName = $prop.Name
        $categoriesObj[$catName] = New-Object System.Collections.Generic.List[object]
        foreach ($app in $prop.Value) {
            if (-not [string]::IsNullOrWhiteSpace($app.id)) {
                $existingMeta[$app.id.ToLowerInvariant()] = [PSCustomObject]@{
                    Category = $catName
                    Name     = $app.name
                    Enabled  = [bool]$app.enabled
                }
            }
        }
    }

    $seenIds = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($installed in $WingetMap.Items) {
        $id = $installed.Id
        if ([string]::IsNullOrWhiteSpace($id) -or ($id -match $noisePattern)) {
            continue
        }
        if (-not $seenIds.Add($id)) {
            continue
        }

        $key = $id.ToLowerInvariant()
        if ($existingMeta.ContainsKey($key)) {
            $meta = $existingMeta[$key]
            $categoriesObj[$meta.Category].Add([ordered]@{
                id      = $id
                name    = $meta.Name
                enabled = $meta.Enabled
            })
        } else {
            if (-not $categoriesObj.Contains('discovered')) {
                $categoriesObj['discovered'] = New-Object System.Collections.Generic.List[object]
            }
            $categoriesObj['discovered'].Add([ordered]@{
                id      = $id
                name    = $installed.Name
                enabled = $true
            })
        }
    }

    foreach ($prop in $CurrentConfig.categories.PSObject.Properties) {
        $catName = $prop.Name
        foreach ($app in $prop.Value) {
            if (-not [string]::IsNullOrWhiteSpace($app.id) -and $seenIds.Add($app.id)) {
                $categoriesObj[$catName].Add([ordered]@{
                    id      = $app.id
                    name    = $app.name
                    enabled = [bool]$app.enabled
                })
            }
        }
    }

    $finalCategories = [ordered]@{}
    foreach ($catKey in $categoriesObj.Keys) {
        if ($categoriesObj[$catKey].Count -gt 0) {
            $finalCategories[$catKey] = @($categoriesObj[$catKey].ToArray())
        }
    }

    $exportRoot = [ordered]@{
        categories = $finalCategories
    }

    return ($exportRoot | ConvertTo-Json -Depth 5)
}

function Register-AutoSyncTasks {
    param(
        [string]$BackupPath,
        [bool]$RegisterChezmoiTask = $true,
        [bool]$RegisterLudusaviTask = $true,
        [int]$ChezmoiDelaySeconds = 20,
        [int]$LudusaviDelaySeconds = 30,
        [scriptblock]$Log = { param($msg) Write-Host $msg }
    )

    $expandedBackupPath = Expand-PortablePath -Path $BackupPath

    $currentUser = if (-not [string]::IsNullOrWhiteSpace($env:USERDOMAIN)) {
        "$env:USERDOMAIN\$env:USERNAME"
    } else {
        $env:USERNAME
    }

    $taskSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable

    if ($RegisterChezmoiTask) {
        $chezmoiExe = Resolve-ExecutablePath -CommandName 'chezmoi'
        if ($null -ne $chezmoiExe) {
            $sourceDir = ''
            try {
                $sourceOut = & $chezmoiExe source-path 2>$null
                if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($sourceOut)) {
                    $sourceDir = ([string]$sourceOut).Trim()
                }
            } catch {
                $sourceDir = ''
            }

            $syncScript = if (-not [string]::IsNullOrWhiteSpace($sourceDir)) {
                Join-Path $sourceDir 'sync-chezmoi.ps1'
            } else {
                ''
            }

            if (-not [string]::IsNullOrWhiteSpace($syncScript) -and (Test-Path -LiteralPath $syncScript)) {
                $chezmoiAction = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$syncScript`""
            } else {
                $chezmoiAction = New-ScheduledTaskAction -Execute $chezmoiExe -Argument 'update --force'
            }

            $chezmoiTrigger = New-ScheduledTaskTrigger -AtLogOn -User $currentUser
            $chezmoiTrigger.Delay = "PT${ChezmoiDelaySeconds}S"

            Register-ScheduledTask -TaskName 'SyncChezmoiDotfiles' -Action $chezmoiAction -Trigger $chezmoiTrigger -Settings $taskSettings -Description 'Auto-sync Chezmoi dotfiles at Windows logon.' -Force | Out-Null
            & $Log "[TASK] Registered SyncChezmoiDotfiles (logon + ${ChezmoiDelaySeconds}s delay)."
        } else {
            & $Log '[WARN] chezmoi executable not found; skipped SyncChezmoiDotfiles task.'
        }
    }

    if ($RegisterLudusaviTask) {
        $ludusaviExe = Resolve-ExecutablePath -CommandName 'ludusavi'
        if ($null -ne $ludusaviExe) {
            $ludusaviArgs = 'backup --force'
            if (-not [string]::IsNullOrWhiteSpace($expandedBackupPath)) {
                $ludusaviArgs = "backup --force --path `"$expandedBackupPath`""
            }

            $ludusaviAction = New-ScheduledTaskAction -Execute $ludusaviExe -Argument $ludusaviArgs
            $ludusaviTrigger = New-ScheduledTaskTrigger -AtLogOn -User $currentUser
            $ludusaviTrigger.Delay = "PT${LudusaviDelaySeconds}S"

            Register-ScheduledTask -TaskName 'LudusaviAutoBackup' -Action $ludusaviAction -Trigger $ludusaviTrigger -Settings $taskSettings -Description 'Auto-backup game saves with Ludusavi at Windows logon.' -Force | Out-Null
            & $Log "[TASK] Registered LudusaviAutoBackup (logon + ${LudusaviDelaySeconds}s delay)."
        } else {
            & $Log '[WARN] ludusavi executable not found; skipped LudusaviAutoBackup task.'
        }
    }
}

function Invoke-InstallPipeline {
    param(
        [Parameter(Mandatory = $true)][object[]]$SelectedApps,
        [bool]$DoUpgrade = $false,
        [hashtable]$InstallLocations = @{},
        [int]$MaxRetries = 2,
        [string]$LogFilePath = '',
        [string]$DotfilesRepoUrl = '',
        [bool]$CreateNewChezmoiRepo = $false,
        [string]$NewChezmoiRepoName = '',
        [bool]$InteractiveGhAuth = $false,
        [string[]]$ChezmoiTrackedPaths = @(),
        [string]$BackupPath = '',
        [bool]$ConfigureLudusaviYaml = $true,
        [bool]$RegisterTasks = $true,
        [bool]$RegisterChezmoiTask = $true,
        [bool]$RegisterLudusaviTask = $true,
        [int]$ChezmoiDelaySeconds = 20,
        [int]$LudusaviDelaySeconds = 30,
        [bool]$SkipPostTasks = $false,
        [scriptblock]$CancelCheck = { $false },
        [scriptblock]$RetryCheck = { $false },
        [scriptblock]$ClearRetry = {},
        [scriptblock]$Log = { param($msg) Write-Host $msg },
        [scriptblock]$Progress = { param($pct, $status) },
        [scriptblock]$OnPhase = { param($phase) },
        [scriptblock]$OnStats = { param($done, $skipped, $failed) },
        [scriptblock]$OnAppProgress = { param($appLabel, $pct, $detail, $indeterminate) },
        [scriptblock]$OnFailedApp = { param($appObj) }
    )

    $wingetCmd = Get-Command 'winget' -ErrorAction SilentlyContinue
    if ($null -eq $wingetCmd) {
        throw 'WinGet is not installed or not available in PATH. Install App Installer from Microsoft Store first.'
    }

    $emitLog = {
        param([string]$msg)
        if (-not [string]::IsNullOrWhiteSpace($LogFilePath)) {
            try {
                $ts = (Get-Date).ToString('HH:mm:ss')
                [System.IO.File]::AppendAllText($LogFilePath, "[$ts] $msg`r`n", (New-Object System.Text.UTF8Encoding($false)))
            } catch {}
        }
        & $Log $msg
    }

    $locLookup = @{}
    if ($null -ne $InstallLocations) {
        foreach ($k in $InstallLocations.Keys) {
            if (-not [string]::IsNullOrWhiteSpace($k) -and -not [string]::IsNullOrWhiteSpace($InstallLocations[$k])) {
                $locLookup[([string]$k).ToLowerInvariant()] = [string]$InstallLocations[$k]
            }
        }
    }

    $totalSteps = $SelectedApps.Count + 2
    if ($totalSteps -lt 1) { $totalSteps = 1 }
    $currentStep = 0
    $doneCount = 0
    $skippedCount = 0
    $failedCount = 0
    $selfUpdateSkipped = New-Object System.Collections.Generic.List[string]

    & $OnStats $doneCount $skippedCount $failedCount

    foreach ($app in $SelectedApps) {
        if (& $CancelCheck) {
            & $emitLog '[CANCELLED] Setup stopped by user.'
            & $OnPhase 'Cancelled'
            & $Progress 0 'Cancelled'
            return
        }

        $currentStep++
        $pct = [int](($currentStep / $totalSteps) * 100)
        $appId = [string]$app.id
        $appName = [string]$app.name

        & $OnPhase 'Checking'
        & $OnAppProgress $appName 0 'Checking...' $true
        & $Progress $pct "Processing $appName ($appId)..."

        $listOut = & winget list --id $appId --exact --accept-source-agreements 2>&1 | Out-String
        $isInstalled = ($LASTEXITCODE -eq 0) -and ($listOut -match "(?i)(?:^|\s)$([regex]::Escape($appId))(?:\s|$)")

        if ($isInstalled -and (-not $DoUpgrade)) {
            $skippedCount++
            & $emitLog "[SKIP] $appName ($appId) is already installed."
            & $OnAppProgress $appName 100 'Skipped (installed)' $false
            & $OnStats $doneCount $skippedCount $failedCount
            continue
        }

        $isSelfUpdating = ($null -ne $app.PSObject.Properties['selfUpdating'] -and [bool]$app.selfUpdating)
        if ($isInstalled -and $DoUpgrade -and $isSelfUpdating) {
            $skippedCount++
            $selfUpdateSkipped.Add($appName)
            & $emitLog "[SELF-UPDATE] $appName has a built-in updater - open the app to update (skipped winget upgrade)."
            & $OnAppProgress $appName 100 'Self-updating app (open to update)' $false
            & $OnStats $doneCount $skippedCount $failedCount
            continue
        }

        $targetLocation = ''
        $idKey = $appId.ToLowerInvariant()
        if (-not $isInstalled -and $locLookup.ContainsKey($idKey)) {
            $targetLocation = Expand-PortablePath -Path $locLookup[$idKey]
            if (-not [string]::IsNullOrWhiteSpace($targetLocation) -and (-not (Test-Path -LiteralPath $targetLocation))) {
                try {
                    New-Item -ItemType Directory -Path $targetLocation -Force | Out-Null
                } catch {
                    & $emitLog "[WARN] Could not create custom folder '$targetLocation' for ${appName}: $($_.Exception.Message)"
                }
            }
        }

        $appOverride = ''
        if ($null -ne $app.PSObject.Properties['override'] -and -not [string]::IsNullOrWhiteSpace($app.override)) {
            $appOverride = [string]$app.override
        }

        if ($isInstalled) {
            & $emitLog "[UPGRADE] Checking $appName ($appId)..."
        } else {
            $locMsg = if (-not [string]::IsNullOrWhiteSpace($targetLocation)) { " -> $targetLocation" } else { '' }
            & $emitLog "[INSTALL] Installing $appName ($appId)$locMsg..."
        }

        $attempt = 0
        $succeeded = $false

        while ($attempt -le $MaxRetries) {
            if (& $CancelCheck) {
                & $emitLog "[CANCELLED] Stopped while processing $appName."
                & $OnPhase 'Cancelled'
                & $Progress 0 'Cancelled'
                return
            }

            $wingetArgs = New-Object System.Collections.Generic.List[string]
            if ($isInstalled) {
                $wingetArgs.Add('upgrade')
            } else {
                $wingetArgs.Add('install')
            }
            $wingetArgs.Add('--id')
            $wingetArgs.Add($appId)
            $wingetArgs.Add('--exact')
            $wingetArgs.Add('--silent')
            $wingetArgs.Add('--accept-package-agreements')
            $wingetArgs.Add('--accept-source-agreements')

            if (-not $isInstalled -and -not [string]::IsNullOrWhiteSpace($targetLocation)) {
                $wingetArgs.Add('--location')
                $wingetArgs.Add($targetLocation)
            }
            if (-not $isInstalled -and -not [string]::IsNullOrWhiteSpace($appOverride)) {
                $wingetArgs.Add('--override')
                $wingetArgs.Add($appOverride)
            }

            $appProgCb = {
                param($p, $d, $indet)
                & $OnAppProgress $appName $p $d $indet
            }

            $res = Invoke-WingetStreaming `
                -Arguments @($wingetArgs.ToArray()) `
                -OnLine { param($line) & $emitLog "  $line" } `
                -OnPhase $OnPhase `
                -OnAppProgress $appProgCb `
                -CancelCheck $CancelCheck `
                -RetryCheck $RetryCheck

            if ($res.Cancelled) {
                & $emitLog "[CANCELLED] Stopped while processing $appName."
                & $OnPhase 'Cancelled'
                & $OnAppProgress $appName 0 'Cancelled' $false
                & $Progress 0 'Cancelled'
                return
            }

            if ($res.RetryRequested) {
                & $ClearRetry
                & $emitLog "[RETRY] Restarting $appName on user request..."
                & $OnPhase 'Retrying'
                & $OnAppProgress $appName 0 'Restarting...' $true
                $attempt = 0
                continue
            }

            $code = $res.ExitCode
            if ($code -eq 0) {
                $doneCount++
                $succeeded = $true
                & $OnAppProgress $appName 100 'Completed' $false
                if ($isInstalled) {
                    & $emitLog "[OK] Upgraded $appName."
                } else {
                    & $emitLog "[OK] Installed $appName."
                }
                break
            } elseif ($code -eq -1978335189 -or $code -eq -1978335135) {
                $skippedCount++
                $succeeded = $true
                & $OnAppProgress $appName 100 'Up to date' $false
                & $emitLog "[OK] $appName is already up to date."
                break
            }

            # Fallback if custom --location is rejected by this installer
            if (-not $isInstalled -and -not [string]::IsNullOrWhiteSpace($targetLocation) -and (
                    $code -eq -1978335212 -or $code -eq -1978335213 -or
                    $res.Output -match '(?i)(location.*not supported|custom location|INSTALLER_ARGUMENT_NOT_SUPPORTED|--location)'
                )) {
                & $emitLog "[WARN] $appName does not support custom install location '$targetLocation'. Falling back to default (C:) install..."
                $targetLocation = ''
                continue
            }

            $attempt++
            if ($attempt -le $MaxRetries) {
                & $OnPhase 'Retrying'
                & $emitLog "[RETRY] $appName failed (exit code $code). Retry $attempt/$MaxRetries in 5s..."
                for ($w = 0; $w -lt 20; $w++) {
                    if (& $CancelCheck) { break }
                    Start-Sleep -Milliseconds 250
                }
                if (-not (& $CancelCheck) -and (-not (Test-InternetAvailable))) {
                    & $emitLog '[WAIT] Internet appears offline; waiting up to 20s for reconnection...'
                    for ($netWait = 0; $netWait -lt 10; $netWait++) {
                        if (& $CancelCheck) { break }
                        Start-Sleep -Seconds 2
                        if (Test-InternetAvailable) {
                            & $emitLog '[OK] Connection restored.'
                            break
                        }
                    }
                }
            } else {
                $failedCount++
                & $OnFailedApp $app
                & $OnAppProgress $appName 0 'Failed' $false
                & $emitLog "[ERROR] Failed to process $appName after $attempt attempts (exit code $code). Continuing with remaining apps..."
            }
        }

        & $OnStats $doneCount $skippedCount $failedCount
    }

    if (& $CancelCheck) {
        & $emitLog '[CANCELLED] Setup stopped before post-install configuration.'
        & $OnPhase 'Cancelled'
        & $Progress 0 'Cancelled'
        return
    }

    if (-not $SkipPostTasks) {
        & $OnPhase 'Configuring'
        & $OnAppProgress 'Post-Install' 0 'Configuring Chezmoi / Ludusavi / Tasks...' $true
        & $Progress 90 'Refreshing environment PATH...'
        Update-SessionPath

        if ($CreateNewChezmoiRepo -and [string]::IsNullOrWhiteSpace($DotfilesRepoUrl)) {
            & $Progress 92 'Creating new private Chezmoi GitHub repo...'
            [void](New-ChezmoiStarterRepo -RepoName $NewChezmoiRepoName -TrackedPaths $ChezmoiTrackedPaths -InteractiveWindowForAuth $InteractiveGhAuth -Log $emitLog)
        } else {
            if (-not [string]::IsNullOrWhiteSpace($DotfilesRepoUrl)) {
                $trimmedRepo = $DotfilesRepoUrl.Trim()
                $chezmoiExe = Resolve-ExecutablePath -CommandName 'chezmoi'
                if ($null -ne $chezmoiExe) {
                    & $emitLog "[CHEZMOI] Initializing dotfiles from $trimmedRepo..."
                    $cmOut = & $chezmoiExe init --apply $trimmedRepo 2>&1 | Out-String
                    if ($LASTEXITCODE -eq 0) {
                        & $emitLog '[OK] Chezmoi dotfiles applied.'
                    } else {
                        & $emitLog "[WARN] Chezmoi init exited with code $LASTEXITCODE. $($cmOut.Trim())"
                    }
                } else {
                    & $emitLog '[WARN] Chezmoi is not installed; skipping dotfiles init.'
                }
            }

            if ($ChezmoiTrackedPaths.Count -gt 0) {
                $chezmoiExe = Resolve-ExecutablePath -CommandName 'chezmoi'
                if ($null -ne $chezmoiExe) {
                    $addedPortablePaths = New-Object System.Collections.Generic.List[string]
                    foreach ($tp in $ChezmoiTrackedPaths) {
                        $expandedPath = Expand-PortablePath -Path $tp
                        if (-not [string]::IsNullOrWhiteSpace($expandedPath) -and (Test-Path -LiteralPath $expandedPath)) {
                            & $chezmoiExe add --quiet $expandedPath 2>&1 | Out-Null
                            if ($LASTEXITCODE -eq 0) {
                                & $emitLog "[CHEZMOI] Tracked $expandedPath"
                                $portableTp = $expandedPath
                                if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
                                    $upPrefix = $env:USERPROFILE.TrimEnd('\') + '\'
                                    if ($portableTp.Equals($env:USERPROFILE, [System.StringComparison]::OrdinalIgnoreCase)) {
                                        $portableTp = '%USERPROFILE%'
                                    } elseif ($portableTp.StartsWith($upPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                                        $portableTp = '%USERPROFILE%\' + $portableTp.Substring($upPrefix.Length)
                                    }
                                }
                                $addedPortablePaths.Add($portableTp)
                            } else {
                                & $emitLog "[WARN] Could not add $expandedPath to Chezmoi (exit code $LASTEXITCODE)."
                            }
                        }
                    }
                    if ($addedPortablePaths.Count -gt 0) {
                        $cmSrcDir = ''
                        try {
                            $cmSrcOut = & $chezmoiExe source-path 2>$null
                            if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($cmSrcOut)) {
                                $cmSrcDir = ([string]$cmSrcOut).Trim()
                            }
                        } catch {
                            $cmSrcDir = ''
                        }
                        if (-not [string]::IsNullOrWhiteSpace($cmSrcDir) -and (Test-Path -LiteralPath $cmSrcDir)) {
                            $trackedListPath = Join-Path $cmSrcDir 'chezmoi-tracked.txt'
                            $mergedTracked = New-Object System.Collections.Generic.List[string]
                            $seenTracked = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
                            if (Test-Path -LiteralPath $trackedListPath) {
                                foreach ($line in (Get-Content -LiteralPath $trackedListPath -Encoding UTF8)) {
                                    $tLine = $line.Trim()
                                    if (-not [string]::IsNullOrWhiteSpace($tLine) -and $seenTracked.Add($tLine)) {
                                        $mergedTracked.Add($tLine)
                                    }
                                }
                            }
                            foreach ($pPath in $addedPortablePaths) {
                                if ($seenTracked.Add($pPath)) {
                                    $mergedTracked.Add($pPath)
                                }
                            }
                            if ($mergedTracked.Count -gt 0) {
                                $utf8Tracked = New-Object System.Text.UTF8Encoding($false)
                                [System.IO.File]::WriteAllText($trackedListPath, (($mergedTracked -join "`r`n") + "`r`n"), $utf8Tracked)
                                & $emitLog '[CHEZMOI] Updated chezmoi-tracked.txt.'
                            }
                        }
                    }
                }
            }
        }

        $expandedBackup = Expand-PortablePath -Path $BackupPath
        if (-not [string]::IsNullOrWhiteSpace($expandedBackup)) {
            if (-not (Test-Path -LiteralPath $expandedBackup)) {
                New-Item -ItemType Directory -Path $expandedBackup -Force | Out-Null
                & $emitLog "[LUDUSAVI] Created backup folder: $expandedBackup"
            }
            if ($ConfigureLudusaviYaml) {
                Set-LudusaviConfigPath -BackupPath $expandedBackup -Log $emitLog
            }
        }

        if ($RegisterTasks -and ($RegisterChezmoiTask -or $RegisterLudusaviTask)) {
            & $Progress 95 'Registering logon auto-sync tasks...'
            Register-AutoSyncTasks `
                -BackupPath $expandedBackup `
                -RegisterChezmoiTask $RegisterChezmoiTask `
                -RegisterLudusaviTask $RegisterLudusaviTask `
                -ChezmoiDelaySeconds $ChezmoiDelaySeconds `
                -LudusaviDelaySeconds $LudusaviDelaySeconds `
                -Log $emitLog
        }
    }

    if ($selfUpdateSkipped.Count -gt 0) {
        & $emitLog "[INFO] Apps with built-in updaters (open them to check for updates): $($selfUpdateSkipped -join ', ')"
    }

    & $OnPhase 'Done'
    & $OnAppProgress 'Idle' 100 'Completed' $false
    & $Progress 100 'Completed'
    & $emitLog "[DONE] Finished: $doneCount installed/updated, $skippedCount skipped, $failedCount failed."
}

function Start-WinUtil {
    Write-Host 'Launching Chris Titus WinUtil in an elevated PowerShell window...' -ForegroundColor Cyan
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -Command "irm https://christitus.com/win | iex"'
}

function Show-SetupGui {
    param(
        [Parameter(Mandatory = $true)]$AppsConfig,
        [Parameter(Mandatory = $true)][string]$SourceLabel,
        [string]$InitialDotfilesRepo = '',
        [string]$InitialBackupPath = '',
        [bool]$InitialUpgrade = $false,
        [bool]$InitialChezmoiTask = $true,
        [bool]$InitialLudusaviTask = $true,
        [bool]$InitialCreateRepo = $false,
        [string]$InitialNewRepoName = '',
        [bool]$InitialWinUtil = $false,
        [object]$InitialProfile = $null,
        [string]$InitialProfileName = 'Default',
        [string]$RepoOwnerName = 'SthNoWork',
        [string]$RepoProjectName = 'win-setup',
        [string]$RepoBranchName = 'main'
    )

    Add-Type -AssemblyName PresentationFramework
    Add-Type -AssemblyName PresentationCore
    Add-Type -AssemblyName WindowsBase
    Add-Type -AssemblyName System.Windows.Forms

    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="win-setup - Windows PC Bootstrapper"
        Width="1160" Height="800" MinWidth="960" MinHeight="660"
        WindowStartupLocation="CenterScreen"
        Background="#0B1120" Foreground="#F8FAFC">
    <Window.Resources>
        <Style TargetType="ScrollBar">
            <Setter Property="Width" Value="8"/>
            <Setter Property="MinWidth" Value="8"/>
            <Setter Property="Background" Value="#0B1120"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ScrollBar">
                        <Grid Background="{TemplateBinding Background}">
                            <Track x:Name="PART_Track" IsDirectionReversed="True">
                                <Track.Thumb>
                                    <Thumb>
                                        <Thumb.Template>
                                            <ControlTemplate TargetType="Thumb">
                                                <Border x:Name="thumbBorder" Background="#334155" CornerRadius="4" Margin="1"/>
                                                <ControlTemplate.Triggers>
                                                    <Trigger Property="IsMouseOver" Value="True">
                                                        <Setter TargetName="thumbBorder" Property="Background" Value="#475569"/>
                                                    </Trigger>
                                                </ControlTemplate.Triggers>
                                            </ControlTemplate>
                                        </Thumb.Template>
                                    </Thumb>
                                </Track.Thumb>
                            </Track>
                        </Grid>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="Button">
            <Setter Property="Background" Value="#1E293B"/>
            <Setter Property="Foreground" Value="#F8FAFC"/>
            <Setter Property="BorderBrush" Value="#334155"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="11,6"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="border" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="6" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="border" Property="Background" Value="#334155"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="border" Property="Opacity" Value="0.45"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="PrimaryButton" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
            <Setter Property="Background" Value="#0EA5E9"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Padding" Value="16,7"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="border" Background="{TemplateBinding Background}" CornerRadius="6" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="border" Property="Background" Value="#38BDF8"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="border" Property="Opacity" Value="0.45"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="DangerButton" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
            <Setter Property="Background" Value="#B91C1C"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Padding" Value="13,7"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="border" Background="{TemplateBinding Background}" CornerRadius="6" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="border" Property="Background" Value="#DC2626"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="border" Property="Opacity" Value="0.45"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="WarnButton" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
            <Setter Property="Background" Value="#D97706"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Padding" Value="13,7"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="border" Background="{TemplateBinding Background}" CornerRadius="6" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="border" Property="Background" Value="#F59E0B"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="border" Property="Opacity" Value="0.45"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="CheckBox">
            <Setter Property="Foreground" Value="#F8FAFC"/>
            <Setter Property="VerticalContentAlignment" Value="Center"/>
            <Setter Property="FontSize" Value="13"/>
        </Style>
        <Style TargetType="TextBox">
            <Setter Property="Background" Value="#0B1120"/>
            <Setter Property="Foreground" Value="#F8FAFC"/>
            <Setter Property="BorderBrush" Value="#334155"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="8,6"/>
            <Setter Property="CaretBrush" Value="#F8FAFC"/>
        </Style>
        <Style TargetType="ListBox">
            <Setter Property="Background" Value="#0B1120"/>
            <Setter Property="Foreground" Value="#F8FAFC"/>
            <Setter Property="BorderBrush" Value="#334155"/>
            <Setter Property="BorderThickness" Value="1"/>
        </Style>
        <Style TargetType="ListBoxItem">
            <Setter Property="Padding" Value="8,6"/>
            <Setter Property="Margin" Value="2"/>
            <Setter Property="Foreground" Value="#F8FAFC"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ListBoxItem">
                        <Border x:Name="itemBorder" Background="Transparent" CornerRadius="4" Padding="{TemplateBinding Padding}">
                            <ContentPresenter/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsSelected" Value="True">
                                <Setter TargetName="itemBorder" Property="Background" Value="#0369A1"/>
                            </Trigger>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="itemBorder" Property="Background" Value="#1E293B"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>

    <Grid>
        <Grid.ColumnDefinitions>
            <ColumnDefinition Width="232"/>
            <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>

        <!-- Left Sidebar Navigation & Info Footer -->
        <Border Grid.Column="0" Background="#111827" BorderBrush="#1E293B" BorderThickness="0,0,1,0" Padding="14">
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="*"/>
                    <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>

                <!-- Brand -->
                <StackPanel Grid.Row="0" Margin="4,4,4,20">
                    <TextBlock Text="win-setup" FontSize="22" FontWeight="Bold" Foreground="#38BDF8"/>
                    <TextBlock Text="Windows PC Bootstrapper" FontSize="11" Foreground="#64748B" Margin="0,2,0,0"/>
                </StackPanel>

                <!-- Navigation Buttons -->
                <StackPanel Grid.Row="1">
                    <Button x:Name="NavAppsBtn" Background="#1E293B" BorderBrush="#38BDF8" BorderThickness="3,0,0,0" Padding="10,10" Margin="0,0,0,6" HorizontalContentAlignment="Stretch">
                        <Grid Width="178">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <TextBlock Text="Apps" FontSize="13" FontWeight="SemiBold" Foreground="#F8FAFC" VerticalAlignment="Center"/>
                            <Border Grid.Column="1" Background="#0EA5E9" CornerRadius="10" Padding="7,1" VerticalAlignment="Center">
                                <TextBlock x:Name="NavAppsCountText" Text="0" FontSize="10.5" FontWeight="Bold" Foreground="#FFFFFF"/>
                            </Border>
                        </Grid>
                    </Button>

                    <Button x:Name="NavChezmoiBtn" Background="Transparent" BorderThickness="0" Padding="10,10" Margin="0,0,0,6" HorizontalContentAlignment="Stretch">
                        <Grid Width="178">
                            <TextBlock Text="Chezmoi" FontSize="13" FontWeight="SemiBold" Foreground="#CBD5E1" VerticalAlignment="Center"/>
                        </Grid>
                    </Button>

                    <Button x:Name="NavLudusaviBtn" Background="Transparent" BorderThickness="0" Padding="10,10" Margin="0,0,0,6" HorizontalContentAlignment="Stretch">
                        <Grid Width="178">
                            <TextBlock Text="Ludusavi" FontSize="13" FontWeight="SemiBold" Foreground="#CBD5E1" VerticalAlignment="Center"/>
                        </Grid>
                    </Button>

                    <Button x:Name="NavLocationsBtn" Background="Transparent" BorderThickness="0" Padding="10,10" Margin="0,0,0,6" HorizontalContentAlignment="Stretch">
                        <Grid Width="178">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <TextBlock Text="Install Locations" FontSize="13" FontWeight="SemiBold" Foreground="#CBD5E1" VerticalAlignment="Center"/>
                            <Border Grid.Column="1" Background="#334155" CornerRadius="10" Padding="7,1" VerticalAlignment="Center">
                                <TextBlock x:Name="NavLocationsCountText" Text="0" FontSize="10.5" FontWeight="Bold" Foreground="#E2E8F0"/>
                            </Border>
                        </Grid>
                    </Button>
                </StackPanel>

                <!-- Sidebar Footer Info Card -->
                <Border Grid.Row="2" Background="#0B1120" BorderBrush="#1E293B" BorderThickness="1" CornerRadius="8" Padding="11">
                    <StackPanel>
                        <TextBlock Text="SYSTEM &amp; PROFILE" FontSize="10" FontWeight="Bold" Foreground="#64748B" Margin="0,0,0,6"/>
                        <TextBlock x:Name="SidebarVersionText" Text="Version: v1.3.0" FontSize="11.5" Foreground="#E2E8F0" Margin="0,0,0,3"/>
                        <Border x:Name="SidebarUpdateBadge" Visibility="Collapsed" Background="#1E3A8A" CornerRadius="4" Padding="6,2" Margin="0,2,0,4" HorizontalAlignment="Left">
                            <TextBlock x:Name="SidebarUpdateText" Text="Update available" FontSize="10.5" Foreground="#93C5FD"/>
                        </Border>
                        <TextBlock x:Name="SidebarSourceText" Text="Source: Local" FontSize="11" Foreground="#94A3B8" TextTrimming="CharacterEllipsis" Margin="0,0,0,3"/>
                        <TextBlock x:Name="SidebarProfileText" Text="Profile: Default" FontSize="11" Foreground="#38BDF8" TextTrimming="CharacterEllipsis" Margin="0,0,0,3"/>
                        <TextBlock x:Name="SidebarPrivilegeText" Text="Mode: Standard User" FontSize="11" Foreground="#94A3B8"/>
                    </StackPanel>
                </Border>
            </Grid>
        </Border>

        <!-- Right Main Content Area -->
        <Grid Grid.Column="1" Margin="16">
            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
                <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>

            <!-- Top Action Bar -->
            <Border Grid.Row="0" Background="#111827" BorderBrush="#1E293B" BorderThickness="1" CornerRadius="8" Padding="14,10" Margin="0,0,0,12">
                <Grid>
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <StackPanel VerticalAlignment="Center">
                        <TextBlock x:Name="PageTitleText" Text="Applications" FontSize="16" FontWeight="Bold" Foreground="#F8FAFC"/>
                        <TextBlock x:Name="PageSubtitleText" Text="Select apps to install or search WinGet online." FontSize="11.5" Foreground="#94A3B8"/>
                    </StackPanel>
                    <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                        <Button x:Name="DetectPcBtn" Content="Detect PC" Margin="0,0,6,0"/>
                        <Button x:Name="ImportProfileBtn" Content="Import Profile" Margin="0,0,6,0"/>
                        <Button x:Name="ExportProfileBtn" Content="Export Profile" Margin="0,0,6,0"/>
                        <Button x:Name="ExportAppsBtn" Content="Export PC Apps" Margin="0,0,6,0"/>
                        <Button x:Name="PreviewBtn" Content="Preview"/>
                    </StackPanel>
                </Grid>
            </Border>

            <!-- Stacked Navigation Views -->
            <Grid Grid.Row="1" Margin="0,0,0,12">
                <!-- View 1: Apps -->
                <Border x:Name="AppsView" Visibility="Visible" Background="#111827" BorderBrush="#1E293B" BorderThickness="1" CornerRadius="8" Padding="12">
                    <Grid>
                        <Grid.RowDefinitions>
                            <RowDefinition Height="Auto"/>
                            <RowDefinition Height="Auto"/>
                            <RowDefinition Height="Auto"/>
                            <RowDefinition Height="*"/>
                            <RowDefinition Height="Auto"/>
                        </Grid.RowDefinitions>

                        <!-- Search Box -->
                        <Grid Grid.Row="0" Margin="0,0,0,10">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <Grid Grid.Column="0">
                                <TextBox x:Name="SearchBox" FontSize="13"/>
                                <TextBlock x:Name="SearchPlaceholder" Text="Filter apps or press Enter to search WinGet online..." Foreground="#64748B" IsHitTestVisible="False" VerticalAlignment="Center" Margin="10,0,0,0"/>
                            </Grid>
                            <Button x:Name="SearchWingetBtn" Grid.Column="1" Content="Search WinGet" Margin="8,0,0,0" Padding="12,6"/>
                        </Grid>

                        <!-- Online Results Panel -->
                        <Border x:Name="OnlineResultsBorder" Grid.Row="1" Visibility="Collapsed" Background="#0B1120" BorderBrush="#0EA5E9" BorderThickness="1" CornerRadius="6" Padding="8" Margin="0,0,0,10">
                            <StackPanel>
                                <Grid Margin="0,0,0,6">
                                    <Grid.ColumnDefinitions>
                                        <ColumnDefinition Width="*"/>
                                        <ColumnDefinition Width="Auto"/>
                                    </Grid.ColumnDefinitions>
                                    <TextBlock x:Name="OnlineResultsTitle" Text="WinGet Online Results" FontSize="11.5" FontWeight="SemiBold" Foreground="#38BDF8" VerticalAlignment="Center"/>
                                    <Button x:Name="CloseOnlineResultsBtn" Grid.Column="1" Content="Clear" Padding="8,2"/>
                                </Grid>
                                <ScrollViewer MaxHeight="160" VerticalScrollBarVisibility="Auto">
                                    <StackPanel x:Name="OnlineResultsPanel"/>
                                </ScrollViewer>
                            </StackPanel>
                        </Border>

                        <!-- Toolbar + Status Filter Pills -->
                        <Grid Grid.Row="2" Margin="0,0,0,10">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="Auto"/>
                                <ColumnDefinition Width="Auto"/>
                                <ColumnDefinition Width="*"/>
                            </Grid.ColumnDefinitions>
                            <StackPanel Grid.Column="0" Orientation="Horizontal">
                                <Button x:Name="SelectAllBtn" Content="Select All" Margin="0,0,5,0" Padding="9,4"/>
                                <Button x:Name="DefaultsBtn" Content="Defaults" Margin="0,0,5,0" Padding="9,4"/>
                                <Button x:Name="ClearBtn" Content="Clear" Margin="0,0,12,0" Padding="9,4"/>
                            </StackPanel>
                            <StackPanel Grid.Column="1" Orientation="Horizontal">
                                <Button x:Name="FilterAllBtn" Content="All" Background="#0EA5E9" BorderThickness="0" Padding="9,4" Margin="0,0,4,0"/>
                                <Button x:Name="FilterSelectedBtn" Content="Selected" Padding="9,4" Margin="0,0,4,0"/>
                                <Button x:Name="FilterNotInstalledBtn" Content="Not Installed" Padding="9,4" Margin="0,0,4,0"/>
                                <Button x:Name="FilterInstalledBtn" Content="Installed" Padding="9,4"/>
                            </StackPanel>
                            <TextBlock x:Name="SelectionCountText" Grid.Column="2" Text="0 / 0 selected" Foreground="#94A3B8" HorizontalAlignment="Right" VerticalAlignment="Center" FontSize="12"/>
                        </Grid>

                        <!-- Categories List -->
                        <ScrollViewer Grid.Row="3" VerticalScrollBarVisibility="Auto">
                            <StackPanel x:Name="CategoriesPanel"/>
                        </ScrollViewer>

                        <!-- Bottom Options Strip -->
                        <Border Grid.Row="4" Background="#0B1120" BorderBrush="#1E293B" BorderThickness="1" CornerRadius="6" Padding="10,8" Margin="0,10,0,0">
                            <StackPanel Orientation="Horizontal">
                                <CheckBox x:Name="UpgradeCheckBox" Content="Upgrade already-installed apps" Margin="0,0,24,0"/>
                                <CheckBox x:Name="WinUtilCheckBox" Content="Launch Chris Titus WinUtil after setup (Admin)"/>
                            </StackPanel>
                        </Border>
                    </Grid>
                </Border>

                <!-- View 2: Chezmoi -->
                <Border x:Name="ChezmoiView" Visibility="Collapsed" Background="#111827" BorderBrush="#1E293B" BorderThickness="1" CornerRadius="8" Padding="16">
                    <ScrollViewer VerticalScrollBarVisibility="Auto">
                        <StackPanel>
                            <TextBlock Text="Chezmoi Dotfiles &amp; AI Configs" FontSize="16" FontWeight="SemiBold" Margin="0,0,0,4"/>
                            <TextBlock Text="Sync AI instructions, skills, editor settings, or any dotfiles across PCs via Git." FontSize="12" Foreground="#94A3B8" TextWrapping="Wrap" Margin="0,0,0,12"/>

                            <Grid Margin="0,0,0,10">
                                <TextBox x:Name="DotfilesRepoBox" ToolTip="Example: https://github.com/&lt;user&gt;/&lt;reponame&gt;.git (leave blank to skip)"/>
                                <TextBlock x:Name="DotfilesRepoPlaceholder" Text="https://github.com/&lt;user&gt;/&lt;reponame&gt;.git" Foreground="#64748B" IsHitTestVisible="False" VerticalAlignment="Center" Margin="10,0,0,0"/>
                            </Grid>

                            <CheckBox x:Name="CreateRepoCheckBox" Content="Create new private GitHub repo (via gh)" Margin="0,0,0,8"/>
                            <StackPanel x:Name="NewRepoNamePanel" Visibility="Collapsed" Margin="0,0,0,12">
                                <Grid Margin="0,0,0,4">
                                    <TextBox x:Name="NewRepoNameBox"/>
                                    <TextBlock x:Name="NewRepoNamePlaceholder" Text="Repo name (leave blank for 'dotfiles')" Foreground="#64748B" IsHitTestVisible="False" VerticalAlignment="Center" Margin="10,0,0,0"/>
                                </Grid>
                                <TextBlock Text="Creates private repo + autoCommit/autoPush + .chezmoiignore + sync-chezmoi.ps1." FontSize="11" Foreground="#64748B" TextWrapping="Wrap"/>
                            </StackPanel>

                            <TextBlock Text="Configs to Track (Optional - chezmoi add)" FontSize="13" FontWeight="SemiBold" Margin="0,4,0,2"/>
                            <TextBlock Text="Detected on this PC or loaded from profile." FontSize="11" Foreground="#64748B" Margin="0,0,0,6"/>
                            <Border Background="#0B1120" BorderBrush="#334155" BorderThickness="1" CornerRadius="6" Padding="8" Margin="0,0,0,14">
                                <ScrollViewer MaxHeight="200" VerticalScrollBarVisibility="Auto">
                                    <StackPanel x:Name="TrackedPathsPanel"/>
                                </ScrollViewer>
                            </Border>

                            <CheckBox x:Name="ChezmoiAutoSyncCheckBox" Content="Auto-pull / sync Chezmoi on Windows startup" Margin="0,0,0,6"/>
                            <TextBlock x:Name="ChezmoiTaskStatusText" Text="Checking SyncChezmoiDotfiles task..." FontSize="11" Foreground="#94A3B8"/>
                        </StackPanel>
                    </ScrollViewer>
                </Border>

                <!-- View 3: Ludusavi -->
                <Border x:Name="LudusaviView" Visibility="Collapsed" Background="#111827" BorderBrush="#1E293B" BorderThickness="1" CornerRadius="8" Padding="16">
                    <StackPanel>
                        <TextBlock Text="Ludusavi Game Saves &amp; Cloud Sync" FontSize="16" FontWeight="SemiBold" Margin="0,0,0,4"/>
                        <TextBlock Text="Custom backup directory (leave blank for Ludusavi default). Pointing this to OneDrive or another cloud folder syncs saves across PCs automatically." FontSize="12" Foreground="#94A3B8" TextWrapping="Wrap" Margin="0,0,0,12"/>

                        <Grid Margin="0,0,0,10">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <TextBox x:Name="BackupPathBox" Margin="0,0,8,0"/>
                            <Button x:Name="BrowseBackupBtn" Grid.Column="1" Content="Browse..."/>
                        </Grid>

                        <Button x:Name="UseCloudBtn" Content="Use OneDrive" IsEnabled="False" HorizontalAlignment="Left" Padding="12,6" Margin="0,0,0,14"/>
                        <CheckBox x:Name="LudusaviAutoBackupCheckBox" Content="Auto-backup Ludusavi saves on Windows startup" Margin="0,0,0,6"/>
                        <TextBlock x:Name="LudusaviTaskStatusText" Text="Checking LudusaviAutoBackup task..." FontSize="11" Foreground="#94A3B8"/>
                    </StackPanel>
                </Border>

                <!-- View 4: Install Locations -->
                <Border x:Name="LocationsView" Visibility="Collapsed" Background="#111827" BorderBrush="#1E293B" BorderThickness="1" CornerRadius="8" Padding="12">
                    <Grid>
                        <Grid.RowDefinitions>
                            <RowDefinition Height="Auto"/>
                            <RowDefinition Height="*"/>
                        </Grid.RowDefinitions>
                        <TextBlock Grid.Row="0" Text="Drag one or more apps from the left onto a folder on the right (or select apps and click Assign). Unassigned apps install to your default C: drive. Note: some installers ignore custom locations and fall back to C:." FontSize="11.5" Foreground="#94A3B8" TextWrapping="Wrap" Margin="0,0,0,10"/>

                        <Grid Grid.Row="1">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="52*"/>
                                <ColumnDefinition Width="12"/>
                                <ColumnDefinition Width="48*"/>
                            </Grid.ColumnDefinitions>

                            <!-- Left: Selected Apps -->
                            <Border Grid.Column="0" Background="#0B1120" BorderBrush="#334155" BorderThickness="1" CornerRadius="6" Padding="8">
                                <Grid>
                                    <Grid.RowDefinitions>
                                        <RowDefinition Height="Auto"/>
                                        <RowDefinition Height="*"/>
                                    </Grid.RowDefinitions>
                                    <TextBlock Grid.Row="0" Text="Selected Apps (multi-select &amp; drag)" FontSize="12" FontWeight="SemiBold" Foreground="#CBD5E1" Margin="0,0,0,6"/>
                                    <ListBox x:Name="LocationAppsList" Grid.Row="1" SelectionMode="Extended" BorderThickness="0"/>
                                </Grid>
                            </Border>

                            <!-- Right: Target Folders -->
                            <Border Grid.Column="2" Background="#0B1120" BorderBrush="#334155" BorderThickness="1" CornerRadius="6" Padding="8">
                                <Grid>
                                    <Grid.RowDefinitions>
                                        <RowDefinition Height="Auto"/>
                                        <RowDefinition Height="Auto"/>
                                        <RowDefinition Height="*"/>
                                    </Grid.RowDefinitions>

                                    <StackPanel Grid.Row="0" Orientation="Horizontal" Margin="0,0,0,8">
                                        <Button x:Name="AddFolderBtn" Content="+ Add Folder" Margin="0,0,6,0"/>
                                        <Button x:Name="AssignSelectedBtn" Content="Assign Selected" Margin="0,0,6,0"/>
                                        <Button x:Name="ResetSelectedBtn" Content="Reset to C:"/>
                                    </StackPanel>

                                    <Border x:Name="DefaultDropBorder" Grid.Row="1" AllowDrop="True" Background="#1E293B" BorderBrush="#334155" BorderThickness="1" CornerRadius="6" Padding="10,8" Margin="0,0,0,8">
                                        <TextBlock Text="Default (C: Drive) - Drop here to reset" FontSize="12" Foreground="#94A3B8" HorizontalAlignment="Center"/>
                                    </Border>

                                    <ScrollViewer Grid.Row="2" VerticalScrollBarVisibility="Auto">
                                        <StackPanel x:Name="DropFoldersPanel"/>
                                    </ScrollViewer>
                                </Grid>
                            </Border>
                        </Grid>
                    </Grid>
                </Border>
            </Grid>

            <!-- Bottom Runner, Dual Progress & Collapsible Log Drawer -->
            <Border Grid.Row="2" Background="#111827" BorderBrush="#1E293B" BorderThickness="1" CornerRadius="8" Padding="12">
                <Grid>
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                    </Grid.RowDefinitions>

                    <!-- Stats Strip -->
                    <Grid Grid.Row="0" Margin="0,0,0,8">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="Auto"/>
                            <ColumnDefinition Width="Auto"/>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <Border x:Name="PhaseBadge" Grid.Column="0" Background="#334155" CornerRadius="4" Padding="8,2" Margin="0,0,10,0" VerticalAlignment="Center">
                            <TextBlock x:Name="PhaseText" Text="Idle" FontSize="11" FontWeight="SemiBold" Foreground="#F8FAFC"/>
                        </Border>
                        <TextBlock x:Name="NetSpeedText" Grid.Column="1" Text="Net: DL 0 KB/s" Foreground="#38BDF8" FontSize="11.5" VerticalAlignment="Center" Margin="0,0,14,0"/>
                        <TextBlock x:Name="CountersText" Grid.Column="2" Text="Done: 0 | Skipped: 0 | Failed: 0" Foreground="#94A3B8" FontSize="11.5" VerticalAlignment="Center"/>
                        <TextBlock x:Name="ElapsedText" Grid.Column="3" Text="00:00" Foreground="#94A3B8" FontSize="11.5" VerticalAlignment="Center"/>
                    </Grid>

                    <!-- Current App Progress -->
                    <Grid Grid.Row="1" Margin="0,0,0,5">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="260"/>
                        </Grid.ColumnDefinitions>
                        <TextBlock x:Name="CurrentAppText" Grid.Column="0" Text="Current: Idle" Foreground="#E2E8F0" FontSize="11.5" TextTrimming="CharacterEllipsis" VerticalAlignment="Center" Margin="0,0,10,0"/>
                        <ProgressBar x:Name="CurrentAppProgressBar" Grid.Column="1" Height="7" Minimum="0" Maximum="100" Value="0" Background="#0B1120" Foreground="#38BDF8" BorderThickness="0" VerticalAlignment="Center"/>
                    </Grid>

                    <!-- Queue Overall Progress -->
                    <Grid Grid.Row="2" Margin="0,0,0,8">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="260"/>
                        </Grid.ColumnDefinitions>
                        <TextBlock x:Name="OverallProgressText" Grid.Column="0" Text="Queue: 0 / 0" Foreground="#94A3B8" FontSize="11.5" TextTrimming="CharacterEllipsis" VerticalAlignment="Center" Margin="0,0,10,0"/>
                        <ProgressBar x:Name="MainProgressBar" Grid.Column="1" Height="7" Minimum="0" Maximum="100" Value="0" Background="#0B1120" Foreground="#10B981" BorderThickness="0" VerticalAlignment="Center"/>
                    </Grid>

                    <!-- Collapsible Log Drawer -->
                    <Border x:Name="LogDrawerBorder" Grid.Row="3" Visibility="Collapsed" Height="145" Margin="0,0,0,8">
                        <TextBox x:Name="LogTextBox" IsReadOnly="True" FontFamily="Consolas" FontSize="11.5" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto" AcceptsReturn="True"/>
                    </Border>

                    <!-- Footer Actions -->
                    <Grid Grid.Row="4">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="Auto"/>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <StackPanel Grid.Column="0" Orientation="Horizontal" Margin="0,0,10,0">
                            <Button x:Name="ToggleLogBtn" Content="Show Log" Margin="0,0,6,0"/>
                            <Button x:Name="CopyLogBtn" Content="Copy Log" Margin="0,0,6,0"/>
                            <Button x:Name="OpenLogBtn" Content="Open Log"/>
                        </StackPanel>
                        <TextBlock x:Name="StatusText" Grid.Column="1" Text="Ready" Foreground="#94A3B8" VerticalAlignment="Center" FontSize="12" TextTrimming="CharacterEllipsis"/>
                        <StackPanel Grid.Column="2" Orientation="Horizontal">
                            <Button x:Name="RetryBtn" Content="Retry" Style="{StaticResource WarnButton}" IsEnabled="False" Margin="0,0,8,0"/>
                            <Button x:Name="CancelBtn" Content="Cancel" Style="{StaticResource DangerButton}" IsEnabled="False" Margin="0,0,8,0"/>
                            <Button x:Name="InstallBtn" Content="Apply / Install" Style="{StaticResource PrimaryButton}"/>
                        </StackPanel>
                    </Grid>
                </Grid>
            </Border>
        </Grid>
    </Grid>
</Window>
'@

    $xmlDoc = [xml]$xaml
    $reader = New-Object System.Xml.XmlNodeReader ($xmlDoc)
    $window = [Windows.Markup.XamlReader]::Load($reader)

    $ctrl = @{
        NavAppsBtn                 = $window.FindName('NavAppsBtn')
        NavAppsCountText           = $window.FindName('NavAppsCountText')
        NavChezmoiBtn              = $window.FindName('NavChezmoiBtn')
        NavLudusaviBtn             = $window.FindName('NavLudusaviBtn')
        NavLocationsBtn            = $window.FindName('NavLocationsBtn')
        NavLocationsCountText      = $window.FindName('NavLocationsCountText')
        SidebarVersionText         = $window.FindName('SidebarVersionText')
        SidebarUpdateBadge         = $window.FindName('SidebarUpdateBadge')
        SidebarUpdateText          = $window.FindName('SidebarUpdateText')
        SidebarSourceText          = $window.FindName('SidebarSourceText')
        SidebarProfileText         = $window.FindName('SidebarProfileText')
        SidebarPrivilegeText       = $window.FindName('SidebarPrivilegeText')
        PageTitleText              = $window.FindName('PageTitleText')
        PageSubtitleText           = $window.FindName('PageSubtitleText')
        DetectPcBtn                = $window.FindName('DetectPcBtn')
        ImportProfileBtn           = $window.FindName('ImportProfileBtn')
        ExportProfileBtn           = $window.FindName('ExportProfileBtn')
        ExportAppsBtn              = $window.FindName('ExportAppsBtn')
        PreviewBtn                 = $window.FindName('PreviewBtn')
        AppsView                   = $window.FindName('AppsView')
        ChezmoiView                = $window.FindName('ChezmoiView')
        LudusaviView               = $window.FindName('LudusaviView')
        LocationsView              = $window.FindName('LocationsView')
        SearchBox                  = $window.FindName('SearchBox')
        SearchPlaceholder          = $window.FindName('SearchPlaceholder')
        SearchWingetBtn            = $window.FindName('SearchWingetBtn')
        OnlineResultsBorder        = $window.FindName('OnlineResultsBorder')
        OnlineResultsTitle         = $window.FindName('OnlineResultsTitle')
        OnlineResultsPanel         = $window.FindName('OnlineResultsPanel')
        CloseOnlineResultsBtn      = $window.FindName('CloseOnlineResultsBtn')
        SelectAllBtn               = $window.FindName('SelectAllBtn')
        DefaultsBtn                = $window.FindName('DefaultsBtn')
        ClearBtn                   = $window.FindName('ClearBtn')
        FilterAllBtn               = $window.FindName('FilterAllBtn')
        FilterSelectedBtn          = $window.FindName('FilterSelectedBtn')
        FilterNotInstalledBtn      = $window.FindName('FilterNotInstalledBtn')
        FilterInstalledBtn         = $window.FindName('FilterInstalledBtn')
        SelectionCount             = $window.FindName('SelectionCountText')
        CategoriesPanel            = $window.FindName('CategoriesPanel')
        DotfilesRepoBox            = $window.FindName('DotfilesRepoBox')
        DotfilesRepoPlaceholder    = $window.FindName('DotfilesRepoPlaceholder')
        CreateRepoCheckBox         = $window.FindName('CreateRepoCheckBox')
        NewRepoNamePanel           = $window.FindName('NewRepoNamePanel')
        NewRepoNameBox             = $window.FindName('NewRepoNameBox')
        NewRepoNamePlaceholder     = $window.FindName('NewRepoNamePlaceholder')
        TrackedPathsPanel          = $window.FindName('TrackedPathsPanel')
        ChezmoiTaskStatusText      = $window.FindName('ChezmoiTaskStatusText')
        BackupPathBox              = $window.FindName('BackupPathBox')
        BrowseBackupBtn            = $window.FindName('BrowseBackupBtn')
        UseCloudBtn                = $window.FindName('UseCloudBtn')
        UpgradeCheckBox            = $window.FindName('UpgradeCheckBox')
        ChezmoiAutoSyncCheckBox    = $window.FindName('ChezmoiAutoSyncCheckBox')
        LudusaviAutoBackupCheckBox = $window.FindName('LudusaviAutoBackupCheckBox')
        LudusaviTaskStatusText     = $window.FindName('LudusaviTaskStatusText')
        WinUtilCheckBox            = $window.FindName('WinUtilCheckBox')
        LocationAppsList           = $window.FindName('LocationAppsList')
        AddFolderBtn               = $window.FindName('AddFolderBtn')
        AssignSelectedBtn          = $window.FindName('AssignSelectedBtn')
        ResetSelectedBtn           = $window.FindName('ResetSelectedBtn')
        DefaultDropBorder          = $window.FindName('DefaultDropBorder')
        DropFoldersPanel           = $window.FindName('DropFoldersPanel')
        PhaseBadge                 = $window.FindName('PhaseBadge')
        PhaseText                  = $window.FindName('PhaseText')
        NetSpeedText               = $window.FindName('NetSpeedText')
        CountersText               = $window.FindName('CountersText')
        ElapsedText                = $window.FindName('ElapsedText')
        CurrentAppText             = $window.FindName('CurrentAppText')
        CurrentAppProgressBar      = $window.FindName('CurrentAppProgressBar')
        OverallProgressText        = $window.FindName('OverallProgressText')
        MainProgressBar            = $window.FindName('MainProgressBar')
        LogDrawerBorder            = $window.FindName('LogDrawerBorder')
        LogTextBox                 = $window.FindName('LogTextBox')
        ToggleLogBtn               = $window.FindName('ToggleLogBtn')
        CopyLogBtn                 = $window.FindName('CopyLogBtn')
        OpenLogBtn                 = $window.FindName('OpenLogBtn')
        StatusText                 = $window.FindName('StatusText')
        RetryBtn                   = $window.FindName('RetryBtn')
        CancelBtn                  = $window.FindName('CancelBtn')
        InstallBtn                 = $window.FindName('InstallBtn')
    }

    $ctrl.SidebarVersionText.Text = "Version: v$ScriptVersion"
    $ctrl.SidebarSourceText.Text = "Source: $SourceLabel"
    $ctrl.SidebarProfileText.Text = "Profile: $InitialProfileName"
    $ctrl.SidebarPrivilegeText.Text = if (Test-IsAdministrator) { 'Mode: Administrator' } else { 'Mode: Standard User' }

    $ctrl.DotfilesRepoBox.Text = $InitialDotfilesRepo
    $ctrl.NewRepoNameBox.Text = $InitialNewRepoName
    $ctrl.CreateRepoCheckBox.IsChecked = $InitialCreateRepo
    $ctrl.BackupPathBox.Text = $InitialBackupPath
    $ctrl.UpgradeCheckBox.IsChecked = $InitialUpgrade
    $ctrl.ChezmoiAutoSyncCheckBox.IsChecked = $InitialChezmoiTask
    $ctrl.LudusaviAutoBackupCheckBox.IsChecked = $InitialLudusaviTask
    $ctrl.WinUtilCheckBox.IsChecked = $InitialWinUtil

    $updateRepoPlaceholders = {
        $ctrl.DotfilesRepoPlaceholder.Visibility = if ([string]::IsNullOrEmpty($ctrl.DotfilesRepoBox.Text)) {
            [System.Windows.Visibility]::Visible
        } else {
            [System.Windows.Visibility]::Collapsed
        }
        $ctrl.NewRepoNamePlaceholder.Visibility = if ([string]::IsNullOrEmpty($ctrl.NewRepoNameBox.Text)) {
            [System.Windows.Visibility]::Visible
        } else {
            [System.Windows.Visibility]::Collapsed
        }
    }

    $syncCreateRepoUi = {
        $creating = [bool]$ctrl.CreateRepoCheckBox.IsChecked
        $ctrl.NewRepoNamePanel.Visibility = if ($creating) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
        $ctrl.DotfilesRepoBox.IsEnabled = (-not $creating)
    }

    $ctrl.DotfilesRepoBox.Add_TextChanged($updateRepoPlaceholders)
    $ctrl.NewRepoNameBox.Add_TextChanged($updateRepoPlaceholders)
    $ctrl.CreateRepoCheckBox.Add_Checked($syncCreateRepoUi)
    $ctrl.CreateRepoCheckBox.Add_Unchecked($syncCreateRepoUi)
    & $updateRepoPlaceholders
    & $syncCreateRepoUi

    $appEntries = New-Object System.Collections.Generic.List[object]
    $categoryCards = New-Object System.Collections.Generic.List[object]
    $activeStatusFilter = 'all'

    $updateSelectionCount = {
        $checked = ($appEntries | Where-Object { $_.CheckBox.IsChecked -eq $true }).Count
        $ctrl.SelectionCount.Text = "$checked / $($appEntries.Count) selected"
        $ctrl.NavAppsCountText.Text = "$checked"
    }

    $brushCardBg = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#0B1120')
    $brushBorder = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#1E293B')
    $brushMuted = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#94A3B8')
    $brushBadgeBg = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#14532D')
    $brushBadgeFg = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#86EFAC')
    $brushCheckingBg = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#1E293B')
    $brushNavActiveBg = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#1E293B')
    $brushAccent = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#38BDF8')
    $brushPillActive = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#0EA5E9')
    $brushTransparent = [System.Windows.Media.Brushes]::Transparent

    $catColors = @{
        'core'     = '#0284C7'
        'browsers' = '#EA580C'
        'dev'      = '#7C3AED'
        'tools'    = '#0D9488'
        'gaming'   = '#DB2777'
        'custom'   = '#D97706'
        'profile'  = '#4F46E5'
    }

    $newAppIconElement = {
        param([object]$AppObj, [string]$CatKey)
        $hex = if ($catColors.ContainsKey($CatKey.ToLowerInvariant())) { $catColors[$CatKey.ToLowerInvariant()] } else { '#334155' }
        $iconHost = New-Object System.Windows.Controls.Border
        $iconHost.Width = 18
        $iconHost.Height = 18
        $iconHost.CornerRadius = New-Object System.Windows.CornerRadius(4)
        $iconHost.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString($hex)
        $iconHost.Margin = New-Object System.Windows.Thickness(0, 0, 7, 0)
        $iconHost.VerticalAlignment = [System.Windows.VerticalAlignment]::Center

        $grid = New-Object System.Windows.Controls.Grid
        $cleanName = ([string]$AppObj.name).Trim()
        $monogram = if ($cleanName.Length -ge 2) { $cleanName.Substring(0, 2).ToUpperInvariant() } elseif ($cleanName.Length -eq 1) { $cleanName.ToUpperInvariant() } else { '?' }
        $monoTb = New-Object System.Windows.Controls.TextBlock
        $monoTb.Text = $monogram
        $monoTb.FontSize = 8.5
        $monoTb.FontWeight = [System.Windows.FontWeights]::Bold
        $monoTb.Foreground = [System.Windows.Media.Brushes]::White
        $monoTb.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Center
        $monoTb.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
        $grid.Children.Add($monoTb) | Out-Null

        $domainVal = ''
        if ($null -ne $AppObj.PSObject.Properties['domain'] -and -not [string]::IsNullOrWhiteSpace($AppObj.domain)) {
            $domainVal = [string]$AppObj.domain
        }
        if (-not [string]::IsNullOrWhiteSpace($domainVal)) {
            try {
                $img = New-Object System.Windows.Controls.Image
                $img.Width = 16
                $img.Height = 16
                $img.Visibility = [System.Windows.Visibility]::Collapsed
                $img.Stretch = [System.Windows.Media.Stretch]::Uniform

                $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
                $bmp.BeginInit()
                $bmp.UriSource = New-Object System.Uri("https://www.google.com/s2/favicons?domain=$domainVal&sz=64")
                $bmp.CreateOptions = [System.Windows.Media.Imaging.BitmapCreateOptions]::IgnoreColorProfile
                $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
                $bmp.EndInit()

                $bmp.Add_DownloadCompleted({
                    param($s, $e)
                    $img.Visibility = [System.Windows.Visibility]::Visible
                    $monoTb.Visibility = [System.Windows.Visibility]::Collapsed
                    $iconHost.Background = $brushTransparent
                }.GetNewClosure())
                $bmp.Add_DownloadFailed({
                    param($s, $e)
                    $img.Visibility = [System.Windows.Visibility]::Collapsed
                }.GetNewClosure())

                $img.Source = $bmp
                $grid.Children.Add($img) | Out-Null
            } catch {}
        }

        $iconHost.Child = $grid
        return $iconHost
    }

    foreach ($catProp in $AppsConfig.categories.PSObject.Properties) {
        $catName = $catProp.Name
        $catCard = New-Object System.Windows.Controls.Border
        $catCard.Background = $brushCardBg
        $catCard.BorderBrush = $brushBorder
        $catCard.BorderThickness = New-Object System.Windows.Thickness(1)
        $catCard.CornerRadius = New-Object System.Windows.CornerRadius(6)
        $catCard.Padding = New-Object System.Windows.Thickness(10)
        $catCard.Margin = New-Object System.Windows.Thickness(0, 0, 0, 10)

        $catStack = New-Object System.Windows.Controls.StackPanel
        $catHeader = New-Object System.Windows.Controls.Grid
        $catHeader.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
        $colLeft = New-Object System.Windows.Controls.ColumnDefinition
        $colLeft.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
        $colRight = New-Object System.Windows.Controls.ColumnDefinition
        $colRight.Width = [System.Windows.GridLength]::Auto
        $catHeader.ColumnDefinitions.Add($colLeft)
        $catHeader.ColumnDefinitions.Add($colRight)

        $catTitle = New-Object System.Windows.Controls.TextBlock
        $catTitle.Text = $catName.ToUpperInvariant()
        $catTitle.FontSize = 12
        $catTitle.FontWeight = [System.Windows.FontWeights]::Bold
        $catTitle.Foreground = $brushMuted
        $catTitle.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
        [System.Windows.Controls.Grid]::SetColumn($catTitle, 0)
        $catHeader.Children.Add($catTitle) | Out-Null

        $catBtns = New-Object System.Windows.Controls.StackPanel
        $catBtns.Orientation = [System.Windows.Controls.Orientation]::Horizontal
        [System.Windows.Controls.Grid]::SetColumn($catBtns, 1)

        $btnCatAll = New-Object System.Windows.Controls.Button
        $btnCatAll.Content = 'All'
        $btnCatAll.Padding = New-Object System.Windows.Thickness(8, 2, 8, 2)
        $btnCatAll.Margin = New-Object System.Windows.Thickness(0, 0, 4, 0)
        $btnCatAll.Tag = $catName

        $btnCatNone = New-Object System.Windows.Controls.Button
        $btnCatNone.Content = 'None'
        $btnCatNone.Padding = New-Object System.Windows.Thickness(8, 2, 8, 2)
        $btnCatNone.Tag = $catName

        $catBtns.Children.Add($btnCatAll) | Out-Null
        $catBtns.Children.Add($btnCatNone) | Out-Null
        $catHeader.Children.Add($catBtns) | Out-Null
        $catStack.Children.Add($catHeader) | Out-Null

        $uniformGrid = New-Object System.Windows.Controls.Primitives.UniformGrid
        $uniformGrid.Columns = 2

        $catEntries = New-Object System.Collections.Generic.List[object]

        foreach ($app in $catProp.Value) {
            $rowGrid = New-Object System.Windows.Controls.Grid
            $rowGrid.Margin = New-Object System.Windows.Thickness(0, 3, 8, 3)

            $c0 = New-Object System.Windows.Controls.ColumnDefinition
            $c0.Width = [System.Windows.GridLength]::Auto
            $c1 = New-Object System.Windows.Controls.ColumnDefinition
            $c1.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
            $c2 = New-Object System.Windows.Controls.ColumnDefinition
            $c2.Width = [System.Windows.GridLength]::Auto
            $rowGrid.ColumnDefinitions.Add($c0)
            $rowGrid.ColumnDefinitions.Add($c1)
            $rowGrid.ColumnDefinitions.Add($c2)

            $iconEl = & $newAppIconElement $app $catName
            [System.Windows.Controls.Grid]::SetColumn($iconEl, 0)

            $cb = New-Object System.Windows.Controls.CheckBox
            $cb.Content = [string]$app.name
            $isSelfUpd = ($null -ne $app.PSObject.Properties['selfUpdating'] -and [bool]$app.selfUpdating)
            $cb.ToolTip = if ($isSelfUpd) { "$($app.id) (uses built-in self-updater)" } else { [string]$app.id }
            $cb.IsChecked = [bool]$app.enabled
            $cb.Add_Checked($updateSelectionCount)
            $cb.Add_Unchecked($updateSelectionCount)
            [System.Windows.Controls.Grid]::SetColumn($cb, 1)

            $badgeBorder = New-Object System.Windows.Controls.Border
            $badgeBorder.Background = $brushCheckingBg
            $badgeBorder.CornerRadius = New-Object System.Windows.CornerRadius(4)
            $badgeBorder.Padding = New-Object System.Windows.Thickness(6, 1, 6, 1)
            $badgeBorder.Margin = New-Object System.Windows.Thickness(6, 0, 0, 0)
            $badgeBorder.VerticalAlignment = [System.Windows.VerticalAlignment]::Center

            $badgeText = New-Object System.Windows.Controls.TextBlock
            $badgeText.Text = 'Checking...'
            $badgeText.FontSize = 10
            $badgeText.Foreground = $brushMuted
            $badgeBorder.Child = $badgeText
            [System.Windows.Controls.Grid]::SetColumn($badgeBorder, 2)

            $rowGrid.Children.Add($iconEl) | Out-Null
            $rowGrid.Children.Add($cb) | Out-Null
            $rowGrid.Children.Add($badgeBorder) | Out-Null
            $uniformGrid.Children.Add($rowGrid) | Out-Null

            $entry = [PSCustomObject]@{
                App         = $app
                Category    = $catName
                RowGrid     = $rowGrid
                CheckBox    = $cb
                BadgeBorder = $badgeBorder
                BadgeText   = $badgeText
                IsInstalled = $false
            }
            $appEntries.Add($entry)
            $catEntries.Add($entry)
        }

        $btnCatAll.Add_Click({
            param($sender, $e)
            $targetCat = [string]$sender.Tag
            foreach ($item in $appEntries) {
                if ($item.Category -eq $targetCat -and $item.RowGrid.Visibility -eq [System.Windows.Visibility]::Visible) {
                    $item.CheckBox.IsChecked = $true
                }
            }
            & $updateSelectionCount
        })

        $btnCatNone.Add_Click({
            param($sender, $e)
            $targetCat = [string]$sender.Tag
            foreach ($item in $appEntries) {
                if ($item.Category -eq $targetCat -and $item.RowGrid.Visibility -eq [System.Windows.Visibility]::Visible) {
                    $item.CheckBox.IsChecked = $false
                }
            }
            & $updateSelectionCount
        })

        $catStack.Children.Add($uniformGrid) | Out-Null
        $catCard.Child = $catStack
        $ctrl.CategoriesPanel.Children.Add($catCard) | Out-Null

        $categoryCards.Add([PSCustomObject]@{
            Category = $catName
            Card     = $catCard
            Entries  = $catEntries
        })
    }

    & $updateSelectionCount

    $applyAppFilters = {
        $query = $ctrl.SearchBox.Text.Trim()
        $ctrl.SearchPlaceholder.Visibility = if ([string]::IsNullOrEmpty($query)) {
            [System.Windows.Visibility]::Visible
        } else {
            [System.Windows.Visibility]::Collapsed
        }

        foreach ($card in $categoryCards) {
            $visibleInCat = 0
            foreach ($entry in $card.Entries) {
                $textMatch = [string]::IsNullOrEmpty($query) -or
                    ($entry.App.name.IndexOf($query, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                    ($entry.App.id.IndexOf($query, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)

                $statusMatch = switch ($activeStatusFilter) {
                    'selected'      { $entry.CheckBox.IsChecked -eq $true }
                    'installed'     { [bool]$entry.IsInstalled }
                    'not_installed' { -not [bool]$entry.IsInstalled }
                    default         { $true }
                }

                if ($textMatch -and $statusMatch) {
                    $entry.RowGrid.Visibility = [System.Windows.Visibility]::Visible
                    $visibleInCat++
                } else {
                    $entry.RowGrid.Visibility = [System.Windows.Visibility]::Collapsed
                }
            }
            $card.Card.Visibility = if ($visibleInCat -gt 0) {
                [System.Windows.Visibility]::Visible
            } else {
                [System.Windows.Visibility]::Collapsed
            }
        }
    }

    $setFilterPill = {
        param([string]$FilterKey)
        $script:activeStatusFilter = $FilterKey
        $activeStatusFilter = $FilterKey
        $pillMap = @{
            'all'           = $ctrl.FilterAllBtn
            'selected'      = $ctrl.FilterSelectedBtn
            'not_installed' = $ctrl.FilterNotInstalledBtn
            'installed'     = $ctrl.FilterInstalledBtn
        }
        foreach ($pk in $pillMap.Keys) {
            $btn = $pillMap[$pk]
            if ($pk -eq $FilterKey) {
                $btn.Background = $brushPillActive
                $btn.BorderThickness = New-Object System.Windows.Thickness(0)
            } else {
                $btn.Background = $brushCheckingBg
                $btn.BorderThickness = New-Object System.Windows.Thickness(1)
            }
        }
        & $applyAppFilters
    }

    $ctrl.FilterAllBtn.Add_Click({ & $setFilterPill 'all' })
    $ctrl.FilterSelectedBtn.Add_Click({ & $setFilterPill 'selected' })
    $ctrl.FilterNotInstalledBtn.Add_Click({ & $setFilterPill 'not_installed' })
    $ctrl.FilterInstalledBtn.Add_Click({ & $setFilterPill 'installed' })
    $ctrl.SearchBox.Add_TextChanged($applyAppFilters)

    # Global Selection Buttons
    $ctrl.SelectAllBtn.Add_Click({
        foreach ($entry in $appEntries) {
            if ($entry.RowGrid.Visibility -eq [System.Windows.Visibility]::Visible) {
                $entry.CheckBox.IsChecked = $true
            }
        }
        & $updateSelectionCount
    })

    $ctrl.DefaultsBtn.Add_Click({
        foreach ($entry in $appEntries) {
            $entry.CheckBox.IsChecked = [bool]$entry.App.enabled
        }
        & $updateSelectionCount
    })

    $ctrl.ClearBtn.Add_Click({
        foreach ($entry in $appEntries) {
            if ($entry.RowGrid.Visibility -eq [System.Windows.Visibility]::Visible) {
                $entry.CheckBox.IsChecked = $false
            }
        }
        & $updateSelectionCount
    })

    $ctrl.BrowseBackupBtn.Add_Click({
        $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
        $dlg.Description = 'Select Ludusavi Game Saves Backup Folder'
        if (-not [string]::IsNullOrWhiteSpace($ctrl.BackupPathBox.Text) -and (Test-Path -LiteralPath $ctrl.BackupPathBox.Text)) {
            $dlg.SelectedPath = $ctrl.BackupPathBox.Text
        }
        if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $ctrl.BackupPathBox.Text = $dlg.SelectedPath
        }
    })

    # Synchronized state for background scan & install runner
    $sync = [hashtable]::Synchronized(@{
        LogQueue                   = (New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]')
        ProgressValue              = 0
        StatusMessage              = 'Ready'
        Phase                      = 'Idle'
        DoneCount                  = 0
        SkippedCount               = 0
        FailedCount                = 0
        AppLabel                   = 'Idle'
        AppProgress                = 0
        AppDetail                  = ''
        AppIndeterminate           = $false
        QueueTotal                 = 0
        RunStartTime               = $null
        LastNetBytes               = (Get-TotalNetworkBytesReceived)
        LastNetSampleTime          = (Get-Date)
        LogFilePath                = (Join-Path $env:TEMP ("win-setup-" + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.log'))
        CancelRequested            = $false
        RetryCurrentRequested      = $false
        FailedApps                 = (New-Object System.Collections.Generic.List[object])
        RemoteVersion              = ''
        IsRunning                  = $false
        InstallDone                = $false
        RunWinUtilAfter            = $false
        ScanDone                   = $false
        InstalledIds               = $null
        LastWingetMap              = $null
        DetectedSetup              = $null
        DetectedCloudRoot          = ''
        ProfileConfigureYaml       = $true
        ProfileRegisterChezmoiTask = $true
        ProfileRegisterLudusaviTask = $true
        ProfileChezmoiDelay        = 20
        ProfileLudusaviDelay       = 30
        SearchDone                 = $false
        SearchQuery                = ''
        SearchResults              = $null
        SearchError                = ''
        SearchPS                   = $null
        SearchAsync                = $null
        ActivePS                   = $null
        ActiveAsync                = $null
        ScanPS                     = $null
        ScanAsync                  = $null
    })

    $addDynamicApp = {
        param(
            [string]$CategoryName = 'custom',
            [Parameter(Mandatory = $true)][string]$AppId,
            [string]$AppName = ''
        )

        $displayName = if ([string]::IsNullOrWhiteSpace($AppName)) { $AppId } else { $AppName }
        $existing = $appEntries | Where-Object { $_.App.id.Equals($AppId, [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
        if ($null -ne $existing) {
            $existing.CheckBox.IsChecked = $true
            $existing.RowGrid.Visibility = [System.Windows.Visibility]::Visible
            & $updateSelectionCount
            return
        }

        $catKey = $CategoryName.ToLowerInvariant()
        $catCardObj = $categoryCards | Where-Object { $_.Category.ToLowerInvariant() -eq $catKey } | Select-Object -First 1
        $uniformGrid = $null

        if ($null -eq $catCardObj) {
            $catCard = New-Object System.Windows.Controls.Border
            $catCard.Background = $brushCardBg
            $catCard.BorderBrush = $brushBorder
            $catCard.BorderThickness = New-Object System.Windows.Thickness(1)
            $catCard.CornerRadius = New-Object System.Windows.CornerRadius(6)
            $catCard.Padding = New-Object System.Windows.Thickness(10)
            $catCard.Margin = New-Object System.Windows.Thickness(0, 0, 0, 10)

            $catStack = New-Object System.Windows.Controls.StackPanel
            $catHeader = New-Object System.Windows.Controls.Grid
            $catHeader.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
            $colLeft = New-Object System.Windows.Controls.ColumnDefinition
            $colLeft.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
            $colRight = New-Object System.Windows.Controls.ColumnDefinition
            $colRight.Width = [System.Windows.GridLength]::Auto
            $catHeader.ColumnDefinitions.Add($colLeft)
            $catHeader.ColumnDefinitions.Add($colRight)

            $catTitle = New-Object System.Windows.Controls.TextBlock
            $catTitle.Text = $catKey.ToUpperInvariant()
            $catTitle.FontSize = 12
            $catTitle.FontWeight = [System.Windows.FontWeights]::Bold
            $catTitle.Foreground = $brushMuted
            $catTitle.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
            [System.Windows.Controls.Grid]::SetColumn($catTitle, 0)
            $catHeader.Children.Add($catTitle) | Out-Null

            $catBtns = New-Object System.Windows.Controls.StackPanel
            $catBtns.Orientation = [System.Windows.Controls.Orientation]::Horizontal
            [System.Windows.Controls.Grid]::SetColumn($catBtns, 1)

            $btnCatAll = New-Object System.Windows.Controls.Button
            $btnCatAll.Content = 'All'
            $btnCatAll.Padding = New-Object System.Windows.Thickness(8, 2, 8, 2)
            $btnCatAll.Margin = New-Object System.Windows.Thickness(0, 0, 4, 0)
            $btnCatAll.Tag = $catKey

            $btnCatNone = New-Object System.Windows.Controls.Button
            $btnCatNone.Content = 'None'
            $btnCatNone.Padding = New-Object System.Windows.Thickness(8, 2, 8, 2)
            $btnCatNone.Tag = $catKey

            $btnCatAll.Add_Click({
                param($sender, $e)
                $tCat = [string]$sender.Tag
                foreach ($item in $appEntries) {
                    if ($item.Category.ToLowerInvariant() -eq $tCat -and $item.RowGrid.Visibility -eq [System.Windows.Visibility]::Visible) {
                        $item.CheckBox.IsChecked = $true
                    }
                }
                & $updateSelectionCount
            })

            $btnCatNone.Add_Click({
                param($sender, $e)
                $tCat = [string]$sender.Tag
                foreach ($item in $appEntries) {
                    if ($item.Category.ToLowerInvariant() -eq $tCat -and $item.RowGrid.Visibility -eq [System.Windows.Visibility]::Visible) {
                        $item.CheckBox.IsChecked = $false
                    }
                }
                & $updateSelectionCount
            })

            $catBtns.Children.Add($btnCatAll) | Out-Null
            $catBtns.Children.Add($btnCatNone) | Out-Null
            $catHeader.Children.Add($catBtns) | Out-Null
            $catStack.Children.Add($catHeader) | Out-Null

            $uniformGrid = New-Object System.Windows.Controls.Primitives.UniformGrid
            $uniformGrid.Columns = 2
            $catStack.Children.Add($uniformGrid) | Out-Null
            $catCard.Child = $catStack
            $ctrl.CategoriesPanel.Children.Add($catCard) | Out-Null

            $catCardObj = [PSCustomObject]@{
                Category    = $catKey
                Card        = $catCard
                Entries     = (New-Object System.Collections.Generic.List[object])
                UniformGrid = $uniformGrid
            }
            $categoryCards.Add($catCardObj)
        } else {
            $uniformGrid = $catCardObj.UniformGrid
        }

        $appObj = [PSCustomObject]@{ id = $AppId; name = $displayName; enabled = $true }
        $rowGrid = New-Object System.Windows.Controls.Grid
        $rowGrid.Margin = New-Object System.Windows.Thickness(0, 3, 8, 3)
        $c0 = New-Object System.Windows.Controls.ColumnDefinition
        $c0.Width = [System.Windows.GridLength]::Auto
        $c1 = New-Object System.Windows.Controls.ColumnDefinition
        $c1.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
        $c2 = New-Object System.Windows.Controls.ColumnDefinition
        $c2.Width = [System.Windows.GridLength]::Auto
        $rowGrid.ColumnDefinitions.Add($c0)
        $rowGrid.ColumnDefinitions.Add($c1)
        $rowGrid.ColumnDefinitions.Add($c2)

        $iconEl = & $newAppIconElement $appObj $catKey
        [System.Windows.Controls.Grid]::SetColumn($iconEl, 0)

        $cb = New-Object System.Windows.Controls.CheckBox
        $cb.Content = $displayName
        $cb.ToolTip = $AppId
        $cb.IsChecked = $true
        $cb.Add_Checked($updateSelectionCount)
        $cb.Add_Unchecked($updateSelectionCount)
        [System.Windows.Controls.Grid]::SetColumn($cb, 1)

        $badgeBorder = New-Object System.Windows.Controls.Border
        $badgeBorder.CornerRadius = New-Object System.Windows.CornerRadius(4)
        $badgeBorder.Padding = New-Object System.Windows.Thickness(6, 1, 6, 1)
        $badgeBorder.Margin = New-Object System.Windows.Thickness(6, 0, 0, 0)
        $badgeBorder.VerticalAlignment = [System.Windows.VerticalAlignment]::Center

        $badgeText = New-Object System.Windows.Controls.TextBlock
        $badgeText.FontSize = 10
        $isInst = ($null -ne $sync.InstalledIds -and $sync.InstalledIds.Contains($AppId))
        if ($isInst) {
            $badgeBorder.Visibility = [System.Windows.Visibility]::Visible
            $badgeBorder.Background = $brushBadgeBg
            $badgeText.Text = 'Installed'
            $badgeText.Foreground = $brushBadgeFg
        } else {
            $badgeBorder.Visibility = [System.Windows.Visibility]::Collapsed
            $badgeBorder.Background = $brushCheckingBg
            $badgeText.Text = ''
            $badgeText.Foreground = $brushMuted
        }
        $badgeBorder.Child = $badgeText
        [System.Windows.Controls.Grid]::SetColumn($badgeBorder, 2)

        $rowGrid.Children.Add($iconEl) | Out-Null
        $rowGrid.Children.Add($cb) | Out-Null
        $rowGrid.Children.Add($badgeBorder) | Out-Null
        $uniformGrid.Children.Add($rowGrid) | Out-Null

        $entry = [PSCustomObject]@{
            App         = $appObj
            Category    = $catKey
            RowGrid     = $rowGrid
            CheckBox    = $cb
            BadgeBorder = $badgeBorder
            BadgeText   = $badgeText
            IsInstalled = $isInst
        }
        $appEntries.Add($entry)
        $catCardObj.Entries.Add($entry)
        $catCardObj.Card.Visibility = [System.Windows.Visibility]::Visible
        & $updateSelectionCount
    }

    $startOnlineSearch = {
        $query = $ctrl.SearchBox.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($query)) {
            $ctrl.StatusText.Text = 'Enter a name or WinGet ID to search online.'
            return
        }

        if ($null -ne $sync.SearchPS) {
            try { $sync.SearchPS.Stop() } catch {}
            try { $sync.SearchPS.Dispose() } catch {}
            $sync.SearchPS = $null
        }

        $ctrl.OnlineResultsBorder.Visibility = [System.Windows.Visibility]::Visible
        $ctrl.OnlineResultsPanel.Children.Clear()
        $ctrl.OnlineResultsTitle.Text = "Searching WinGet for '$query'..."
        $ctrl.SearchWingetBtn.IsEnabled = $false
        $ctrl.SearchWingetBtn.Content = 'Searching...'

        $sync.SearchDone = $false
        $sync.SearchError = ''
        $sync.SearchResults = $null
        $sync.SearchQuery = $query

        $ps = [PowerShell]::Create()
        $searchScript = {
            param($SyncState, $SearchQueryArg, $FnSearchWinget)
            Set-Item -Path 'Function:\Search-WingetPackages' -Value $FnSearchWinget
            try {
                $SyncState.SearchResults = Search-WingetPackages -Query $SearchQueryArg -MaxResults 20
            } catch {
                $SyncState.SearchError = $_.Exception.Message
            } finally {
                $SyncState.SearchDone = $true
            }
        }
        $ps.AddScript($searchScript) | Out-Null
        $ps.AddArgument($sync) | Out-Null
        $ps.AddArgument($query) | Out-Null
        $ps.AddArgument(${function:Search-WingetPackages}.ToString()) | Out-Null
        $sync.SearchPS = $ps
        $sync.SearchAsync = $ps.BeginInvoke()
    }

    $ctrl.SearchWingetBtn.Add_Click({
        & $startOnlineSearch
    })

    $ctrl.SearchBox.Add_KeyDown({
        param($sender, $e)
        if ($e.Key -eq [System.Windows.Input.Key]::Enter) {
            & $startOnlineSearch
            $e.Handled = $true
        }
    })

    $ctrl.CloseOnlineResultsBtn.Add_Click({
        $ctrl.OnlineResultsPanel.Children.Clear()
        $ctrl.OnlineResultsBorder.Visibility = [System.Windows.Visibility]::Collapsed
    })

    $trackedPathEntries = New-Object System.Collections.Generic.List[object]
    $installLocationsMap = @{}
    $customFolders = New-Object System.Collections.Generic.List[string]
    $dragState = @{ StartPoint = $null; IsDragging = $false }

    $refreshLocationAppsList = {
        $prevSelectedIds = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($selItem in @($ctrl.LocationAppsList.SelectedItems)) {
            if ($null -ne $selItem -and $null -ne $selItem.Tag) {
                [void]$prevSelectedIds.Add([string]$selItem.Tag)
            }
        }
        $ctrl.LocationAppsList.Items.Clear()
        foreach ($entry in $appEntries) {
            if ($entry.CheckBox.IsChecked -eq $true) {
                $id = [string]$entry.App.id
                $key = $id.ToLowerInvariant()
                $target = if ($installLocationsMap.ContainsKey($key) -and -not [string]::IsNullOrWhiteSpace($installLocationsMap[$key])) {
                    $installLocationsMap[$key]
                } else {
                    'Default (C:)'
                }
                $lbi = New-Object System.Windows.Controls.ListBoxItem
                $lbi.Content = "$($entry.App.name)  ->  $target"
                $lbi.Tag = $id
                $lbi.ToolTip = $id
                if ($prevSelectedIds.Contains($id)) {
                    $lbi.IsSelected = $true
                }
                $ctrl.LocationAppsList.Items.Add($lbi) | Out-Null
            }
        }
    }

    $assignIdsToFolder = {
        param([string[]]$Ids, [string]$FolderPath)
        if ($null -eq $Ids -or $Ids.Count -eq 0) { return }
        $portable = if ([string]::IsNullOrWhiteSpace($FolderPath)) { '' } else { ConvertTo-PortablePath -Path $FolderPath }
        foreach ($id in $Ids) {
            if ([string]::IsNullOrWhiteSpace($id)) { continue }
            $k = $id.Trim().ToLowerInvariant()
            if ([string]::IsNullOrWhiteSpace($portable)) {
                if ($installLocationsMap.ContainsKey($k)) {
                    $installLocationsMap.Remove($k)
                }
            } else {
                $installLocationsMap[$k] = $portable
            }
        }
        & $refreshLocationAppsList
        & $renderDropFolders
    }

    $renderDropFolders = {
        $ctrl.NavLocationsCountText.Text = "$($installLocationsMap.Count)"
        $ctrl.DropFoldersPanel.Children.Clear()
        foreach ($folder in $customFolders) {
            $assignedCount = @($installLocationsMap.Values | Where-Object { ([string]$_).Equals($folder, [System.StringComparison]::OrdinalIgnoreCase) }).Count

            $card = New-Object System.Windows.Controls.Border
            $card.Background = $brushCheckingBg
            $card.BorderBrush = $brushBorder
            $card.BorderThickness = New-Object System.Windows.Thickness(1)
            $card.CornerRadius = New-Object System.Windows.CornerRadius(6)
            $card.Padding = New-Object System.Windows.Thickness(10, 8, 10, 8)
            $card.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)
            $card.AllowDrop = $true
            $card.Tag = $folder

            $g = New-Object System.Windows.Controls.Grid
            $cInfo = New-Object System.Windows.Controls.ColumnDefinition
            $cInfo.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
            $cBtns = New-Object System.Windows.Controls.ColumnDefinition
            $cBtns.Width = [System.Windows.GridLength]::Auto
            $g.ColumnDefinitions.Add($cInfo)
            $g.ColumnDefinitions.Add($cBtns)

            $st = New-Object System.Windows.Controls.StackPanel
            $tbPath = New-Object System.Windows.Controls.TextBlock
            $tbPath.Text = $folder
            $tbPath.FontSize = 12
            $tbPath.FontWeight = [System.Windows.FontWeights]::SemiBold
            $tbPath.TextTrimming = [System.Windows.TextTrimming]::CharacterEllipsis
            $tbCount = New-Object System.Windows.Controls.TextBlock
            $tbCount.Text = "$assignedCount app(s) assigned (drop here)"
            $tbCount.FontSize = 10.5
            $tbCount.Foreground = $brushMuted
            $st.Children.Add($tbPath) | Out-Null
            $st.Children.Add($tbCount) | Out-Null
            [System.Windows.Controls.Grid]::SetColumn($st, 0)

            $btnStack = New-Object System.Windows.Controls.StackPanel
            $btnStack.Orientation = [System.Windows.Controls.Orientation]::Horizontal
            $btnStack.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
            [System.Windows.Controls.Grid]::SetColumn($btnStack, 1)

            $btnAssign = New-Object System.Windows.Controls.Button
            $btnAssign.Content = 'Assign'
            $btnAssign.Padding = New-Object System.Windows.Thickness(8, 3, 8, 3)
            $btnAssign.Margin = New-Object System.Windows.Thickness(6, 0, 4, 0)
            $btnAssign.Tag = $folder

            $btnRemove = New-Object System.Windows.Controls.Button
            $btnRemove.Content = 'x'
            $btnRemove.Padding = New-Object System.Windows.Thickness(8, 3, 8, 3)
            $btnRemove.Tag = $folder

            $btnAssign.Add_Click({
                param($sender, $e)
                $targetF = [string]$sender.Tag
                $ids = @($ctrl.LocationAppsList.SelectedItems | ForEach-Object { [string]$_.Tag })
                if ($ids.Count -gt 0) {
                    & $assignIdsToFolder $ids $targetF
                }
            })

            $btnRemove.Add_Click({
                param($sender, $e)
                $targetF = [string]$sender.Tag
                $keysToRemove = @($installLocationsMap.Keys | Where-Object { ([string]$installLocationsMap[$_]).Equals($targetF, [System.StringComparison]::OrdinalIgnoreCase) })
                foreach ($k in $keysToRemove) { $installLocationsMap.Remove($k) }
                for ($idx = $customFolders.Count - 1; $idx -ge 0; $idx--) {
                    if ($customFolders[$idx].Equals($targetF, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $customFolders.RemoveAt($idx)
                    }
                }
                & $refreshLocationAppsList
                & $renderDropFolders
            })

            $card.Add_DragEnter({
                param($sender, $e)
                if ($e.Data.GetDataPresent('WinSetupAppIds')) {
                    $sender.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#38BDF8')
                    $e.Effects = [System.Windows.DragDropEffects]::Move
                } else {
                    $e.Effects = [System.Windows.DragDropEffects]::None
                }
                $e.Handled = $true
            })

            $card.Add_DragLeave({
                param($sender, $e)
                $sender.BorderBrush = $brushBorder
            })

            $card.Add_Drop({
                param($sender, $e)
                $sender.BorderBrush = $brushBorder
                if ($e.Data.GetDataPresent('WinSetupAppIds')) {
                    $droppedIds = @($e.Data.GetData('WinSetupAppIds'))
                    & $assignIdsToFolder $droppedIds ([string]$sender.Tag)
                }
                $e.Handled = $true
            })

            $btnStack.Children.Add($btnAssign) | Out-Null
            $btnStack.Children.Add($btnRemove) | Out-Null
            $g.Children.Add($st) | Out-Null
            $g.Children.Add($btnStack) | Out-Null
            $card.Child = $g
            $ctrl.DropFoldersPanel.Children.Add($card) | Out-Null
        }
    }

    $addCustomFolderCard = {
        param([string]$FolderPath)
        if ([string]::IsNullOrWhiteSpace($FolderPath)) { return }
        $portable = ConvertTo-PortablePath -Path $FolderPath
        $exists = $customFolders | Where-Object { $_.Equals($portable, [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
        if ($null -eq $exists) {
            $customFolders.Add($portable)
            & $renderDropFolders
        }
    }

    $ctrl.LocationAppsList.Add_PreviewMouseLeftButtonDown({
        param($sender, $e)
        $dragState.StartPoint = $e.GetPosition($null)
        $dragState.IsDragging = $false
    })

    $ctrl.LocationAppsList.Add_PreviewMouseMove({
        param($sender, $e)
        if ($e.LeftButton -ne [System.Windows.Input.MouseButtonState]::Pressed -or $null -eq $dragState.StartPoint -or $dragState.IsDragging) {
            return
        }
        $pos = $e.GetPosition($null)
        $diffX = [Math]::Abs($pos.X - $dragState.StartPoint.X)
        $diffY = [Math]::Abs($pos.Y - $dragState.StartPoint.Y)
        if ($diffX -gt [System.Windows.SystemParameters]::MinimumHorizontalDragDistance -or
            $diffY -gt [System.Windows.SystemParameters]::MinimumVerticalDragDistance) {
            $ids = @($ctrl.LocationAppsList.SelectedItems | ForEach-Object { [string]$_.Tag } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            if ($ids.Count -gt 0) {
                $dragState.IsDragging = $true
                $dataObj = New-Object System.Windows.DataObject('WinSetupAppIds', $ids)
                [System.Windows.DragDrop]::DoDragDrop($ctrl.LocationAppsList, $dataObj, [System.Windows.DragDropEffects]::Move) | Out-Null
                $dragState.IsDragging = $false
            }
        }
    })

    $ctrl.DefaultDropBorder.Add_DragEnter({
        param($sender, $e)
        if ($e.Data.GetDataPresent('WinSetupAppIds')) {
            $sender.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#38BDF8')
            $e.Effects = [System.Windows.DragDropEffects]::Move
        } else {
            $e.Effects = [System.Windows.DragDropEffects]::None
        }
        $e.Handled = $true
    })

    $ctrl.DefaultDropBorder.Add_DragLeave({
        param($sender, $e)
        $sender.BorderBrush = $brushBorder
    })

    $ctrl.DefaultDropBorder.Add_Drop({
        param($sender, $e)
        $sender.BorderBrush = $brushBorder
        if ($e.Data.GetDataPresent('WinSetupAppIds')) {
            $droppedIds = @($e.Data.GetData('WinSetupAppIds'))
            & $assignIdsToFolder $droppedIds ''
        }
        $e.Handled = $true
    })

    $ctrl.AddFolderBtn.Add_Click({
        $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
        $dlg.Description = 'Select Custom App Install Folder'
        if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            & $addCustomFolderCard $dlg.SelectedPath
        }
    })

    $ctrl.AssignSelectedBtn.Add_Click({
        $ids = @($ctrl.LocationAppsList.SelectedItems | ForEach-Object { [string]$_.Tag })
        if ($ids.Count -eq 0) {
            [System.Windows.MessageBox]::Show('Select one or more apps on the left first.', 'win-setup', 'OK', 'Information') | Out-Null
            return
        }
        if ($customFolders.Count -eq 0) {
            $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
            $dlg.Description = 'Select Target Install Folder'
            if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                & $addCustomFolderCard $dlg.SelectedPath
                & $assignIdsToFolder $ids $dlg.SelectedPath
            }
        } else {
            & $assignIdsToFolder $ids $customFolders[$customFolders.Count - 1]
        }
    })

    $ctrl.ResetSelectedBtn.Add_Click({
        $ids = @($ctrl.LocationAppsList.SelectedItems | ForEach-Object { [string]$_.Tag })
        if ($ids.Count -gt 0) {
            & $assignIdsToFolder $ids ''
        }
    })

    $selectNav = {
        param([string]$SectionKey)
        $navItems = @{
            'apps'      = @{ Btn = $ctrl.NavAppsBtn; View = $ctrl.AppsView; Title = 'Applications'; Sub = 'Select apps to install or search WinGet online.' }
            'chezmoi'   = @{ Btn = $ctrl.NavChezmoiBtn; View = $ctrl.ChezmoiView; Title = 'Chezmoi Dotfiles & AI Configs'; Sub = 'Initialize or create a Git repo for your configs and AI instructions.' }
            'ludusavi'  = @{ Btn = $ctrl.NavLudusaviBtn; View = $ctrl.LudusaviView; Title = 'Ludusavi Game Saves'; Sub = 'Configure game-save backup folder and OneDrive/cloud sync.' }
            'locations' = @{ Btn = $ctrl.NavLocationsBtn; View = $ctrl.LocationsView; Title = 'Install Locations'; Sub = 'Drag and drop selected apps onto custom install folders.' }
        }
        foreach ($nk in $navItems.Keys) {
            $item = $navItems[$nk]
            if ($nk -eq $SectionKey) {
                $item.View.Visibility = [System.Windows.Visibility]::Visible
                $item.Btn.Background = $brushNavActiveBg
                $item.Btn.BorderBrush = $brushAccent
                $item.Btn.BorderThickness = New-Object System.Windows.Thickness(3, 0, 0, 0)
                $ctrl.PageTitleText.Text = $item.Title
                $ctrl.PageSubtitleText.Text = $item.Sub
            } else {
                $item.View.Visibility = [System.Windows.Visibility]::Collapsed
                $item.Btn.Background = $brushTransparent
                $item.Btn.BorderThickness = New-Object System.Windows.Thickness(0)
            }
        }
        if ($SectionKey -eq 'locations') {
            & $refreshLocationAppsList
        }
    }

    $ctrl.NavAppsBtn.Add_Click({ & $selectNav 'apps' })
    $ctrl.NavChezmoiBtn.Add_Click({ & $selectNav 'chezmoi' })
    $ctrl.NavLudusaviBtn.Add_Click({ & $selectNav 'ludusavi' })
    $ctrl.NavLocationsBtn.Add_Click({ & $selectNav 'locations' })

    $setLogDrawerVisible = {
        param([bool]$Visible)
        if ($Visible) {
            $ctrl.LogDrawerBorder.Visibility = [System.Windows.Visibility]::Visible
            $ctrl.ToggleLogBtn.Content = 'Hide Log'
        } else {
            $ctrl.LogDrawerBorder.Visibility = [System.Windows.Visibility]::Collapsed
            $ctrl.ToggleLogBtn.Content = 'Show Log'
        }
    }

    $ctrl.ToggleLogBtn.Add_Click({
        $isVis = ($ctrl.LogDrawerBorder.Visibility -eq [System.Windows.Visibility]::Visible)
        & $setLogDrawerVisible (-not $isVis)
    })

    $ctrl.CopyLogBtn.Add_Click({
        try {
            $txt = $ctrl.LogTextBox.Text
            if (-not [string]::IsNullOrEmpty($txt)) {
                [System.Windows.Clipboard]::SetText($txt)
                $ctrl.StatusText.Text = 'Copied log to clipboard'
            } else {
                $ctrl.StatusText.Text = 'Log is empty'
            }
        } catch {
            $ctrl.StatusText.Text = 'Clipboard unavailable'
        }
    })

    $ctrl.PreviewBtn.Add_Click({
        $selected = @($appEntries | Where-Object { $_.CheckBox.IsChecked -eq $true })
        $doUpgrade = [bool]$ctrl.UpgradeCheckBox.IsChecked
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine('=== DRY-RUN PREVIEW (NO CHANGES MADE) ===')
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine("Selected Apps ($($selected.Count)):")
        foreach ($entry in $selected) {
            $id = [string]$entry.App.id
            $k = $id.ToLowerInvariant()
            $isSelfUpd = ($null -ne $entry.App.PSObject.Properties['selfUpdating'] -and [bool]$entry.App.selfUpdating)
            $action = if ($entry.IsInstalled) {
                if ($doUpgrade) {
                    if ($isSelfUpd) { 'SELF-UPDATE (open app)' } else { 'UPGRADE' }
                } else {
                    'SKIP (Installed)'
                }
            } else {
                'INSTALL'
            }
            $loc = if ($installLocationsMap.ContainsKey($k) -and -not [string]::IsNullOrWhiteSpace($installLocationsMap[$k])) {
                $installLocationsMap[$k]
            } else {
                'Default (C:)'
            }
            $ovr = if ($null -ne $entry.App.PSObject.Properties['override'] -and -not [string]::IsNullOrWhiteSpace($entry.App.override)) { ' [custom flags]' } else { '' }
            [void]$sb.AppendLine("  - [$action] $($entry.App.name) ($id) -> $loc$ovr")
        }
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('Chezmoi:')
        if ([bool]$ctrl.CreateRepoCheckBox.IsChecked) {
            $rn = if ([string]::IsNullOrWhiteSpace($ctrl.NewRepoNameBox.Text)) { 'dotfiles' } else { $ctrl.NewRepoNameBox.Text.Trim() }
            [void]$sb.AppendLine("  - Create new private GitHub repo '$rn' (via gh) + starter config")
        } elseif (-not [string]::IsNullOrWhiteSpace($ctrl.DotfilesRepoBox.Text)) {
            [void]$sb.AppendLine("  - Apply repo: $($ctrl.DotfilesRepoBox.Text.Trim())")
        } else {
            [void]$sb.AppendLine('  - Skip repo init')
        }
        $trackedSel = @($trackedPathEntries | Where-Object { $_.CheckBox.IsChecked -eq $true } | ForEach-Object { $_.PortablePath })
        if ($trackedSel.Count -gt 0) {
            [void]$sb.AppendLine("  - Track paths: $($trackedSel -join ', ')")
        }
        [void]$sb.AppendLine("  - Startup auto-pull task: $([bool]$ctrl.ChezmoiAutoSyncCheckBox.IsChecked)")
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('Ludusavi:')
        $bp = if ([string]::IsNullOrWhiteSpace($ctrl.BackupPathBox.Text)) { 'Default Ludusavi path' } else { $ctrl.BackupPathBox.Text.Trim() }
        [void]$sb.AppendLine("  - Backup path: $bp")
        [void]$sb.AppendLine("  - Startup auto-backup task: $([bool]$ctrl.LudusaviAutoBackupCheckBox.IsChecked)")
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine("Launch Chris Titus WinUtil after setup: $([bool]$ctrl.WinUtilCheckBox.IsChecked)")

        $prevWin = New-Object System.Windows.Window
        $prevWin.Title = 'win-setup - Dry-Run Preview'
        $prevWin.Width = 700
        $prevWin.Height = 520
        $prevWin.WindowStartupLocation = [System.Windows.WindowStartupLocation]::CenterOwner
        $prevWin.Owner = $window
        $prevWin.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#0B1120')
        $prevWin.Foreground = [System.Windows.Brushes]::White

        $g = New-Object System.Windows.Controls.Grid
        $g.Margin = New-Object System.Windows.Thickness(14)
        $r0 = New-Object System.Windows.Controls.RowDefinition
        $r0.Height = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
        $r1 = New-Object System.Windows.Controls.RowDefinition
        $r1.Height = [System.Windows.GridLength]::Auto
        $g.RowDefinitions.Add($r0)
        $g.RowDefinitions.Add($r1)

        $tb = New-Object System.Windows.Controls.TextBox
        $tb.IsReadOnly = $true
        $tb.Text = $sb.ToString()
        $tb.FontFamily = New-Object System.Windows.Media.FontFamily('Consolas')
        $tb.FontSize = 12
        $tb.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#111827')
        $tb.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#E2E8F0')
        $tb.BorderBrush = $brushBorder
        $tb.VerticalScrollBarVisibility = [System.Windows.Controls.ScrollBarVisibility]::Auto
        $tb.TextWrapping = [System.Windows.TextWrapping]::Wrap
        [System.Windows.Controls.Grid]::SetRow($tb, 0)

        $closeBtn = New-Object System.Windows.Controls.Button
        $closeBtn.Content = 'Close'
        $closeBtn.Padding = New-Object System.Windows.Thickness(16, 6, 16, 6)
        $closeBtn.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Right
        $closeBtn.Margin = New-Object System.Windows.Thickness(0, 10, 0, 0)
        $closeBtn.Background = $brushPillActive
        $closeBtn.Foreground = [System.Windows.Brushes]::White
        $closeBtn.Add_Click({ $prevWin.Close() })
        [System.Windows.Controls.Grid]::SetRow($closeBtn, 1)

        $g.Children.Add($tb) | Out-Null
        $g.Children.Add($closeBtn) | Out-Null
        $prevWin.Content = $g
        $prevWin.ShowDialog() | Out-Null
    })

    $ctrl.OpenLogBtn.Add_Click({
        if (Test-Path -LiteralPath $sync.LogFilePath) {
            Start-Process -FilePath 'notepad.exe' -ArgumentList "`"$($sync.LogFilePath)`""
        } else {
            [System.Windows.MessageBox]::Show("Log file will be created at:`n$($sync.LogFilePath)", 'win-setup', 'OK', 'Information') | Out-Null
        }
    })

    $addTrackedPathItem = {
        param(
            [string]$Label,
            [string]$PortablePath,
            [bool]$Checked = $false
        )
        if ([string]::IsNullOrWhiteSpace($PortablePath)) { return }
        $existing = $trackedPathEntries | Where-Object { $_.PortablePath.Equals($PortablePath, [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
        if ($null -ne $existing) {
            if ($Checked) { $existing.CheckBox.IsChecked = $true }
            return
        }
        $cb = New-Object System.Windows.Controls.CheckBox
        $cb.Content = if ([string]::IsNullOrWhiteSpace($Label)) { $PortablePath } else { $Label }
        $cb.ToolTip = $PortablePath
        $cb.FontSize = 12
        $cb.Margin = New-Object System.Windows.Thickness(2, 2, 2, 2)
        $cb.IsChecked = $Checked
        $ctrl.TrackedPathsPanel.Children.Add($cb) | Out-Null
        $trackedPathEntries.Add([PSCustomObject]@{
            Label        = $cb.Content
            PortablePath = $PortablePath
            CheckBox     = $cb
        })
    }

    $addProfileCategoryApps = {
        param([string[]]$MissingIds)
        if ($null -eq $MissingIds -or $MissingIds.Count -eq 0) { return }

        $profileCard = $categoryCards | Where-Object { $_.Category -eq 'profile' } | Select-Object -First 1
        $uniformGrid = $null
        if ($null -eq $profileCard) {
            $catCard = New-Object System.Windows.Controls.Border
            $catCard.Background = $brushCardBg
            $catCard.BorderBrush = $brushBorder
            $catCard.BorderThickness = New-Object System.Windows.Thickness(1)
            $catCard.CornerRadius = New-Object System.Windows.CornerRadius(6)
            $catCard.Padding = New-Object System.Windows.Thickness(10)
            $catCard.Margin = New-Object System.Windows.Thickness(0, 0, 0, 10)

            $catStack = New-Object System.Windows.Controls.StackPanel
            $catHeader = New-Object System.Windows.Controls.Grid
            $catHeader.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
            $colLeft = New-Object System.Windows.Controls.ColumnDefinition
            $colLeft.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
            $catHeader.ColumnDefinitions.Add($colLeft)

            $catTitle = New-Object System.Windows.Controls.TextBlock
            $catTitle.Text = 'PROFILE'
            $catTitle.FontSize = 12
            $catTitle.FontWeight = [System.Windows.FontWeights]::Bold
            $catTitle.Foreground = $brushMuted
            $catTitle.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
            $catHeader.Children.Add($catTitle) | Out-Null
            $catStack.Children.Add($catHeader) | Out-Null

            $uniformGrid = New-Object System.Windows.Controls.Primitives.UniformGrid
            $uniformGrid.Columns = 2
            $catStack.Children.Add($uniformGrid) | Out-Null
            $catCard.Child = $catStack
            $ctrl.CategoriesPanel.Children.Add($catCard) | Out-Null

            $profileCard = [PSCustomObject]@{
                Category    = 'profile'
                Card        = $catCard
                Entries     = (New-Object System.Collections.Generic.List[object])
                UniformGrid = $uniformGrid
            }
            $categoryCards.Add($profileCard)
        } else {
            $uniformGrid = $profileCard.UniformGrid
        }

        foreach ($mid in $MissingIds) {
            if ([string]::IsNullOrWhiteSpace($mid)) { continue }
            $appObj = [PSCustomObject]@{ id = $mid; name = $mid; enabled = $true }
            $rowGrid = New-Object System.Windows.Controls.Grid
            $rowGrid.Margin = New-Object System.Windows.Thickness(0, 3, 8, 3)
            $c0 = New-Object System.Windows.Controls.ColumnDefinition
            $c0.Width = [System.Windows.GridLength]::Auto
            $c1 = New-Object System.Windows.Controls.ColumnDefinition
            $c1.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
            $c2 = New-Object System.Windows.Controls.ColumnDefinition
            $c2.Width = [System.Windows.GridLength]::Auto
            $rowGrid.ColumnDefinitions.Add($c0)
            $rowGrid.ColumnDefinitions.Add($c1)
            $rowGrid.ColumnDefinitions.Add($c2)

            $iconEl = & $newAppIconElement $appObj 'profile'
            [System.Windows.Controls.Grid]::SetColumn($iconEl, 0)

            $cb = New-Object System.Windows.Controls.CheckBox
            $cb.Content = $mid
            $cb.ToolTip = $mid
            $cb.IsChecked = $true
            $cb.Add_Checked($updateSelectionCount)
            $cb.Add_Unchecked($updateSelectionCount)
            [System.Windows.Controls.Grid]::SetColumn($cb, 1)

            $badgeBorder = New-Object System.Windows.Controls.Border
            $badgeBorder.Background = $brushCheckingBg
            $badgeBorder.CornerRadius = New-Object System.Windows.CornerRadius(4)
            $badgeBorder.Padding = New-Object System.Windows.Thickness(6, 1, 6, 1)
            $badgeBorder.Margin = New-Object System.Windows.Thickness(6, 0, 0, 0)
            $badgeBorder.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
            $badgeBorder.Visibility = [System.Windows.Visibility]::Collapsed

            $badgeText = New-Object System.Windows.Controls.TextBlock
            $badgeText.Text = ''
            $badgeText.FontSize = 10
            $badgeText.Foreground = $brushMuted
            $badgeBorder.Child = $badgeText
            [System.Windows.Controls.Grid]::SetColumn($badgeBorder, 2)

            $rowGrid.Children.Add($iconEl) | Out-Null
            $rowGrid.Children.Add($cb) | Out-Null
            $rowGrid.Children.Add($badgeBorder) | Out-Null
            $uniformGrid.Children.Add($rowGrid) | Out-Null

            $entry = [PSCustomObject]@{
                App         = $appObj
                Category    = 'profile'
                RowGrid     = $rowGrid
                CheckBox    = $cb
                BadgeBorder = $badgeBorder
                BadgeText   = $badgeText
                IsInstalled = $false
            }
            $appEntries.Add($entry)
            $profileCard.Entries.Add($entry)
        }
    }

    $applyProfileToUi = {
        param([Parameter(Mandatory = $true)]$ProfileObj)

        if ($null -ne $ProfileObj.PSObject.Properties['apps']) {
            if ($null -ne $ProfileObj.apps.PSObject.Properties['selectedIds']) {
                $selSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
                foreach ($sid in @($ProfileObj.apps.selectedIds)) {
                    if (-not [string]::IsNullOrWhiteSpace($sid)) { [void]$selSet.Add($sid.Trim()) }
                }

                $knownSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
                foreach ($entry in $appEntries) {
                    [void]$knownSet.Add([string]$entry.App.id)
                    $entry.CheckBox.IsChecked = $selSet.Contains([string]$entry.App.id)
                }

                $missing = @($selSet | Where-Object { -not $knownSet.Contains($_) })
                if ($missing.Count -gt 0) {
                    & $addProfileCategoryApps $missing
                }
                & $updateSelectionCount
            }
            if ($null -ne $ProfileObj.apps.PSObject.Properties['upgrade']) {
                $ctrl.UpgradeCheckBox.IsChecked = [bool]$ProfileObj.apps.upgrade
            }
            if ($null -ne $ProfileObj.apps.PSObject.Properties['installLocations'] -and $null -ne $ProfileObj.apps.installLocations) {
                $installLocationsMap.Clear()
                foreach ($locProp in $ProfileObj.apps.installLocations.PSObject.Properties) {
                    $appKey = ([string]$locProp.Name).ToLowerInvariant()
                    $folderVal = [string]$locProp.Value
                    if (-not [string]::IsNullOrWhiteSpace($appKey) -and -not [string]::IsNullOrWhiteSpace($folderVal)) {
                        $installLocationsMap[$appKey] = $folderVal
                        & $addCustomFolderCard $folderVal
                    }
                }
                & $refreshLocationAppsList
                & $renderDropFolders
            }
        }

        if ($null -ne $ProfileObj.PSObject.Properties['chezmoi']) {
            if ($null -ne $ProfileObj.chezmoi.PSObject.Properties['repo']) {
                $ctrl.DotfilesRepoBox.Text = [string]$ProfileObj.chezmoi.repo
                & $updateRepoPlaceholders
            }
            if ($null -ne $ProfileObj.chezmoi.PSObject.Properties['trackedPaths']) {
                foreach ($tp in @($ProfileObj.chezmoi.trackedPaths)) {
                    if (-not [string]::IsNullOrWhiteSpace($tp)) {
                        & $addTrackedPathItem -Label ([string]$tp) -PortablePath ([string]$tp) -Checked $true
                    }
                }
            }
            if ($null -ne $ProfileObj.chezmoi.PSObject.Properties['autoSyncTask']) {
                $ctrl.ChezmoiAutoSyncCheckBox.IsChecked = [bool]$ProfileObj.chezmoi.autoSyncTask
            }
            if ($null -ne $ProfileObj.chezmoi.PSObject.Properties['delaySeconds']) {
                $sync.ProfileChezmoiDelay = [int]$ProfileObj.chezmoi.delaySeconds
            }
        }

        if ($null -ne $ProfileObj.PSObject.Properties['ludusavi']) {
            if ($null -ne $ProfileObj.ludusavi.PSObject.Properties['backupPath']) {
                $ctrl.BackupPathBox.Text = [string]$ProfileObj.ludusavi.backupPath
            }
            if ($null -ne $ProfileObj.ludusavi.PSObject.Properties['configureYaml']) {
                $sync.ProfileConfigureYaml = [bool]$ProfileObj.ludusavi.configureYaml
            }
            if ($null -ne $ProfileObj.ludusavi.PSObject.Properties['autoBackupTask']) {
                $ctrl.LudusaviAutoBackupCheckBox.IsChecked = [bool]$ProfileObj.ludusavi.autoBackupTask
            }
            if ($null -ne $ProfileObj.ludusavi.PSObject.Properties['delaySeconds']) {
                $sync.ProfileLudusaviDelay = [int]$ProfileObj.ludusavi.delaySeconds
            }
        }

        if ($null -ne $ProfileObj.PSObject.Properties['winUtil'] -and $null -ne $ProfileObj.winUtil.PSObject.Properties['launchAfterSetup']) {
            $ctrl.WinUtilCheckBox.IsChecked = [bool]$ProfileObj.winUtil.launchAfterSetup
        }

        $sync.LogQueue.Enqueue('[PROFILE] Applied profile settings to UI.')
    }

    $startBackgroundScan = {
        if ($null -ne $sync.ScanPS) {
            try { $sync.ScanPS.Dispose() } catch {}
        }
        foreach ($entry in $appEntries) {
            $entry.BadgeBorder.Visibility = [System.Windows.Visibility]::Visible
            $entry.BadgeBorder.Background = $brushCheckingBg
            $entry.BadgeText.Text = 'Checking...'
            $entry.BadgeText.Foreground = $brushMuted
        }
        $sync.ScanDone = $false

        $ps = [PowerShell]::Create()
        $scanScript = {
            param(
                $SyncState,
                $OwnerArg,
                $ProjectArg,
                $BranchArg,
                $FnGetMap,
                $FnResolveExe,
                $FnStripCreds,
                $FnCloudRoot,
                $FnLudusaviCfg,
                $FnPortablePath,
                $FnDetectPc,
                $FnRemoteVer
            )
            Set-Item -Path 'Function:\Get-InstalledWingetMap' -Value $FnGetMap
            Set-Item -Path 'Function:\Resolve-ExecutablePath' -Value $FnResolveExe
            Set-Item -Path 'Function:\Remove-GitUrlCredentials' -Value $FnStripCreds
            Set-Item -Path 'Function:\Get-CloudSyncRoot' -Value $FnCloudRoot
            Set-Item -Path 'Function:\Get-LudusaviConfigPath' -Value $FnLudusaviCfg
            Set-Item -Path 'Function:\ConvertTo-PortablePath' -Value $FnPortablePath
            Set-Item -Path 'Function:\Get-ExistingPcSetup' -Value $FnDetectPc
            Set-Item -Path 'Function:\Get-RemoteScriptVersion' -Value $FnRemoteVer
            try {
                $setup = Get-ExistingPcSetup
                $SyncState.DetectedSetup = $setup
                $SyncState.LastWingetMap = $setup.WingetMap
                $SyncState.InstalledIds = $setup.WingetMap.IdSet
                $SyncState.RemoteVersion = Get-RemoteScriptVersion -Owner $OwnerArg -Name $ProjectArg -BranchName $BranchArg
            } catch {
                $SyncState.LogQueue.Enqueue("[WARN] PC detection failed: $($_.Exception.Message)")
            } finally {
                $SyncState.ScanDone = $true
            }
        }
        $ps.AddScript($scanScript) | Out-Null
        $ps.AddArgument($sync) | Out-Null
        $ps.AddArgument($RepoOwnerName) | Out-Null
        $ps.AddArgument($RepoProjectName) | Out-Null
        $ps.AddArgument($RepoBranchName) | Out-Null
        $ps.AddArgument(${function:Get-InstalledWingetMap}.ToString()) | Out-Null
        $ps.AddArgument(${function:Resolve-ExecutablePath}.ToString()) | Out-Null
        $ps.AddArgument(${function:Remove-GitUrlCredentials}.ToString()) | Out-Null
        $ps.AddArgument(${function:Get-CloudSyncRoot}.ToString()) | Out-Null
        $ps.AddArgument(${function:Get-LudusaviConfigPath}.ToString()) | Out-Null
        $ps.AddArgument(${function:ConvertTo-PortablePath}.ToString()) | Out-Null
        $ps.AddArgument(${function:Get-ExistingPcSetup}.ToString()) | Out-Null
        $ps.AddArgument(${function:Get-RemoteScriptVersion}.ToString()) | Out-Null
        $sync.ScanPS = $ps
        $sync.ScanAsync = $ps.BeginInvoke()
    }

    $ctrl.DetectPcBtn.Add_Click({
        & $startBackgroundScan
    })

    $ctrl.UseCloudBtn.Add_Click({
        if (-not [string]::IsNullOrWhiteSpace($sync.DetectedCloudRoot)) {
            $ctrl.BackupPathBox.Text = ConvertTo-PortablePath -Path (Join-Path $sync.DetectedCloudRoot 'ludusavi-backup')
        }
    })

    $ctrl.ImportProfileBtn.Add_Click({
        try {
            $ofd = New-Object Microsoft.Win32.OpenFileDialog
            $ofd.Filter = 'JSON Files (*.json)|*.json|All Files (*.*)|*.*'
            if ($ofd.ShowDialog() -eq $true) {
                $prof = Import-SetupProfile -PathOrUrl $ofd.FileName
                & $applyProfileToUi $prof
                $profName = [System.IO.Path]::GetFileName($ofd.FileName)
                $ctrl.SidebarProfileText.Text = "Profile: $profName"
                $ctrl.StatusText.Text = "Imported profile: $profName"
            }
        } catch {
            $sync.LogQueue.Enqueue("[ERROR] Profile import failed: $($_.Exception.Message)")
        }
    })

    $ctrl.ExportProfileBtn.Add_Click({
        try {
            $selectedIds = @($appEntries | Where-Object { $_.CheckBox.IsChecked -eq $true } | ForEach-Object { [string]$_.App.id })
            $checkedTracked = @($trackedPathEntries | Where-Object { $_.CheckBox.IsChecked -eq $true } | ForEach-Object { [string]$_.PortablePath })
            $jsonProfile = Build-SetupProfileJson `
                -SelectedIds $selectedIds `
                -UpgradeApps ([bool]$ctrl.UpgradeCheckBox.IsChecked) `
                -InstallLocations $installLocationsMap `
                -ChezmoiRepo $ctrl.DotfilesRepoBox.Text `
                -TrackedPaths $checkedTracked `
                -LudusaviBackupPath $ctrl.BackupPathBox.Text `
                -ChezmoiAutoSync ([bool]$ctrl.ChezmoiAutoSyncCheckBox.IsChecked) `
                -LudusaviAutoBackup ([bool]$ctrl.LudusaviAutoBackupCheckBox.IsChecked) `
                -LaunchWinUtil ([bool]$ctrl.WinUtilCheckBox.IsChecked)

            $sfd = New-Object Microsoft.Win32.SaveFileDialog
            $sfd.Filter = 'Profile JSON (*.profile.json;*.json)|*.profile.json;*.json|All Files (*.*)|*.*'
            $sfd.FileName = 'my-pc.profile.json'
            if ($sfd.ShowDialog() -eq $true) {
                $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
                [System.IO.File]::WriteAllText($sfd.FileName, $jsonProfile, $utf8NoBom)
                $sync.LogQueue.Enqueue("[PROFILE] Exported portable profile to $($sfd.FileName)")
                $ctrl.StatusText.Text = 'Exported profile'
            }
        } catch {
            $sync.LogQueue.Enqueue("[ERROR] Profile export failed: $($_.Exception.Message)")
        }
    })

    $ctrl.ExportAppsBtn.Add_Click({
        try {
            $map = $sync.LastWingetMap
            if ($null -eq $map) {
                $ctrl.StatusText.Text = 'Scanning installed WinGet apps for export...'
                $map = Get-InstalledWingetMap
                $sync.LastWingetMap = $map
            }
            $jsonOut = Export-AppsJsonObject -CurrentConfig $AppsConfig -WingetMap $map
            $sfd = New-Object Microsoft.Win32.SaveFileDialog
            $sfd.Filter = 'JSON Files (*.json)|*.json|All Files (*.*)|*.*'
            $sfd.FileName = 'apps.json'
            if ($sfd.ShowDialog() -eq $true) {
                $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
                [System.IO.File]::WriteAllText($sfd.FileName, $jsonOut, $utf8NoBom)
                $sync.LogQueue.Enqueue("[EXPORT] Saved current PC apps to $($sfd.FileName)")
                $ctrl.StatusText.Text = 'Exported apps.json'
            }
        } catch {
            $sync.LogQueue.Enqueue("[ERROR] Export failed: $($_.Exception.Message)")
        }
    })

    $setRunningUi = {
        param([bool]$Running)
        $ctrl.InstallBtn.IsEnabled = (-not $Running)
        $ctrl.DetectPcBtn.IsEnabled = (-not $Running)
        $ctrl.ImportProfileBtn.IsEnabled = (-not $Running)
        $ctrl.ExportProfileBtn.IsEnabled = (-not $Running)
        $ctrl.ExportAppsBtn.IsEnabled = (-not $Running)
        $ctrl.PreviewBtn.IsEnabled = (-not $Running)
        $ctrl.SearchWingetBtn.IsEnabled = (-not $Running)
        $ctrl.CancelBtn.IsEnabled = $Running
        if ($Running) {
            $ctrl.RetryBtn.Content = 'Retry Current'
            $ctrl.RetryBtn.IsEnabled = $true
        } else {
            $failedCount = $sync.FailedApps.Count
            if ($failedCount -gt 0) {
                $ctrl.RetryBtn.Content = "Retry Failed ($failedCount)"
                $ctrl.RetryBtn.IsEnabled = $true
            } else {
                $ctrl.RetryBtn.Content = 'Retry'
                $ctrl.RetryBtn.IsEnabled = $false
            }
        }
    }

    $ctrl.CancelBtn.Add_Click({
        $sync.CancelRequested = $true
        $sync.LogQueue.Enqueue('[CANCEL] Cancellation requested; stopping after current step...')
        $ctrl.CancelBtn.IsEnabled = $false
    })

    $startInstallRunner = {
        param(
            [object[]]$AppsToRun,
            [bool]$SkipPostTasksFlag = $false
        )

        $doUpgrade = [bool]$ctrl.UpgradeCheckBox.IsChecked
        $createNewRepo = [bool]$ctrl.CreateRepoCheckBox.IsChecked
        $newRepoName = $ctrl.NewRepoNameBox.Text
        $dotfilesUrl = if ($createNewRepo) { '' } else { $ctrl.DotfilesRepoBox.Text }
        $checkedTracked = @($trackedPathEntries | Where-Object { $_.CheckBox.IsChecked -eq $true } | ForEach-Object { [string]$_.PortablePath })
        $backupDir = $ctrl.BackupPathBox.Text
        $regChezmoi = [bool]$ctrl.ChezmoiAutoSyncCheckBox.IsChecked
        $regLudusavi = [bool]$ctrl.LudusaviAutoBackupCheckBox.IsChecked
        $regTasks = ($regChezmoi -or $regLudusavi)
        $runWinUtil = if ($SkipPostTasksFlag) { $false } else { [bool]$ctrl.WinUtilCheckBox.IsChecked }

        if ($AppsToRun.Count -eq 0 -and $SkipPostTasksFlag) { return }
        if ($AppsToRun.Count -eq 0 -and [string]::IsNullOrWhiteSpace($dotfilesUrl) -and (-not $createNewRepo) -and $checkedTracked.Count -eq 0 -and (-not $regTasks) -and (-not $runWinUtil)) {
            [System.Windows.MessageBox]::Show('Select at least one app or option to apply.', 'win-setup', 'OK', 'Information') | Out-Null
            return
        }

        & $setLogDrawerVisible $true
        $sync.CancelRequested = $false
        $sync.RetryCurrentRequested = $false
        $sync.InstallDone = $false
        $sync.IsRunning = $true
        $sync.RunWinUtilAfter = $runWinUtil
        $sync.ProgressValue = 0
        $sync.StatusMessage = 'Starting setup...'
        $sync.Phase = 'Starting'
        $sync.DoneCount = 0
        $sync.SkippedCount = 0
        $sync.FailedCount = 0
        $sync.AppLabel = 'Initializing...'
        $sync.AppProgress = 0
        $sync.AppDetail = ''
        $sync.AppIndeterminate = $true
        $sync.QueueTotal = $AppsToRun.Count
        $sync.FailedApps.Clear()
        $sync.RunStartTime = Get-Date
        $sync.LastNetBytes = Get-TotalNetworkBytesReceived
        $sync.LastNetSampleTime = Get-Date
        $ctrl.CountersText.Text = 'Done: 0 | Skipped: 0 | Failed: 0'
        $ctrl.ElapsedText.Text = '00:00'
        $ctrl.OverallProgressText.Text = "Queue: 0 / $($AppsToRun.Count)"
        & $setRunningUi $true

        $locCopy = @{}
        foreach ($k in $installLocationsMap.Keys) {
            $locCopy[$k] = $installLocationsMap[$k]
        }

        $ps = [PowerShell]::Create()
        $runnerScript = {
            param(
                $SyncState,
                $AppsList,
                $DoUpgradeFlag,
                $LocationsMapArg,
                $LogFilePathArg,
                $DotfilesUrlArg,
                $CreateNewRepoFlag,
                $NewRepoNameArg,
                $TrackedPathsArg,
                $BackupDirArg,
                $ConfigureYamlFlag,
                $RegTasksFlag,
                $RegChezmoiFlag,
                $RegLudusaviFlag,
                $ChezmoiDelayArg,
                $LudusaviDelayArg,
                $SkipPostFlag,
                $FnUpdatePath,
                $FnResolveExe,
                $FnExpandPath,
                $FnStripCreds,
                $FnTestInternet,
                $FnFormatArgs,
                $FnWingetStream,
                $FnSetLudusavi,
                $FnRegisterTasks,
                $FnNewStarterRepo,
                $FnPipeline
            )

            Set-Item -Path 'Function:\Update-SessionPath' -Value $FnUpdatePath
            Set-Item -Path 'Function:\Resolve-ExecutablePath' -Value $FnResolveExe
            Set-Item -Path 'Function:\Expand-PortablePath' -Value $FnExpandPath
            Set-Item -Path 'Function:\Remove-GitUrlCredentials' -Value $FnStripCreds
            Set-Item -Path 'Function:\Test-InternetAvailable' -Value $FnTestInternet
            Set-Item -Path 'Function:\Format-ProcessArguments' -Value $FnFormatArgs
            Set-Item -Path 'Function:\Invoke-WingetStreaming' -Value $FnWingetStream
            Set-Item -Path 'Function:\Set-LudusaviConfigPath' -Value $FnSetLudusavi
            Set-Item -Path 'Function:\Register-AutoSyncTasks' -Value $FnRegisterTasks
            Set-Item -Path 'Function:\New-ChezmoiStarterRepo' -Value $FnNewStarterRepo
            Set-Item -Path 'Function:\Invoke-InstallPipeline' -Value $FnPipeline

            $logCb = {
                param($msg)
                $SyncState.LogQueue.Enqueue([string]$msg)
            }
            $progCb = {
                param($pct, $status)
                $SyncState.ProgressValue = [int]$pct
                $SyncState.StatusMessage = [string]$status
            }
            $phaseCb = {
                param($phase)
                $SyncState.Phase = [string]$phase
            }
            $statsCb = {
                param($done, $skipped, $failed)
                $SyncState.DoneCount = [int]$done
                $SyncState.SkippedCount = [int]$skipped
                $SyncState.FailedCount = [int]$failed
            }
            $appProgCb = {
                param($label, $pct, $detail, $indet)
                $SyncState.AppLabel = [string]$label
                $SyncState.AppProgress = [int]$pct
                $SyncState.AppDetail = [string]$detail
                $SyncState.AppIndeterminate = [bool]$indet
            }
            $failedAppCb = {
                param($appObj)
                [void]$SyncState.FailedApps.Add($appObj)
            }
            $cancelCb = {
                return [bool]$SyncState.CancelRequested
            }
            $retryCb = {
                return [bool]$SyncState.RetryCurrentRequested
            }
            $clearRetryCb = {
                $SyncState.RetryCurrentRequested = $false
            }

            try {
                Invoke-InstallPipeline `
                    -SelectedApps $AppsList `
                    -DoUpgrade ([bool]$DoUpgradeFlag) `
                    -InstallLocations $LocationsMapArg `
                    -MaxRetries 2 `
                    -LogFilePath ([string]$LogFilePathArg) `
                    -DotfilesRepoUrl ([string]$DotfilesUrlArg) `
                    -CreateNewChezmoiRepo ([bool]$CreateNewRepoFlag) `
                    -NewChezmoiRepoName ([string]$NewRepoNameArg) `
                    -InteractiveGhAuth $true `
                    -ChezmoiTrackedPaths @($TrackedPathsArg) `
                    -BackupPath ([string]$BackupDirArg) `
                    -ConfigureLudusaviYaml ([bool]$ConfigureYamlFlag) `
                    -RegisterTasks ([bool]$RegTasksFlag) `
                    -RegisterChezmoiTask ([bool]$RegChezmoiFlag) `
                    -RegisterLudusaviTask ([bool]$RegLudusaviFlag) `
                    -ChezmoiDelaySeconds ([int]$ChezmoiDelayArg) `
                    -LudusaviDelaySeconds ([int]$LudusaviDelayArg) `
                    -SkipPostTasks ([bool]$SkipPostFlag) `
                    -CancelCheck $cancelCb `
                    -RetryCheck $retryCb `
                    -ClearRetry $clearRetryCb `
                    -Log $logCb `
                    -Progress $progCb `
                    -OnPhase $phaseCb `
                    -OnStats $statsCb `
                    -OnAppProgress $appProgCb `
                    -OnFailedApp $failedAppCb
            } catch {
                $SyncState.LogQueue.Enqueue("[ERROR] $($_.Exception.Message)")
                $SyncState.StatusMessage = 'Failed'
                $SyncState.Phase = 'Failed'
            } finally {
                $SyncState.InstallDone = $true
            }
        }

        $ps.AddScript($runnerScript) | Out-Null
        $ps.AddArgument($sync) | Out-Null
        $ps.AddArgument($AppsToRun) | Out-Null
        $ps.AddArgument($doUpgrade) | Out-Null
        $ps.AddArgument($locCopy) | Out-Null
        $ps.AddArgument($sync.LogFilePath) | Out-Null
        $ps.AddArgument($dotfilesUrl) | Out-Null
        $ps.AddArgument($createNewRepo) | Out-Null
        $ps.AddArgument($newRepoName) | Out-Null
        $ps.AddArgument($checkedTracked) | Out-Null
        $ps.AddArgument($backupDir) | Out-Null
        $ps.AddArgument($sync.ProfileConfigureYaml) | Out-Null
        $ps.AddArgument($regTasks) | Out-Null
        $ps.AddArgument($regChezmoi) | Out-Null
        $ps.AddArgument($regLudusavi) | Out-Null
        $ps.AddArgument($sync.ProfileChezmoiDelay) | Out-Null
        $ps.AddArgument($sync.ProfileLudusaviDelay) | Out-Null
        $ps.AddArgument($SkipPostTasksFlag) | Out-Null
        $ps.AddArgument(${function:Update-SessionPath}.ToString()) | Out-Null
        $ps.AddArgument(${function:Resolve-ExecutablePath}.ToString()) | Out-Null
        $ps.AddArgument(${function:Expand-PortablePath}.ToString()) | Out-Null
        $ps.AddArgument(${function:Remove-GitUrlCredentials}.ToString()) | Out-Null
        $ps.AddArgument(${function:Test-InternetAvailable}.ToString()) | Out-Null
        $ps.AddArgument(${function:Format-ProcessArguments}.ToString()) | Out-Null
        $ps.AddArgument(${function:Invoke-WingetStreaming}.ToString()) | Out-Null
        $ps.AddArgument(${function:Set-LudusaviConfigPath}.ToString()) | Out-Null
        $ps.AddArgument(${function:Register-AutoSyncTasks}.ToString()) | Out-Null
        $ps.AddArgument(${function:New-ChezmoiStarterRepo}.ToString()) | Out-Null
        $ps.AddArgument(${function:Invoke-InstallPipeline}.ToString()) | Out-Null

        $sync.ActivePS = $ps
        $sync.ActiveAsync = $ps.BeginInvoke()
    }

    $ctrl.InstallBtn.Add_Click({
        $selected = @($appEntries | Where-Object { $_.CheckBox.IsChecked -eq $true } | ForEach-Object { $_.App })
        & $startInstallRunner $selected $false
    })

    $ctrl.RetryBtn.Add_Click({
        if ($sync.IsRunning) {
            $sync.RetryCurrentRequested = $true
            $ctrl.RetryBtn.IsEnabled = $false
            $sync.LogQueue.Enqueue('[RETRY] Manual retry requested for current app...')
        } elseif ($sync.FailedApps.Count -gt 0) {
            $failedSnapshot = @($sync.FailedApps.ToArray())
            & $startInstallRunner $failedSnapshot $true
        }
    })

    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(120)
    $timer.Add_Tick({
        $line = $null
        $added = $false
        while ($sync.LogQueue.TryDequeue([ref]$line)) {
            $ctrl.LogTextBox.AppendText("$line`r`n")
            $added = $true
        }
        if ($added) {
            $ctrl.LogTextBox.ScrollToEnd()
        }

        if ($sync.ScanDone) {
            $sync.ScanDone = $false
            $idSet = $sync.InstalledIds
            foreach ($entry in $appEntries) {
                if ($null -ne $idSet -and $idSet.Contains([string]$entry.App.id)) {
                    $entry.IsInstalled = $true
                    $entry.BadgeBorder.Visibility = [System.Windows.Visibility]::Visible
                    $entry.BadgeBorder.Background = $brushBadgeBg
                    $entry.BadgeText.Text = 'Installed'
                    $entry.BadgeText.Foreground = $brushBadgeFg
                } else {
                    $entry.IsInstalled = $false
                    $entry.BadgeBorder.Visibility = [System.Windows.Visibility]::Collapsed
                }
            }
            & $applyAppFilters

            if (-not [string]::IsNullOrWhiteSpace($sync.RemoteVersion)) {
                try {
                    if ([version]$sync.RemoteVersion -gt [version]$ScriptVersion) {
                        $ctrl.SidebarUpdateText.Text = "Update available: v$($sync.RemoteVersion)"
                        $ctrl.SidebarUpdateBadge.Visibility = [System.Windows.Visibility]::Visible
                    }
                } catch {}
            }

            $detected = $sync.DetectedSetup
            if ($null -ne $detected) {
                if ([string]::IsNullOrWhiteSpace($ctrl.DotfilesRepoBox.Text) -and -not [string]::IsNullOrWhiteSpace($detected.ChezmoiRepo)) {
                    $ctrl.DotfilesRepoBox.Text = $detected.ChezmoiRepo
                    & $updateRepoPlaceholders
                    $sync.LogQueue.Enqueue("[DETECT] Found Chezmoi repo: $($detected.ChezmoiRepo)")
                }
                if ([string]::IsNullOrWhiteSpace($ctrl.BackupPathBox.Text) -and -not [string]::IsNullOrWhiteSpace($detected.LudusaviPath)) {
                    $ctrl.BackupPathBox.Text = ConvertTo-PortablePath -Path $detected.LudusaviPath
                }
                foreach ($dp in $detected.DetectedPaths) {
                    & $addTrackedPathItem -Label $dp.Label -PortablePath $dp.PortablePath -Checked $false
                }
                if ($null -ne $detected.CloudSync) {
                    $sync.DetectedCloudRoot = $detected.CloudSync.Path
                    $ctrl.UseCloudBtn.Content = "Use $($detected.CloudSync.Name)"
                    $ctrl.UseCloudBtn.IsEnabled = $true
                } else {
                    $sync.DetectedCloudRoot = ''
                    $ctrl.UseCloudBtn.IsEnabled = $false
                }
                $ctrl.ChezmoiTaskStatusText.Text = if ($detected.HasChezmoiTask) {
                    'Task status: SyncChezmoiDotfiles is registered.'
                } else {
                    'Task status: SyncChezmoiDotfiles not registered yet.'
                }
                $ctrl.LudusaviTaskStatusText.Text = if ($detected.HasLudusaviTask) {
                    'Task status: LudusaviAutoBackup is registered.'
                } else {
                    'Task status: LudusaviAutoBackup not registered yet.'
                }
            }

            if ($null -ne $sync.ScanPS) {
                try { $sync.ScanPS.EndInvoke($sync.ScanAsync) } catch {}
                try { $sync.ScanPS.Dispose() } catch {}
                $sync.ScanPS = $null
            }
        }

        if ($sync.SearchDone) {
            $sync.SearchDone = $false
            $ctrl.SearchWingetBtn.IsEnabled = (-not $sync.IsRunning)
            $ctrl.SearchWingetBtn.Content = 'Search WinGet'

            if ($null -ne $sync.SearchPS) {
                try { $sync.SearchPS.EndInvoke($sync.SearchAsync) } catch {}
                try { $sync.SearchPS.Dispose() } catch {}
                $sync.SearchPS = $null
            }

            $ctrl.OnlineResultsPanel.Children.Clear()
            if (-not [string]::IsNullOrWhiteSpace($sync.SearchError)) {
                $ctrl.OnlineResultsTitle.Text = 'WinGet Online Search Error'
                $errTb = New-Object System.Windows.Controls.TextBlock
                $errTb.Text = $sync.SearchError
                $errTb.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#FCA5A5')
                $errTb.TextWrapping = [System.Windows.TextWrapping]::Wrap
                $ctrl.OnlineResultsPanel.Children.Add($errTb) | Out-Null
                $sync.LogQueue.Enqueue("[WARN] Online search failed: $($sync.SearchError)")
            } else {
                $resList = @($sync.SearchResults)
                $ctrl.OnlineResultsTitle.Text = "WinGet Online Results for '$($sync.SearchQuery)' ($($resList.Count))"
                if ($resList.Count -eq 0) {
                    $emptyTb = New-Object System.Windows.Controls.TextBlock
                    $emptyTb.Text = 'No WinGet packages found.'
                    $emptyTb.Foreground = $brushMuted
                    $emptyTb.FontSize = 12
                    $ctrl.OnlineResultsPanel.Children.Add($emptyTb) | Out-Null
                } else {
                    foreach ($r in $resList) {
                        $rowBorder = New-Object System.Windows.Controls.Border
                        $rowBorder.Background = $brushCheckingBg
                        $rowBorder.BorderBrush = $brushBorder
                        $rowBorder.BorderThickness = New-Object System.Windows.Thickness(1)
                        $rowBorder.CornerRadius = New-Object System.Windows.CornerRadius(4)
                        $rowBorder.Padding = New-Object System.Windows.Thickness(8, 5, 8, 5)
                        $rowBorder.Margin = New-Object System.Windows.Thickness(0, 0, 0, 4)

                        $rowGrid = New-Object System.Windows.Controls.Grid
                        $colInfo = New-Object System.Windows.Controls.ColumnDefinition
                        $colInfo.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
                        $colBtn = New-Object System.Windows.Controls.ColumnDefinition
                        $colBtn.Width = [System.Windows.GridLength]::Auto
                        $rowGrid.ColumnDefinitions.Add($colInfo)
                        $rowGrid.ColumnDefinitions.Add($colBtn)

                        $infoStack = New-Object System.Windows.Controls.StackPanel
                        $nameTb = New-Object System.Windows.Controls.TextBlock
                        $nameTb.Text = [string]$r.Name
                        $nameTb.FontSize = 12
                        $nameTb.FontWeight = [System.Windows.FontWeights]::SemiBold
                        $metaTb = New-Object System.Windows.Controls.TextBlock
                        $metaTb.Text = if ([string]::IsNullOrWhiteSpace($r.Version)) { [string]$r.Id } else { "$($r.Id)  |  $($r.Version)" }
                        $metaTb.FontSize = 10.5
                        $metaTb.Foreground = $brushMuted
                        $infoStack.Children.Add($nameTb) | Out-Null
                        $infoStack.Children.Add($metaTb) | Out-Null
                        [System.Windows.Controls.Grid]::SetColumn($infoStack, 0)

                        $alreadyAdded = ($null -ne ($appEntries | Where-Object { $_.App.id.Equals([string]$r.Id, [System.StringComparison]::OrdinalIgnoreCase) -and $_.CheckBox.IsChecked -eq $true } | Select-Object -First 1))
                        $addBtn = New-Object System.Windows.Controls.Button
                        $addBtn.Content = if ($alreadyAdded) { 'Added' } else { '+ Add' }
                        $addBtn.IsEnabled = (-not $alreadyAdded)
                        $addBtn.Padding = New-Object System.Windows.Thickness(10, 4, 10, 4)
                        $addBtn.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
                        $addBtn.Tag = $r
                        [System.Windows.Controls.Grid]::SetColumn($addBtn, 1)

                        $addBtn.Add_Click({
                            param($sender, $e)
                            $item = $sender.Tag
                            & $addDynamicApp -CategoryName 'custom' -AppId ([string]$item.Id) -AppName ([string]$item.Name)
                            $sender.Content = 'Added'
                            $sender.IsEnabled = $false
                            $sync.LogQueue.Enqueue("[SEARCH] Added $($item.Name) ($($item.Id)) to CUSTOM.")
                        })

                        $rowGrid.Children.Add($infoStack) | Out-Null
                        $rowGrid.Children.Add($addBtn) | Out-Null
                        $rowBorder.Child = $rowGrid
                        $ctrl.OnlineResultsPanel.Children.Add($rowBorder) | Out-Null
                    }
                }
            }
        }

        if ($sync.IsRunning) {
            $ctrl.MainProgressBar.Value = $sync.ProgressValue
            $ctrl.StatusText.Text = $sync.StatusMessage
            $ctrl.PhaseText.Text = $sync.Phase
            $ctrl.CountersText.Text = "Done: $($sync.DoneCount) | Skipped: $($sync.SkippedCount) | Failed: $($sync.FailedCount)"
            $processed = $sync.DoneCount + $sync.SkippedCount + $sync.FailedCount
            $ctrl.OverallProgressText.Text = "Queue: $processed / $($sync.QueueTotal)"

            $curDetail = if ([string]::IsNullOrWhiteSpace($sync.AppDetail)) { '' } else { " - $($sync.AppDetail)" }
            $ctrl.CurrentAppText.Text = "Current: $($sync.AppLabel)$curDetail"
            $ctrl.CurrentAppProgressBar.IsIndeterminate = [bool]$sync.AppIndeterminate
            if (-not $sync.AppIndeterminate) {
                $ctrl.CurrentAppProgressBar.Value = $sync.AppProgress
            }
            if (-not $sync.RetryCurrentRequested -and -not $ctrl.RetryBtn.IsEnabled) {
                $ctrl.RetryBtn.IsEnabled = $true
            }

            $phaseColor = switch ($sync.Phase) {
                'Downloading' { '#0284C7' }
                'Extracting'  { '#7C3AED' }
                'Installing'  { '#0D9488' }
                'Verifying'   { '#4F46E5' }
                'Retrying'    { '#D97706' }
                'Done'        { '#15803D' }
                'Failed'      { '#B91C1C' }
                'Cancelled'   { '#B91C1C' }
                default       { '#334155' }
            }
            $ctrl.PhaseBadge.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString($phaseColor)

            $now = Get-Date
            if ($null -ne $sync.RunStartTime) {
                $elapsed = $now - $sync.RunStartTime
                $ctrl.ElapsedText.Text = ('{0:00}:{1:00}' -f [int][Math]::Floor($elapsed.TotalMinutes), $elapsed.Seconds)
            }
            $netDeltaSec = ($now - $sync.LastNetSampleTime).TotalSeconds
            if ($netDeltaSec -ge 1.0) {
                $curBytes = Get-TotalNetworkBytesReceived
                $diffBytes = $curBytes - $sync.LastNetBytes
                if ($diffBytes -lt 0) { $diffBytes = 0 }
                $rate = $diffBytes / $netDeltaSec
                $ctrl.NetSpeedText.Text = "Net: DL $(Format-ByteRate -BytesPerSec $rate)"
                $sync.LastNetBytes = $curBytes
                $sync.LastNetSampleTime = $now
            }
        }

        if ($sync.InstallDone) {
            $sync.InstallDone = $false
            $sync.IsRunning = $false
            $ctrl.MainProgressBar.Value = $sync.ProgressValue
            $ctrl.StatusText.Text = $sync.StatusMessage
            $ctrl.PhaseText.Text = $sync.Phase
            $ctrl.CountersText.Text = "Done: $($sync.DoneCount) | Skipped: $($sync.SkippedCount) | Failed: $($sync.FailedCount)"
            $processed = $sync.DoneCount + $sync.SkippedCount + $sync.FailedCount
            $ctrl.OverallProgressText.Text = "Queue: $processed / $($sync.QueueTotal)"
            $ctrl.CurrentAppProgressBar.IsIndeterminate = $false
            $ctrl.CurrentAppProgressBar.Value = $sync.AppProgress
            $ctrl.CurrentAppText.Text = "Current: $($sync.AppLabel)"
            $ctrl.NetSpeedText.Text = 'Net: DL 0 KB/s'
            & $setRunningUi $false

            if ($null -ne $sync.ActivePS) {
                try { $sync.ActivePS.EndInvoke($sync.ActiveAsync) } catch {}
                try { $sync.ActivePS.Dispose() } catch {}
                $sync.ActivePS = $null
            }

            if ($sync.RunWinUtilAfter -and (-not $sync.CancelRequested)) {
                $sync.RunWinUtilAfter = $false
                try {
                    Start-WinUtil
                    $ctrl.LogTextBox.AppendText("[WINUTIL] Launched Chris Titus WinUtil.`r`n")
                    $ctrl.LogTextBox.ScrollToEnd()
                } catch {
                    $ctrl.LogTextBox.AppendText("[WARN] Could not launch WinUtil: $($_.Exception.Message)`r`n")
                }
            }

            & $startBackgroundScan
        }
    })

    $window.Add_Loaded({
        $timer.Start()
        & $startBackgroundScan
    })

    $window.Add_Closing({
        $timer.Stop()
        $sync.CancelRequested = $true
        if ($null -ne $sync.ActivePS) {
            try { $sync.ActivePS.Stop() } catch {}
            try { $sync.ActivePS.Dispose() } catch {}
        }
        if ($null -ne $sync.ScanPS) {
            try { $sync.ScanPS.Stop() } catch {}
            try { $sync.ScanPS.Dispose() } catch {}
        }
        if ($null -ne $sync.SearchPS) {
            try { $sync.SearchPS.Stop() } catch {}
            try { $sync.SearchPS.Dispose() } catch {}
        }
    })

    if ($null -ne $InitialProfile) {
        & $applyProfileToUi $InitialProfile
    }

    $window.ShowDialog() | Out-Null
}

function Invoke-CliMode {
    param(
        [Parameter(Mandatory = $true)]$AppsConfig,
        [Parameter(Mandatory = $true)][string]$SourceLabel,
        [object]$LoadedProfile = $null
    )

    Write-Host "win-setup ($SourceLabel)" -ForegroundColor Cyan

    $appLookup = @{}
    foreach ($catProp in $AppsConfig.categories.PSObject.Properties) {
        foreach ($app in $catProp.Value) {
            if (-not [string]::IsNullOrWhiteSpace($app.id)) {
                $appLookup[$app.id.ToLowerInvariant()] = $app
            }
        }
    }

    $selectedApps = New-Object System.Collections.Generic.List[object]
    $filterCats = @($Categories | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.ToLowerInvariant() })

    if ($null -ne $LoadedProfile -and $null -ne $LoadedProfile.PSObject.Properties['apps'] -and $null -ne $LoadedProfile.apps.PSObject.Properties['selectedIds'] -and @($LoadedProfile.apps.selectedIds).Count -gt 0) {
        foreach ($sid in @($LoadedProfile.apps.selectedIds)) {
            if ([string]::IsNullOrWhiteSpace($sid)) { continue }
            $key = $sid.Trim().ToLowerInvariant()
            if ($appLookup.ContainsKey($key)) {
                $selectedApps.Add($appLookup[$key])
            } else {
                $selectedApps.Add([PSCustomObject]@{ id = $sid.Trim(); name = $sid.Trim(); enabled = $true })
            }
        }
    } else {
        foreach ($catProp in $AppsConfig.categories.PSObject.Properties) {
            if ($filterCats.Count -gt 0 -and ($filterCats -notcontains $catProp.Name.ToLowerInvariant())) {
                continue
            }
            foreach ($app in $catProp.Value) {
                if ([bool]$app.enabled) {
                    $selectedApps.Add($app)
                }
            }
        }
    }

    $doUpgrade = [bool]$Upgrade
    $repoInput = $DotfilesRepo
    $createRepo = [bool]$CreateDotfilesRepo
    $newRepoName = $NewDotfilesRepoName
    $trackedPathsInput = @()
    $backupInput = $LudusaviBackupPath
    $configureYaml = $true
    $regChezmoiTask = (-not [bool]$SkipTasks) -and (-not [bool]$SkipChezmoiTask)
    $regLudusaviTask = (-not [bool]$SkipTasks) -and (-not [bool]$SkipLudusaviTask)
    $chezmoiDelay = 20
    $ludusaviDelay = 30
    $runWinUtil = [bool]$WinUtil
    $profileSetChezmoiTask = $false
    $profileSetLudusaviTask = $false

    $cliLocations = @{}
    if ($null -ne $LoadedProfile) {
        if (-not $Upgrade.IsPresent -and $null -ne $LoadedProfile.PSObject.Properties['apps'] -and $null -ne $LoadedProfile.apps.PSObject.Properties['upgrade']) {
            $doUpgrade = [bool]$LoadedProfile.apps.upgrade
        }
        if ($null -ne $LoadedProfile.PSObject.Properties['apps'] -and $null -ne $LoadedProfile.apps.PSObject.Properties['installLocations'] -and $null -ne $LoadedProfile.apps.installLocations) {
            foreach ($lp in $LoadedProfile.apps.installLocations.PSObject.Properties) {
                if (-not [string]::IsNullOrWhiteSpace($lp.Name) -and -not [string]::IsNullOrWhiteSpace($lp.Value)) {
                    $cliLocations[([string]$lp.Name).ToLowerInvariant()] = [string]$lp.Value
                }
            }
        }
        if ($null -ne $LoadedProfile.PSObject.Properties['chezmoi']) {
            if ([string]::IsNullOrWhiteSpace($repoInput) -and $null -ne $LoadedProfile.chezmoi.PSObject.Properties['repo']) {
                $repoInput = [string]$LoadedProfile.chezmoi.repo
            }
            if ($null -ne $LoadedProfile.chezmoi.PSObject.Properties['trackedPaths']) {
                $trackedPathsInput = @($LoadedProfile.chezmoi.trackedPaths)
            }
            if (-not $SkipTasks.IsPresent -and -not $SkipChezmoiTask.IsPresent -and $null -ne $LoadedProfile.chezmoi.PSObject.Properties['autoSyncTask']) {
                $regChezmoiTask = [bool]$LoadedProfile.chezmoi.autoSyncTask
                $profileSetChezmoiTask = $true
            }
            if ($null -ne $LoadedProfile.chezmoi.PSObject.Properties['delaySeconds']) {
                $chezmoiDelay = [int]$LoadedProfile.chezmoi.delaySeconds
            }
        }
        if ($null -ne $LoadedProfile.PSObject.Properties['ludusavi']) {
            if ([string]::IsNullOrWhiteSpace($backupInput) -and $null -ne $LoadedProfile.ludusavi.PSObject.Properties['backupPath']) {
                $backupInput = [string]$LoadedProfile.ludusavi.backupPath
            }
            if ($null -ne $LoadedProfile.ludusavi.PSObject.Properties['configureYaml']) {
                $configureYaml = [bool]$LoadedProfile.ludusavi.configureYaml
            }
            if (-not $SkipTasks.IsPresent -and -not $SkipLudusaviTask.IsPresent -and $null -ne $LoadedProfile.ludusavi.PSObject.Properties['autoBackupTask']) {
                $regLudusaviTask = [bool]$LoadedProfile.ludusavi.autoBackupTask
                $profileSetLudusaviTask = $true
            }
            if ($null -ne $LoadedProfile.ludusavi.PSObject.Properties['delaySeconds']) {
                $ludusaviDelay = [int]$LoadedProfile.ludusavi.delaySeconds
            }
        }
        if (-not $WinUtil.IsPresent -and $null -ne $LoadedProfile.PSObject.Properties['winUtil'] -and $null -ne $LoadedProfile.winUtil.PSObject.Properties['launchAfterSetup']) {
            $runWinUtil = [bool]$LoadedProfile.winUtil.launchAfterSetup
        }
    }

    if (-not $Unattended) {
        if ([string]::IsNullOrWhiteSpace($repoInput) -and (-not $createRepo)) {
            $repoInput = Read-Host 'Enter Chezmoi dotfiles Git URL (e.g. https://github.com/<user>/<reponame>.git, leave blank to create or skip)'
            if ([string]::IsNullOrWhiteSpace($repoInput)) {
                $createAns = Read-Host 'Create a new private Chezmoi GitHub repo? [y/N]'
                if ($createAns -match '^(y|yes)$') {
                    $createRepo = $true
                    if ([string]::IsNullOrWhiteSpace($newRepoName)) {
                        $newRepoName = Read-Host "Enter new repo name (leave blank for default 'dotfiles')"
                    }
                }
            }
        }
        if ([string]::IsNullOrWhiteSpace($backupInput)) {
            $backupInput = Read-Host 'Enter custom Ludusavi backup path (leave blank for default)'
        }
        if (-not $SkipTasks.IsPresent -and -not $SkipChezmoiTask.IsPresent -and -not $profileSetChezmoiTask) {
            $cmTaskAns = Read-Host 'Auto-pull/sync Chezmoi on Windows startup? [Y/n]'
            if ($cmTaskAns -match '^(n|no)$') {
                $regChezmoiTask = $false
            }
        }
        if (-not $SkipTasks.IsPresent -and -not $SkipLudusaviTask.IsPresent -and -not $profileSetLudusaviTask) {
            $luTaskAns = Read-Host 'Auto-backup Ludusavi saves on Windows startup? [Y/n]'
            if ($luTaskAns -match '^(n|no)$') {
                $regLudusaviTask = $false
            }
        }
        if (-not $runWinUtil) {
            $ans = Read-Host 'Launch Chris Titus WinUtil after setup? [y/N]'
            if ($ans -match '^(y|yes)$') {
                $runWinUtil = $true
            }
        }
    }

    $regTasks = ($regChezmoiTask -or $regLudusaviTask)
    $cliLogFile = Join-Path $env:TEMP ("win-setup-" + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.log')

    Invoke-InstallPipeline `
        -SelectedApps @($selectedApps.ToArray()) `
        -DoUpgrade $doUpgrade `
        -InstallLocations $cliLocations `
        -MaxRetries 2 `
        -LogFilePath $cliLogFile `
        -DotfilesRepoUrl $repoInput `
        -CreateNewChezmoiRepo $createRepo `
        -NewChezmoiRepoName $newRepoName `
        -InteractiveGhAuth $false `
        -ChezmoiTrackedPaths $trackedPathsInput `
        -BackupPath $backupInput `
        -ConfigureLudusaviYaml $configureYaml `
        -RegisterTasks $regTasks `
        -RegisterChezmoiTask $regChezmoiTask `
        -RegisterLudusaviTask $regLudusaviTask `
        -ChezmoiDelaySeconds $chezmoiDelay `
        -LudusaviDelaySeconds $ludusaviDelay

    if ($runWinUtil) {
        Start-WinUtil
    }
}

# Entry Point
$configResult = Get-AppsConfig -CustomPath $AppsPath -Owner $RepoOwner -Name $RepoName -BranchName $Branch -ScriptDir $PSScriptRoot
$appsConfig = $configResult[0]
$sourceLabel = $configResult[1]

$loadedProfile = $null
$initialProfileName = 'Default'
if (-not [string]::IsNullOrWhiteSpace($ProfilePath)) {
    $loadedProfile = Import-SetupProfile -PathOrUrl $ProfilePath
    $initialProfileName = if ($ProfilePath -match '^https?://') {
        ($ProfilePath -split '/')[-1]
    } else {
        [System.IO.Path]::GetFileName($ProfilePath)
    }
}

$isSta = ([System.Threading.Thread]::CurrentThread.ApartmentState -eq [System.Threading.ApartmentState]::STA)

if ($NoGui -or (-not $isSta)) {
    if ((-not $NoGui) -and (-not $isSta)) {
        Write-Warning 'PowerShell is not running in STA mode; falling back to CLI mode.'
    }
    Invoke-CliMode -AppsConfig $appsConfig -SourceLabel $sourceLabel -LoadedProfile $loadedProfile
} else {
    Show-SetupGui `
        -AppsConfig $appsConfig `
        -SourceLabel $sourceLabel `
        -InitialDotfilesRepo $DotfilesRepo `
        -InitialBackupPath $LudusaviBackupPath `
        -InitialUpgrade ([bool]$Upgrade) `
        -InitialChezmoiTask ((-not [bool]$SkipTasks) -and (-not [bool]$SkipChezmoiTask)) `
        -InitialLudusaviTask ((-not [bool]$SkipTasks) -and (-not [bool]$SkipLudusaviTask)) `
        -InitialCreateRepo ([bool]$CreateDotfilesRepo) `
        -InitialNewRepoName $NewDotfilesRepoName `
        -InitialWinUtil ([bool]$WinUtil) `
        -InitialProfile $loadedProfile `
        -InitialProfileName $initialProfileName `
        -RepoOwnerName $RepoOwner `
        -RepoProjectName $RepoName `
        -RepoBranchName $Branch
}
