@echo off
rem OSNotepad Logs: shows OSNotepad's log of warnings and errors. The log is
rem encrypted: this asks for the username and password of an OSNotepad Admin.
rem
rem Opened from the Start menu (OSNotepad Logs). From a Command Prompt that was
rem opened as administrator, "logs.cmd --all > file.txt" saves the whole log.
setlocal

net session >nul 2>&1
if errorlevel 1 goto elevate

cd /d "%TEMP%"
set "RELEASE_DISTRIBUTION=none"
set "RELEASE_TMP=%TEMP%"
set "OSN_ARGS="
if "%~1"=="--all" set "OSN_ARGS=--all"

rem PowerShell reads the two from the keyboard, without showing the password, and
rem passes them on through the pipe, so that no list of running programs shows them.
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$e = [Console]::Error; function Read-Line($ask, $show) { $e.Write($ask); $t = New-Object Text.StringBuilder; while ($true) { $k = [Console]::ReadKey($true); if ($k.Key -eq 'Enter') { break } elseif ($k.Key -eq 'Backspace') { if ($t.Length -gt 0) { [void]$t.Remove($t.Length - 1, 1); if ($show) { $e.Write([string][char]8 + ' ' + [char]8) } } } elseif (-not [char]::IsControl($k.KeyChar)) { [void]$t.Append($k.KeyChar); if ($show) { $e.Write($k.KeyChar) } } }; $e.WriteLine(); [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($t.ToString())) }; $u = Read-Line 'OSNotepad Admin username: ' $true; $p = Read-Line 'Password: ' $false; [Console]::Out.WriteLine('osnotepad-login:' + $u + ':' + $p)" | call "%~dp0rel\bin\notepad.bat" eval "Notepad.Release.logs(System.argv())" %OSN_ARGS%
set "code=%errorlevel%"
if not "%OSN_ARGS%"=="" exit /b %code%
echo.
pause
exit /b %code%

:elevate
rem Ask Windows for administrator rights (the UAC prompt) and start again.
set "LOGS_CMD=%~f0"
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "try { Start-Process -FilePath $env:LOGS_CMD -Verb RunAs -ErrorAction Stop } catch { exit 1 }"
if errorlevel 1 (
  echo OSNotepad Logs needs administrator rights. Nothing was opened.
  pause
  exit /b 1
)
exit /b 0
