# Internet Log - background checker.
# Checks the connection every 5 seconds, tests the speed twice a day on your
# home network, reads KeyShare's log if you use KeyShare, and records it in data.js,
# which report.html displays, and in a note in your Obsidian vault. Works with the PowerShell built into Windows.
param([switch]$LoadOnly)

$Folder      = $PSScriptRoot
$DataFile    = Join-Path $Folder 'data.js'
$BackupFile  = Join-Path $Folder 'data.backup.js'
$StopFile    = Join-Path $Folder 'stop.flag'
$NoteSetting = Join-Path $Folder 'note-folder.txt'   # written by setup.ps1
$HomeSetting = Join-Path $Folder 'home-network.txt'  # written by setup.ps1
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
        speedState = 'off'
        speeds   = [System.Collections.ArrayList]::new()
        links    = [System.Collections.ArrayList]::new()
        hiccups  = [System.Collections.ArrayList]::new()
        keyShare = [System.Collections.ArrayList]::new()
        keyShareFiles = [System.Collections.ArrayList]::new()
        lag      = [System.Collections.ArrayList]::new()
        keyShareView = $null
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
            foreach ($s in $raw.speeds)  { [void]$log.speeds.Add($s) }
            foreach ($h in $raw.links)   { [void]$log.links.Add($h) }
            foreach ($name in 'hiccups', 'keyShare', 'keyShareFiles', 'lag') { foreach ($item in $raw.$name) { [void]$log.$name.Add($item) } }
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

    while ($Log.speeds.Count -and $Log.speeds[0].time -lt $oldest) { $Log.speeds.RemoveAt(0) }
    while ($Log.links.Count -and $Log.links[0].hour -lt (Get-Epoch) - 30 * 86400) { $Log.links.RemoveAt(0) }
    $month = (Get-Epoch) - 30 * 86400
    while ($Log.hiccups.Count -and ($Log.hiccups[0].end -lt $month -or $Log.hiccups.Count -gt 3000)) { $Log.hiccups.RemoveAt(0) }
    while ($Log.lag.Count -and $Log.lag[0].hour -lt $month) { $Log.lag.RemoveAt(0) }
    while ($Log.keyShare.Count -and ($Log.keyShare[0].start -lt $month - 60 * 86400 -or $Log.keyShare.Count -gt 3000)) { $Log.keyShare.RemoveAt(0) }

    $temp = "$DataFile.tmp"
    try {
        $json = ConvertTo-Json -InputObject $Log -Depth 8 -Compress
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

$script:Router = ''

function Test-Ping([string]$Address, [int]$Wait = 1500) {
    $ping = [Net.NetworkInformation.Ping]::new()
    try { $ping.Send($Address, $Wait).Status -eq 'Success' } catch { $false } finally { $ping.Dispose() }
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
        if ($gateway) { [pscustomobject]@{ kind = $kind; router = [string]$gateway.Address; id = $nic.Name; speed = [long]($nic.Speed / 1000000) } }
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
    Add-LinkSample $Log $link (Get-Epoch)
    if (Test-Ping $link.router) { $script:RouterAnswers[$link.router] = $true }
    $script:Router = if ($script:RouterAnswers[$link.router]) { $link.router } else { '' }
    try {
        $netProfile = Get-NetConnectionProfile -InterfaceAlias $link.id -ErrorAction Stop | Select-Object -First 1
        $Log.network = [string]$netProfile.Name
    } catch { }
    $Log.speedState = Get-SpeedState $link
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

# ---------- Speed tests ----------

$PlanSpeed   = 1000   # Mbps your provider promises, each way
$LowSpeed    = 300    # Mbps; anything under this is logged as slow
$SpeedSite   = 'https://speed.cloudflare.com'
$SpeedChunk  = 25000000    # bytes per request
$SpeedLimit  = 500000000   # most data to use in each direction

# The router's hardware address, which tells your home network from any other.
function Get-RouterId($Link) {
    if (-not $Link) { return '' }
    try {
        $entry = Get-NetNeighbor -IPAddress $Link.router -InterfaceAlias $Link.id -ErrorAction Stop | Select-Object -First 1
        $id = [string]$entry.LinkLayerAddress
        if ($id -match '[1-9A-Fa-f]') { $id } else { '' }
    } catch { '' }
}

# 'off' until setup is told which network is home, then 'ready' or 'away'.
function Get-SpeedState($Link) {
    if (-not (Test-Path -LiteralPath $HomeSetting)) { return 'off' }
    $routerId = Get-RouterId $Link
    if ($routerId -and $routerId -eq [IO.File]::ReadAllText($HomeSetting).Trim()) { 'ready' } else { 'away' }
}

# True when traffic is leaving through something other than the Wi-Fi or cable.
function Test-Vpn($Link) {
    try {
        $route = Find-NetRoute -RemoteIPAddress '1.1.1.1' -ErrorAction Stop | Select-Object -First 1
        [bool]($route.InterfaceAlias -and $route.InterfaceAlias -ne $Link.id)
    } catch { $false }
}

# One test in the daytime (8 AM to 4 PM) and one in the evening (4 PM to
# midnight). The exact time varies by day and computer, so that over time the
# log covers different hours and two computers rarely test at once.
function Test-SpeedDue($Log, [datetime]$Local) {
    if ($Local.Hour -lt 8) { return $false }
    $evening = $Local.Hour -ge 16
    $slot = $Local.Date.AddHours($(if ($evening) { 16 } else { 8 }))
    if ($Log.speeds.Count -and (Get-LocalTime $Log.speeds[$Log.speeds.Count - 1].time) -ge $slot) { return $false }
    $mix = [long]17
    foreach ($c in "$($Log.computer) $($slot.ToString('yyyyMMddHH'))".ToCharArray()) { $mix = ($mix * 31 + [int]$c) % 1000003 }
    $Local -ge $slot.AddMinutes($(if ($evening) { 60 } else { 0 }) + $mix % 300)
}

# Moves data over six connections for four seconds and returns Mbps. The first
# second is a warm-up. Returns nothing if any part fails, so that a refused
# test is never mistaken for a slow connection.
function Measure-Direction([string]$Way) {
    Add-Type -AssemblyName System.Net.Http
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    [Net.ServicePointManager]::DefaultConnectionLimit = 12
    [Net.ServicePointManager]::Expect100Continue = $false
    $cancel = [Threading.CancellationTokenSource]::new()
    $client = [Net.Http.HttpClient]::new()
    try {
        if ($Way -eq 'up') {
            # A memory-mapped view is sent piece by piece, so its position shows
            # real progress. A plain MemoryStream jumps straight to the end.
            $bytes = [byte[]]::new($SpeedChunk); [Random]::new().NextBytes($bytes)
            $payload = [IO.MemoryMappedFiles.MemoryMappedFile]::CreateNew([NullString]::Value, $SpeedChunk)
            $view = $payload.CreateViewStream(0, $SpeedChunk); $view.Write($bytes, 0, $SpeedChunk); $view.Dispose()
        }
        $slots = foreach ($i in 1..6) {
            [pscustomobject]@{ stream = $(if ($Way -eq 'down') { [IO.MemoryStream]::new($SpeedChunk) }); request = $null; copy = $null }
        }
        $finished = [long]0; $base = [long]-1; $baseTime = 0; $total = [long]0
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            $partial = [long]0
            foreach ($slot in $slots) {
                if ($slot.request -and $slot.request.IsCompleted) {
                    if ($slot.request.Status -ne 'RanToCompletion' -or -not $slot.request.Result.IsSuccessStatusCode) { return }
                    if ($Way -eq 'up') {
                        $finished += $SpeedChunk; $slot.request.Result.Dispose(); $slot.request = $null
                    } elseif (-not $slot.copy) {
                        $slot.copy = $slot.request.Result.Content.CopyToAsync($slot.stream)
                    } elseif ($slot.copy.IsCompleted) {
                        if ($slot.copy.Status -ne 'RanToCompletion') { return }
                        $finished += $slot.stream.Length; $slot.stream.SetLength(0)
                        $slot.request.Result.Dispose(); $slot.request = $null; $slot.copy = $null
                    }
                }
                if (-not $slot.request) {
                    if ($Way -eq 'up') {
                        $slot.stream = $payload.CreateViewStream(0, $SpeedChunk, 'Read')
                        $content = [Net.Http.StreamContent]::new($slot.stream, 131072)
                        $content.Headers.ContentLength = $SpeedChunk
                        $slot.request = $client.PostAsync("$SpeedSite/__up", $content, $cancel.Token)
                    } else {
                        $slot.request = $client.GetAsync("$SpeedSite/__down?bytes=$SpeedChunk", [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cancel.Token)
                    }
                }
                if ($Way -eq 'down') { $partial += $slot.stream.Length }
                elseif ($slot.stream.CanRead) { $partial += $slot.stream.Position }
                else { $partial += $SpeedChunk }   # all sent, waiting for the reply
            }
            $total = $finished + $partial
            $elapsed = $clock.ElapsedMilliseconds
            if ($base -lt 0 -and $elapsed -ge 1000) { $base = $total; $baseTime = $elapsed }
            if ($elapsed -ge 4000 -or $total -ge $SpeedLimit) { break }
            Start-Sleep -Milliseconds 10
        }
        if ($base -lt 0 -or $elapsed - $baseTime -lt 500) { $base = 0; $baseTime = 0 }   # hit the data limit early
        if ($total -le $base) { return }
        [int][Math]::Max(1, ($total - $base) * 8 / ($elapsed - $baseTime) / 1000)
    } finally {
        $cancel.Cancel()
        # Close downloads still in progress, or they would carry on and slow the next test.
        foreach ($slot in $slots) {
            if ($slot.request -and $slot.request.Status -eq 'RanToCompletion') { $slot.request.Result.Dispose() }
        }
        $client.Dispose(); $cancel.Dispose()
        if ($payload) { $payload.Dispose() }
    }
}

function Measure-Speed {
    try {
        $link = Get-Link
        $down = Measure-Direction 'down'
        if (-not $down) { return }
        $during = Get-Link   # read while the connection is busy, when it is most accurate
        $up = Measure-Direction 'up'
        if (-not $up -or -not $link -or -not $during) { return }
        [pscustomobject]@{ time = Get-Epoch; down = $down; up = $up; kind = $during.kind; link = $during.speed; vpn = Test-Vpn $during }
    } catch { } finally { [GC]::Collect() }
}

# Keep an hourly average of the link speed. Reading it uses no data.
function Add-LinkSample($Log, $Link, [long]$Now) {
    if ($Link.speed -le 0) { return }
    $hour = $Now - $Now % 3600
    $last = if ($Log.links.Count) { $Log.links[$Log.links.Count - 1] }
    if ($last -and $last.hour -eq $hour -and $last.kind -eq $Link.kind) { $last.sum += $Link.speed; $last.count++ }
    else { [void]$Log.links.Add([pscustomobject]@{ hour = $hour; kind = $Link.kind; sum = [long]$Link.speed; count = 1 }) }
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

function Get-Typical($Numbers) {
    $sorted = @($Numbers | Sort-Object)
    if ($sorted.Count) { [int]$sorted[[Math]::Floor(($sorted.Count - 1) / 2)] }
}

function Get-SlowReason($Test) {
    if ($Test.vpn) { return "A VPN was on, which can slow things down, so this may not be your connection's true speed." }
    if ($Test.kind -eq 'cable') {
        if ($Test.link -gt 0 -and $Test.link -lt 500) { return "The network cable was only linked at $($Test.link) Mbps, which points to the cable or the port it's plugged into." }
        return 'The network cable link was fine, which points to the router, the internet provider or a busy network.'
    }
    if ($Test.link -gt 0 -and $Test.link -lt 500) { return "The Wi-Fi link was weak too ($($Test.link) Mbps), so this looks like a Wi-Fi problem." }
    if ($Test.link -gt 0) { return "The Wi-Fi link looked fine ($($Test.link) Mbps), which points to the router, the internet provider or a busy network." }
    'The Wi-Fi link speed was not available, so the cause is unclear.'
}

function Test-Slow($Test) { $Test.down -lt $LowSpeed -or $Test.up -lt $LowSpeed }

# The two-hour stretch of the day that the most entries fall in.
function Get-BusiestHours([long[]]$Times) {
    $byHour = [int[]]::new(24)
    foreach ($t in $Times) { $byHour[(Get-LocalTime $t).Hour]++ }
    $best = 0; $most = 0
    foreach ($h in 0..23) {
        $sum = $byHour[$h] + $byHour[($h + 1) % 24]
        if ($sum -gt $most) { $most = $sum; $best = $h }
    }
    $day = (Get-Date).Date
    "between $($day.AddHours($best).ToString('t')) and $($day.AddHours(($best + 2) % 24).ToString('t')) ($most of $($Times.Count))"
}

function Format-Speed($Log, [long]$Now) {
    $tests = @($Log.speeds | Where-Object { $_.time -ge $Now - 7 * 86400 })
    $links = @($Log.links | Where-Object { $_.kind -eq 'wifi' -and $_.hour -ge $Now - 7 * 86400 })
    '## Speed (last 7 days)'
    ''
    if ($tests.Count) {
        "- **Typical download:** $(Get-Typical $tests.down) Mbps (your plan: $PlanSpeed)"
        "- **Typical upload:** $(Get-Typical $tests.up) Mbps (your plan: $PlanSpeed)"
    }
    if ($links.Count) {
        $averages = @($links | ForEach-Object { $_.sum / $_.count })
        "- **Typical Wi-Fi link:** $(Get-Typical $averages) Mbps"
        $weak = $links | Sort-Object { $_.sum / $_.count } | Select-Object -First 1
        $when = Get-LocalTime $weak.hour
        "- **Weakest hour for Wi-Fi:** $([int]($weak.sum / $weak.count)) Mbps, $($when.ToString('dddd, MMMM d')) around $($when.ToString('t'))"
    }
    if ($tests.Count) {
        "- **Slow results:** $(@($tests | Where-Object { Test-Slow $_ }).Count) of $(Format-Count $tests.Count 'test') (under $LowSpeed Mbps)"
        $slow = @($Log.speeds | Where-Object { $_.time -ge $Now - 30 * 86400 -and (Test-Slow $_) })
        if ($slow.Count -ge 3) { "- **Slow results happen most:** $(Get-BusiestHours $slow.time) in the last 30 days" }
    }
    if ($Log.speedState -eq 'off') { '- Speed tests are off. Run Install while connected to your home network to turn them on.' }
    elseif ($Log.speedState -eq 'away') { '- Speed tests are paused because this isn''t your home network.' }
    elseif (-not $tests.Count) { '- No speed tests yet. They run twice a day while the computer is on.' }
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
    if ($month.Count -ge 5) { $lines.Add("- **Most drops happen:** $(Get-BusiestHours $month.start)") }
    $lines.Add('')
    foreach ($line in Format-Speed $Log $Now) { $lines.Add($line) }
    if ($Log.keyShareView -and $Log.keyShareView.facts.Count) {
        $lines.Add(''); $lines.Add('## KeyShare (last 7 days)'); $lines.Add('')
        foreach ($f in $Log.keyShareView.facts) { $lines.Add("- **$($f.name):** $(Format-Plain $f.text)") }
    }

    if (-not $Log.outages.Count) { $lines.Add(''); $lines.Add('No drops recorded yet.') }
    $slowTests = @($Log.speeds | Where-Object { Test-Slow $_ } | ForEach-Object { [pscustomobject]@{ at = $_.time; test = $_; outage = $null; link = $null } })
    $drops = @($Log.outages | ForEach-Object { [pscustomobject]@{ at = $_.start; test = $null; outage = $_; link = $null } })
    $linkEntries = @(if ($Log.keyShareView) { $Log.keyShareView.entries | ForEach-Object { [pscustomobject]@{ at = $_.at; test = $null; outage = $null; link = $_ } } })
    $day = ''
    foreach ($entry in ($slowTests + $drops + $linkEntries | Sort-Object at -Descending)) {
        $began = Get-LocalTime $entry.at
        $thisDay = $began.ToString('dddd, MMMM d, yyyy')
        if ($thisDay -ne $day) { $day = $thisDay; $lines.Add(''); $lines.Add("## $day"); $lines.Add('') }
        if ($entry.test) {
            $lines.Add("- **$($began.ToString('t')), slow: $($entry.test.down) Mbps down, $($entry.test.up) Mbps up**")
            $lines.Add("    - $(Get-SlowReason $entry.test)")
            continue
        }
        if ($entry.link) {
            $lines.Add("- **$($began.ToString('t')), $(Format-Plain $entry.link.title)**")
            foreach ($text in $entry.link.detail) { $lines.Add("    - $(Format-Plain $text)") }
            continue
        }
        $o = $entry.outage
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

# ---------- Brief router hiccups ----------

function New-RouterWatch { [pscustomobject]@{ misses = 0; firstMiss = [long]0; last = [long]0 } }

# Records a hiccup when the router misses two or more one-second checks in a row.
function Step-Router($Log, $Watch, [long]$Now, [bool]$Answered) {
    if ($Now - $Watch.last -gt 5 -or $Now -lt $Watch.last) { $Watch.misses = 0 }   # paused or slept
    $Watch.last = $Now
    if (-not $Answered) {
        if (-not $Watch.misses) { $Watch.firstMiss = $Now }
        $Watch.misses++
        return
    }
    if ($Watch.misses -ge 2 -and $Watch.misses -le 30) {
        [void]$Log.hiccups.Add([pscustomobject]@{ start = $Watch.firstMiss; end = $Now })
    }
    $Watch.misses = 0
}

# Fills the wait between full checks with a quick router check every second.
function Watch-Router($Log, $Watch, [int]$Seconds) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($clock.Elapsed.TotalSeconds -lt $Seconds) {
        $next = $clock.ElapsedMilliseconds + 1000
        $now = Get-Epoch
        Step-Router $Log $Watch $now (Test-Ping $script:Router 900)
        $rest = $next - $clock.ElapsedMilliseconds
        if ($rest -gt 0) { Start-Sleep -Milliseconds $rest }
    }
}

# ---------- KeyShare ----------
#
# KeyShare (and KeyShare Lite) logs each time its link to another computer
# freezes, drops or comes back. This reads that log, without changing it, and
# checks what this computer's own connection was doing at that moment.

$KeyShareRoot = $env:APPDATA
$AwayAfter    = 600   # an unexplained loss this long usually means asleep, off or not sharing

$KeyShareCauses = @{
    mine    = @('this computer''s own connection dropped', 'This computer''s own connection dropped at the same moment.')
    hiccup  = @('this computer briefly lost touch with the router', 'This computer lost touch with the router at the same moment, which points to its Wi-Fi.')
    wifi    = @('this computer''s Wi-Fi reconnected', 'Windows shows this computer''s Wi-Fi disconnecting or reconnecting at that moment.')
    router  = @('the internet dropped too', 'The internet dropped at the same moment while this computer stayed connected, which points to the router.')
    changed = @('the network changed, often a VPN turning on or off', 'The network changed on one of the computers. A VPN turning on or off, or a switch to another Wi-Fi, often does this.')
    other   = @('nothing wrong on this computer''s side', 'This computer''s connection looked fine. Check the other computer''s log for the same time.')
    before  = @('unknown, from before Internet Log was watching', 'Internet Log wasn''t watching yet, so the cause is unknown.')
}

function Read-SharedFile([string]$Path, [long]$From, [int]$Most) {
    $share = [IO.FileShare]'ReadWrite, Delete'   # never get in KeyShare's way
    $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
    try {
        [void]$stream.Seek($From, 'Begin')
        $bytes = [byte[]]::new([Math]::Max(0, [Math]::Min($Most, $stream.Length - $From)))
        $got = 0
        while ($got -lt $bytes.Length) {
            $n = $stream.Read($bytes, $got, $bytes.Length - $got)
            if (-not $n) { break }
            $got += $n
        }
        , $bytes
    } finally { $stream.Dispose() }
}

# Whole lines added to a KeyShare log since last time.
function Read-KeyShareLines([string]$Path, $Place) {
    $utf8 = [Text.Encoding]::UTF8
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $length = (Get-Item -LiteralPath $Path).Length
    $head = $utf8.GetString((Read-SharedFile $Path 0 23))
    if ($head.Length -lt 23) { return }
    if ($Place.head -and $Place.head -ne $head) {
        # KeyShare started a new file. Finish the old one first.
        if ((Test-Path -LiteralPath "$Path.old") -and $utf8.GetString((Read-SharedFile "$Path.old" 0 23)) -eq $Place.head) {
            $utf8.GetString((Read-SharedFile "$Path.old" $Place.pos 3000000)) -split "`r?`n"
        }
        $Place.pos = [long]0
    } elseif (-not $Place.head -and (Test-Path -LiteralPath "$Path.old")) {
        $utf8.GetString((Read-SharedFile "$Path.old" 0 3000000)) -split "`r?`n"
    }
    $Place.head = $head
    if ($length -le $Place.pos) { return }
    $bytes = Read-SharedFile $Path $Place.pos 3000000
    $end = [Array]::LastIndexOf($bytes, [byte]10)
    if ($end -lt 0) { return }
    $Place.pos += $end + 1
    $utf8.GetString($bytes, 0, $end) -split "`r?`n"
}

function Get-OpenLink($Log, [string]$Peer) {
    for ($i = $Log.keyShare.Count - 1; $i -ge 0 -and $i -ge $Log.keyShare.Count - 50; $i--) {
        $e = $Log.keyShare[$i]
        if (-not $e.end -and (-not $Peer -or $e.peer -eq $Peer)) { return $e }
    }
}

# Takes in one KeyShare log line. Returns $true if it began or ended a problem.
function Step-KeyShare($Log, $Place, [string]$Line) {
    if ($Line -notmatch '^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\.\d+ INFO (Link to|Network to|Connected to|Disconnected from|KeyShare started|Woke from sleep)(.*)$') { return $false }
    $what = $Matches[2]; $rest = $Matches[3].Trim()
    $local = [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
    $at = ([DateTimeOffset]$local).ToUnixTimeSeconds()
    $before = [long]$Place.last
    $Place.last = $at
    if ($at -lt (Get-Epoch) - 30 * 86400) { return $false }

    if ($what -eq 'Network to') {
        if ($rest -match 'worst (\d+) ms') {
            $worst = [int]$Matches[1]; $hour = $at - $at % 3600
            $last = if ($Log.lag.Count) { $Log.lag[$Log.lag.Count - 1] }
            if ($last -and $last.hour -eq $hour) { $last.minutes++; $last.worst = [Math]::Max($last.worst, $worst) }
            else { [void]$Log.lag.Add([pscustomobject]@{ hour = $hour; minutes = 1; worst = $worst }) }
        }
        return $false
    }
    if ($what -eq 'KeyShare started' -or $what -eq 'Woke from sleep') {
        # Whatever was going on ended when KeyShare or the computer stopped.
        $any = $false
        while ($open = Get-OpenLink $Log '') {
            $any = $true
            if ($open.kind -eq 'freeze' -or $before - $open.start -lt 60) { $Log.keyShare.Remove($open) }
            else { $open.end = $before; $open.cutOff = $true }
        }
        return $any
    }
    if ($what -eq 'Link to') {
        if ($rest -match '^(.+) stalled:') {
            if (Get-OpenLink $Log $Matches[1]) { return $false }
            [void]$Log.keyShare.Add([pscustomobject]@{ start = $at - 3; end = $null; peer = $Matches[1]; kind = 'freeze'; reason = ''; cutOff = $false; why = '' })
            return $true
        }
        if ($rest -match '^(.+) recovered$' -and ($open = Get-OpenLink $Log $Matches[1])) { $open.end = $at; return $true }
        return $false
    }
    if ($what -eq 'Connected to') {
        if ($rest -match '^(.+) \([^()]*, KeyShare .*\)$' -and ($open = Get-OpenLink $Log $Matches[1])) { $open.end = [Math]::Max($at, $open.start + 1); return $true }
        return $false
    }
    if ($rest -notmatch '^(.+) after \d+ (?:h \d+ min|min|s): (.*)$') { return $false }
    $peer = $Matches[1]; $reason = $Matches[2]
    $open = Get-OpenLink $Log $peer
    if ($reason -match 'KeyShare was stopped|woke from sleep|closed by this PC') {
        if ($open) { $Log.keyShare.Remove($open) }   # on purpose, or just waking up
        return [bool]$open
    }
    if ($reason -match 'it reconnected from|the network changed|not needed') {
        # Swapped straight to a new connection, so at most a freeze.
        if ($open) { $open.end = $at; $open.reason = $reason }
        return [bool]$open
    }
    if ($open) { $open.kind = 'lost'; $open.reason = $reason }
    else { [void]$Log.keyShare.Add([pscustomobject]@{ start = $at; end = $null; peer = $peer; kind = 'lost'; reason = $reason; cutOff = $false; why = '' }) }
    $true
}

function Update-KeyShare($Log) {
    $changed = $false
    foreach ($app in 'KeyShare', 'KeyShareLite') {
        $path = [IO.Path]::Combine($KeyShareRoot, $app, 'log.txt')
        if (-not (Test-Path -LiteralPath $path)) { continue }
        $place = $Log.keyShareFiles | Where-Object { $_.app -eq $app } | Select-Object -First 1
        if (-not $place) {
            $place = [pscustomobject]@{ app = $app; head = ''; pos = [long]0; last = [long]0 }
            [void]$Log.keyShareFiles.Add($place)
            $changed = $true
        }
        try { foreach ($line in Read-KeyShareLines $path $place) { if (Step-KeyShare $Log $place $line) { $changed = $true } } } catch { }
    }
    # If KeyShare was closed while disconnected, it never says so.
    if ((Get-OpenLink $Log '') -and -not (Get-Process -Name 'KeyShare*' -ErrorAction SilentlyContinue)) {
        while ($open = Get-OpenLink $Log '') { $open.end = [Math]::Max((Get-Epoch), $open.start + 1); $open.cutOff = $true }
        $changed = $true
    }
    $changed
}

# When Windows says Wi-Fi connected or disconnected, since a given time.
function Get-WifiMoments([long]$From) {
    try {
        Get-WinEvent -MaxEvents 2000 -ErrorAction Stop -FilterHashtable @{
            LogName = 'Microsoft-Windows-WLAN-AutoConfig/Operational'; Id = 8001, 8003
            StartTime = [DateTimeOffset]::FromUnixTimeSeconds($From).LocalDateTime
        } | ForEach-Object { ([DateTimeOffset]$_.TimeCreated).ToUnixTimeSeconds() }
    } catch { }
}

function Get-KeyShareCause($Log, $Problem, $WifiMoments) {
    $from = $Problem.start - 10
    $to = $(if ($Problem.end) { $Problem.end } else { $Log.updated }) + 10
    for ($i = 1; $i -lt $Log.watched.Count; $i++) {
        if ($Log.watched[$i - 1].to -lt $to -and $Log.watched[$i].from + 60 -gt $from) { return 'sleep' }
    }
    $start = $Problem.start - 10; $soon = $Problem.start + 15   # the cause comes at the start, not later
    foreach ($o in $Log.outages) {
        if ($o.start -gt $soon -or ($o.end -and $o.end -lt $start)) { continue }
        if ($o.wifiToo -or $o.cause -in 'wifi', 'cable', 'router') { return 'mine' }
        if ($o.cause -in 'internet', 'unclear') { return 'router' }
    }
    foreach ($h in $Log.hiccups) { if ($h.start -le $soon -and $h.end -ge $start) { return 'hiccup' } }
    foreach ($m in $WifiMoments) { if ($m -ge $start -and $m -le $soon) { return 'wifi' } }
    if ($Problem.reason -match 'network changed|network stack aborted') { return 'changed' }
    if (-not $Log.watched.Count -or $Problem.start -lt $Log.watched[0].from) { return 'before' }
    'other'
}

# Recent causes are worked out again, since a drop may be logged a moment later.
function Update-KeyShareCauses($Log) {
    $recent = (Get-Epoch) - 900
    $todo = @($Log.keyShare | Where-Object { -not $_.why -or -not $_.end -or $_.end -gt $recent })
    if (-not $todo.Count) { return }
    $moments = @(Get-WifiMoments ($todo[0].start - 60))
    foreach ($e in $todo) { $e.why = Get-KeyShareCause $Log $e $moments }
}

# The KeyShare summary and diary entries, shared by the note and the browser page.
function Get-KeyShareView($Log, [long]$Now) {
    $facts = [System.Collections.ArrayList]::new(); $entries = [System.Collections.ArrayList]::new()
    $real = [System.Collections.ArrayList]::new(); $away = 0
    $week = $Now - 7 * 86400
    foreach ($e in $Log.keyShare) {
        if ($e.why -eq 'sleep') { continue }
        if ($e.kind -eq 'lost' -and (Get-Length $e $Log) -ge $AwayAfter -and $e.why -notin 'mine', 'hiccup', 'wifi', 'router') {
            if ($e.start -ge $week) { $away++ }
            continue
        }
        [void]$real.Add($e)
    }
    if ($Log.keyShareFiles.Count) {
        $recent = @($real | Where-Object { $_.start -ge $week })
        $lost = @($recent | Where-Object { $_.kind -eq 'lost' }); $froze = @($recent | Where-Object { $_.kind -eq 'freeze' })
        [void]$facts.Add([pscustomobject]@{ name = 'Lost connection'; text = Format-Count $lost.Count 'time' })
        [void]$facts.Add([pscustomobject]@{ name = 'Short freezes'; text = "$($froze.Count)" })
        if ($recent.Count) {
            $top = $recent | Group-Object why | Sort-Object Count -Descending | Select-Object -First 1
            [void]$facts.Add([pscustomobject]@{ name = 'Usual cause'; text = "$($KeyShareCauses[$top.Name][0]) ($($top.Count) of $($recent.Count))" })
        }
        if ($recent.Count -ge 5) { [void]$facts.Add([pscustomobject]@{ name = 'Problems happen most'; text = Get-BusiestHours $recent.start }) }
        $lag = @($Log.lag | Where-Object { $_.hour -ge $week })
        if ($lag.Count) {
            $minutes = ($lag | Measure-Object minutes -Sum).Sum; $worst = ($lag | Measure-Object worst -Maximum).Maximum
            [void]$facts.Add([pscustomobject]@{ name = 'Laggy minutes'; text = "$minutes (slowest reply took $([Math]::Round($worst / 1000, 1)) seconds)" })
        }
        if ($away) { [void]$facts.Add([pscustomobject]@{ name = 'Long gaps not counted'; text = "$away (the other computer was probably asleep, off or not sharing)" }) }
    }

    $groups = $real | Group-Object {
        $hour = (Get-LocalTime $_.start).ToString('yyyyMMddHH')
        if ($_.kind -eq 'freeze') { "$hour $($_.peer)" } else { "lost $($_.start) $($_.peer)" }
    }
    foreach ($g in $groups) {
        $first = $g.Group[0]
        if ($g.Count -gt 1) {
            $longest = ($g.Group | ForEach-Object { Get-Length $_ $Log } | Measure-Object -Maximum).Maximum
            $top = $g.Group | Group-Object why | Sort-Object Count -Descending | Select-Object -First 1
            $title = "KeyShare froze $($g.Count) times by $((Get-LocalTime $g.Group[$g.Count - 1].start).ToString('t'))"
            $detail = @("Link to $($first.peer). The longest lasted $(Format-Length $longest).", "$($KeyShareCauses[$top.Name][1])$(if ($top.Count -lt $g.Count) { " ($($top.Count) of $($g.Count))" })")
        } else {
            $length = Format-Length (Get-Length $first $Log)
            $title = if ($first.kind -eq 'freeze') { "KeyShare froze with $($first.peer) for $length" }
                elseif (-not $first.end) { "KeyShare has lost $($first.peer)" }
                else { "KeyShare lost $($first.peer) for $(if ($first.cutOff) { 'at least ' })$length" }
            $detail = @($KeyShareCauses[$first.why][1])
            if ($first.reason) { $detail += "KeyShare's own note: `"$($first.reason)`"" }
        }
        [void]$entries.Add([pscustomobject]@{ at = $first.start; title = $title; detail = $detail })
    }
    [pscustomobject]@{ facts = $facts; entries = $entries }
}

# ---------- Main loop ----------

if ($LoadOnly) { return }

$mutex = [Threading.Mutex]::new($false, 'Local\InternetLogChecker')
try { $mine = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $mine = $true }
if (-not $mine) { return }   # already running

Remove-Item -LiteralPath $StopFile -Force -ErrorAction SilentlyContinue   # left over from an earlier stop
$log = Read-Log
$tracker = New-Tracker
$routerWatch = New-RouterWatch
$lastSave = [long]0
$lastInfo = [long]0
$noteHour = -1
$nextSpeedTry = [long]0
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
            if (-not $cause -and $log.speedState -eq 'ready' -and $end -ge $nextSpeedTry -and
                $end -ge $tracker.graceUntil + 60 -and (Test-SpeedDue $log (Get-Date))) {
                $nextSpeedTry = $end + 1800   # if this one fails, wait half an hour
                $result = Measure-Speed
                # Ignore a test cut short by sleep or a drop.
                if ((Get-Epoch) - $end -lt 40) {
                    if ($result -and -not (Get-Cause $log)) { [void]$log.speeds.Add($result); $changed = $true }
                    $log.updated = Get-Epoch
                }
            }
            if (Update-KeyShare $log) { $changed = $true }
            $hour = (Get-Date).Hour
            if ($changed -or $hour -ne $noteHour) {
                Update-KeyShareCauses $log
                $log.keyShareView = Get-KeyShareView $log $end
            }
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
        if (-not $tracker.fails -and $script:Router) { Watch-Router $log $routerWatch $CheckEvery }
        else { Start-Sleep -Seconds $(if ($tracker.fails -eq 1) { 1 } else { $CheckEvery }) }
    }
    [void](Save-Log $log)
} finally { $mutex.ReleaseMutex() }
