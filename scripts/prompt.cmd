@echo off
rem claude-ferry UserPromptSubmit hook. Starts PowerShell only when needed:
rem the lock is on, or the prompt contains "ferry save". Everything else passes in a few ms.
setlocal
if exist "%USERPROFILE%\.claude\claude-ferry-lock.on" (
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0lock.ps1" prompt
  exit /b 0
)
set "F=%TEMP%\claude-ferry-prompt-%RANDOM%%RANDOM%.json"
findstr /l /c:"ferry save" > "%F%" 2>nul
for %%A in ("%F%") do if %%~zA GTR 0 powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0vault.ps1" hooksave < "%F%"
del "%F%" >nul 2>&1
exit /b 0
