@echo off
rem claude-ferry lock hooks (start / end); idle unless the lock is on (vault.ps1 config -Lock on).
if not exist "%USERPROFILE%\.claude\claude-ferry-lock.on" exit /b 0
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0lock.ps1" %1
exit /b 0
