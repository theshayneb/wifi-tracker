# Internet Log - background checker.
# Checks the connection every 5 seconds and records each drop in data.js,
# which report.html displays. Works with the PowerShell built into Windows.
param([switch]$LoadOnly)

$Folder      = $PSScriptRoot
$DataFile    = Join-Path $Folder 'data.js'
$BackupFile  = Join-Path $Folder 'data.backup.js'
$StopFile    = Join-Path $Folder 'stop.flag'
$Prefix      = 'window.INTERNET_LOG = '
$CheckEvery  = 5     # seconds between checks
$SaveEvery   = 30    # seconds between saves when nothing has changed
$GapSeconds  = 30    # a longer pause means the computer slept or was off
$GraceAfter  = 60    # time allowed to reconnect after waking up
$KeepDays    = 365

function Get-Epoch { [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }

# ---------- Saving and loading ----------

function New-Log {
    [pscustomobject]@{
        computer = [Environment]::MachineName
        updated  = [long]0
        status   = 'starting'
        link     = ''
        network  = ''
        outages  = [System.Collections.ArrayList]::new()
        watched  = [System.Collections.ArrayList]::new()
    }
}

function Read-Log {
    foreach ($file in $DataFile, $BackupFile) {
        if (-not (Test-Path -LiteralPath $file)) { continue }
        try {
            $text = [IO.File]::ReadAllText($file)
            $raw = $text.Substring($Prefix.Length).TrimEnd().TrimEnd(';') | ConvertFrom-Json
            if ($null -eq $raw -or $null -eq $raw.updated) { throw 'Incomplete file' }
            $log = New-Log
            $log.updated = [long]$raw.updated
            $log.status  = [string]$raw.status
            $log.link    = [string]$raw.link
            $log.network = [string]$raw.network
            foreach ($o in $raw.outages) { [void]$log.outages.Add($o) }
            foreach ($w in $raw.watched) { [void]$log.watched.Add($w) }
            return $log
        } catch {
            # Keep the unreadable file for reference and try the backup.
            try { Copy-Item -LiteralPath $file "$file.damaged" -Force } catch { }
        }
    }
    New-Log
}

function Save-Log($Log) {
    $oldest = (Get-Epoch) - $KeepDays * 86400
    while ($Log.outages.Count -and $Log.outages[0].end -and $Log.outages[0].end -lt $oldest) { $Log.outages.RemoveAt(0) }
    while ($Log.watched.Count -gt 1 -and $Log.watched[0].to -lt $oldest) { $Log.watched.RemoveAt(0) }

    $temp = "$DataFile.tmp"
    try {
        $json = ConvertTo-Json -InputObject $Log -Depth 5 -Compress
        [IO.File]::WriteAllText($temp, "$Prefix$json;", [Text.UTF8Encoding]::new($false))
        if (Test-Path -LiteralPath $DataFile) { [IO.File]::Replace($temp, $DataFile, $BackupFile) }
        else { [IO.File]::Move($temp, $DataFile) }
        return $true
    } catch { return $false }   # file briefly in use; the next save will catch up
}

# ---------- Deciding what counts as a drop ----------

function New-Tracker { [pscustomobject]@{ fails = 0; firstFail = [long]0; graceUntil = [long]0 } }

function Get-OpenOutage($Log) {
    if ($Log.outages.Count -and -not $Log.outages[$Log.outages.Count - 1].end) { $Log.outages[$Log.outages.Count - 1] }
}

# Start/End: when this check began and finished. Cause: '' when online.
# Returns $true when something worth saving immediately happened.
function Step-Log($Log, $Tracker, [long]$Start, [long]$End, [string]$Cause) {
    $changed = $false
    $pause = $Start - $Log.updated
    $slept = ($End - $Start) -gt 60
    if ($Log.watched.Count -eq 0 -or $pause -gt $GapSeconds -or $pause -lt 0 -or $slept) {
        # The computer was asleep, off, or its clock moved. That is not a drop.
        $open = Get-OpenOutage $Log
        if ($open) {
            if ($Log.updated - $open.start -lt 60) { $Log.outages.Remove($open) }   # just going to sleep
            else { $open.end = $Log.updated; $open.cutOff = $true }
        }
        $begin = if ($slept) { $End } else { $Start }
        [void]$Log.watched.Add([pscustomobject]@{ from = $begin; to = $End })
        $Tracker.fails = 0; $Tracker.firstFail = 0; $Tracker.graceUntil = $begin + $GraceAfter
        $changed = $true
    }
    $Log.updated = $End
    $Log.watched[$Log.watched.Count - 1].to = $End
    if ($slept) { return $true }

    $open = Get-OpenOutage $Log
    if (-not $Cause) {
        $Tracker.fails = 0; $Tracker.firstFail = 0
        if ($open) { $open.end = $End; $changed = $true }
        if ($Log.status -ne 'online') { $Log.status = 'online'; $changed = $true }
        return $changed
    }

    $Tracker.fails++
    if (-not $Tracker.firstFail) { $Tracker.firstFail = $Start }
    if ($open) {
        if ($Cause -eq 'wifi' -and $open.cause -ne 'wifi' -and -not $open.wifiToo) { $open.wifiToo = $true; $changed = $true }
    } elseif ($Tracker.fails -ge 2 -and $Start -ge $Tracker.graceUntil) {
        # Two failed checks in a row: a real drop, not a one-off hiccup.
        [void]$Log.outages.Add([pscustomobject]@{
            start = $Tracker.firstFail; end = $null; cause = $Cause
            network = $Log.network; wifiToo = $false; cutOff = $false; reason = ''
        })
        $Log.status = 'offline'
        $changed = $true
    }
    $changed
}

# ---------- Checking the connection ----------

$script:RouterAnswers = @{}

function Test-Ping([string]$Address) {
    $ping = [Net.NetworkInformation.Ping]::new()
    try { $ping.Send($Address, 1500).Status -eq 'Success' } catch { $false } finally { $ping.Dispose() }
}

function Test-Lookup {
    try {
        $task = [Net.Dns]::GetHostAddressesAsync('www.msftconnecttest.com')
        $task.Wait(4000) -and $task.Result.Count -gt 0
    } catch { $false }
}

# Microsoft's own "am I online?" page. Covers workplaces that block pings,
# and is not fooled by hotel-style sign-in pages.
function Test-Web {
    $response = $null
    try {
        $request = [Net.WebRequest]::Create('http://www.msftconnecttest.com/connecttest.txt')
        $request.Timeout = 4000
        $request.ReadWriteTimeout = 4000
        $response = $request.GetResponse()
        $reader = [IO.StreamReader]::new($response.GetResponseStream())
        $reader.ReadToEnd() -like 'Microsoft Connect Test*'
    } catch { $false } finally { if ($response) { $response.Dispose() } }
}

# The cable or Wi-Fi connection in use, or nothing if neither is connected.
function Get-Link {
    $found = foreach ($nic in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($nic.OperationalStatus -ne 'Up') { continue }
        $kind = switch -Wildcard ([string]$nic.NetworkInterfaceType) { 'Wireless80211' { 'wifi' } '*Ethernet*' { 'cable' } }
        if (-not $kind) { continue }
        $gateway = $nic.GetIPProperties().GatewayAddresses |
            Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' -and [string]$_.Address -ne '0.0.0.0' } |
            Select-Object -First 1
        if ($gateway) { [pscustomobject]@{ kind = $kind; router = [string]$gateway.Address; id = $nic.Name } }
    }
    $found | Sort-Object kind | Select-Object -First 1   # cable first, as Windows does
}

function Get-Cause($Log) {
    if ((Test-Ping '1.1.1.1') -or (Test-Ping '8.8.8.8')) {
        if ((Test-Lookup) -or (Test-Web)) { return '' }
        return 'lookup'
    }
    if (Test-Web) { return '' }

    $link = Get-Link
    if (-not $link) { if ($Log.link -eq 'cable') { return 'cable' } else { return 'wifi' } }
    if ((Test-Ping $link.router) -or (Test-Ping $link.router)) { return 'internet' }
    if ($script:RouterAnswers[$link.router]) { return 'router' }
    'unclear'   # this router never answers, so its silence proves nothing
}

function Update-LinkInfo($Log) {
    $link = Get-Link
    if (-not $link) { return }
    $Log.link = $link.kind
    if (Test-Ping $link.router) { $script:RouterAnswers[$link.router] = $true }
    try {
        $netProfile = Get-NetConnectionProfile -InterfaceAlias $link.id -ErrorAction Stop | Select-Object -First 1
        $Log.network = [string]$netProfile.Name
    } catch { }
}

# Windows keeps its own note of why Wi-Fi disconnected; borrow it if we can.
function Get-WifiReason($Outage) {
    try {
        $wifiEvent = Get-WinEvent -MaxEvents 1 -ErrorAction Stop -FilterHashtable @{
            LogName   = 'Microsoft-Windows-WLAN-AutoConfig/Operational'
            Id        = 8003
            StartTime = [DateTimeOffset]::FromUnixTimeSeconds($Outage.start - 20).LocalDateTime
            EndTime   = [DateTimeOffset]::FromUnixTimeSeconds($Outage.end).LocalDateTime
        }
        $node = ([xml]$wifiEvent.ToXml()).Event.EventData.Data | Where-Object { $_.Name -eq 'Reason' }
        ([string]$node.'#text').Trim()
    } catch { '' }
}

# ---------- Main loop ----------

if ($LoadOnly) { return }

$mutex = [Threading.Mutex]::new($false, 'Local\InternetLogChecker')
try { $mine = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $mine = $true }
if (-not $mine) { return }   # already running

Remove-Item -LiteralPath $StopFile -Force -ErrorAction SilentlyContinue   # left over from an earlier stop
$log = Read-Log
$tracker = New-Tracker
$lastSave = [long]0
$lastInfo = [long]0
try {
    while (-not (Test-Path -LiteralPath $StopFile)) {
        try {
            $start = Get-Epoch
            $cause = Get-Cause $log
            $end = Get-Epoch
            $changed = Step-Log $log $tracker $start $end $cause

            if (-not $cause -and [Math]::Abs($end - $lastInfo) -ge 60) { Update-LinkInfo $log; $lastInfo = $end }
            if ($changed -and $log.outages.Count) {
                $latest = $log.outages[$log.outages.Count - 1]
                if ($latest.end -and $latest.cause -eq 'wifi' -and -not $latest.reason) { $latest.reason = [string](Get-WifiReason $latest) }
            }
            $log.updated = Get-Epoch
            if ($changed -or [Math]::Abs($end - $lastSave) -ge $SaveEvery) {
                if (Save-Log $log) { $lastSave = $end }
            }
        } catch {
            try { "$(Get-Date -Format s)  $_" | Set-Content -LiteralPath (Join-Path $Folder 'last-error.txt') } catch { }
        }
        Start-Sleep -Seconds $(if ($tracker.fails -eq 1) { 1 } else { $CheckEvery })
    }
    [void](Save-Log $log)
} finally { $mutex.ReleaseMutex() }
