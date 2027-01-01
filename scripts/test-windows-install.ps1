<#
.SYNOPSIS
  Tests the Windows installer in dist\ on a GitHub-hosted Windows PC: installing,
  updating and uninstalling OSNotepad while it is open, and who can open its data.

.DESCRIPTION
  Runs after scripts\build-windows.ps1, in the "Windows build" and "Release" jobs:

    1. install, start OSNotepad and wait until its backend answers. The backend
       runs under the background service's own account, and only that account,
       Windows and administrators can open the data folder. End the backend by
       force: the same window gets a new one on the same port;
    2. install again over the open app: it is closed, and the notes database and
       the app's secret are still the same ones;
    3. end the window by force: OSNotepad opens again, and stays closed when it is
       closed in the normal way. Then install an update with the program behind the
       Update button (scripts\make-test-update.mjs). A changed installer is refused;
    4. as a second Windows user, without administrator rights: the data folder
       cannot be opened, but OSNotepad works. scripts\test-window.mjs writes a
       note, saves a backup in that user's own folder and restores it;
    5. open the data folder for everybody, as versions before the background
       service had it, and install again: it is closed, with a new secret and the
       same database;
    6. start it for both users, leave a backend without a window, and uninstall:
       everything of OSNotepad is closed and deleted, and an Erlang program of
       another app keeps running.

  It stops at the first check that fails, and the job fails with it. Needs Node 22
  or later for steps 3 and 4. Here the test has administrator rights already, so
  Windows does not ask for them as it asks a person.

  Only for GitHub's own PCs, which are deleted after the job: it makes a Windows
  user and DELETES OSNotepad's data. It refuses to run anywhere else.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
  Write-Host "ERROR: This test deletes OSNotepad's notes and users. It runs only on GitHub's own PCs." -ForegroundColor Red
  exit 1
}

$Root = Split-Path -Parent $PSScriptRoot
$Program = Join-Path $env:ProgramFiles 'OSNotepad'
$Data = Join-Path $env:ProgramData 'OSNotepad'
$UserData = Join-Path $env:LOCALAPPDATA 'OSNotepad'
$Database = Join-Path $Data 'notepad.db'
$Secret = Join-Path $Data 'secret_key_base'
$ServiceProgram = Join-Path $Program 'osnotepad-service.exe'

# The second Windows user, and a folder where that user can read this test's files.
$SecondUser = 'osnotepad-test'
$SecondPassword = 'Aa1-' + [Guid]::NewGuid().ToString('N')
$Shared = Join-Path $env:PUBLIC 'osnotepad-test'
$DebugPort = 9333

function Step([string]$Text) {
  Write-Host ""
  Write-Host "==> $Text" -ForegroundColor Cyan
}

# The programs that run from OSNotepad's folder.
function Get-Running {
  @(Get-CimInstance Win32_Process | Where-Object {
      $_.ExecutablePath -and $_.ExecutablePath.StartsWith("$Program\", 'OrdinalIgnoreCase')
    })
}

# The same without the background service, which always runs.
function Get-Open { @(Get-Running | Where-Object { $_.Name -ne 'osnotepad-service.exe' }) }

# The programs of the windows, and not the copies of them that wait for a crash.
function Get-Windows {
  @(Get-Running | Where-Object { $_.Name -eq 'osnotepad.exe' -and $_.CommandLine -notlike '*--watch=*' })
}

function Get-Backends { @(Get-Running | Where-Object { $_.Name -eq 'erl.exe' }) }

# The ports a program listens on.
function Get-ListeningPorts([uint32]$Id) {
  @(Get-NetTCPConnection -State Listen -OwningProcess $Id -ErrorAction SilentlyContinue |
      ForEach-Object { $_.LocalPort })
}

function Get-OSNotepadService { Get-CimInstance Win32_Service -Filter "Name='OSNotepad'" }

function Get-Sid([string]$Account) {
  [Security.Principal.NTAccount]::new($Account).Translate([Security.Principal.SecurityIdentifier]).Value
}

# The entry in Settings > Apps.
function Get-AppsEntry {
  @('HKLM:\Software', 'HKLM:\Software\WOW6432Node', 'HKCU:\Software' |
      ForEach-Object { "$_\Microsoft\Windows\CurrentVersion\Uninstall\OSNotepad" } |
      Where-Object { Test-Path -LiteralPath $_ })
}

function Get-Shortcuts {
  $folders = 'CommonPrograms', 'Programs', 'CommonDesktopDirectory', 'DesktopDirectory' |
    ForEach-Object { [Environment]::GetFolderPath($_) } |
    Where-Object { $_ -and (Test-Path -LiteralPath $_) }
  @(Get-ChildItem -LiteralPath $folders -Recurse -Filter '*OSNotepad*.lnk' -ErrorAction SilentlyContinue)
}

# The file's own number on the disk: a new file with the same name has another one.
# (Not its creation time, which Windows can give to a new file of that name.)
function Get-FileId([string]$Path) {
  $id = (& fsutil.exe file queryFileID $Path) -join ' '
  if ($LASTEXITCODE -ne 0) { Fail "Could not read the file ID of '$Path': $id" }
  $id
}

function Fail([string]$Text) {
  Write-Host ""
  Write-Host "::error::$Text"
  Write-Host "Running from ${Program}:"
  Get-Running | ForEach-Object { Write-Host "    $($_.ProcessId) $($_.ExecutablePath)" }
  Write-Host "The service:"
  Get-OSNotepadService | ForEach-Object {
    Write-Host "    $($_.State), $($_.StartName), exit codes $($_.ExitCode) $($_.ServiceSpecificExitCode)"
  }
  foreach ($name in 'service.log', 'stops.log') {
    $log = Join-Path $Data "logs\$name"
    if (Test-Path -LiteralPath $log) {
      Write-Host "End of ${log}:"
      Get-Content -LiteralPath $log -Tail 40 | ForEach-Object { Write-Host "    $_" }
    }
  }
  exit 1
}

function Check([bool]$Passed, [string]$Text) {
  if (-not $Passed) { Fail "Not true: $Text" }
  Write-Host "    ok: $Text"
}

function Wait-Until([int]$Seconds, [scriptblock]$Condition) {
  $watch = [Diagnostics.Stopwatch]::StartNew()
  while ($watch.Elapsed.TotalSeconds -lt $Seconds) {
    if (& $Condition) { return $true }
    Start-Sleep -Milliseconds 500
  }
  return [bool](& $Condition)
}

# Runs the installer or the uninstaller without questions and waits for it.
function Invoke-Setup([string]$Exe) {
  $watch = [Diagnostics.Stopwatch]::StartNew()
  $process = Start-Process -FilePath $Exe -ArgumentList '/S' -PassThru
  $null = $process.Handle # without this, ExitCode stays empty
  if (-not $process.WaitForExit(300000)) { Fail "'$Exe' did not finish within 5 minutes." }
  if ($process.ExitCode -ne 0) {
    # Without questions the installer does not say why. Its last step, setting up
    # the service, can say it.
    if ($Exe -eq $Installer -and (Test-Path -LiteralPath $ServiceProgram)) {
      Write-Host "osnotepad-service.exe install:"
      & $ServiceProgram install 2>&1 | ForEach-Object { Write-Host "    $_" }
      Write-Host "    exit code $LASTEXITCODE"
    }
    Fail "'$Exe' stopped with exit code $($process.ExitCode)."
  }
  Write-Host "    finished after $([int]$watch.Elapsed.TotalSeconds) seconds"
}

# Runs a file from $Shared as the second Windows user.
function Start-AsSecondUser([string]$File) {
  $info = [Diagnostics.ProcessStartInfo]::new((Join-Path $env:SystemRoot 'System32\cmd.exe'))
  $info.Arguments = '/d /c ' + (Join-Path $Shared $File)
  $info.UserName = $SecondUser
  $info.Domain = $env:COMPUTERNAME
  $info.PasswordInClearText = $SecondPassword
  $info.LoadUserProfile = $true
  $info.UseShellExecute = $false
  $info.CreateNoWindow = $true
  $info.WorkingDirectory = Join-Path $env:SystemRoot 'System32'
  [Diagnostics.Process]::Start($info)
}

# What the second Windows user can do with the data folder: see look.cmd below.
function Get-SecondUsersAccess {
  $process = Start-AsSecondUser 'look.cmd'
  if (-not $process.WaitForExit(60000)) { Fail "'look.cmd' did not finish within a minute." }
  $process.ExitCode
}

# Opens a window with $Start and waits until its backend answers.
function Start-OSNotepad([scriptblock]$Start) {
  $earlier = @(Get-Backends | ForEach-Object { $_.ProcessId })
  $windows = @(Get-Windows).Count
  $null = & $Start
  $answers = Wait-Until 120 {
    foreach ($backend in Get-Backends) {
      if ($backend.ProcessId -notin $earlier -and
        (Get-NetTCPConnection -State Listen -OwningProcess $backend.ProcessId -ErrorAction SilentlyContinue)) {
        return $true
      }
    }
    return $false
  }
  Check $answers 'OSNotepad started and its backend answers'
  Check (@(Get-Windows).Count -eq $windows + 1) 'its window program is running'
  Check (Test-Path -LiteralPath $Database) 'the notes database is there'
  $owners = @(Get-Backends | ForEach-Object { (Invoke-CimMethod -InputObject $_ -MethodName GetOwnerSid).Sid })
  Check (@($owners | Where-Object { $_ -ne $ServiceSid }).Count -eq 0) "the backend runs under the service's account"
}

$AsThisUser = { Start-Process -FilePath (Join-Path $Program 'osnotepad.exe') }
$AsSecondUser = { Start-AsSecondUser 'window.cmd' }

# Closes every window like its X button.
function Close-OSNotepad {
  foreach ($open in Get-Windows) {
    & taskkill.exe /PID $open.ProcessId | ForEach-Object { Write-Host "    $_" }
  }
  Check (Wait-Until 30 { @(Get-Open).Count -eq 0 }) 'OSNotepad closes, with its backend'
  $leftovers = {
    @(Get-ChildItem -LiteralPath (Join-Path $Data 'temp'), (Join-Path $Data 'handover') -Force -ErrorAction SilentlyContinue)
  }
  Check (Wait-Until 10 { @(& $leftovers).Count -eq 0 }) 'its private folders are deleted'
}

# Only Windows itself, administrators and the service's account may open the data
# folder and what is in it. Call this while no window is open.
function Assert-Closed {
  $allowed = 'S-1-5-18', 'S-1-5-32-544', $ServiceSid
  $kind = [Security.Principal.SecurityIdentifier]
  Check (Get-Acl -LiteralPath $Data).AreAccessRulesProtected 'the data folder gets no rights from the folder around it'
  $items = @(Get-Item -LiteralPath $Data -Force) + @(Get-ChildItem -LiteralPath $Data -Recurse -Force)
  foreach ($item in $items) {
    $acl = Get-Acl -LiteralPath $item.FullName
    $people = @($acl.GetOwner($kind).Value) +
      @($acl.GetAccessRules($true, $true, $kind) | ForEach-Object { $_.IdentityReference.Value })
    $others = @($people | Where-Object { $_ -notin $allowed })
    if ($others.Count -ne 0) { Fail "'$($item.FullName)' is open to $($others -join ', ')." }
  }
  Check $true "only OSNotepad's service, Windows and administrators can open it ($($items.Count) files and folders)"
}

function Assert-Service {
  $service = Get-OSNotepadService
  Check ($null -ne $service -and $service.State -eq 'Running') 'the background service is running'
  Check ($service.StartName -eq 'NT SERVICE\OSNotepad') 'it has its own account'
}

$installers = @(Get-ChildItem -Path (Join-Path $Root 'dist') -Filter 'osnotepad_*_x64-setup.exe')
if ($installers.Count -ne 1) { Fail "Expected one installer in dist, found $($installers.Count)." }
$Installer = $installers[0].FullName

# --- 1. A new install ---------------------------------------------------------
Step "Installing OSNotepad"
Invoke-Setup $Installer
Check (Test-Path -LiteralPath (Join-Path $Program 'osnotepad.exe')) 'the program is installed'
Check (@(Get-AppsEntry).Count -eq 1) 'it is listed in Settings > Apps'
Check (@(Get-Shortcuts).Count -ge 2) 'its Start-menu shortcuts are there'

Assert-Service
$ServiceSid = Get-Sid 'NT SERVICE\OSNotepad'

Step "Starting it"
Start-OSNotepad $AsThisUser

# taskkill may also end programs of another account, like this one.
Step "Ending its backend by force"
$window = @(Get-Windows)[0].ProcessId
$ended = @(Get-Backends)[0].ProcessId
$port = @(Get-ListeningPorts $ended)[0]
& taskkill.exe /F /PID $ended | ForEach-Object { Write-Host "    $_" }
$again = Wait-Until 60 {
  @(Get-Backends | Where-Object { $_.ProcessId -ne $ended -and $port -in @(Get-ListeningPorts $_.ProcessId) }).Count -eq 1
}
Check $again 'a new backend answers on the same port'
Check (@(Get-Windows).Count -eq 1 -and @(Get-Windows)[0].ProcessId -eq $window) 'the window is still the same one'
$logged = Wait-Until 10 {
  [bool](Select-String -LiteralPath (Join-Path $Data 'logs\stops.log') -SimpleMatch 'the backend before this one stopped' -Quiet)
}
Check $logged 'the log says that the backend was started again'

$encrypted = Join-Path $Data 'logs\notepad.elog'
Check ((Test-Path -LiteralPath $encrypted) -and (Get-Item -LiteralPath $encrypted).Length -gt 0) 'the full log is there'
Check (-not (Select-String -LiteralPath $encrypted -SimpleMatch 'backend', 'warning' -Quiet)) 'it cannot be read'
$env:RELEASE_DISTRIBUTION = 'none'
$env:RELEASE_TMP = $env:TEMP
$answer = ('osnotepad-login:bm9ib2R5:d3Jvbmc=' |
  & (Join-Path $Program 'rel\bin\notepad.bat') eval '"Notepad.Release.logs(System.argv())"' 2>&1 | Out-String)
Check ($LASTEXITCODE -eq 1 -and $answer -match 'has not been set up yet') "nobody can open it before there is an Admin"

# --- 2. An update while it is open --------------------------------------------
Step "Installing again while it is open"
$databaseId = Get-FileId $Database
$secretHash = (Get-FileHash -LiteralPath $Secret).Hash
Invoke-Setup $Installer
Check (@(Get-Open).Count -eq 0) 'OSNotepad was closed'
Check ((Test-Path -LiteralPath $Database) -and (Get-FileId $Database) -eq $databaseId) 'the notes database was kept'
Check ((Get-FileHash -LiteralPath $Secret).Hash -eq $secretHash) "the app's secret was kept"
Check (Test-Path -LiteralPath (Join-Path $Program 'osnotepad.exe')) 'the program is installed'
Assert-Service
Assert-Closed
# SQLite deletes this file when the database is closed in the normal way.
if (Test-Path -LiteralPath "$Database-wal") {
  Write-Host "::warning::OSNotepad was ended by force: it had not closed its database."
}

# --- 3. A crash, and the Update button ----------------------------------------
# A window that is not $Earlier, with one backend that answers.
function Wait-NewWindow([uint32]$Earlier, [int]$Seconds) {
  Wait-Until $Seconds {
    $windows = @(Get-Windows)
    $backends = @(Get-Backends)
    $windows.Count -eq 1 -and $windows[0].ProcessId -ne $Earlier -and
      $backends.Count -eq 1 -and @(Get-ListeningPorts $backends[0].ProcessId).Count -gt 0
  }
}

Step "Ending the window by force"
Start-OSNotepad $AsThisUser
$window = @(Get-Windows)[0].ProcessId
& taskkill.exe /F /PID $window | ForEach-Object { Write-Host "    $_" }
Check (Wait-NewWindow $window 60) 'OSNotepad opened again, with a new backend'
Close-OSNotepad
Start-Sleep -Seconds 8 # longer than it takes to open again
Check (@(Get-Open).Count -eq 0) 'it stays closed after it was closed in the normal way'

Step "Making an update for this test"
$Update = Join-Path $env:RUNNER_TEMP 'osnotepad-update'
& node (Join-Path $Root 'scripts\make-test-update.mjs') $Update
if ($LASTEXITCODE -ne 0) { Fail 'The test update could not be made.' }

# The updater in the install folder gets the administrator rights. This one knows the
# test's key; the update puts the real one back.
$Updater = Join-Path $Program 'osnotepad-updater.exe'
$updaterHash = (Get-FileHash -LiteralPath $Updater).Hash
Copy-Item -LiteralPath (Join-Path $Update 'osnotepad-updater.exe') -Destination $Updater -Force

# Starts the updater like the window does, and returns it with its first word.
function Start-Update([string]$Folder) {
  $info = [Diagnostics.ProcessStartInfo]::new((Join-Path $Update 'osnotepad-updater.exe'))
  $info.Arguments = 'run --app "{0}" --dir "{1}"' -f (Join-Path $Program 'osnotepad.exe'), (Join-Path $Update $Folder)
  $info.UseShellExecute = $false
  $info.RedirectStandardInput = $true
  $info.RedirectStandardOutput = $true
  $process = [Diagnostics.Process]::Start($info)
  $word = $process.StandardOutput.ReadLineAsync()
  if (-not $word.Wait(120000)) { Fail 'The updater said nothing within 2 minutes.' }
  @{ Process = $process; Word = $word.Result }
}

Step "Updating it like the Update button"
Start-OSNotepad $AsThisUser
$window = @(Get-Windows)[0].ProcessId
$refused = Start-Update 'updates-bad\bad'
Check ($refused.Word -eq 'invalid') "a changed installer is refused (answer '$($refused.Word)')"
Check (@(Get-Windows).Count -eq 1 -and @(Get-Windows)[0].ProcessId -eq $window) 'OSNotepad stays open'
$databaseId = Get-FileId $Database
$accepted = Start-Update 'updates\good'
Check ($accepted.Word -eq 'close') "the update is checked, and the window may close (answer '$($accepted.Word)')"
& taskkill.exe /PID $window | ForEach-Object { Write-Host "    $_" }
Check (Wait-Until 30 { $window -notin @(Get-Windows | ForEach-Object { $_.ProcessId }) }) 'the window closes'
$accepted.Process.StandardInput.Close()
Check ($accepted.Process.WaitForExit(300000) -and $accepted.Process.ExitCode -eq 0) 'the updater is done'
Check (Wait-NewWindow $window 120) 'OSNotepad opened again, and its backend answers'
Check ((Get-FileHash -LiteralPath $Updater).Hash -eq $updaterHash) 'the files are those of the update'
Check ((Get-FileId $Database) -eq $databaseId) 'the notes database was kept'
Assert-Service
Close-OSNotepad
Assert-Closed

# --- 4. A second Windows user -------------------------------------------------
Step "A second Windows user without administrator rights"
Set-Service -Name seclogon -StartupType Manual # it starts programs as another user
& net.exe user $SecondUser $SecondPassword /add /y | Out-Null
if ($LASTEXITCODE -ne 0) { Fail 'Could not make the second Windows user.' }
$SecondSid = Get-Sid "$env:COMPUTERNAME\$SecondUser"

$null = New-Item -ItemType Directory -Path $Shared
# The exit code says what the user can do with the data folder.
Set-Content -LiteralPath (Join-Path $Shared 'look.cmd') -Encoding Ascii -Value @'
@echo off
set "FOLDER=%ProgramData%\OSNotepad"
set "OTHER=%ProgramFiles%\OSNotepad\recover-admin.cmd"
type "%OTHER%" >nul 2>&1 || exit 9
dir /b "%FOLDER%" >nul 2>&1 && exit 1
type "%FOLDER%\notepad.db" >nul 2>&1 && exit 2
type "%FOLDER%\secret_key_base" >nul 2>&1 && exit 3
copy /y "%OTHER%" "%FOLDER%\copy.txt" >nul 2>&1 && exit 4
exit 0
'@
# cmd.exe waits here until the window is closed.
Set-Content -LiteralPath (Join-Path $Shared 'window.cmd') -Encoding Ascii -Value @"
@echo off
set WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS=--remote-debugging-port=$DebugPort
"%ProgramFiles%\OSNotepad\osnotepad.exe"
"@

$access = Get-SecondUsersAccess
Check ($access -eq 0) "this user cannot list, read or write the data folder (answer $access)"

Start-OSNotepad $AsSecondUser
$SecondHome = (Get-CimInstance Win32_UserProfile -Filter "SID='$SecondSid'").LocalPath
$chosen = Join-Path $SecondHome 'Documents\USB stick'
$null = New-Item -ItemType Directory -Path $chosen -Force
& node (Join-Path $Root 'scripts\test-window.mjs') $DebugPort $chosen
if ($LASTEXITCODE -ne 0) { Fail 'OSNotepad does not work for the second Windows user.' }
foreach ($file in Get-ChildItem -LiteralPath $chosen -Force) {
  $owner = (Get-Acl -LiteralPath $file.FullName).GetOwner([Security.Principal.SecurityIdentifier]).Value
  Check ($owner -eq $SecondSid) "'$($file.Name)' belongs to this user"
}
$backups = @(Get-ChildItem -LiteralPath $chosen -Filter '*.npbak')
Check ($backups.Count -eq 1) "there is one backup in this user's own folder"
Close-OSNotepad
Assert-Closed

# --- 5. A data folder that everybody could open -------------------------------
Step "Installing over a data folder that every Windows user can open"
& $ServiceProgram stop
if ($LASTEXITCODE -ne 0) { Fail 'The service could not be stopped.' }
& icacls.exe $Data /grant '*S-1-5-32-545:(OI)(CI)M' /T /Q | Out-Null
if ($LASTEXITCODE -ne 0) { Fail 'The data folder could not be opened for this test.' }
Check ((Get-SecondUsersAccess) -eq 1) 'the second user can open it now'
$databaseId = Get-FileId $Database
$secretHash = (Get-FileHash -LiteralPath $Secret).Hash
Invoke-Setup $Installer
Check ((Get-FileId $Database) -eq $databaseId) 'the notes database was kept'
Check ((Get-FileHash -LiteralPath $Secret).Hash -ne $secretHash) "the app has a new secret"
Assert-Service
Assert-Closed
$access = Get-SecondUsersAccess
Check ($access -eq 0) "the second user cannot open it any more (answer $access)"

# --- 6. Uninstalling while it is open -----------------------------------------
Step "Starting it for both users, with one more backend that has no window"
Start-OSNotepad $AsSecondUser
Start-OSNotepad $AsThisUser

$env:RELEASE_DISTRIBUTION = 'none'
$env:RELEASE_TMP = $env:TEMP
$before = @(Get-Backends).Count
Start-Process -FilePath (Join-Path $Program 'rel\bin\notepad.bat') -ArgumentList 'eval "Process.sleep(:infinity)"' -WindowStyle Hidden
Check (Wait-Until 60 { @(Get-Backends).Count -gt $before }) 'a backend without a window is running'

# An Erlang program that is not OSNotepad's. The uninstaller must leave it alone.
$other = Start-Process -FilePath (Get-Command erl.exe).Source -ArgumentList '-noshell -eval "timer:sleep(infinity)."' -WindowStyle Hidden -PassThru
Start-Sleep -Seconds 3
Check (-not $other.HasExited) "another app's Erlang program is running"

Step "Uninstalling while it is open"
$UserFolders = $UserData, (Join-Path $SecondHome 'AppData\Local\OSNotepad')
foreach ($folder in $UserFolders) { Check (Test-Path -LiteralPath $folder) "'$folder' is there" }
Invoke-Setup (Join-Path $Program 'uninstall.exe')
# The uninstaller goes on in a copy of itself in the temp folder.
$null = Wait-Until 120 {
  -not (Test-Path -LiteralPath $Program) -and -not (Test-Path -LiteralPath $Data) -and
  @($UserFolders | Where-Object { Test-Path -LiteralPath $_ }).Count -eq 0 -and @(Get-AppsEntry).Count -eq 0
}
Check (@(Get-Running).Count -eq 0) 'no OSNotepad program is running'
Check (-not (Test-Path -LiteralPath $Program)) 'the program folder is gone'
Check (-not (Test-Path -LiteralPath $Data)) 'the data folder is gone'
foreach ($folder in $UserFolders) { Check (-not (Test-Path -LiteralPath $folder)) "'$folder' is gone" }
Check ($null -eq (Get-OSNotepadService)) 'the background service is gone'
Check (@(Get-Shortcuts).Count -eq 0) 'the shortcuts are gone'
Check (@(Get-AppsEntry).Count -eq 0) 'it is no longer listed in Settings > Apps'
Check (-not $other.HasExited) "the other app's Erlang program is still running"
Stop-Process -Id $other.Id -Force
Check (Test-Path -LiteralPath $backups[0].FullName) "the backup in the second user's own folder is still there"
# Windows makes this folder for the service's account. It has nothing of OSNotepad in it.
if (Get-CimInstance Win32_UserProfile -Filter "SID='$ServiceSid'") {
  Write-Host "::warning::The folder that Windows made for the service's account is still there."
}

Write-Host ""
Write-Host "Installing, updating and uninstalling work while OSNotepad is open, and only OSNotepad can open its data." -ForegroundColor Green
