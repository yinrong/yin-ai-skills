<#
.SYNOPSIS
    Read-only environment probe for background-app-runner.
    Outputs a single UTF-8 JSON report covering all 4 isolation tiers without leaking PII or raw private IPs.
#>
[CmdletBinding()]
param(
    [string]$RemoteMcpUrl = $env:WINDOWS_MCP_REMOTE_URL,
    [string]$PhoneBridgeDir = $env:PHONE_BRIDGE_DIR,
    [string]$AndroidFarmDir = $env:ANDROID_FARM_DIR,
    [string]$MuMuManagerExe = $env:MUMU_MANAGER_EXE
)

$ErrorActionPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

function Test-CmdExists {
    param([string]$Name)
    return ($null -ne (Get-Command $Name -ErrorAction SilentlyContinue))
}

function Find-AppExe {
    param([string]$ExeName)
    if (Test-CmdExists $ExeName) { return $true }
    $regPaths = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\$ExeName",
        "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\$ExeName"
    )
    foreach ($rp in $regPaths) {
        if (Test-Path $rp) {
            $val = (Get-ItemProperty $rp).'(default)'
            if ($val -and (Test-Path $val)) { return $true }
        }
    }
    return $false
}

function Find-MuMuManager {
    param([string]$HintPath)
    if ($HintPath -and (Test-Path $HintPath)) { return $true }
    if (Test-CmdExists 'MuMuManager.exe') { return $true }
    $drives = [System.IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady }
    foreach ($d in $drives) {
        $root = $d.RootDirectory.FullName
        $candidates = @(
            (Join-Path $root 'MuMuPlayer-12.0\nx_main\MuMuManager.exe'),
            (Join-Path $root 'Program Files\Netease\MuMuPlayer-12.0\nx_main\MuMuManager.exe'),
            (Join-Path $root 'Program Files (x86)\Netease\MuMuPlayer-12.0\nx_main\MuMuManager.exe'),
            (Join-Path $root 'Program Files\Netease\MuMu\nx_main\MuMuManager.exe')
        )
        foreach ($c in $candidates) {
            if (Test-Path $c) { return $true }
        }
    }
    return $false
}

function Find-VmRun {
    if (Test-CmdExists 'vmrun.exe') { return $true }
    $candidates = @(
        (Join-Path ${env:ProgramFiles(x86)} 'VMware\VMware Workstation\vmrun.exe'),
        (Join-Path $env:ProgramFiles 'VMware\VMware Workstation\vmrun.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'VMware\VMware Player\vmrun.exe')
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path $c)) { return $true }
    }
    return $false
}

function Test-HttpTcpReachable {
    param([string]$Url)
    if (-not $Url) { return $false }
    try {
        $uri = [System.Uri]$Url
        $port = if ($uri.Port -gt 0) { $uri.Port } elseif ($uri.Scheme -eq 'https') { 443 } else { 80 }
        $client = New-Object System.Net.Sockets.TcpClient
        $iar = $client.BeginConnect($uri.Host, $port, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne(1500, $false)
        if ($ok -and $client.Connected) {
            $client.EndConnect($iar)
            $client.Close()
            return $true
        }
        $client.Close()
    } catch {
        return $false
    }
    return $false
}

# Host metadata
$os = Get-CimInstance Win32_OperatingSystem
$cs = Get-CimInstance Win32_ComputerSystem
$cpu = (Get-CimInstance Win32_Processor | Select-Object -First 1).Name
$editionId = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').EditionID
$isProOrHigher = ($editionId -notmatch '^(Core|Home)') -and ($os.Caption -notmatch 'Home|家庭')

# Tier 1: Scheme 2 (Windows Sandbox / Hyper-V)
$sandboxExe = Join-Path $env:SystemRoot 'System32\WindowsSandbox.exe'
$hasSandbox = $isProOrHigher -and ((Test-Path $sandboxExe) -or (Test-CmdExists 'WindowsSandbox.exe'))
$vmms = Get-Service -Name 'vmms' -ErrorAction SilentlyContinue
$hasHyperV = $isProOrHigher -and ($null -ne $vmms)
$tier1Available = $isProOrHigher -and ($hasSandbox -or $hasHyperV)
$tier1SkipReason = ''
if (-not $isProOrHigher) {
    $tier1SkipReason = 'Host OS is Windows Home edition; Windows Sandbox and Hyper-V require Pro/Enterprise/Education.'
} elseif (-not $tier1Available) {
    $tier1SkipReason = 'Windows Sandbox and Hyper-V features are not enabled on this host.'
}

# Tier 2: Scheme 3 (Persistent Web / UIA)
$hasChrome = Find-AppExe 'chrome.exe'
$hasEdge = Find-AppExe 'msedge.exe'
$hasNode = Test-CmdExists 'node'
$hasPython = Test-CmdExists 'python'
$hasPlaywrightCli = Test-CmdExists 'playwright'
$tier2Available = $hasChrome -or $hasEdge -or $hasPlaywrightCli

# Tier 3: Android Background Automation
$hasMuMu = Find-MuMuManager -HintPath $MuMuManagerExe
$hasWsl = Test-CmdExists 'wsl.exe'
$hasDocker = Test-CmdExists 'docker.exe'
$dockerRunning = $null -ne (Get-Process -Name 'Docker Desktop' -ErrorAction SilentlyContinue)
$hasAndroidFarm = [bool]($AndroidFarmDir -and (Test-Path $AndroidFarmDir))

$hasAdb = Test-CmdExists 'adb.exe'
$hasScrcpy = Test-CmdExists 'scrcpy.exe'
$hasPhoneBridge = [bool]($PhoneBridgeDir -and (Test-Path $PhoneBridgeDir))
$adbServerRunning = [bool](Get-Process -Name 'adb' -ErrorAction SilentlyContinue)
$adbOnlineCount = 0
$adbTransports = @()
$adbTimedOut = $false
if ($hasAdb -and $adbServerRunning) {
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = (Get-Command 'adb.exe' -ErrorAction Stop).Source
        $psi.Arguments = 'devices'
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        if ($proc.WaitForExit(2500)) {
            $adbText = $stdoutTask.GetAwaiter().GetResult()
            foreach ($line in ($adbText -split "`r?`n")) {
                if ($line -match '^(\S+)\s+device$') {
                    $adbOnlineCount++
                    $serial = $matches[1]
                    $transport = if ($serial -match ':\d+$') { 'tcpip' } else { 'usb' }
                    if ($adbTransports -notcontains $transport) {
                        $adbTransports += $transport
                    }
                }
            }
        } else {
            $adbTimedOut = $true
            try { $proc.Kill() } catch {}
        }
    } catch {
        $adbTimedOut = $true
    }
}
$tier3Available = $hasMuMu -or ($hasWsl -and $hasDocker) -or ($hasAdb -and $hasScrcpy) -or $hasPhoneBridge

# Tier 4: Scheme 1 (VMware Lite VM + Remote windows-mcp)
$hasVmRun = Find-VmRun
$hasUvxOrWinMcp = (Test-CmdExists 'windows-mcp') -or (Test-CmdExists 'uvx') -or (Test-Path (Join-Path $env:USERPROFILE 'bin\uvx.exe'))
$remoteConfigured = [bool]$RemoteMcpUrl
$remoteReachable = if ($remoteConfigured) { Test-HttpTcpReachable -Url $RemoteMcpUrl } else { $false }
$tier4Available = $hasVmRun -or $remoteReachable

$report = [ordered]@{
    host = [ordered]@{
        caption        = $os.Caption.Trim()
        version        = $os.Version
        build          = $os.BuildNumber
        edition_id     = $editionId
        is_pro_or_higher = [bool]$isProOrHigher
        ram_gb         = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
        cpu            = if ($cpu) { $cpu.Trim() } else { '' }
    }
    tiers = @(
        [ordered]@{
            tier        = 1
            id          = 'scheme2_sandbox_hyperv'
            available   = [bool]$tier1Available
            skip_reason = $tier1SkipReason
            details     = [ordered]@{
                windows_sandbox = [bool]$hasSandbox
                hyperv          = [bool]$hasHyperV
            }
        },
        [ordered]@{
            tier        = 2
            id          = 'scheme3_web_uia'
            available   = [bool]$tier2Available
            skip_reason = ''
            details     = [ordered]@{
                chrome         = [bool]$hasChrome
                msedge         = [bool]$hasEdge
                playwright_cli = [bool]$hasPlaywrightCli
                node           = [bool]$hasNode
                python         = [bool]$hasPython
                uia_supported  = $true
            }
        },
        [ordered]@{
            tier        = 3
            id          = 'android_background'
            available   = [bool]$tier3Available
            skip_reason = ''
            details     = [ordered]@{
                mumu_emulator  = [ordered]@{
                    available = [bool]$hasMuMu
                }
                redroid_docker = [ordered]@{
                    wsl              = [bool]$hasWsl
                    docker_cli       = [bool]$hasDocker
                    docker_running   = [bool]$dockerRunning
                    farm_dir_present = [bool]$hasAndroidFarm
                }
                real_phone_vd  = [ordered]@{
                    adb                 = [bool]$hasAdb
                    scrcpy              = [bool]$hasScrcpy
                    phone_bridge_dir    = [bool]$hasPhoneBridge
                    adb_server_running  = [bool]$adbServerRunning
                    online_device_count = $adbOnlineCount
                    transports          = $adbTransports
                    adb_timed_out       = [bool]$adbTimedOut
                }
            }
        },
        [ordered]@{
            tier        = 4
            id          = 'scheme1_vmware_remote_mcp'
            available   = [bool]$tier4Available
            skip_reason = if (-not $tier4Available) { 'Neither VMware vmrun.exe nor a reachable remote windows-mcp endpoint was detected.' } else { '' }
            details     = [ordered]@{
                vmrun_found               = [bool]$hasVmRun
                windows_mcp_or_uvx_found  = [bool]$hasUvxOrWinMcp
                remote_mcp_configured     = [bool]$remoteConfigured
                remote_mcp_reachable      = [bool]$remoteReachable
            }
        }
    )
}

$report | ConvertTo-Json -Depth 5
