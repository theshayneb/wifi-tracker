# Checks the rules for what counts as a drop, using a scratch copy of the logger.
$d = Join-Path ([IO.Path]::GetTempPath()) "internet-log-test-$PID"
[void](New-Item -ItemType Directory $d -Force)
Copy-Item (Join-Path $PSScriptRoot '../InternetLogger.ps1') $d
. "$d/InternetLogger.ps1" -LoadOnly
$script:bad=0
function Is($n,$a,$b){ if("$a" -ne "$b"){$script:bad++; "FAIL $n : got '$a' want '$b'"}else{"ok   $n"} }
function Run($l,$t,$from,$to,$c){ for($s=$from;$s -le $to;$s+=5){ [void](Step-Log $l $t $s ($s+1) $c) } }
$l=New-Log;$t=New-Tracker
Run $l $t 1000 1100 ''; Is 'online' $l.status 'online'
[void](Step-Log $l $t 1105 1106 'wifi'); Run $l $t 1110 1150 ''; Is 'one blip ignored' $l.outages.Count 0
Run $l $t 1155 1200 'internet'; Run $l $t 1205 1215 'wifi'; Run $l $t 1220 1300 ''
$o=$l.outages[0]; Is 'drop' "$($o.start)-$($o.end) $($o.cause) $($o.wifiToo) $($o.cutOff)" '1155-1221 internet True False'
Run $l $t 1305 1315 'wifi'; Is 'open' $l.status 'offline'
Run $l $t 5000 5040 'wifi'; Is 'going to sleep + wake reconnect ignored' $l.outages.Count 1
Run $l $t 5045 5200 ''; Is 'two watch periods' $l.watched.Count 2
Run $l $t 5205 5400 'router'; Run $l $t 9000 9200 ''
$o=$l.outages[1]; Is 'cut off by sleep' "$($o.start)-$($o.end) $($o.cutOff)" '5205-5401 True'
Run $l $t 20000 20100 'wifi'; Is 'still offline after wake' $l.outages[2].start 20000
Is 'recovers' ((Run $l $t 20105 20105 ''),$l.outages[2].end) ' 20106'
[void](Step-Log $l $t 20110 25000 'wifi'); Is 'slept mid-check' "$($l.outages.Count) $($l.watched[-1].from)" '3 25000'
$l=New-Log; $l.computer='X'; $now=Get-Epoch; Run $l (New-Tracker) ($now-300) ($now-100) ''
Is 'save1' (Save-Log $l) True; Is 'save2' (Save-Log $l) True
$r=Read-Log; Is 'round trip' "$($r.outages.Count) $($r.watched.Count) $($r.updated)" "0 1 $($l.updated)"
Set-Content "$d/data.js" 'junk'; Is 'recovers from backup' (Read-Log).watched.Count 1
$l=New-Log; $l.computer='MY_PC'; $noon=([DateTimeOffset](Get-Date '2026-03-10 12:00')).ToUnixTimeSeconds()
Is 'empty note' ((Format-Note $l $noon) -match 'No drops recorded yet') True
$t=New-Tracker; Run $l $t ($noon-7200) ($noon-7000) ''; Run $l $t ($noon-6995) ($noon-6820) 'internet'; Run $l $t ($noon-6815) ($noon-6000) ''
function Speed($ago,$down,$up,$link,$vpn=$false){ [void]$l.speeds.Add([pscustomobject]@{time=$noon-$ago;down=$down;up=$up;kind='wifi';link=$link;vpn=$vpn}) }
Speed 90000 540 480 866; Speed 7100 85 60 120; Speed 3600 600 500 866
Add-LinkSample $l ([pscustomobject]@{kind='wifi';speed=800}) ($noon-60); Add-LinkSample $l ([pscustomobject]@{kind='wifi';speed=600}) ($noon-10)
Is 'link average' "$($l.links.Count) $($l.links[0].sum/$l.links[0].count)" '1 700'
$l.speedState='ready'
$n=Format-Note $l $noon
Is 'typical speed' ($n.Contains('**Typical download:** 540 Mbps')) True
Is 'slow count' ($n.Contains('**Slow results:** 1 of 3 tests')) True
Is 'slow entry' ($n.Contains('slow: 85 Mbps down, 60 Mbps up**')) True
Is 'slow reason' ($n.Contains('looks like a Wi-Fi problem')) True
Is 'newest first' ($n.IndexOf('couldn''t reach the internet') -lt $n.IndexOf('slow: 85')) True
$s=New-Log; $s.computer='PC'; $when=@()
foreach($m in 0..2879){ $at=(Get-Date '2026-03-10').AddMinutes($m); if(Test-SpeedDue $s $at){ $when+=$at; [void]$s.speeds.Add([pscustomobject]@{time=([DateTimeOffset]$at).ToUnixTimeSeconds()}) } }
Is 'two tests a day' $when.Count 4
Is 'in daytime and evening' (@($when | Where-Object { $_.Hour -ge 8 -and $_.Hour -lt 13 }).Count, @($when | Where-Object { $_.Hour -ge 17 -and $_.Hour -lt 22 }).Count) '2 2'
$s=New-Log; $s.computer='PC'; Is 'late start still tests' (Test-SpeedDue $s (Get-Date '2026-03-10 23:00')) True
$l.updated=Get-Epoch; [void](Save-Log $l); Is 'speeds saved' "$((Read-Log).speeds.Count) $((Read-Log).speeds[1].down)" '3 85'
Is 'note title' ($n.StartsWith('# Internet Log - MY\_PC')) True
Is 'note totals' ($n.Contains('**Today:** 1 drop, 3 minutes offline')) True
Is 'note cause' ($n.Contains("router couldn't reach the internet.")) True
Is 'note off' (Save-Note $l) 'off'
$v=Join-Path $d ('V' + [char]0xE5 + 'ult'); [void](New-Item -ItemType Directory $v); [IO.File]::WriteAllText("$d/note-folder.txt",$v)
Is 'note saved' "$(Save-Note $l) $(Test-Path "$v/Internet Log - MY_PC.md")" 'ok True'
Remove-Item $v -Recurse; Is 'vault missing' "$(Save-Note $l) $(Test-Path $v)" 'problem False'
$n
Remove-Item $d -Recurse -Force
"failures: $script:bad"
if ($script:bad) { exit 1 }
