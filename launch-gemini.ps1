# launch-gemini.ps1
# Starts the Gemini desktop app through the local proxy.
#
# Why a different trick than Antigravity: Antigravity's language_server is a Go
# program, so it only reads HTTP(S)_PROXY from the environment and we can scope
# the proxy to that one process tree. Gemini is Electron: it reads the Windows
# system proxy (HKCU\...\Internet Settings) and refuses --proxy-server as a
# "network override" on the command line. So the only lever that works is the
# system proxy itself.
#
# This launcher therefore flips the system proxy on - pointing it at whatever
# port the local proxy is really listening on - right before starting Gemini,
# and flips it back off when no proxy is listening, so a closed Clash/FlClash
# can never leave a dead proxy behind for everything else on the machine.

param(
    [string]$AppPath = '',
    [string]$VergeDir = (Join-Path $env:APPDATA 'io.github.clash-verge-rev.clash-verge-rev'),
    [string]$FlClashDir = (Join-Path $env:APPDATA 'com.follow\clash'),
    [int]$FallbackPort = 7897,
    [string]$LogPath = (Join-Path $env:LOCALAPPDATA 'gemini-proxy-launch.log'),
    [int]$WaitSeconds = 12,
    [switch]$DryRun,
    # Pretend the proxy port is listening. Only for tests.
    [switch]$SkipPortCheck
)

$ErrorActionPreference = 'SilentlyContinue'

$inetKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'

function Add-LaunchLog([string]$Path, [string]$Message) {
    try {
        $stamp = Get-Date -Format 'yyyy-MM-ddTHH:mm:ss'
        "$stamp $Message" | Add-Content -Path $Path -Encoding UTF8
        if ((Get-Item $Path).Length -gt 32768) {
            $keep = Get-Content $Path -Tail 200
            Set-Content -Path $Path -Value $keep -Encoding UTF8
        }
    } catch {
        Write-Verbose "log write failed: $($_.Exception.Message)"
    }
}

function Get-PortFromFile([string]$Path) {
    if (-not (Test-Path $Path)) { return $null }
    $hit = Select-String -Path $Path -Pattern '^\s*(?:verge_)?mixed[-_]port:\s*(\d+)' | Select-Object -First 1
    if ($hit -and $hit.Matches.Count -gt 0) { return [int]$hit.Matches[0].Groups[1].Value }
    return $null
}

function Get-VergePort([string]$Dir) {
    $port = Get-PortFromFile (Join-Path $Dir 'clash-verge.yaml')
    if ($port) { return $port }
    $profiles = Join-Path $Dir 'profiles'
    if (Test-Path $profiles) {
        $newest = Get-ChildItem $profiles -Filter *.yaml -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 5
        foreach ($file in $newest) {
            $found = Get-PortFromFile $file.FullName
            if ($found) { return $found }
        }
    }
    return $null
}

function Get-FlClashPort([string]$Dir) {
    if (-not (Test-Path $Dir)) { return $null }
    $port = Get-PortFromFile (Join-Path $Dir 'config.yaml')
    if ($port) { return $port }
    $prefs = Join-Path $Dir 'shared_preferences.json'
    if (Test-Path $prefs) {
        $hit = Select-String -Path $prefs -Pattern '\\"mixed-port\\":(\d+)' | Select-Object -First 1
        if ($hit -and $hit.Matches.Count -gt 0) { return [int]$hit.Matches[0].Groups[1].Value }
    }
    return $null
}

function Test-ProxyPort([int]$Port, [int]$TimeoutMs = 400) {
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $task = $client.ConnectAsync('127.0.0.1', $Port)
        if (-not $task.Wait($TimeoutMs)) { $client.Close(); return $false }
        $ok = $client.Connected
        $client.Close()
        return $ok
    } catch {
        return $false
    }
}

function Resolve-GeminiPath([string]$Given) {
    if ($Given) { return $Given }
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'Google\Gemini\Gemini.exe'),
        (Join-Path $env:ProgramFiles 'Google\Gemini\Gemini.exe')
    )
    foreach ($candidate in $candidates) {
        if (Test-Path $candidate) { return $candidate }
    }
    return $candidates[0]
}

function Set-SystemProxy([bool]$Enabled, [int]$Port) {
    if ($Enabled) {
        Set-ItemProperty $inetKey -Name ProxyEnable -Value 1 -Type DWord
        Set-ItemProperty $inetKey -Name ProxyServer -Value "127.0.0.1:$Port"
    } else {
        Set-ItemProperty $inetKey -Name ProxyEnable -Value 0 -Type DWord
    }

    $sig = @'
using System;
using System.Runtime.InteropServices;
public class NetSettingsBroadcast {
    [DllImport("user32.dll", CharSet = CharSet.Auto, SetLastError = true)]
    public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
}
'@
    if (-not ('NetSettingsBroadcast' -as [type])) { Add-Type -TypeDefinition $sig | Out-Null }
    $result = [UIntPtr]::Zero
    [void][NetSettingsBroadcast]::SendMessageTimeout([IntPtr]0xffff, 0x1A, [UIntPtr]::Zero, 'Software\Microsoft\Windows\CurrentVersion\Internet Settings', 2, 200, [ref]$result)
}

$exe = Resolve-GeminiPath $AppPath
$port = Get-VergePort $VergeDir
if (-not $port) { $port = Get-FlClashPort $FlClashDir }
if (-not $port) { $port = $FallbackPort }

$live = if ($SkipPortCheck) { $true } else { Test-ProxyPort $port }
if (-not $live -and -not $DryRun -and $WaitSeconds -gt 0) {
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    $started = Get-Date
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 500
        if (Test-ProxyPort $port) {
            $live = $true
            Add-LaunchLog $LogPath ("port {0} came up after {1:N1}s" -f $port, ((Get-Date) - $started).TotalSeconds)
            break
        }
    }
}

$current = Get-ItemProperty $inetKey -Name ProxyEnable, ProxyServer -ErrorAction SilentlyContinue
$currentOn = ($current.ProxyEnable -eq 1)
$currentServer = [string]$current.ProxyServer

if ($DryRun) {
    if ($live) {
        Write-Output "would set the system proxy to 127.0.0.1:$port and start `"$exe`" (current: enabled=$currentOn server=$currentServer)"
    } else {
        Write-Output "would clear the system proxy (port $port is closed) and start `"$exe`" (current: enabled=$currentOn server=$currentServer)"
    }
    exit 0
}

if ($live) {
    $want = "127.0.0.1:$port"
    if (-not $currentOn -or $currentServer -ne $want) {
        Set-SystemProxy $true $port
        Add-LaunchLog $LogPath "system proxy on, port $port is listening (was: enabled=$currentOn server=$currentServer)"
    }
} elseif ($currentOn) {
    Set-SystemProxy $false $port
    Add-LaunchLog $LogPath "system proxy cleared (port $port closed), was pointing at $currentServer"
}

Start-Process -FilePath $exe
Add-LaunchLog $LogPath "started Gemini ($exe)"