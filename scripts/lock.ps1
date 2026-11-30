<#
claude-ferry lock: one window per session on this PC.
  start  (SessionStart)     take the lock, or warn when another window holds it
  prompt (UserPromptSubmit) refuse prompts in a window that does not hold the lock
  end    (SessionEnd)       release the lock
Output goes to the user only (systemMessage / block reason), never to the model.
A prompt of exactly "ferry takeover" moves the lock to the window that sent it; "ferry save" is passed to vault.ps1.
Idle unless the lock is on (vault.ps1 config -Lock on); prompt.cmd and lock.cmd check that first.
#>
param([string]$Mode)
$ErrorActionPreference = 'SilentlyContinue'

$raw = [Console]::In.ReadToEnd()
try { $in = $raw | ConvertFrom-Json } catch { exit 0 }
$sid = [string]$in.session_id
if ($sid -notmatch '^[0-9a-f-]{36}$') { exit 0 }

$dir = Join-Path $env:TEMP 'claude-ferry-locks'
$file = Join-Path $dir $sid

# The Claude Code process that ran this hook (hook shell -> cmd/bash -> claude.exe).
function Get-OwnerPid {
    if ($env:CLAUDE_PID -match '^\d+$') { return [int]$env:CLAUDE_PID }
    $p = $PID
    for ($i = 0; $i -lt 5; $i++) {
        $c = Get-CimInstance Win32_Process -Filter "ProcessId=$p" -Property Name, ParentProcessId
        if (-not $c) { return $null }
        if ($c.Name -eq 'claude.exe') { return [int]$p }
        $p = $c.ParentProcessId
    }
    return $null
}

function Test-Alive([int]$id) {
    $p = Get-Process -Id $id
    return [bool]($p -and $p.ProcessName -eq 'claude')
}

function Out-Json($obj) { [Console]::Out.Write(($obj | ConvertTo-Json -Compress)) }

$me = Get-OwnerPid
if (-not $me) { exit 0 }
$holder = $null
if (Test-Path -LiteralPath $file) { $holder = [int]([IO.File]::ReadAllText($file).Trim()) }
$other = $holder -and $holder -ne $me -and (Test-Alive $holder)

function Set-Lock { [void](New-Item -ItemType Directory -Force $dir); [IO.File]::WriteAllText($file, [string]$me) }

switch ($Mode) {
    'start' {
        if ($other) {
            Out-Json @{ systemMessage = "claude-ferry: this session is already open in another window (process $holder). Prompts here are refused so the conversation does not split. Close the other window, open a copy instead (claude --resume <id> --fork-session), or send 'ferry takeover' to move the lock here." }
        } else { Set-Lock }
    }
    'prompt' {
        $text = ([string]$in.prompt).Trim()
        if ($text -eq 'ferry save') {
            # Saving is safe from any window; hand the prompt to vault.ps1.
            $raw | powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'vault.ps1') hooksave
        } elseif ($text -eq 'ferry takeover') {
            Set-Lock
            Out-Json @{ decision = 'block'; reason = 'claude-ferry: this window now holds the session. Do not keep typing in the other window. Send your message again.' }
        } elseif ($other) {
            Out-Json @{ decision = 'block'; reason = "claude-ferry: this session is open in another window (process $holder), so this prompt was not sent. Close that window, or send 'ferry takeover' to use this one." }
        } elseif ($holder -ne $me) { Set-Lock }
    }
    'end' {
        if ($holder -eq $me) { Remove-Item -LiteralPath $file -Force }
    }
}
exit 0
