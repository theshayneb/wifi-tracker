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

# KeyShare: a made-up log in KeyShare's own wording
$KeyShareRoot=$d; [void](New-Item -ItemType Directory "$d/KeyShare" -Force); $ks="$d/KeyShare/log.txt"
$b=(Get-Epoch) - 7200; $b-=$b%3600
function At($s,$text){ "$((Get-LocalTime ($b+$s)).ToString('yyyy-MM-dd HH:mm:ss')).123 INFO $text" }
$l=New-Log; $l.computer='DESK'; $l.updated=$b+9000
[void]$l.watched.Add([pscustomobject]@{from=$b+100;to=$b+3000}); [void]$l.watched.Add([pscustomobject]@{from=$b+5000;to=$b+9000})
[void]$l.outages.Add([pscustomobject]@{start=$b+1000;end=$b+1060;cause='wifi';network='';wifiToo=$false;cutOff=$false;reason=''})
[void]$l.hiccups.Add([pscustomobject]@{start=$b+500;end=$b+504})
[IO.File]::WriteAllLines("$ks.old",[string[]]@((At 10 'KeyShare started'),(At 12 'Connected to LAP (2) (10.0.0.5:4000, KeyShare 1.8.3)'),(At 50 'Link to LAP (2) stalled: no answer for 2.5 s'),(At 53 'Link to LAP (2) recovered')))
[IO.File]::WriteAllLines($ks,[string[]]@(
 (At 503 'Link to LAP (2) stalled: no answer for 2.5 s'),(At 507 'Link to LAP (2) recovered'),
 (At 600 'Network to LAP (2): typical delay 5 ms, worst 850 ms, 3 of 60 checks over 100 ms'),
 (At 1003 'Link to LAP (2) stalled: no answer for 2.5 s'),(At 1045 'Disconnected from LAP (2) after 16 min: nothing heard for 45 s (the other PC asleep or off the network?)'),
 (At 1065 'Connected to LAP (2) (10.0.0.5:4000, KeyShare 1.8.3)'),
 (At 1500 'Link to LAP (2) stalled: no answer for 2.5 s'),(At 1506 'Connected to LAP (2) (10.0.0.5:4001, KeyShare 1.8.3)'),(At 1507 'Disconnected from LAP (2) after 7 min: it reconnected from 10.0.0.5:4001'),
 (At 1600 'Disconnected from LAP (2) after 1 min: the other PC closed it: KeyShare was stopped'),(At 1700 'Connected to LAP (2) (10.0.0.5:4000, KeyShare 1.8.3)'),
 (At 2000 'Disconnected from LAP (2) after 5 min: the network stopped delivering (TCP timeout)'),(At 2900 'Connected to LAP (2) (10.0.0.5:4000, KeyShare 1.8.3)'),
 (At 5010 'Link to LAP (2) stalled: no answer for 2.5 s'),(At 5011 'Woke from sleep'),(At 5012 'Disconnected from LAP (2) after 1 h 2 min: woke from sleep'),(At 5013 'Connected to LAP (2) (10.0.0.5:4000, KeyShare 1.8.3)')))
Is 'KeyShare read' (Update-KeyShare $l) True
Update-KeyShareCauses $l
Is 'KeyShare problems' (($l.keyShare | ForEach-Object { "$($_.kind):$($_.start-$b)-$($_.end-$b):$($_.why)" }) -join ' ') 'freeze:47-53:before freeze:500-507:hiccup lost:1000-1065:mine freeze:1497-1506:other lost:2000-2900:other'
Is 'nothing new' (Update-KeyShare $l) False
[IO.File]::AppendAllText($ks,(At 6000 'Link to LAP (2) stalled: no ans')); [void](Update-KeyShare $l); Is 'half a line waits' $l.keyShare.Count 5
[IO.File]::AppendAllText($ks,"wer for 2.5 s`r`n"+(At 6004 'Link to LAP (2) recovered')+"`r`n"); [void](Update-KeyShare $l); Is 'then counts' "$($l.keyShare.Count) $($l.keyShare[5].end-$b)" '6 6004'
Remove-Item "$ks.old"; Move-Item $ks "$ks.old"; [IO.File]::AppendAllText("$ks.old",(At 6100 'Link to LAP (2) stalled: no answer for 2.5 s')+"`r`n")
[IO.File]::WriteAllText($ks,(At 6106 'Link to LAP (2) recovered')+"`r`n"); [void](Update-KeyShare $l); Is 'follows into a new file' "$($l.keyShare.Count) $($l.keyShare[6].end-$b)" '7 6106'
Update-KeyShareCauses $l; $l.keyShareView=Get-KeyShareView $l ($b+9000)
[void](Save-Log $l); $r=Read-Log; Is 'KeyShare saved' "$($r.keyShare.Count) $($r.keyShareFiles[0].pos) $($r.hiccups.Count) $($r.lag[0].worst)" "7 $((Get-Item $ks).Length) 1 850"
$n=Format-Note $l ($b+9000)
Is 'KeyShare note' ($n.Contains('**Lost connection:** 1 time') -and $n.Contains('**Short freezes:** 5') -and $n.Contains('**Long gaps not counted:** 1')) True
$n
$w=New-RouterWatch; $l=New-Log
$s=100; foreach($a in 1,0,1,0,0,0,1,1){ Step-Router $l $w $s ([bool]$a); $s++ }
Is 'router hiccup' "$($l.hiccups.Count) $($l.hiccups[0].start)-$($l.hiccups[0].end)" '1 103-106'
Remove-Item $d -Recurse -Force
"failures: $script:bad"
if ($script:bad) { exit 1 }
