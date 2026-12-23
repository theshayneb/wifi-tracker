# Checks that the speed test reads a known speed correctly, using speed-server.py.
param([string]$Python = 'python')
. (Join-Path $PSScriptRoot '../InternetLogger.ps1') -LoadOnly
$bad = 0
foreach ($mbps in 40, 400) {
    $server = Start-Process $Python "`"$(Join-Path $PSScriptRoot 'speed-server.py')`" 8765 $mbps" -PassThru
    Start-Sleep 2
    $SpeedSite = 'http://127.0.0.1:8765'
    foreach ($way in 'down', 'up') {
        $got = Measure-Direction $way
        "$way at ${mbps}: measured $got"
        if ($got -lt $mbps * 0.8 -or $got -gt $mbps * 1.2) { $bad++; 'FAIL' }
    }
    Stop-Process -Id $server.Id; Start-Sleep 1
}
$got = Measure-Direction 'down'
if ($got) { $bad++; "FAIL: got $got with no server" } else { 'no server: no result' }
if ($bad) { exit 1 }
