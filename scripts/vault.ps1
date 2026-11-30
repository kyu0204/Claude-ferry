<#
claude-ferry: back up Claude Code sessions to a folder (for example a Google Drive
synced folder), list them, restore chosen ones on another PC with a different folder
layout, open them with `claude --resume`, or turn one into a readable digest.

Commands:
  config  [-VaultDir <path>] [-Lock on|off]      show or set the vault folder; turn the one-window-per-session lock on or off
  backup  [-All] [-Id <id>]                      copy sessions into the vault (changed files only)
  hook                                           SessionEnd hook entry (reads hook JSON on stdin)
  list    [-Source vault|local|<path>] [-Filter <text>] [-Id <prefix>]
  restore [-Source ...] [-Id ...] [-ProjectPath <path> | -PathMap @{old=new}] [-WithMemory] [-Force]
  open    -Id <prefix> [-Fork] [-PrintOnly]      open the session in a new terminal with claude --resume
  digest  -Id <prefix> [-Source ...] [-New]       write a readable transcript digest, print its path (-New: only turns this conversation has not loaded yet)
  link    -Current | -Id <prefix>                link a session to its git state (snapshot kept in the vault)
  unlink  -Id <prefix>                           stop linking a session (removes its snapshot)
  links                                          list linked sessions
  check   -Id <prefix> [-ProjectPath <path>] [-Pull] [-NoFetch]
                                                 compare this PC's clone with the session's last git state
  sync    -Id <prefix,...> | -All [-ProjectPath <path>] [-Prefer local|vault] [-Force]
                                                 bring a session's transcript up to date both ways (this PC <-> vault)
  save    -Id <prefix,...> | -All                back up the conversation and git push the linked repository (what "ferry save" does)
  hookstart                                      SessionStart hook: update linked sessions, warn when this copy or clone is stale
  hookstop                                       Stop hook: back up the running session at most every 5 minutes

Transcripts only grow, so two copies are compared line by line: the longer one wins when the
shorter is its prefix; when both added lines, nothing is overwritten (a conflict copy is kept and
`sync -Prefer` picks the winner).
#>
param(
    [Parameter(Position = 0, Mandatory = $true)]
    [ValidateSet('config', 'backup', 'hook', 'list', 'restore', 'open', 'digest', 'link', 'unlink', 'links', 'check', 'sync', 'hookstart', 'hookstop', 'hooksave', 'save')][string]$Command,
    [string]$Source = 'vault',
    [string[]]$Id,
    [string]$Filter,
    [string]$ProjectPath,
    [hashtable]$PathMap,
    [string]$VaultDir,
    [switch]$All,
    [switch]$WithMemory,
    [switch]$Force,
    [switch]$Fork,
    [switch]$PrintOnly,
    [switch]$Current,
    [switch]$Pull,
    [switch]$NoFetch,
    [string]$Group,
    [string]$Repo,
    [switch]$NoRepo,
    [switch]$New,
    [ValidateSet('on', 'off')][string]$Lock,
    [ValidateSet('local', 'vault')][string]$Prefer,
    [string[]]$SearchRoot,
    [int]$Limit = 30,
    [string]$ClaudeHome = (Join-Path $env:USERPROFILE '.claude')
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
$Utf8 = New-Object Text.UTF8Encoding($false)
$ProjectsDir = Join-Path $ClaudeHome 'projects'
$ConfigFile = Join-Path $ClaudeHome 'claude-ferry.json'
# Settings written before the rename from session-vault carry over once.
foreach ($pair in @(@('session-vault.json', 'claude-ferry.json'), @('session-vault-state.json', 'claude-ferry-state.json'))) {
    $oldName = Join-Path $ClaudeHome $pair[0]; $newName = Join-Path $ClaudeHome $pair[1]
    if ((Test-Path $oldName) -and -not (Test-Path $newName)) { try { Move-Item -LiteralPath $oldName -Destination $newName } catch {} }
}
$GuidPattern = '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

# ---------- config ----------

function Get-Config {
    if (Test-Path $ConfigFile) { try { return ([IO.File]::ReadAllText($ConfigFile, $Utf8) | ConvertFrom-Json) } catch {} }
    return [pscustomobject]@{}
}

function Get-VaultDir {
    if ($env:CLAUDE_FERRY_DIR) { return $env:CLAUDE_FERRY_DIR }
    if ($env:SESSION_VAULT_DIR) { return $env:SESSION_VAULT_DIR }
    $c = Get-Config
    if ($c.vaultDir) { return [string]$c.vaultDir }
    return $null
}

function Get-SearchRoots {
    # Folders searched (two levels deep) for a clone of a linked session's repository.
    $c = Get-Config
    $r = @($c.searchRoots | Where-Object { $_ })
    $r += @($env:USERPROFILE, (Join-Path $env:USERPROFILE 'Documents'), (Join-Path $env:USERPROFILE 'source\repos'))
    return @($r | Where-Object { Test-Path $_ } | Select-Object -Unique)
}

function Resolve-Source([string]$s) {
    if ($s -eq 'local') { return $ClaudeHome }
    if ($s -eq 'vault') {
        $v = Get-VaultDir
        if (-not $v) { throw "Vault folder not set. Run: vault.ps1 config -VaultDir <folder>" }
        return $v
    }
    return $s
}

# ---------- helpers ----------

function ConvertTo-ProjectDirName([string]$path) {
    # Claude Code names a project's folder after its path with every non-alphanumeric character as '-'.
    $name = [regex]::Replace($path.TrimEnd('\', '/'), '[^a-zA-Z0-9]', '-')
    if ($name.Length -gt 200) { Write-Warning "Project path is very long ($($name.Length) chars); Claude Code may name its folder differently." }
    return $name
}
function ConvertTo-JsonString([string]$s) { return $s.Replace('\', '\\').Replace('"', '\"') }
function ConvertFrom-JsonString([string]$s) { try { return ('"' + $s + '"' | ConvertFrom-Json) } catch { return $s.Replace('\"', '"').Replace('\\', '\') } }

function Read-Head([string]$path, [int]$bytes) {
    $fs = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
    try { $buf = New-Object byte[] ([Math]::Min($bytes, $fs.Length)); [void]$fs.Read($buf, 0, $buf.Length); return $Utf8.GetString($buf) } finally { $fs.Close() }
}

function Get-DesktopTitles {
    # The desktop app keeps a title per session in its own metadata; read them when present.
    $map = @{}
    $roots = @(Get-ChildItem "$env:LOCALAPPDATA\Claude-Data\*\claude-code-sessions", "$env:APPDATA\Claude\claude-code-sessions" -Directory -ErrorAction SilentlyContinue)
    foreach ($r in $roots) {
        foreach ($f in Get-ChildItem $r.FullName -Recurse -File -Filter 'local_*.json' -ErrorAction SilentlyContinue) {
            $head = Read-Head $f.FullName 16384
            $cli = [regex]::Match($head, '"cliSessionId":"([0-9a-f-]{36})"')
            $t = [regex]::Match($head, '"title":"((?:[^"\\]|\\.)*)"')
            if ($cli.Success -and $t.Success) { $map[$cli.Groups[1].Value] = ConvertFrom-JsonString $t.Groups[1].Value }
        }
    }
    return $map
}

function Get-VaultTitles([string]$root) {
    $map = @{}
    $f = Join-Path $root 'titles.json'
    if (Test-Path $f) {
        try { $o = [IO.File]::ReadAllText($f, $Utf8) | ConvertFrom-Json; foreach ($p in $o.PSObject.Properties) { $map[$p.Name] = [string]$p.Value } } catch {}
    }
    return $map
}

function Open-Lines([string]$path) {
    $fs = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
    return New-Object IO.StreamReader($fs, $Utf8)
}

function Get-SessionInfo([IO.FileInfo]$file, [hashtable]$titles) {
    $cwd = $null; $first = $null; $n = 0
    $reader = Open-Lines $file.FullName
    try {
        while ($null -ne ($line = $reader.ReadLine()) -and $n -lt 400) {
            $n++
            if (-not $cwd) {
                $m = [regex]::Match($line, '"cwd":"((?:[^"\\]|\\.)*)"')
                if ($m.Success) { $cwd = ConvertFrom-JsonString $m.Groups[1].Value }
            }
            if (-not $first -and $line.Contains('"type":"user"') -and $line.Contains('"role":"user","content":"')) {
                try {
                    $c = [string]($line | ConvertFrom-Json).message.content
                    if ($c -and -not $c.TrimStart().StartsWith('<')) { $first = ($c -replace '\s+', ' ').Trim() }
                } catch {}
            }
            if ($cwd -and $first) { break }
        }
    } finally { $reader.Close() }
    if ($first -and $first.Length -gt 50) { $first = $first.Substring(0, 50) + '...' }
    $title = $titles[$file.BaseName]
    [pscustomobject]@{
        Id     = $file.BaseName
        Date   = $file.LastWriteTime
        SizeKB = [int]($file.Length / 1KB)
        Title  = $(if ($title) { $title } else { $first })
        Cwd    = $cwd
        File   = $file
    }
}

function Get-Sessions([string]$root) {
    if (-not (Test-Path $root)) { throw "Source not found: $root" }
    $titles = Get-VaultTitles $root
    if ($root -eq $ClaudeHome) { $titles = Get-DesktopTitles }
    $files = Get-ChildItem -Path $root -Recurse -File -Filter *.jsonl -ErrorAction SilentlyContinue |
        Where-Object { $_.BaseName -match $GuidPattern -and $_.Directory.Name -ne 'subagents' }
    if ($Id) { $files = $files | Where-Object { $b = $_.BaseName; @($Id | Where-Object { $b.StartsWith($_) }).Count -gt 0 } }
    $list = foreach ($f in $files) { Get-SessionInfo $f $titles }
    if ($Filter) { $list = $list | Where-Object { "$($_.Cwd) $($_.Title)" -like "*$Filter*" } }
    return @($list | Sort-Object Date -Descending)
}

function Get-OneSession([string]$root) {
    if (-not $Id) { throw "Pass -Id <session id or prefix>." }
    $s = @(Get-Sessions $root)
    if ($s.Count -eq 0) { throw "No session matching '$($Id -join ',')' in $root" }
    if ($s.Count -gt 1) { throw "Id prefix matches $($s.Count) sessions; use a longer prefix." }
    return $s[0]
}

# ---------- backup ----------

function Copy-IfChanged([string]$from, [string]$to) {
    if (Test-Path $to) {
        $a = Get-Item $from; $b = Get-Item $to
        if ($a.Length -eq $b.Length -and $a.LastWriteTimeUtc -le $b.LastWriteTimeUtc) { return $false }
    }
    New-Item -ItemType Directory -Force -Path (Split-Path $to) | Out-Null
    Copy-Item $from $to -Force
    return $true
}

# Transcript versions. Each line gets a key (its "uuid", or a hash of the line without "cwd" values,
# so copies restored under another folder still compare equal). <vault>\heads\<id>.json records the
# vault copy's location, line count and last key, so a push does not have to read the vault copy.

function Get-LineKey([string]$line) {
    $m = [regex]::Match($line, '"uuid":"([0-9a-f-]{36})"')
    if ($m.Success) { return $m.Groups[1].Value }
    if (-not $script:Md5) { $script:Md5 = [Security.Cryptography.MD5]::Create() }
    $norm = [regex]::Replace($line, '"(cwd|relocatedCwd)":"(?:[^"\\]|\\.)*"', '')
    return [BitConverter]::ToString($script:Md5.ComputeHash($Utf8.GetBytes($norm))).Replace('-', '')
}

function Get-Keys([string]$path) {
    $keys = New-Object Collections.Generic.List[string]
    $r = Open-Lines $path
    try { while ($null -ne ($l = $r.ReadLine())) { if ($l.Trim()) { $keys.Add((Get-LineKey $l)) } } } finally { $r.Close() }
    return , $keys
}

function Get-VaultIndex([string]$vault) {
    if (-not $script:VaultIndex) {
        $script:VaultIndex = @{}
        foreach ($f in Get-ChildItem (Join-Path $vault 'projects') -Recurse -File -Filter *.jsonl -ErrorAction SilentlyContinue) {
            if ($f.BaseName -match $GuidPattern -and $f.Directory.Name -ne 'subagents' -and -not $script:VaultIndex.ContainsKey($f.BaseName)) { $script:VaultIndex[$f.BaseName] = $f.FullName }
        }
    }
    return $script:VaultIndex
}

function Save-VaultHead([string]$vault, [string]$id, [string]$fullPath, $keys, [string]$pc) {
    $dir = Join-Path $vault 'heads'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $o = [pscustomobject]@{
        sessionId = $id
        rel       = $fullPath.Substring($vault.TrimEnd('\').Length + 1)
        lines     = $keys.Count
        lastKey   = $(if ($keys.Count) { $keys[$keys.Count - 1] } else { '' })
        pc        = $pc
        at        = (Get-Date).ToString('o')
    }
    [IO.File]::WriteAllText((Join-Path $dir ($id + '.json')), ($o | ConvertTo-Json), $Utf8)
    return $o
}

function Read-VaultHead([string]$vault, [string]$id) {
    $f = Join-Path (Join-Path $vault 'heads') ($id + '.json')
    if (Test-Path $f) {
        try { $h = Read-Link $f; if ($h.rel -and (Test-Path (Join-Path $vault $h.rel))) { return $h } } catch {}
    }
    $idx = Get-VaultIndex $vault
    if (-not $idx.ContainsKey($id)) { return $null }
    return (Save-VaultHead $vault $id $idx[$id] (Get-Keys $idx[$id]) '')
}

function Compare-WithVault($localKeys, $head, [string]$vault) {
    # same | local-only | local-ahead | vault-ahead | diverged
    if (-not $head) { return 'local-only' }
    $n = $localKeys.Count; $m = [int]$head.lines
    if ($m -eq 0) { if ($n -eq 0) { return 'same' } return 'local-ahead' }
    if ($n -ge $m -and $localKeys[$m - 1] -eq $head.lastKey) { if ($n -eq $m) { return 'same' } return 'local-ahead' }
    if ($n -lt $m) {
        if ($n -eq 0) { return 'vault-ahead' }
        $vk = Get-Keys (Join-Path $vault $head.rel)
        if ($vk.Count -ge $n -and $vk[$n - 1] -eq $localKeys[$n - 1]) { return 'vault-ahead' }
    }
    return 'diverged'
}

function Save-Conflict([string]$vault, [string]$path, [string]$id, [string]$label) {
    $dir = Join-Path $vault 'conflicts'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $len = (Get-Item $path).Length
    $same = Get-ChildItem $dir -Filter "$id.$label.*.jsonl" -File -ErrorAction SilentlyContinue | Where-Object { $_.Length -eq $len }
    if ($same) { return $same[0].FullName }
    $out = Join-Path $dir ("{0}.{1}.{2}.jsonl" -f $id, $label, (Get-Date).ToString('yyyyMMdd-HHmmss'))
    Copy-Item $path $out
    return $out
}

function Backup-Transcript([string]$transcript, [string]$vault, [hashtable]$titles, [bool]$forcePush = $false) {
    # Push this PC's copy unless the vault copy has lines this one lacks. Returns the comparison status.
    $file = Get-Item $transcript
    $id = $file.BaseName
    $head = Read-VaultHead $vault $id
    $keys = Get-Keys $file.FullName
    $status = Compare-WithVault $keys $head $vault
    $dest = if ($head) { Join-Path $vault $head.rel } else { Join-Path (Join-Path (Join-Path $vault 'projects') $file.Directory.Name) $file.Name }
    $destDir = Split-Path $dest
    if ($forcePush -and $status -in 'vault-ahead', 'diverged') {
        $null = Save-Conflict $vault $dest $id 'vault'
        $status = 'local-ahead'
    }
    if ($status -in 'local-only', 'local-ahead') {
        New-Item -ItemType Directory -Force -Path $destDir | Out-Null
        Copy-Item $file.FullName $dest -Force
        $null = Save-VaultHead $vault $id $dest $keys $env:COMPUTERNAME
        if ($script:VaultIndex) { $script:VaultIndex[$id] = $dest }
    }
    if ($status -eq 'diverged') { $null = Save-Conflict $vault $file.FullName $id $env:COMPUTERNAME }
    if ($status -ne 'diverged') {
        $side = Join-Path $file.DirectoryName $file.BaseName
        if (Test-Path $side -PathType Container) {
            foreach ($f in Get-ChildItem $side -Recurse -File) {
                $null = Copy-IfChanged $f.FullName (Join-Path $destDir ($f.FullName.Substring($file.DirectoryName.Length + 1)))
            }
        }
    }
    $mem = Join-Path $file.DirectoryName 'memory'
    if (Test-Path $mem) {
        $memDest = Join-Path (Join-Path $vault 'projects') $file.Directory.Name
        foreach ($f in Get-ChildItem $mem -Recurse -File) {
            $null = Copy-IfChanged $f.FullName (Join-Path $memDest ($f.FullName.Substring($file.DirectoryName.Length + 1)))
        }
    }
    if ($titles.ContainsKey($id)) { $script:VaultTitles[$id] = $titles[$id] }
    return $status
}

function Save-VaultTitles([string]$vault) {
    $o = New-Object PSObject
    foreach ($k in $script:VaultTitles.Keys) { $o | Add-Member -NotePropertyName $k -NotePropertyValue $script:VaultTitles[$k] }
    [IO.File]::WriteAllText((Join-Path $vault 'titles.json'), ($o | ConvertTo-Json), $Utf8)
}

function Invoke-Backup([string[]]$transcripts, [bool]$forcePush = $false) {
    # Returns a hashtable: status -> list of session ids.
    $vault = Get-VaultDir
    if (-not $vault) { throw "Vault folder not set. Run: vault.ps1 config -VaultDir <folder>" }
    New-Item -ItemType Directory -Force -Path $vault | Out-Null
    $script:VaultTitles = Get-VaultTitles $vault
    $titles = Get-DesktopTitles
    $res = @{}
    foreach ($t in $transcripts) {
        $st = Backup-Transcript $t $vault $titles $forcePush
        if (-not $res.ContainsKey($st)) { $res[$st] = New-Object Collections.Generic.List[string] }
        $res[$st].Add([IO.Path]::GetFileNameWithoutExtension($t))
    }
    Save-VaultTitles $vault
    return $res
}

# ---------- restore ----------

function Resolve-NewRoot([string]$old) {
    # Returns @(oldRoot, newRoot) to rewrite, or $null to keep the path.
    if ($ProjectPath) { return @($old, $ProjectPath.TrimEnd('\')) }
    if ($PathMap -and $old) {
        foreach ($k in ($PathMap.Keys | Sort-Object Length -Descending)) {
            $kk = $k.TrimEnd('\')
            if ($old -eq $kk -or $old.StartsWith($kk + '\', [StringComparison]::OrdinalIgnoreCase)) { return @($kk, ([string]$PathMap[$k]).TrimEnd('\')) }
        }
    }
    return $null
}

function Restore-Session($s, [hashtable]$titles) {
    if (-not $s.Cwd -and -not $ProjectPath) { Write-Warning "$($s.Id): no project path recorded; pass -ProjectPath. Skipped."; return }
    $map = Resolve-NewRoot $s.Cwd
    $newCwd = $s.Cwd
    if ($map) { $newCwd = $map[1] + $s.Cwd.Substring($map[0].Length) }
    if ($ProjectPath) { $newCwd = $ProjectPath.TrimEnd('\') }
    $targetDir = Join-Path $ProjectsDir (ConvertTo-ProjectDirName $newCwd)
    $target = Join-Path $targetDir ($s.Id + '.jsonl')
    if ((Test-Path $target) -and -not $Force) { Write-Warning "$($s.Id): already in $targetDir (use -Force to overwrite). Skipped."; return }
    New-Item -ItemType Directory -Force -Path $targetDir | Out-Null

    $text = [IO.File]::ReadAllText($s.File.FullName, $Utf8)
    if ($map -and $map[0] -and $map[0] -ne $map[1]) {
        # Rewrite every "cwd" under the old root (sub-folders included) to the new root.
        $pattern = '"cwd":"' + [regex]::Escape((ConvertTo-JsonString $map[0])) + '(?=["\\])'
        $replacement = '"cwd":"' + (ConvertTo-JsonString $map[1])
        $text = [regex]::Replace($text, $pattern, { param($m) $replacement }, 'IgnoreCase')
    }
    [IO.File]::WriteAllText($target, $text, $Utf8)

    $side = Join-Path $s.File.DirectoryName $s.Id
    if (Test-Path $side -PathType Container) { Copy-Item $side -Destination $targetDir -Recurse -Force }
    if ($WithMemory) {
        $mem = Join-Path $s.File.DirectoryName 'memory'
        if ((Test-Path $mem) -and -not (Test-Path (Join-Path $targetDir 'memory'))) { Copy-Item $mem -Destination $targetDir -Recurse }
    }
    if (-not (Test-Path $newCwd)) { Write-Warning "$($s.Id.Substring(0,8)): folder $newCwd does not exist yet; create or clone it before resuming." }
    Write-Output ("restored {0}  {1}  ->  {2}" -f $s.Id.Substring(0, 8), $s.Title, $newCwd)
}

# ---------- open ----------

function Find-ClaudeExe {
    $c = Get-Command claude -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $cands = @(Get-ChildItem "$env:LOCALAPPDATA\Claude-Data\*\claude-code\*\*\claude.exe", "$env:USERPROFILE\.local\bin\claude.exe" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending)
    if ($cands.Count) { return $cands[0].FullName }
    return $null
}

# ---------- digest ----------

function Get-Short($v, [int]$max) {
    $s = [string]$v
    $s = ($s -replace '\s+', ' ').Trim()
    if ($s.Length -gt $max) { $s = $s.Substring(0, $max) + '...' }
    return $s
}

function Get-ToolLine($block) {
    $inp = $block.input
    $keys = 'description', 'command', 'file_path', 'path', 'pattern', 'url', 'query', 'prompt'
    $parts = foreach ($k in $keys) { if ($inp -and $inp.PSObject.Properties[$k]) { "${k}: " + (Get-Short $inp.$k 140) } }
    return "- tool **$($block.name)** " + (($parts | Select-Object -First 2) -join ' | ')
}

# What each conversation already loaded with digest -New: { "<current session id>": { "<loaded session id>": { lines, key, at } } }
$LoadedFile = Join-Path $ClaudeHome 'claude-ferry-loaded.json'

function Get-LoadedMark([string]$srcId) {
    $cur = $env:CLAUDE_CODE_SESSION_ID
    if (-not $New -or -not $cur -or -not (Test-Path $LoadedFile)) { return $null }
    try { $all = [IO.File]::ReadAllText($LoadedFile, $Utf8) | ConvertFrom-Json } catch { return $null }
    $c = $all.PSObject.Properties[$cur]; if (-not $c) { return $null }
    $m = $c.Value.PSObject.Properties[$srcId]; if ($m) { return $m.Value }
    return $null
}

function Save-LoadedMark([string]$srcId, [int]$lines, [string]$key) {
    $cur = $env:CLAUDE_CODE_SESSION_ID
    if (-not $New -or -not $cur -or $lines -le 0) { return }
    $all = [pscustomobject]@{}
    if (Test-Path $LoadedFile) { try { $all = [IO.File]::ReadAllText($LoadedFile, $Utf8) | ConvertFrom-Json } catch {} }
    if (-not $all.PSObject.Properties[$cur]) { $all | Add-Member -NotePropertyName $cur -NotePropertyValue ([pscustomobject]@{}) }
    $mark = [pscustomobject]@{ lines = $lines; key = $key; at = (Get-Date).ToString('o') }
    $all.$cur | Add-Member -NotePropertyName $srcId -NotePropertyValue $mark -Force
    [IO.File]::WriteAllText($LoadedFile, ($all | ConvertTo-Json -Depth 5), $Utf8)
}

function Write-Digest($s) {
    $outDir = Join-Path $env:TEMP 'claude-ferry'
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    $out = Join-Path $outDir ($s.Id + '.md')
    # With -New, skip what this conversation already loaded, when that part is unchanged.
    $mark = Get-LoadedMark $s.Id
    $skip = 0
    if ($mark -and [int]$mark.lines -gt 0) {
        $r = Open-Lines $s.File.FullName
        try { $n = 0; $last = $null; while ($n -lt [int]$mark.lines -and $null -ne ($l = $r.ReadLine())) { $n++; $last = $l } } finally { $r.Close() }
        if ($n -eq [int]$mark.lines -and $last -and (Get-LineKey $last) -eq [string]$mark.key) { $skip = $n }
    }
    $sb = New-Object Text.StringBuilder
    [void]$sb.AppendLine("# Session $($s.Id)")
    [void]$sb.AppendLine("Title: $($s.Title)")
    [void]$sb.AppendLine("Project: $($s.Cwd)")
    [void]$sb.AppendLine("Last activity: $($s.Date.ToString('yyyy-MM-dd HH:mm'))")
    [void]$sb.AppendLine("Original file: $($s.File.FullName)")
    if ($skip) { [void]$sb.AppendLine("Only the turns after the part this conversation loaded on $($mark.at) (transcript line $skip).") }
    [void]$sb.AppendLine('')
    $turns = 0
    $lineNo = 0; $lastLine = $null
    $reader = Open-Lines $s.File.FullName
    try {
        while ($null -ne ($line = $reader.ReadLine())) {
            $lineNo++; $lastLine = $line
            if ($lineNo -le $skip) { continue }
            if ($line.Length -gt 3MB) { continue }
            $isUser = $line.Contains('"type":"user"'); $isAsst = $line.Contains('"type":"assistant"')
            if (-not ($isUser -or $isAsst)) { continue }
            if ($line.Contains('"isSidechain":true')) { continue }
            if ($isUser -and $line.Contains('"tool_use_id"') -and -not $line.Contains('"isCompactSummary":true')) { continue }
            try { $o = $line | ConvertFrom-Json } catch { continue }
            $content = $o.message.content
            if ($o.type -eq 'user') {
                $text = if ($content -is [string]) { $content } else { (@($content | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text }) -join "`n") }
                if (-not $text) { continue }
                if ($o.isCompactSummary) { [void]$sb.AppendLine("## [Summary of earlier conversation]`n" + $text.Trim() + "`n"); continue }
                if ($o.isMeta) { continue }
                $t = $text.Trim()
                if ($t.StartsWith('<command-name>')) { $t = 'slash command: ' + (Get-Short ([regex]::Match($t, '<command-name>(.*?)</command-name>').Groups[1].Value + ' ' + [regex]::Match($t, '<command-args>(.*?)</command-args>', 'Singleline').Groups[1].Value) 300) }
                elseif ($t.StartsWith('<')) { continue }
                $t = [regex]::Replace($t, '<system-reminder>.*?</system-reminder>', '', 'Singleline').Trim()
                if (-not $t) { continue }
                if ($t.Length -gt 4000) { $t = $t.Substring(0, 4000) + ' ...[truncated]' }
                $turns++
                [void]$sb.AppendLine("## User`n$t`n")
            } else {
                foreach ($b in @($content)) {
                    if ($b.type -eq 'text' -and $b.text.Trim()) {
                        $t = $b.text.Trim(); if ($t.Length -gt 3000) { $t = $t.Substring(0, 3000) + ' ...[truncated]' }
                        [void]$sb.AppendLine("**Assistant:** $t`n")
                    } elseif ($b.type -eq 'tool_use') {
                        [void]$sb.AppendLine((Get-ToolLine $b))
                    }
                }
            }
        }
    } finally { $reader.Close() }
    if ($lastLine) { Save-LoadedMark $s.Id $lineNo (Get-LineKey $lastLine) }
    if ($skip -and $lineNo -eq $skip) { [void]$sb.AppendLine('No new turns since the last load.') }
    [IO.File]::WriteAllText($out, $sb.ToString(), $Utf8)
    Write-Output "digest: $out"
    Write-Output ("user turns: {0}  chars: {1}{2}" -f $turns, $sb.Length, $(if ($skip) { "  (new part only, after line $skip)" } else { '' }))
}

# ---------- git links ----------
# A linked session keeps a snapshot of its project's git state in <vault>\links\<id>.json
# (remote, branch, HEAD, whether HEAD is pushed, uncommitted files, commits the session made).
# Another PC compares its clone with that snapshot before resuming the session.

function Invoke-Git([string]$dir, [string[]]$gitArgs) {
    $ErrorActionPreference = 'Continue'
    $env:GIT_TERMINAL_PROMPT = '0'
    $out = & git -C $dir @gitArgs 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    if ($null -eq $out) { return '' }
    return $out
}

function Get-LinksDir {
    $v = Get-VaultDir
    if (-not $v) { throw "Vault folder not set. Run: vault.ps1 config -VaultDir <folder>" }
    return (Join-Path $v 'links')
}

function Read-Link([string]$path) { return ([IO.File]::ReadAllText($path, $Utf8) | ConvertFrom-Json) }

function Find-LinkFile([string]$prefix) {
    $dir = Get-LinksDir
    $m = @(Get-ChildItem $dir -Filter '*.json' -File -ErrorAction SilentlyContinue | Where-Object { $_.BaseName.StartsWith($prefix) })
    if ($m.Count -eq 0) { return $null }
    if ($m.Count -gt 1) { throw "Id prefix matches $($m.Count) linked sessions; use a longer prefix." }
    return $m[0]
}

function Get-CurrentSession {
    # The running session is the most recently written transcript of the current folder's project.
    $dir = Join-Path $ProjectsDir (ConvertTo-ProjectDirName (Get-Location).Path)
    $f = Get-ChildItem $dir -Filter *.jsonl -File -ErrorAction SilentlyContinue |
        Where-Object { $_.BaseName -match $GuidPattern } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $f) { throw "No session found for $((Get-Location).Path); pass -Id." }
    return (Get-SessionInfo $f (Get-DesktopTitles))
}

function Get-SessionCommits([string]$transcript, [string]$repo) {
    # Commits the session made: hashes printed by `git commit` ("[branch abc1234] subject"), plus
    # commits in the repo whose commit time falls inside a shell call that ran `git ... commit`
    # (catches `git commit -q`).
    $hashes = New-Object Collections.Generic.List[string]
    $starts = @{}; $windows = New-Object Collections.Generic.List[object]
    $reader = Open-Lines $transcript
    try {
        while ($null -ne ($line = $reader.ReadLine())) {
            if ($line.Contains('"isSidechain":true')) { continue }
            $ts = [regex]::Match($line, '"timestamp":"([^"]+)"')
            if ($line.Contains('"type":"tool_use"') -and $line -match '"name":"(Bash|PowerShell)"') {
                foreach ($m in [regex]::Matches($line, '"id":"(toolu_[^"]+)","name":"(?:Bash|PowerShell)","input":\{"command":"((?:[^"\\]|\\.)*)"')) {
                    if ($m.Groups[2].Value -match '\bgit\b[^|;&]*?\bcommit\b' -and $ts.Success) { $starts[$m.Groups[1].Value] = [datetime]$ts.Groups[1].Value }
                }
            }
            if (-not $line.Contains('"tool_use_id"')) { continue }
            foreach ($m in [regex]::Matches($line, '\[[\w./+-]+(?: \(root-commit\))? ([0-9a-f]{7,40})\] ')) {
                $h = $m.Groups[1].Value
                if (-not $hashes.Contains($h)) { $hashes.Add($h) }
            }
            if ($ts.Success) {
                foreach ($m in [regex]::Matches($line, '"tool_use_id":"(toolu_[^"]+)"')) {
                    $sid = $m.Groups[1].Value
                    if ($starts.ContainsKey($sid)) { $windows.Add(@($starts[$sid], [datetime]$ts.Groups[1].Value)); $starts.Remove($sid) }
                }
            }
        }
    } finally { $reader.Close() }
    foreach ($w in $windows) {
        $since = $w[0].ToUniversalTime().AddSeconds(-2).ToString('yyyy-MM-ddTHH:mm:ssZ')
        $until = $w[1].ToUniversalTime().AddSeconds(2).ToString('yyyy-MM-ddTHH:mm:ssZ')
        foreach ($h in @(Invoke-Git $repo @('log', '--all', '--format=%H', "--since=$since", "--until=$until"))) {
            if ($h -and -not $hashes.Contains($h)) { $hashes.Add($h) }
        }
    }
    $seen = @{}
    $list = foreach ($h in $hashes) {
        $info = Invoke-Git $repo @('log', '-1', '--format=%H%x09%cI%x09%s', "$h^{commit}")
        if (-not $info) { continue }
        $p = ([string]$info).Split("`t", 3)
        if ($seen.ContainsKey($p[0])) { continue }
        $seen[$p[0]] = 1
        $pushed = [bool](Invoke-Git $repo @('branch', '-r', '--contains', $p[0]))
        [pscustomobject]@{ hash = $p[0]; date = $p[1]; subject = $p[2]; pushed = $pushed }
    }
    return @($list | Sort-Object date)
}

function Get-GitState([string]$dir) {
    $top = Invoke-Git $dir @('rev-parse', '--show-toplevel')
    if (-not $top) { return $null }
    $top = ([string]$top).Replace('/', '\')
    $head = [string](Invoke-Git $top @('rev-parse', 'HEAD'))
    $dirty = @(Invoke-Git $top @('status', '--porcelain') | Where-Object { $_ })
    $untracked = @($dirty | Where-Object { $_.StartsWith('??') }).Count
    [pscustomobject]@{
        root        = $top
        remote      = [string](Invoke-Git $top @('remote', 'get-url', 'origin'))
        branch      = [string](Invoke-Git $top @('rev-parse', '--abbrev-ref', 'HEAD'))
        upstream    = [string](Invoke-Git $top @('rev-parse', '--abbrev-ref', '--symbolic-full-name', '@{u}'))
        head        = $head
        headSubject = [string](Invoke-Git $top @('log', '-1', '--format=%s'))
        headPushed  = [bool]($head -and (Invoke-Git $top @('branch', '-r', '--contains', $head)))
        changed     = $dirty.Count - $untracked
        untracked   = $untracked
        dirty       = @($dirty | Where-Object { -not $_.StartsWith('??') } | Select-Object -First 200)
    }
}

function Save-LinkSnapshot($s) {
    $dir = Get-LinksDir
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $file = Join-Path $dir ($s.Id + '.json')
    $linkedAt = (Get-Date).ToString('o'); $grp = $null; $old = $null
    if (Test-Path $file) { try { $old = Read-Link $file; $linkedAt = $old.linkedAt; $grp = $old.group } catch {} }
    if ($script:GroupToSet) { $grp = $script:GroupToSet }
    # Which repository: -Repo pins one (the session's work may live outside its folder), -NoRepo keeps
    # only the conversation; otherwise the repository of the session's folder.
    $noRepo = [bool]($old -and $old.noRepo); $pinned = [bool]($old -and $old.repoPinned); $base = $s.Cwd
    if ($script:NoRepoToSet) { $noRepo = $true; $pinned = $false }
    if ($script:RepoToSet) { $noRepo = $false; $pinned = $true; $base = $script:RepoToSet }
    elseif ($pinned -and $old.repo) {
        $base = Find-LocalClone $old.repo.remote
        if (-not $base -and $old.repo.root -and (Test-Path $old.repo.root)) { $base = $old.repo.root }
    }
    $git = if ($noRepo) { $null } elseif ($base -and (Test-Path $base)) { Get-GitState $base } else { $null }
    if ($pinned -and -not $git -and $old) { $git = $old.repo }
    $commits = if ($git -and $git.root -and (Test-Path $git.root)) { Get-SessionCommits $s.File.FullName $git.root } elseif ($old) { @($old.commits) } else { @() }
    $o = [pscustomobject]@{
        sessionId = $s.Id
        title     = $s.Title
        group     = $grp
        linkedAt  = $linkedAt
        updatedAt = (Get-Date).ToString('o')
        pc        = $env:COMPUTERNAME
        cwd       = $s.Cwd
        noRepo    = $noRepo
        repoPinned = $pinned
        repo      = $git
        commits   = @($commits)
    }
    [IO.File]::WriteAllText($file, ($o | ConvertTo-Json -Depth 6), $Utf8)
    return $o
}

function Get-RemoteKey([string]$url) {
    # https://github.com/a/b.git and git@github.com:a/b compare equal.
    $u = $url.Trim().ToLower() -replace '\.git$', '' -replace '/$', ''
    $u = $u -replace '^[a-z+]+://([^@/]+@)?', '' -replace '^[^@/]+@', '' -replace ':', '/'
    return $u
}

function Get-ShortHash([string]$h) { if ($h) { return $h.Substring(0, [Math]::Min(7, $h.Length)) } return '' }

function Get-LinkStatus($link, [string]$dir, [bool]$doFetch, [bool]$doPull) {
    $r = $link.repo
    $notes = New-Object Collections.Generic.List[string]
    if (-not $r) { return [pscustomobject]@{ Status = 'no-repo'; Dir = $dir; Notes = @('The session was not in a git repository when linked.') } }
    if (-not $dir -or -not (Test-Path $dir)) {
        return [pscustomobject]@{ Status = 'missing'; Dir = $dir; Notes = @("Project folder not found on this PC. Clone it first: git clone $($r.remote) <folder>") }
    }
    $g = Get-GitState $dir
    if (-not $g) { return [pscustomobject]@{ Status = 'not-a-repo'; Dir = $dir; Notes = @("$dir is not a git repository. Clone $($r.remote) there.") } }
    if ($r.remote -and $g.remote -and (Get-RemoteKey $r.remote) -ne (Get-RemoteKey $g.remote)) {
        $notes.Add("Different remote: snapshot $($r.remote), here $($g.remote).")
    }
    if ($doFetch -and $g.remote) {
        if ($null -eq (Invoke-Git $g.root @('fetch', '--quiet', 'origin'))) { $notes.Add('git fetch failed; the remote state may be out of date.') }
        $g = Get-GitState $g.root
    }
    if ($r.branch -and $g.branch -ne $r.branch) { $notes.Add("Branch here is '$($g.branch)', the session was on '$($r.branch)'. Switch: git checkout $($r.branch)") }

    $has = $null -ne (Invoke-Git $g.root @('cat-file', '-e', "$($r.head)^{commit}"))
    $status =
        if (-not $has) { if ($r.headPushed) { 'behind' } else { 'not-pushed' } }
        elseif ($g.head -eq $r.head) { 'same' }
        elseif ($null -ne (Invoke-Git $g.root @('merge-base', '--is-ancestor', $r.head, $g.head))) { 'ahead' }
        elseif ($null -ne (Invoke-Git $g.root @('merge-base', '--is-ancestor', $g.head, $r.head))) { 'behind' }
        else { 'diverged' }

    if ($doPull -and $status -eq 'behind') {
        if ($g.branch -ne $r.branch -or -not $g.upstream -or $g.changed -gt 0) {
            $notes.Add('Not pulled: switch to the same branch with a clean working tree and an upstream first.')
        } elseif ($null -ne (Invoke-Git $g.root @('pull', '--ff-only', '--quiet'))) {
            $after = Get-LinkStatus $link $dir $false $false
            return [pscustomobject]@{ Status = $after.Status; Dir = $dir; Notes = @('Pulled (fast-forward).') + @($after.Notes) }
        } else { $notes.Add('git pull --ff-only failed.') }
    }
    switch ($status) {
        'same' { $notes.Add("Up to date: HEAD $(Get-ShortHash $g.head) matches the session's last state.") }
        'ahead' { $notes.Add("This clone is newer than the session's last state $(Get-ShortHash $r.head); fine to continue.") }
        'behind' { $notes.Add("This clone is behind the session's last state $(Get-ShortHash $r.head) ($($r.headSubject)). Update: git pull --ff-only") }
        'not-pushed' { $notes.Add("The session's last commit $(Get-ShortHash $r.head) was never pushed from $($link.pc). Push it there first.") }
        'diverged' { $notes.Add("This clone and the session's last state $(Get-ShortHash $r.head) have diverged; merge or rebase by hand.") }
    }
    if ($g.upstream -and $status -ne 'behind') {
        $n = Invoke-Git $g.root @('rev-list', '--count', "HEAD..$($g.upstream)")
        if ($n -and [int]$n -gt 0) { $notes.Add("$($g.upstream) has $n newer commit(s) than this clone.") }
    }
    if ($g.changed -gt 0) { $notes.Add("This clone has $($g.changed) uncommitted change(s) to tracked files.") }
    if (-not $r.remote) { $notes.Add("The repository has no 'origin' remote; its commits exist only on $($link.pc).") }
    if ($link.pc -ne $env:COMPUTERNAME) {
        if ($r.changed -gt 0) {
            $notes.Add("$($link.pc) had $($r.changed) uncommitted change(s) at the last snapshot; they are not on GitHub: " + ((@($r.dirty) | Select-Object -First 8 | ForEach-Object { $_.Trim() }) -join ', '))
        }
        if ($r.untracked -gt 0) { $notes.Add("$($link.pc) also had $($r.untracked) untracked file(s)/folder(s) that git does not carry.") }
    }
    $unpushed = @($link.commits | Where-Object { -not $_.pushed })
    if ($unpushed.Count -gt 0) { $notes.Add("$($unpushed.Count) commit(s) made in the session were not pushed at the last snapshot.") }
    return [pscustomobject]@{ Status = $status; Dir = $dir; Notes = @($notes) }
}

function Resolve-LinkDir($link) {
    if ($ProjectPath) { return $ProjectPath }
    if ($link.repoPinned -and $link.repo) {
        $c = Find-LocalClone $link.repo.remote
        if ($c) { return $c }
        if ($link.repo.root -and (Test-Path $link.repo.root)) { return $link.repo.root }
    }
    $local = @(Get-ChildItem $ProjectsDir -Recurse -File -Filter "$($link.sessionId).jsonl" -ErrorAction SilentlyContinue | Where-Object { $_.Directory.Name -ne 'subagents' })
    if ($local.Count) { $c = (Get-SessionInfo $local[0] @{}).Cwd; if ($c -and (Test-Path $c)) { return $c } }
    if ($link.repo -and $link.repo.root -and (Test-Path $link.repo.root)) { return $link.repo.root }
    return $link.cwd
}

function Update-LinkFromHook($h) {
    # Refresh the snapshot of a linked session when it ends (on whichever PC ran it).
    if (-not $h.session_id -or -not $h.transcript_path -or -not (Test-Path $h.transcript_path)) { return }
    if (-not (Test-Path (Join-Path (Get-LinksDir) ($h.session_id + '.json')))) { return }
    $s = Get-SessionInfo (Get-Item $h.transcript_path) (Get-DesktopTitles)
    if ($h.cwd -and (Test-Path $h.cwd)) { $s.Cwd = $h.cwd }
    $null = Save-LinkSnapshot $s
}

# ---------- transcript sync ----------

function Find-LocalTranscript([string]$id) {
    return (Get-ChildItem $ProjectsDir -Recurse -File -Filter "$id.jsonl" -ErrorAction SilentlyContinue |
        Where-Object { $_.Directory.Name -ne 'subagents' } | Select-Object -First 1)
}

function Get-FirstCwd([string]$path) {
    $m = [regex]::Match((Read-Head $path 262144), '"cwd":"((?:[^"\\]|\\.)*)"')
    if ($m.Success) { return (ConvertFrom-JsonString $m.Groups[1].Value) }
    return $null
}

function Find-LocalClone([string]$remote) {
    # Finds a folder on this PC whose 'origin' is the same repository.
    if (-not $remote) { return $null }
    if (-not $script:CloneIndex) {
        $script:CloneIndex = @{}
        $dirs = New-Object Collections.Generic.HashSet[string]
        foreach ($f in Get-ChildItem $ProjectsDir -Recurse -File -Filter *.jsonl -ErrorAction SilentlyContinue | Where-Object { $_.BaseName -match $GuidPattern -and $_.Directory.Name -ne 'subagents' }) {
            $c = Get-FirstCwd $f.FullName
            if ($c -and (Test-Path $c)) { [void]$dirs.Add($c) }
        }
        foreach ($r in Get-SearchRoots) {
            foreach ($d in @(Get-ChildItem $r -Directory -Depth 1 -ErrorAction SilentlyContinue)) { if (Test-Path (Join-Path $d.FullName '.git')) { [void]$dirs.Add($d.FullName) } }
        }
        foreach ($d in $dirs) {
            $top = Invoke-Git $d @('rev-parse', '--show-toplevel')
            if (-not $top) { continue }
            $u = Invoke-Git $d @('remote', 'get-url', 'origin')
            if ($u) { $k = Get-RemoteKey ([string]$u); if (-not $script:CloneIndex.ContainsKey($k)) { $script:CloneIndex[$k] = ([string]$top).Replace('/', '\') } }
        }
    }
    return $script:CloneIndex[(Get-RemoteKey $remote)]
}

function Get-PullMap($link, [string]$vaultCwd, [string]$localCwd) {
    # @(old root, new root) for rewriting "cwd" values of the vault copy into this PC's folder.
    if (-not $vaultCwd -or -not $localCwd) { return @($null, $null) }
    if ($link -and $link.repo -and $link.repo.root -and $vaultCwd.StartsWith([string]$link.repo.root, [StringComparison]::OrdinalIgnoreCase)) {
        $lt = Invoke-Git $localCwd @('rev-parse', '--show-toplevel')
        if ($lt) { return @([string]$link.repo.root, ([string]$lt).Replace('/', '\')) }
    }
    return @($vaultCwd, $localCwd)
}

function Copy-VaultToLocal([string]$vaultFile, [string]$target, [string]$oldRoot, [string]$newRoot) {
    $text = [IO.File]::ReadAllText($vaultFile, $Utf8)
    if ($oldRoot -and $newRoot -and $oldRoot -ne $newRoot) {
        $pattern = '"cwd":"' + [regex]::Escape((ConvertTo-JsonString $oldRoot)) + '(?=["\\])'
        $replacement = '"cwd":"' + (ConvertTo-JsonString $newRoot)
        $text = [regex]::Replace($text, $pattern, { param($m) $replacement }, 'IgnoreCase')
    }
    New-Item -ItemType Directory -Force -Path (Split-Path $target) | Out-Null
    [IO.File]::WriteAllText($target, $text, $Utf8)
    $side = Join-Path (Split-Path $vaultFile) ([IO.Path]::GetFileNameWithoutExtension($vaultFile))
    if (Test-Path $side -PathType Container) { Copy-Item $side -Destination (Split-Path $target) -Recurse -Force }
}

function Sync-Session([string]$id, $link, [bool]$allowPull) {
    # Brings this PC's copy and the vault copy of one session level. Returns Status + Note.
    $vault = Get-VaultDir
    $ret = { param($st, $note) [pscustomobject]@{ Id = $id; Status = $st; Note = $note } }
    $head = Read-VaultHead $vault $id
    $local = Find-LocalTranscript $id
    if (-not $local) {
        if (-not $head) { return (& $ret 'none' 'Not on this PC and not in the vault.') }
        $vf = Join-Path $vault $head.rel
        $vaultCwd = Get-FirstCwd $vf
        $root = if ($ProjectPath) { $ProjectPath.TrimEnd('\') } elseif ($link -and $link.repo) { Find-LocalClone $link.repo.remote } else { $null }
        if (-not $root) {
            $what = if ($link -and $link.repo -and $link.repo.remote) { "a clone of $($link.repo.remote)" } else { 'the project folder' }
            return (& $ret 'missing-clone' "Only in the vault; $what was not found on this PC. Clone it, or pass -ProjectPath.")
        }
        if (-not $allowPull) { return (& $ret 'vault-only' "Only in the vault; would restore into $root.") }
        $map = Get-PullMap $link $vaultCwd $root
        if (-not $map[0]) { $map = @($vaultCwd, $root) }
        $newCwd = if ($vaultCwd -and $vaultCwd.StartsWith($map[0], [StringComparison]::OrdinalIgnoreCase)) { $map[1] + $vaultCwd.Substring($map[0].Length) } else { $root }
        $target = Join-Path (Join-Path $ProjectsDir (ConvertTo-ProjectDirName $newCwd)) ($id + '.jsonl')
        Copy-VaultToLocal $vf $target $map[0] $map[1]
        return (& $ret 'pulled' "Restored from the vault ($($head.pc), $($head.at)) into $newCwd.")
    }
    $keys = Get-Keys $local.FullName
    $st = Compare-WithVault $keys $head $vault
    $pull = {
        $vf = Join-Path $vault $head.rel
        $map = Get-PullMap $link (Get-FirstCwd $vf) (Get-FirstCwd $local.FullName)
        Copy-VaultToLocal $vf $local.FullName $map[0] $map[1]
    }
    $recent = ((Get-Date) - $local.LastWriteTime).TotalSeconds -lt 120
    switch ($st) {
        'same' { return (& $ret 'same' 'This PC and the vault have the same conversation.') }
        { $_ -in 'local-only', 'local-ahead' } {
            $null = Invoke-Backup @($local.FullName)
            return (& $ret 'pushed' 'This PC had newer turns; copied them to the vault.')
        }
        'vault-ahead' {
            $more = [int]$head.lines - $keys.Count
            if (-not $allowPull) { return (& $ret 'vault-ahead' "The vault has $more newer line(s) from $($head.pc) ($($head.at)).") }
            if ($recent -and -not $Force) { return (& $ret 'active' "The vault has $more newer line(s) from $($head.pc), but this PC's copy was written in the last 2 minutes (open in a window?). Close it, then: sync -Id $($id.Substring(0, 8))") }
            & $pull
            return (& $ret 'pulled' "Updated with $more newer line(s) from $($head.pc) ($($head.at)).")
        }
        'diverged' {
            if ($Prefer -eq 'vault') {
                $c = Save-Conflict $vault $local.FullName $id $env:COMPUTERNAME
                & $pull
                return (& $ret 'pulled' "Took the vault copy; this PC's copy is kept at $c")
            }
            if ($Prefer -eq 'local') {
                $null = Invoke-Backup @($local.FullName) $true
                return (& $ret 'pushed' "Took this PC's copy; the vault copy is kept in $(Join-Path $vault 'conflicts').")
            }
            return (& $ret 'diverged' "Both this PC and $($head.pc) added turns. Pick one: sync -Id $($id.Substring(0, 8)) -Prefer local|vault (the other copy is kept in conflicts). To keep both, open one with -Fork.")
        }
    }
}

function Resolve-SessionId([string]$prefix) {
    $ids = New-Object Collections.Generic.HashSet[string]
    foreach ($f in Get-ChildItem $ProjectsDir -Recurse -File -Filter "$prefix*.jsonl" -ErrorAction SilentlyContinue | Where-Object { $_.BaseName -match $GuidPattern -and $_.Directory.Name -ne 'subagents' }) { [void]$ids.Add($f.BaseName) }
    $v = Get-VaultDir
    if ($v) {
        foreach ($f in Get-ChildItem (Join-Path $v 'links') -Filter "$prefix*.json" -File -ErrorAction SilentlyContinue) { [void]$ids.Add($f.BaseName) }
        foreach ($k in (Get-VaultIndex $v).Keys) { if ($k.StartsWith($prefix)) { [void]$ids.Add($k) } }
    }
    if ($ids.Count -eq 0) { throw "No session matching '$prefix' on this PC or in the vault." }
    if ($ids.Count -gt 1) { throw "Id prefix '$prefix' matches $($ids.Count) sessions; use a longer prefix." }
    return @($ids)[0]
}

function Push-LinkedRepo([string]$id, [string]$cwd) {
    # ferry save: push the linked session's repository. Commits only (uncommitted work is reported, never committed),
    # never forced; a branch with no upstream is pushed to origin under the same name.
    $link = Get-LinkFor $id
    if (-not $link) { return 'git: this session is not linked, so nothing was pushed (link it with /claude-ferry:link).' }
    if ($link.noRepo -or -not $link.repo) { return $null }
    $dir = if (-not $link.repoPinned -and $cwd -and (Test-Path $cwd)) { $cwd } else { Resolve-LinkDir $link }
    $g = if ($dir -and (Test-Path $dir)) { Get-GitState $dir } else { $null }
    if (-not $g) { return "git: no repository found at $dir; nothing pushed." }
    $notes = New-Object Collections.Generic.List[string]
    if (-not $g.remote) { return "git: $($g.root) has no 'origin' remote; nothing pushed." }
    if (-not $g.branch -or $g.branch -eq 'HEAD') { return 'git: HEAD is detached; nothing pushed.' }
    $ErrorActionPreference = 'Continue'; $env:GIT_TERMINAL_PROMPT = '0'
    if ($g.upstream) {
        $ahead = [int]([string](Invoke-Git $g.root @('rev-list', '--count', '@{u}..HEAD')))
        if ($ahead -eq 0) { $notes.Add("git: $($g.branch) already pushed") }
        else {
            $out = & git -C $g.root push 2>&1 | Out-String
            if ($LASTEXITCODE -eq 0) { $notes.Add("git: pushed $ahead commit(s) to $($g.upstream)") }
            else { $notes.Add("git: push failed: " + (Get-Short (($out -split "`n" | Where-Object { $_ -match 'error|rejected|fatal|hint' } | Select-Object -First 2) -join ' ') 200)) }
        }
    } else {
        $out = & git -C $g.root push -u origin $g.branch 2>&1 | Out-String
        if ($LASTEXITCODE -eq 0) { $notes.Add("git: pushed new branch $($g.branch) to origin") }
        else { $notes.Add("git: push failed: " + (Get-Short (($out -split "`n" | Where-Object { $_ -match 'error|rejected|fatal|hint' } | Select-Object -First 2) -join ' ') 200)) }
    }
    $dirty = @(Invoke-Git $g.root @('status', '--porcelain', '--untracked-files=no') | Where-Object { $_ }).Count
    if ($dirty) { $notes.Add("$dirty uncommitted change(s) were not pushed (commit them first)") }
    return ($notes -join '; ')
}

function Get-LinkFor([string]$id) {
    $v = Get-VaultDir
    if (-not $v) { return $null }
    $f = Join-Path (Join-Path $v 'links') ($id + '.json')
    if (Test-Path $f) { try { return (Read-Link $f) } catch {} }
    return $null
}

# ---------- main ----------

switch ($Command) {
    'config' {
        # The lock is a flag file so the cmd hooks can check it without starting PowerShell.
        $lockFlag = Join-Path $ClaudeHome 'claude-ferry-lock.on'
        if ($Lock -eq 'on') { [IO.File]::WriteAllText($lockFlag, '') }
        if ($Lock -eq 'off' -and (Test-Path $lockFlag)) { Remove-Item -LiteralPath $lockFlag -Force }
        if ($VaultDir -or $SearchRoot) {
            $c = Get-Config
            $o = [ordered]@{ vaultDir = $c.vaultDir; searchRoots = @($c.searchRoots | Where-Object { $_ }) }
            if ($VaultDir) { New-Item -ItemType Directory -Force -Path $VaultDir | Out-Null; $o.vaultDir = (Resolve-Path $VaultDir).Path }
            if ($SearchRoot) { $o.searchRoots = @($SearchRoot | ForEach-Object { (Resolve-Path $_).Path }) }
            [IO.File]::WriteAllText($ConfigFile, ([pscustomobject]$o | ConvertTo-Json), $Utf8)
        }
        $v = Get-VaultDir
        Write-Output ("vault: " + $(if ($v) { $v } else { '(not set)' }))
        Write-Output ("clone search roots: " + ((Get-SearchRoots) -join '; '))
        Write-Output ("one window per session (lock): " + $(if (Test-Path $lockFlag) { 'on' } else { 'off' }))
        Write-Output "config file: $ConfigFile"
    }
    'hook' {
        # SessionEnd hook: never fail the session; quietly skip when no vault is set.
        try {
            $raw = [Console]::In.ReadToEnd()
            $h = $raw | ConvertFrom-Json
            if ((Get-VaultDir) -and $h.transcript_path -and (Test-Path $h.transcript_path)) {
                $null = Invoke-Backup @($h.transcript_path)
                try { Update-LinkFromHook $h } catch {}
            }
        } catch {}
        exit 0
    }
    'hookstart' {
        # SessionStart hook: (1) warn when this window holds an older copy of a conversation that went on
        # on another PC, (2) bring the other linked sessions on this PC up to date from the vault,
        # (3) for a linked session, warn when this clone is behind the session's last git state.
        try {
            $h = [Console]::In.ReadToEnd() | ConvertFrom-Json
            $vault = Get-VaultDir
            if (-not $vault -or -not $h.session_id) { exit 0 }
            $cur = [string]$h.session_id
            $msgs = New-Object Collections.Generic.List[string]; $alert = $false

            if ($h.source -ne 'startup' -and $h.transcript_path -and (Test-Path $h.transcript_path)) {
                $hf = Join-Path (Join-Path $vault 'heads') ($cur + '.json')
                $head = if (Test-Path $hf) { Read-VaultHead $vault $cur } else { $null }
                if ($head) {
                    $st = Compare-WithVault (Get-Keys $h.transcript_path) $head $vault
                    if ($st -eq 'vault-ahead') { $alert = $true; $msgs.Add("This conversation went on at $($head.pc) ($($head.at)) after the copy this window opened. Close this window and reopen it with claude-ferry resume (open -Id $($cur.Substring(0, 8))), which loads the newer copy first; new turns here would split the conversation.") }
                    elseif ($st -eq 'diverged') { $alert = $true; $msgs.Add("This conversation also went on at $($head.pc) ($($head.at)); the two copies differ. Pick one with: sync -Id $($cur.Substring(0, 8)) -Prefer local|vault") }
                }
            }

            $stateFile = Join-Path $ClaudeHome 'claude-ferry-state.json'
            $state = @{}
            if (Test-Path $stateFile) { try { $so = Read-Link $stateFile; foreach ($p in $so.PSObject.Properties) { $state[$p.Name] = $p.Value } } catch {} }
            $missing = New-Object Collections.Generic.List[string]
            foreach ($lf in Get-ChildItem (Join-Path $vault 'links') -Filter '*.json' -File -ErrorAction SilentlyContinue) {
                $sid = $lf.BaseName
                if ($sid -eq $cur) { continue }
                try {
                    $link = Read-Link $lf.FullName
                    $hf = Join-Path (Join-Path $vault 'heads') ($sid + '.json')
                    $hd = if (Test-Path $hf) { Read-Link $hf } else { $null }
                    $loc = Find-LocalTranscript $sid
                    $prev = $state[$sid]
                    if ($prev -and $loc -and $hd -and $prev.size -eq $loc.Length -and $prev.mtime -eq $loc.LastWriteTimeUtc.Ticks -and $prev.at -eq $hd.at) { continue }
                    $r = Sync-Session $sid $link $true
                    if ($r.Status -eq 'pulled') { $msgs.Add("Updated '$($link.title)' ($($sid.Substring(0, 8))) from the vault: $($r.Note)") }
                    elseif ($r.Status -in 'diverged', 'active') { $msgs.Add("'$($link.title)' ($($sid.Substring(0, 8))): $($r.Note)") }
                    elseif ($r.Status -eq 'missing-clone') { $missing.Add("'$($link.title)' ($($sid.Substring(0, 8)))") }
                    $loc = Find-LocalTranscript $sid
                    $hd = if (Test-Path $hf) { Read-Link $hf } else { $null }
                    if ($loc -and $hd -and $r.Status -in 'same', 'pulled', 'pushed') { $state[$sid] = [pscustomobject]@{ size = $loc.Length; mtime = $loc.LastWriteTimeUtc.Ticks; at = $hd.at } }
                } catch {}
            }
            if ($missing.Count) { $msgs.Add("Linked but no clone on this PC yet: " + ($missing -join ', ') + ". Clone the repository (or set config -SearchRoot), then: sync -All") }
            $so = New-Object PSObject
            foreach ($k in $state.Keys) { $so | Add-Member -NotePropertyName $k -NotePropertyValue $state[$k] }
            [IO.File]::WriteAllText($stateFile, ($so | ConvertTo-Json -Depth 3), $Utf8)

            $link = Get-LinkFor $cur
            if ($link -and $link.repo) {
                $dir = if ($h.cwd -and (Test-Path $h.cwd) -and -not $link.repoPinned) { $h.cwd } else { Resolve-LinkDir $link }
                $st = Get-LinkStatus $link $dir $true $false
                $msgs.Add("Linked session: git status '$($st.Status)' in $dir (snapshot from $($link.pc), $($link.updatedAt)). " + ($st.Notes -join ' '))
                if ($st.Status -notin 'same', 'ahead') { $alert = $true }
            }
            if ($msgs.Count -eq 0) { exit 0 }
            $msg = 'claude-ferry: ' + ($msgs -join ' | ')
            # Shown to the user only (systemMessage), never added to the model's context; quiet when all is well.
            if ($alert -or @($msgs | Where-Object { $_.StartsWith('Updated') }).Count) {
                [Console]::Out.Write(([pscustomobject]@{ systemMessage = $msg } | ConvertTo-Json -Compress))
            }
        } catch {}
        exit 0
    }
    'hooksave' {
        # UserPromptSubmit hook, reached only for prompts containing "ferry save" (prompt.cmd filters the rest).
        # A prompt of exactly "ferry save" backs up this session now and is not sent to the model.
        try {
            $h = [Console]::In.ReadToEnd() | ConvertFrom-Json
            if (([string]$h.prompt).Trim() -ne 'ferry save') { exit 0 }
            $msg = $null
            if (-not (Get-VaultDir)) { $msg = 'claude-ferry: no vault folder is set. Run /claude-ferry:backup to set one.' }
            elseif (-not $h.transcript_path -or -not (Test-Path $h.transcript_path)) { $msg = 'claude-ferry: this session has no transcript to save yet.' }
            else {
                $r = Invoke-Backup @($h.transcript_path)
                $names = @{ 'local-only' = 'first copy uploaded'; 'local-ahead' = 'new turns uploaded'; 'same' = 'already up to date'; 'diverged' = 'both copies changed, this copy kept in conflicts'; 'vault-ahead' = 'the vault has newer turns, not overwritten' }
                $st = @($r.Keys | Where-Object { $r[$_].Count } | ForEach-Object { if ($names[$_]) { $names[$_] } else { $_ } }) -join ', '
                $git = $null; try { $git = Push-LinkedRepo ([string]$h.session_id) ([string]$h.cwd) } catch { $git = "git: $($_.Exception.Message)" }
                try { Update-LinkFromHook $h } catch {}
                $lines = 0; $rd = Open-Lines $h.transcript_path; try { while ($null -ne $rd.ReadLine()) { $lines++ } } finally { $rd.Close() }
                $msg = "claude-ferry: saved this session to the vault ($st, $lines lines, $((Get-Date).ToString('HH:mm:ss')))." + $(if ($git) { " $git." } else { '' }) + " This message was not sent to Claude."
            }
            [Console]::Out.Write(([pscustomobject]@{ decision = 'block'; reason = $msg } | ConvertTo-Json -Compress))
        } catch {
            [Console]::Out.Write(([pscustomobject]@{ decision = 'block'; reason = "claude-ferry: save failed: $($_.Exception.Message)" } | ConvertTo-Json -Compress))
        }
        exit 0
    }
    'save' {
        # What "ferry save" does, for chosen or all linked sessions: back up the conversation, push the linked repository.
        if (-not (Get-VaultDir)) { throw "Vault folder not set. Run: vault.ps1 config -VaultDir <folder>" }
        if ($All) { $ids = @(Get-ChildItem (Get-LinksDir) -Filter '*.json' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.BaseName }) }
        elseif ($Id) { $ids = @($Id | ForEach-Object { Resolve-SessionId $_ }) }
        else { throw "Pass -Id <prefix,...> or -All (every linked session)." }
        foreach ($sid in $ids) {
            $t = Find-LocalTranscript $sid
            if (-not $t) { Write-Output ("{0}  not on this PC; skipped" -f $sid.Substring(0, 8)); continue }
            $tp = if ($t -is [IO.FileInfo]) { $t.FullName } else { [string]$t }
            $r = Invoke-Backup @($tp)
            $st = @($r.Keys | Where-Object { $r[$_].Count }) -join ', '
            $s = Get-SessionInfo (Get-Item $tp) (Get-DesktopTitles)
            $git = $null; try { $git = Push-LinkedRepo $sid ([string]$s.Cwd) } catch { $git = "git: $($_.Exception.Message)" }
            try { Update-LinkFromHook ([pscustomobject]@{ session_id = $sid; transcript_path = $tp; cwd = $s.Cwd }) } catch {}
            Write-Output ("{0}  {1}  conversation: {2}" -f $sid.Substring(0, 8), $s.Title, $st)
            if ($git) { Write-Output "          $git" }
        }
    }
    'hookstop' {
        # Former Stop hook (until 0.6): back up the running session at most every 5 minutes. No longer registered.
        try {
            $h = [Console]::In.ReadToEnd() | ConvertFrom-Json
            if (-not (Get-VaultDir) -or -not $h.session_id -or -not $h.transcript_path -or -not (Test-Path $h.transcript_path)) { exit 0 }
            $stampDir = Join-Path $env:TEMP 'claude-ferry'
            $stamp = Join-Path $stampDir ("stop-" + $h.session_id)
            if ((Test-Path $stamp) -and ((Get-Date) - (Get-Item $stamp).LastWriteTime).TotalMinutes -lt 5) { exit 0 }
            New-Item -ItemType Directory -Force -Path $stampDir | Out-Null
            [IO.File]::WriteAllText($stamp, (Get-Date).ToString('o'))
            $null = Invoke-Backup @($h.transcript_path)
            try { Update-LinkFromHook $h } catch {}
        } catch {}
        exit 0
    }
    'sync' {
        if (-not (Get-VaultDir)) { throw "Vault folder not set. Run: vault.ps1 config -VaultDir <folder>" }
        if ($All) { $ids = @(Get-ChildItem (Get-LinksDir) -Filter '*.json' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.BaseName }) }
        elseif ($Id) { $ids = @($Id | ForEach-Object { Resolve-SessionId $_ }) }
        else { throw "Pass -Id <prefix,...> or -All (every linked session)." }
        foreach ($sid in $ids) {
            $r = Sync-Session $sid (Get-LinkFor $sid) $true
            Write-Output ("{0}  {1,-13} {2}" -f $sid.Substring(0, 8), $r.Status, $r.Note)
        }
    }
    'link' {
        if ($Current) { $s = Get-CurrentSession } else { $s = Get-OneSession $ClaudeHome }
        if ($Group) { $script:GroupToSet = $Group }
        if ($Repo -and $NoRepo) { throw "Pass -Repo or -NoRepo, not both." }
        if ($Repo) { if (-not (Test-Path $Repo)) { throw "Folder not found: $Repo" }; $script:RepoToSet = (Resolve-Path $Repo).Path }
        if ($NoRepo) { $script:NoRepoToSet = $true }
        $null = Invoke-Backup @($s.File.FullName)
        $o = Save-LinkSnapshot $s
        Write-Output ("linked {0}  {1}{2}" -f $s.Id, $s.Title, $(if ($o.group) { "  [group: $($o.group)]" }))
        if ($o.repo) {
            Write-Output ("repo: {0}  remote: {1}" -f $o.repo.root, $o.repo.remote)
            Write-Output ("branch: {0}  HEAD: {1} {2}  pushed: {3}  uncommitted: {4} changed, {5} untracked" -f $o.repo.branch, (Get-ShortHash $o.repo.head), $o.repo.headSubject, $o.repo.headPushed, $o.repo.changed, $o.repo.untracked)
            Write-Output ("commits made in this session: {0}" -f @($o.commits).Count)
            foreach ($c in @($o.commits)) { Write-Output ("  {0} {1}{2}" -f (Get-ShortHash $c.hash), $c.subject, $(if (-not $c.pushed) { '  (not pushed)' })) }
        } elseif ($o.noRepo) { Write-Output "No repository (-NoRepo): only the conversation is kept and synced." }
        else { Write-Output "Not a git repository: $($s.Cwd). Only the conversation is kept; pass -Repo <folder> if its work lives elsewhere." }
        Write-Output "Snapshot: $(Join-Path (Get-LinksDir) ($s.Id + '.json'))  (refreshed each time the session ends)"
    }
    'unlink' {
        if (-not $Id) { throw "Pass -Id <prefix>." }
        $f = Find-LinkFile $Id[0]
        if (-not $f) { throw "No linked session matching '$($Id[0])'." }
        Remove-Item $f.FullName
        Write-Output "unlinked $($f.BaseName)"
    }
    'links' {
        $dir = Get-LinksDir
        $rows = foreach ($f in Get-ChildItem $dir -Filter '*.json' -File -ErrorAction SilentlyContinue) {
            try { $l = Read-Link $f.FullName } catch { continue }
            if ($Group -and $l.group -ne $Group) { continue }
            [pscustomobject]@{
                Id = $l.sessionId.Substring(0, 8); Updated = ([datetime]$l.updatedAt).ToString('yyyy-MM-dd HH:mm'); PC = $l.pc
                Group = $l.group; Title = $l.title; Branch = $l.repo.branch; Head = (Get-ShortHash $l.repo.head); Pushed = $l.repo.headPushed
                Dirty = $l.repo.changed; Commits = @($l.commits).Count; Repo = $l.repo.remote
            }
        }
        $rows | Sort-Object Updated -Descending | Format-Table -AutoSize -Wrap | Out-String -Width 220
        Write-Output "$(@($rows).Count) linked session(s) in $dir"
    }
    'check' {
        if (-not $Id) { throw "Pass -Id <prefix>." }
        $f = Find-LinkFile $Id[0]
        if (-not $f) { throw "Session '$($Id[0])' is not linked. Link it with: vault.ps1 link -Id <prefix>" }
        $link = Read-Link $f.FullName
        $st = Get-LinkStatus $link (Resolve-LinkDir $link) (-not $NoFetch) ([bool]$Pull)
        Write-Output ("session: {0}  {1}" -f $link.sessionId, $link.title)
        Write-Output ("snapshot: {0} on {1}, branch {2}, HEAD {3} {4}" -f $link.updatedAt, $link.pc, $link.repo.branch, (Get-ShortHash $link.repo.head), $link.repo.headSubject)
        Write-Output "folder here: $($st.Dir)"
        foreach ($n in $st.Notes) { Write-Output "- $n" }
        Write-Output "status: $($st.Status)"
    }
    'backup' {
        $files = Get-ChildItem $ProjectsDir -Recurse -File -Filter *.jsonl |
            Where-Object { $_.BaseName -match $GuidPattern -and $_.Directory.Name -ne 'subagents' }
        if ($Id) { $files = $files | Where-Object { $b = $_.BaseName; @($Id | Where-Object { $b.StartsWith($_) }).Count -gt 0 } }
        elseif (-not $All) { throw "Pass -All to back up every session, or -Id <prefix>." }
        $res = Invoke-Backup @($files | ForEach-Object { $_.FullName })
        $cnt = { param($k) if ($res.ContainsKey($k)) { $res[$k].Count } else { 0 } }
        Write-Output ("checked {0} session(s): {1} copied, {2} unchanged, vault: {3}" -f @($files).Count, ((& $cnt 'local-only') + (& $cnt 'local-ahead')), (& $cnt 'same'), (Get-VaultDir))
        if ($res.ContainsKey('vault-ahead')) { Write-Output ("newer in the vault (continued on another PC), not overwritten: {0}. Update this PC with: sync -Id <id>" -f (($res['vault-ahead'] | ForEach-Object { $_.Substring(0, 8) }) -join ', ')) }
        if ($res.ContainsKey('diverged')) { Write-Output ("changed on both sides, kept a conflict copy: {0}. Pick one with: sync -Id <id> -Prefer local|vault" -f (($res['diverged'] | ForEach-Object { $_.Substring(0, 8) }) -join ', ')) }
    }
    'list' {
        $root = Resolve-Source $Source
        $s = Get-Sessions $root
        $s | Select-Object -First $Limit |
            Format-Table @{n = 'Id'; e = { $_.Id.Substring(0, 8) } }, @{n = 'Date'; e = { $_.Date.ToString('yyyy-MM-dd HH:mm') } }, SizeKB, Title, Cwd -AutoSize -Wrap | Out-String -Width 220
        Write-Output "$($s.Count) session(s) in $root$(if ($s.Count -gt $Limit) { " (showing $Limit, use -Limit or -Filter)" })"
    }
    'restore' {
        $root = Resolve-Source $Source
        if (-not $Id -and -not $All) { throw "Pass -Id <prefix,...> or -All." }
        $s = Get-Sessions $root
        if ($s.Count -eq 0) { throw "No matching sessions in $root" }
        foreach ($x in $s) { Restore-Session $x @{} }
        Write-Output "Done. Open with: vault.ps1 open -Id <id>   (or run 'claude --resume' in the project folder)"
    }
    'open' {
        if ((Get-VaultDir) -and $Id) {
            # Bring this PC's copy level with the vault first (restores it when only the vault has it).
            $fid = Resolve-SessionId $Id[0]
            $r = Sync-Session $fid (Get-LinkFor $fid) (-not $PrintOnly)
            Write-Output "transcript: $($r.Status) - $($r.Note)"
            if ($r.Status -in 'diverged', 'missing-clone', 'active' -and -not $Force) { Write-Output "Not opened: resolve the above first (sync), or pass -Force to open this PC's copy anyway."; break }
            $Id = @($fid)
        }
        $s = Get-OneSession $ClaudeHome
        $exe = Find-ClaudeExe
        $cwd = $s.Cwd
        if (-not $cwd -or -not (Test-Path $cwd)) { throw "Project folder '$cwd' for this session does not exist on this PC. Restore it with -ProjectPath first." }
        if (Get-VaultDir) {
            $lf = Join-Path (Get-LinksDir) ($s.Id + '.json')
            $lk = if (Test-Path $lf) { Read-Link $lf } else { $null }
            if ($lk -and $lk.repo) {
                $rd = if ($lk.repoPinned) { Resolve-LinkDir $lk } else { $cwd }
                $st = Get-LinkStatus $lk $rd (-not $NoFetch) $false
                Write-Output "git: $($st.Status)"; foreach ($n in $st.Notes) { Write-Output "- $n" }
                if ($st.Status -notin 'same', 'ahead' -and -not $Force) { Write-Output "Not opened: bring the clone up to date first (check -Pull), or pass -Force to open anyway."; break }
            }
        }
        $forkArg = if ($Fork) { ' --fork-session' } else { '' }
        if (-not $exe) { Write-Output "claude CLI not found. Run in the project folder:  claude --resume $($s.Id)$forkArg"; break }
        $cmd = "Set-Location -LiteralPath '$($cwd.Replace("'", "''"))'; & '$($exe.Replace("'", "''"))' --resume $($s.Id)$forkArg"
        if ($PrintOnly) { Write-Output $cmd; break }
        Start-Process powershell.exe -ArgumentList '-NoExit', '-Command', $cmd -WorkingDirectory $cwd
        Write-Output "Opened a new PowerShell window resuming $($s.Id) ($($s.Title)) in $cwd"
    }
    'digest' {
        $root = Resolve-Source $Source
        if ($Group) {
            # One digest for every linked session in the group, oldest first.
            $ids = @(Get-ChildItem (Get-LinksDir) -Filter '*.json' -File -ErrorAction SilentlyContinue |
                Where-Object { try { (Read-Link $_.FullName).group -eq $Group } catch { $false } } | ForEach-Object { $_.BaseName })
            if ($ids.Count -eq 0) { throw "No linked sessions in group '$Group'. Add one with: link -Id <prefix> -Group $Group" }
            $Id = $ids
            $ss = @(Get-Sessions $root | Sort-Object { $m = [regex]::Match((Read-Head $_.File.FullName 65536), '"timestamp":"([^"]+)"'); if ($m.Success) { [datetime]$m.Groups[1].Value } else { $_.Date } })
            $sb = New-Object Text.StringBuilder
            [void]$sb.AppendLine("# Session group: $Group")
            [void]$sb.AppendLine("Sessions, oldest first: " + (($ss | ForEach-Object { "$($_.Id.Substring(0, 8)) $($_.Title)" }) -join ' / '))
            $absent = @($ids | Where-Object { $i = $_; -not ($ss | Where-Object { $_.Id -eq $i }) })
            if ($absent.Count) { [void]$sb.AppendLine("Not found in $root" + ": " + (($absent | ForEach-Object { $_.Substring(0, 8) }) -join ', ')) }
            [void]$sb.AppendLine('')
            foreach ($s in $ss) {
                $p = [regex]::Match(((Write-Digest $s) -join "`n"), 'digest: (.+)').Groups[1].Value.Trim()
                [void]$sb.AppendLine("`n---`n")
                [void]$sb.Append([IO.File]::ReadAllText($p, $Utf8))
            }
            $outDir = Join-Path $env:TEMP 'claude-ferry'
            New-Item -ItemType Directory -Force -Path $outDir | Out-Null
            $out = Join-Path $outDir ("group-" + ([regex]::Replace($Group, '[^\w.-]', '_')) + '.md')
            [IO.File]::WriteAllText($out, $sb.ToString(), $Utf8)
            Write-Output "digest: $out"
            Write-Output ("sessions: {0}  chars: {1}" -f $ss.Count, $sb.Length)
            break
        }
        $s = Get-OneSession $root
        Write-Digest $s
    }
}
