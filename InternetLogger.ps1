# Internet Log - background checker.
# Checks the connection every 5 seconds and records each drop in data.js,
# which report.html displays, and in a note in your Obsidian vault. Works with the PowerShell built into Windows.
param([switch]$LoadOnly)

$Folder      = $PSScriptRoot
$DataFile    = Join-Path $Folder 'data.js'
$BackupFile  = Join-Path $Folder 'data.backup.js'
$StopFile    = Join-Path $Folder 'stop.flag'
$NoteSetting = Join-Path $Folder 'note-folder.txt'   # written by setup.ps1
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
        note     = 'off'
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

# ---------- The Obsidian note ----------

$Causes = @{
    wifi     = @('the computer lost its Wi-Fi connection', 'Your computer lost its Wi-Fi connection.')
    cable    = @('the network cable connection dropped', 'The network cable connection dropped.')
    router   = @('the router stopped responding', 'Your computer was still connected, but the router stopped responding.')
    internet = @('the internet was down, but the Wi-Fi or cable was fine', 'Your computer could reach the router, but the router couldn''t reach the internet.')
    lookup   = @('website names could not be looked up', 'The internet was reachable, but website names couldn''t be looked up, so sites wouldn''t load.')
    unclear  = @('no internet, exact cause unclear', 'Your computer was still connected, but the internet wasn''t working. The log can''t tell whether the router or the internet service failed.')
}

function Get-LocalTime([long]$Epoch) { [DateTimeOffset]::FromUnixTimeSeconds($Epoch).LocalDateTime }
function Format-Count([long]$Number, [string]$Word) { if ($Number -eq 1) { "1 $Word" } else { "$Number ${Word}s" } }
function Format-Plain([string]$Text) { $Text -replace '([\\`*_\[\]<>#|~=$%])', '\$1' }   # show symbols as typed

function Format-Length([long]$Seconds) {
    if ($Seconds -lt 60) { return Format-Count ([Math]::Max(1, $Seconds)) 'second' }
    $minutes = [long][Math]::Floor($Seconds / 60 + 0.5)
    if ($minutes -lt 60) { return Format-Count $minutes 'minute' }
    $text = Format-Count ([long][Math]::Floor($minutes / 60)) 'hour'
    if ($minutes % 60) { $text += ' ' + (Format-Count ($minutes % 60) 'minute') }
    $text
}

function Get-Length($Outage, $Log) { $(if ($Outage.end) { $Outage.end } else { $Log.updated }) - $Outage.start }

function Format-Total([string]$Title, $Outages, $Log) {
    if (-not $Outages.Count) { return "- **${Title}:** no drops" }
    $seconds = 0
    foreach ($o in $Outages) { $seconds += Get-Length $o $Log }
    "- **${Title}:** $(Format-Count $Outages.Count 'drop'), $(Format-Length $seconds) offline"
}

function Format-Note($Log, [long]$Now) {
    $local = Get-LocalTime $Now
    $midnight = ([DateTimeOffset]$local.Date).ToUnixTimeSeconds()
    $today = @($Log.outages | Where-Object { $_.start -ge $midnight })
    $week  = @($Log.outages | Where-Object { $_.start -ge $Now - 7 * 86400 })
    $month = @($Log.outages | Where-Object { $_.start -ge $Now - 30 * 86400 })

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("# Internet Log - $(Format-Plain $Log.computer)")
    $lines.Add('')
    $lines.Add("*Last updated $($local.ToString('dddd, MMMM d')) at $($local.ToString('t')). Updates after each drop and about once an hour. Don't add your own text here, because it will be replaced.*")
    $lines.Add('')
    $lines.Add((Format-Total 'Today' $today $Log))
    $lines.Add((Format-Total 'Last 7 days' $week $Log))
    $lines.Add((Format-Total 'Last 30 days' $month $Log))
    if ($month.Count) {
        $top = $month | Group-Object cause | Sort-Object Count -Descending | Select-Object -First 1
        $lines.Add("- **Most common cause:** $($Causes[$top.Name][0]) ($($top.Count) of $($month.Count))")
    }
    if ($month.Count -ge 5) {
        $byHour = [int[]]::new(24)
        foreach ($o in $month) { $byHour[(Get-LocalTime $o.start).Hour]++ }
        $best = 0; $most = 0
        foreach ($h in 0..23) {
            $sum = $byHour[$h] + $byHour[($h + 1) % 24]
            if ($sum -gt $most) { $most = $sum; $best = $h }
        }
        $from = $local.Date.AddHours($best).ToString('t'); $to = $local.Date.AddHours(($best + 2) % 24).ToString('t')
        $lines.Add("- **Most drops happen:** between $from and $to ($most of $($month.Count))")
    }

    if (-not $Log.outages.Count) { $lines.Add(''); $lines.Add('No drops recorded yet.') }
    $day = ''
    for ($i = $Log.outages.Count - 1; $i -ge 0; $i--) {
        $o = $Log.outages[$i]
        $began = Get-LocalTime $o.start
        $thisDay = $began.ToString('dddd, MMMM d, yyyy')
        if ($thisDay -ne $day) { $day = $thisDay; $lines.Add(''); $lines.Add("## $day"); $lines.Add('') }
        $length = if (-not $o.end) { 'offline now' } else { "offline $(if ($o.cutOff) { 'at least ' })$(Format-Length (Get-Length $o $Log))" }
        $lines.Add("- **$($began.ToString('t')), $length**")
        $lines.Add("    - $($Causes[[string]$o.cause][1])")
        if ($o.wifiToo) { $lines.Add('    - The Wi-Fi connection dropped as well before it was over.') }
        if ($o.cutOff)  { $lines.Add('    - It was still offline when the computer went to sleep or was switched off.') }
        if ($o.reason)  { $lines.Add("    - Windows' own note: `"$(Format-Plain $o.reason)`"") }
        if ($o.network) { $lines.Add("    - Network: $(Format-Plain $o.network)") }
    }
    ($lines -join "`n") + "`n"
}

# Returns 'off' when no folder was chosen, 'ok' when saved, or 'problem'.
function Save-Note($Log) {
    try {
        if (-not (Test-Path -LiteralPath $NoteSetting)) { return 'off' }
        $noteFolder = [IO.File]::ReadAllText($NoteSetting).Trim()
        $note = [IO.Path]::Combine($noteFolder, "Internet Log - $($Log.computer).md")
        [IO.File]::WriteAllText($note, (Format-Note $Log (Get-Epoch)), [Text.UTF8Encoding]::new($false))
        'ok'
    } catch { 'problem' }   # vault moved or file busy; tried again at the next check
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
$noteHour = -1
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
            $hour = (Get-Date).Hour
            if ($changed -or $hour -ne $noteHour -or $log.note -eq 'problem') {
                $before = $log.note
                $log.note = Save-Note $log
                $noteHour = $hour
                if ($log.note -ne $before) { $changed = $true }
            }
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
