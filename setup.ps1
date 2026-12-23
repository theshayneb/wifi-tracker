# Used by Install.cmd and Uninstall.cmd. Affects only your own Windows account.
# -NoteFolder skips the folder picker.
param([ValidateSet('Install', 'Uninstall')][string]$Action = 'Install', [string]$NoteFolder)
$ErrorActionPreference = 'Stop'

$target   = Join-Path $env:LOCALAPPDATA 'InternetLog'
$logger   = Join-Path $target 'InternetLogger.ps1'
$report   = Join-Path $target 'report.html'
$setting  = Join-Path $target 'note-folder.txt'
$stopFile = Join-Path $target 'stop.flag'
$startup  = Join-Path ([Environment]::GetFolderPath('Startup')) 'Internet Log.lnk'
$desktop  = Join-Path ([Environment]::GetFolderPath('Desktop')) 'My Internet Log.lnk'

function Stop-Logger {
    if (-not (Test-Path -LiteralPath $target)) { return }
    Set-Content -LiteralPath $stopFile 'stop'
    $mutex = [Threading.Mutex]::new($false, 'Local\InternetLogChecker')
    try {
        try { $free = $mutex.WaitOne(60000) } catch [Threading.AbandonedMutexException] { $free = $true }
        if (-not $free) { throw 'The checker is still busy. Restart the computer, then try again.' }
        $mutex.ReleaseMutex()
    } finally {
        $mutex.Dispose()
        if ($free) { Remove-Item -LiteralPath $stopFile -Force }
    }
}

# Ask which folder in the Obsidian vault should hold the note.
function Select-NoteFolder([string]$Current) {
    Add-Type -AssemblyName System.Windows.Forms
    $owner = New-Object System.Windows.Forms.Form -Property @{ TopMost = $true }
    $picker = New-Object System.Windows.Forms.FolderBrowserDialog
    $picker.Description = 'Choose your Obsidian vault, or a folder inside it. Your internet log note will be saved there.'
    if ($Current -and (Test-Path -LiteralPath $Current)) { $picker.SelectedPath = $Current }
    try { if ($picker.ShowDialog($owner) -eq 'OK') { $picker.SelectedPath } else { $Current } }
    finally { $picker.Dispose(); $owner.Dispose() }
}

try {
    if ($Action -eq 'Install') {
        Write-Host 'Setting up Internet Log...'
        if (-not $NoteFolder) {
            $current = if (Test-Path -LiteralPath $setting) { [IO.File]::ReadAllText($setting).Trim() }
            Write-Host 'Choose a folder in your Obsidian vault in the window that opens.'
            $NoteFolder = Select-NoteFolder $current
        } elseif (-not (Test-Path -LiteralPath $NoteFolder -PathType Container)) { throw "There is no folder at $NoteFolder" }
        Stop-Logger
        [void](New-Item -ItemType Directory -Path $target -Force)
        foreach ($name in 'InternetLogger.ps1', 'report.html') {
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) $target -Force
            Unblock-File -LiteralPath (Join-Path $target $name)
        }

        if ($NoteFolder) { [IO.File]::WriteAllText($setting, $NoteFolder) }

        $shell = New-Object -ComObject WScript.Shell
        $link = $shell.CreateShortcut($startup)
        $link.TargetPath = Join-Path $env:SystemRoot 'System32\conhost.exe'
        $link.Arguments = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$logger`""
        $link.WindowStyle = 7
        $link.Description = 'Keeps a log of internet drops'
        $link.Save()

        $link = $shell.CreateShortcut($desktop)
        $link.TargetPath = $report
        $link.Description = 'Open my internet log'
        $link.Save()

        $began = Get-Date
        Invoke-Item -LiteralPath $startup
        Write-Host 'Waiting for the first check...'
        $data = Join-Path $target 'data.js'
        $working = $false
        foreach ($i in 1..45) {
            # The file can vanish for an instant while it is being saved.
            $saved = Get-Item -LiteralPath $data -ErrorAction SilentlyContinue
            if ($saved -and $saved.LastWriteTime -ge $began) { $working = $true; break }
            Start-Sleep -Seconds 1
        }
        if (-not $working) { throw 'The checker did not start. Security software or a work policy may be blocking it.' }
        Write-Host ''
        Write-Host 'Done. Internet Log is running and will start by itself when you sign in.'
        Write-Host 'Open "My Internet Log" on your desktop any time to see it.'
        if ($NoteFolder) { Write-Host "Your Obsidian note is saved in: $NoteFolder" }
        else { Write-Host 'No Obsidian folder was chosen. Run Install again to add the note.' }
        Invoke-Item -LiteralPath $report
    } else {
        Write-Host 'Removing Internet Log...'
        Stop-Logger
        foreach ($file in $startup, $desktop, $logger) {
            if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
        }
        Write-Host ''
        Write-Host 'Done. The checker has stopped and will not start again.'
        Write-Host 'Your saved log was kept in this folder. Delete the folder if you do not want it:'
        Write-Host "  $target"
        Write-Host 'Any Obsidian note was kept too.'
    }
} catch {
    Write-Host ''
    Write-Host "Something went wrong: $_" -ForegroundColor Red
    exit 1
}
