# claude-profile-init.ps1 — Dot-source this in your $PROFILE
#
#   . "${env:LOCALAPPDATA}\claude-profile\claude-profile-init.ps1"    (Windows)
#   . "${XDG_DATA_HOME:-$HOME/.local/share}/claude-profile/claude-profile-init.ps1"  (Linux/macOS)
#
# Provides:
#   claude           — runs Claude Code with the active/default profile
#   claude-profile   — manage profiles (create, list, delete, default, use, which)

# --- Version tracking helpers ---

function Get-CPInstallDir {
    if ($IsWindows -or ($PSVersionTable.PSEdition -eq 'Desktop')) {
        return Join-Path $env:LOCALAPPDATA 'claude-profile'
    }
    if ($env:XDG_DATA_HOME) {
        return Join-Path $env:XDG_DATA_HOME 'claude-profile'
    }
    return Join-Path $HOME '.local' 'share' 'claude-profile'
}

function Get-CPDataDir {
    if ($IsWindows -or ($PSVersionTable.PSEdition -eq 'Desktop')) {
        return Join-Path $env:LOCALAPPDATA 'claude-profiles'
    }
    if ($env:XDG_DATA_HOME) {
        return Join-Path $env:XDG_DATA_HOME 'claude-profiles'
    }
    return Join-Path $HOME '.local' 'share' 'claude-profiles'
}

function Get-CPInstalledVersion {
    $versionFile = Join-Path (Get-CPInstallDir) 'VERSION'
    if (Test-Path $versionFile) {
        $raw = Get-Content $versionFile -Raw -ErrorAction SilentlyContinue
        if ($raw) {
            $v = $raw.Trim()
            if ($v) { return $v }
        }
    }
    return 'unknown'
}

# Numeric MAJOR.MINOR.PATCH comparison. "unknown" is always less than any
# real version, and equal to itself.
function Test-CPVersionLessThan {
    param([string]$A, [string]$B)
    if ($A -eq 'unknown') { return ($B -ne 'unknown') }
    if ($B -eq 'unknown') { return $false }
    try {
        return ([version]$A) -lt ([version]$B)
    } catch {
        return $false
    }
}

# --- Passive update check ---

$Script:CPRepoApi = if ($env:CLAUDE_PROFILE_UPDATE_API_BASE) { $env:CLAUDE_PROFILE_UPDATE_API_BASE } else { 'https://api.github.com/repos/quinnjr/claude-code-profiles' }
$Script:CPAssetBase = if ($env:CLAUDE_PROFILE_UPDATE_ASSET_BASE) { $env:CLAUDE_PROFILE_UPDATE_ASSET_BASE } else { 'https://github.com/quinnjr/claude-code-profiles/releases/download' }

function Test-CPChecksum {
    param([string]$FilePath, [string]$SumsPath)
    $name = Split-Path $FilePath -Leaf
    $line = (Get-Content $SumsPath -ErrorAction SilentlyContinue) | Where-Object { $_ -match [regex]::Escape($name) } | Select-Object -First 1
    if (-not $line) { return $false }
    $expected = ($line -split '\s+')[0]
    $actual = (Get-FileHash -Path $FilePath -Algorithm SHA256).Hash
    return ($expected.ToLower() -eq $actual.ToLower())
}

$Script:CPUpdateInterval = 86400
if ($env:CLAUDE_PROFILE_UPDATE_CHECK_INTERVAL) {
    try { $Script:CPUpdateInterval = [long]$env:CLAUDE_PROFILE_UPDATE_CHECK_INTERVAL }
    catch { }
}

function Get-CPTagVersion {
    param([string]$Json)
    if ($Json -notmatch '"tag_name"\s*:\s*"([^"]*)"') { return $null }
    $tag = $Matches[1].TrimStart('v')
    if ($tag -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$') { return $null }
    return $tag
}

function Read-CPUpdateCache {
    $cacheFile = Join-Path (Get-CPInstallDir) '.update-check'
    $result = [ordered]@{ Timestamp = [long]0; Version = 'unknown'; Notified = 0 }
    if (-not (Test-Path $cacheFile)) { return $result }
    $lines = @(Get-Content $cacheFile -ErrorAction SilentlyContinue)
    if ($lines.Count -ge 1 -and $lines[0] -match '^\d+$') { $result.Timestamp = [long]$lines[0] }
    if ($lines.Count -ge 2 -and $lines[1]) { $result.Version = $lines[1] }
    if ($lines.Count -ge 3 -and ($lines[2] -eq '0' -or $lines[2] -eq '1')) { $result.Notified = [int]$lines[2] }
    return $result
}

# Rate-limited stderr diagnostic for persistent local cache-file I/O
# failures (permissions, disk full) -- distinct from transient network
# failures, which stay silent by design in Invoke-CPUpdateCheck.
# Best-effort: uses a separate marker file so a broken .update-check
# write doesn't also block this diagnostic; if even the marker can't be
# written, this degrades to printing every invocation rather than
# staying silent forever (never worse than the bug being fixed).
#
# Deliberately reuses $Script:CPUpdateInterval (default 86400s) as a
# rolling window approximating "at most once per calendar day" -- not a
# literal calendar-day boundary, and coupled to the same user-tunable
# CLAUDE_PROFILE_UPDATE_CHECK_INTERVAL override that governs the update
# check's own polling frequency. This is an accepted simplification, not
# a separate config knob (matches the sh implementation's tradeoff).
#
# Called from inside Write-CPUpdateCache (not from its callers) so the
# already-resolved install dir and timestamp are reused rather than
# re-resolved -- this also means every current and future caller of
# Write-CPUpdateCache gets this diagnostic for free, with no risk of a
# call site forgetting to check the write's return value.
function Write-CPCacheFailureDiagnostic {
    param([string]$InstallDir, [long]$Now)
    $marker = Join-Path $InstallDir '.update-check-diag'
    $last = [long]0
    if (Test-Path $marker) {
        $raw = Get-Content $marker -Raw -ErrorAction SilentlyContinue
        if ($raw -and ($raw.Trim() -match '^\d+$')) { $last = [long]$raw.Trim() }
    }
    if (($Now - $last) -ge $Script:CPUpdateInterval) {
        $host.UI.WriteErrorLine("claude-profile: warning: could not write update-check cache in $InstallDir -- update notifications may not work until this is fixed")
        $tmpMarker = "$marker.tmp.$PID"
        try {
            Set-Content -Path $tmpMarker -Value "$Now" -ErrorAction Stop
            Move-Item -Path $tmpMarker -Destination $marker -Force -ErrorAction Stop
        } catch {
            Remove-Item -Path $tmpMarker -Force -ErrorAction SilentlyContinue
        }
    }
}

# Atomic write: temp file + Move-Item, so a crash mid-write can't corrupt
# the cache that every claude() invocation reads.
function Write-CPUpdateCache {
    param([long]$Timestamp, [string]$Version, [int]$Notified)
    $installDir = Get-CPInstallDir
    New-Item -ItemType Directory -Path $installDir -Force -ErrorAction SilentlyContinue | Out-Null
    $cacheFile = Join-Path $installDir '.update-check'
    $tmpFile = "$cacheFile.tmp.$PID"
    try {
        Set-Content -Path $tmpFile -Value "$Timestamp`n$Version`n$Notified" -ErrorAction Stop
        Move-Item -Path $tmpFile -Destination $cacheFile -Force -ErrorAction Stop
        return $true
    } catch {
        Remove-Item -Path $tmpFile -Force -ErrorAction SilentlyContinue
        Write-CPCacheFailureDiagnostic -InstallDir $installDir -Now $Timestamp
        return $false
    }
}

function Invoke-CPUpdateCheck {
    try {
        if ($env:CLAUDE_PROFILE_NO_UPDATE_CHECK) { return }
        $cache = Read-CPUpdateCache
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

        if (($now - $cache.Timestamp) -ge $Script:CPUpdateInterval) {
            $newVer = $cache.Version
            try {
                $resp = Invoke-RestMethod -Uri "$($Script:CPRepoApi)/releases/latest" -TimeoutSec 3 -ErrorAction Stop
                $extracted = Get-CPTagVersion -Json ($resp | ConvertTo-Json -Compress -Depth 10)
                if ($extracted) { $newVer = $extracted }
            } catch {
                # network/API failure: silently keep the previous cached version
            }
            if ($newVer -ne $cache.Version) {
                Write-CPUpdateCache -Timestamp $now -Version $newVer -Notified 0 | Out-Null
                $cache.Version = $newVer
                $cache.Notified = 0
            } else {
                Write-CPUpdateCache -Timestamp $now -Version $cache.Version -Notified $cache.Notified | Out-Null
            }
        }

        if ($cache.Notified -eq 0 -and $cache.Version -ne 'unknown') {
            $installed = Get-CPInstalledVersion
            if (Test-CPVersionLessThan -A $installed -B $cache.Version) {
                $installedDisplay = if ($installed -eq 'unknown') { 'unknown' } else { "v$installed" }
                $host.UI.WriteErrorLine("A new claude-profile version is available ($installedDisplay -> v$($cache.Version)). Run 'claude-profile update' to upgrade.")
                Write-CPUpdateCache -Timestamp $now -Version $cache.Version -Notified 1 | Out-Null
            }
        }
    } catch {
        # Never let the update check break claude() startup.
    }
}

# --- Directory-local profile (.claude-profile) auto-switching ---
#
# A directory may contain a `.claude-profile` file whose first non-empty,
# non-comment line names a profile. Entering that directory (or any
# descendant) switches CLAUDE_CONFIG_DIR to it; leaving reverts to the
# default. An explicit `claude-profile use <name>` pins the session and
# suppresses auto-switching until `claude-profile auto on`.
#
# Environment knobs:
#   CLAUDE_PROFILE_NO_AUTO_SWITCH=1   disable auto-switching entirely
#   CLAUDE_PROFILE_AUTO_QUIET=1       switch silently (no stderr notices)
#
# CLAUDE_PROFILE_AUTO_SET is an environment variable (not a script variable)
# so nested shells know the current CLAUDE_CONFIG_DIR came from
# auto-switching rather than from an explicit `use`.

$Script:CPDotfileName = '.claude-profile'

function Write-CPAutoNotice {
    param([string]$Message)
    if ($env:CLAUDE_PROFILE_AUTO_QUIET) { return }
    $host.UI.WriteErrorLine("claude-profile: $Message")
}

# Returns the path of the nearest .claude-profile at or above $StartDir, or
# $null when none exists.
function Find-CPDotfile {
    param([string]$StartDir)
    if (-not $StartDir) { return $null }
    try {
        $dir = Get-Item -LiteralPath $StartDir -Force -ErrorAction Stop
    } catch {
        return $null
    }
    while ($dir) {
        $candidate = Join-Path $dir.FullName $Script:CPDotfileName
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
        $dir = $dir.Parent
    }
    return $null
}

# Returns the first non-empty, non-comment line of $Path, trimmed, or $null.
function Read-CPDotfile {
    param([string]$Path)
    try {
        $lines = @(Get-Content -LiteralPath $Path -ErrorAction Stop)
    } catch {
        return $null
    }
    foreach ($line in $lines) {
        $trimmed = $line.Trim()
        if (-not $trimmed) { continue }
        if ($trimmed.StartsWith('#')) { continue }
        return $trimmed
    }
    return $null
}

# Returns the current filesystem directory, or $null when the session is on a
# non-filesystem provider (Registry:, Cert:, ...) where .claude-profile has no
# meaning.
function Get-CPCurrentFileSystemPath {
    $loc = Get-Location
    if ($loc.Provider.Name -ne 'FileSystem') { return $null }
    return $loc.ProviderPath
}

# Resolves and applies the directory-local profile for the current directory.
# Safe to call repeatedly: it short-circuits when the directory hasn't
# changed, which also rate-limits the warnings below to once per directory
# entry rather than once per prompt.
function Invoke-CPAutoSwitch {
    try {
        if ($env:CLAUDE_PROFILE_NO_AUTO_SWITCH) { return }
        if ($Script:CPAutoOff) { return }
        $cwd = Get-CPCurrentFileSystemPath
        if (-not $cwd) { return }
        if ($cwd -eq $Script:CPAutoLastPwd) { return }
        $Script:CPAutoLastPwd = $cwd

        # An explicitly-chosen profile (claude-profile use, or a
        # CLAUDE_CONFIG_DIR inherited from outside) wins over .claude-profile.
        if ($env:CLAUDE_CONFIG_DIR -and ($env:CLAUDE_CONFIG_DIR -ne $env:CLAUDE_PROFILE_AUTO_SET)) { return }

        $dotfile = Find-CPDotfile -StartDir $cwd
        $name = if ($dotfile) { Read-CPDotfile -Path $dotfile } else { $null }

        if (-not $name) {
            if ($env:CLAUDE_PROFILE_AUTO_SET) {
                Remove-Item Env:\CLAUDE_CONFIG_DIR -ErrorAction SilentlyContinue
                Remove-Item Env:\CLAUDE_PROFILE_AUTO_SET -ErrorAction SilentlyContinue
                Write-CPAutoNotice 'directory profile cleared; using the default profile'
            }
            if ($dotfile) {
                $host.UI.WriteErrorLine("claude-profile: ignoring ${dotfile}: no profile name in file")
            }
            return
        }

        if ($name -notmatch '^[A-Za-z0-9_-]+$' -or $name -eq 'skills') {
            $host.UI.WriteErrorLine("claude-profile: ignoring ${dotfile}: invalid profile name '$name'")
            return
        }

        $profileDir = Join-Path (Get-CPDataDir) $name
        if (-not (Test-Path -LiteralPath $profileDir -PathType Container)) {
            $host.UI.WriteErrorLine("claude-profile: ignoring ${dotfile}: profile '$name' does not exist")
            return
        }

        if ($env:CLAUDE_CONFIG_DIR -ne $profileDir) {
            $env:CLAUDE_CONFIG_DIR = $profileDir
            Write-CPAutoNotice "switched to profile '$name' (from $dotfile)"
        }
        $env:CLAUDE_PROFILE_AUTO_SET = $profileDir
    } catch {
        # Never let auto-switching break the prompt.
    }
}

# Registers Invoke-CPAutoSwitch with whatever directory-change mechanism the
# running host offers. PowerShell 6+ has a real LocationChangedAction hook;
# Windows PowerShell 5.1 only has the prompt function. Both paths are guarded
# so re-dot-sourcing this file can't chain a handler into itself.
if (-not $Script:CPLocationHookInstalled) {
    if ($ExecutionContext.InvokeCommand.PSObject.Properties.Name -contains 'LocationChangedAction') {
        $Script:CPPrevLocationAction = $ExecutionContext.InvokeCommand.LocationChangedAction
        $ExecutionContext.InvokeCommand.LocationChangedAction = {
            param($EventSender, $EventArgs)
            if ($Script:CPPrevLocationAction) { & $Script:CPPrevLocationAction $EventSender $EventArgs }
            Invoke-CPAutoSwitch
        }
    } else {
        $Script:CPPrevPrompt = $function:prompt
        function global:prompt {
            Invoke-CPAutoSwitch
            if ($Script:CPPrevPrompt) {
                & $Script:CPPrevPrompt
            } else {
                "PS $($ExecutionContext.SessionState.Path.CurrentLocation)$('>' * ($NestedPromptLevel + 1)) "
            }
        }
    }
    $Script:CPLocationHookInstalled = $true
}

# Resolve once at load time so a session started inside a .claude-profile
# tree is already on the right profile.
Invoke-CPAutoSwitch

# --- Skill pool helpers ---
#
# A central pool at <data-root>/skills holds registered skills (directories
# or links to skill source directories). Each profile may carry a
# skills.conf manifest (one pool-skill name per line, # comments) naming
# the subset it wants; no manifest means every pool skill. Sync
# materializes the selection as links in <profile>/skills. Only links
# whose target lies under the pool are ever created or removed — hand-made
# links, real directories, and files are left alone.

function Get-CPSkillPoolDir {
    return Join-Path (Get-CPDataDir) 'skills'
}

# Creates a link at $Dest pointing to directory $Source: a directory
# junction on Windows (no admin rights needed, readable by the cmd and sh
# implementations), a symlink elsewhere. Returns $true on success.
function New-CPSkillLink {
    param([string]$Source, [string]$Dest)
    try {
        if ($IsWindows -or ($PSVersionTable.PSEdition -eq 'Desktop')) {
            New-Item -ItemType Junction -Path $Dest -Target $Source -ErrorAction Stop | Out-Null
        } else {
            New-Item -ItemType SymbolicLink -Path $Dest -Target $Source -ErrorAction Stop | Out-Null
        }
        return $true
    } catch {
        return $false
    }
}

# Returns the literal link target of $Path, or $null when it is not a
# link (junction or symlink).
function Get-CPLinkTarget {
    param([string]$Path)
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    } catch {
        return $null
    }
    if (-not $item.LinkType) { return $null }
    $target = @($item.Target) | Select-Object -First 1
    if (-not $target) { return $null }
    $target = [string]$target
    # Windows PowerShell returns a symlink's raw substitute name with only
    # the \??\ prefix removed, so a UNC target reads as UNC\server\share.
    if ((Test-CPIsWindows) -and $target.StartsWith('UNC\', [System.StringComparison]::OrdinalIgnoreCase)) {
        $target = '\\' + $target.Substring(4)
    }
    return $target
}

# Removes a link without touching its target. FileSystemInfo.Delete() is
# non-recursive, so on a junction it removes only the reparse point.
# Deliberately NO Remove-Item fallback: on Windows PowerShell 5.1,
# Remove-Item on a junction follows the reparse point and deletes the
# TARGET's contents (fixed only in PS 6.2+) — failing here must never
# escalate into deleting the user's skill source.
function Remove-CPSkillLink {
    param([string]$Path)
    try {
        (Get-Item -LiteralPath $Path -Force -ErrorAction Stop).Delete()
        return $true
    } catch {
        return $false
    }
}

# Returns $true when the link at $Path is managed, i.e. its target lies
# under the pool directory.
function Test-CPManagedSkillLink {
    param([string]$Path, [string]$PoolDir)
    $target = Get-CPLinkTarget -Path $Path
    if (-not $target) { return $false }
    $normTarget = $target.Replace('\', '/').TrimEnd('/')
    $normPool = $PoolDir.Replace('\', '/').TrimEnd('/')
    # Windows paths are case-insensitive; %LOCALAPPDATA% casing can differ
    # between the shell that created a junction and this one.
    if ($IsWindows -or ($PSVersionTable.PSEdition -eq 'Desktop')) {
        return $normTarget.StartsWith("$normPool/", [System.StringComparison]::OrdinalIgnoreCase)
    }
    return $normTarget.StartsWith("$normPool/", [System.StringComparison]::Ordinal)
}

# Returns the valid skill names from manifest file $Path. Blank lines and
# # comments are skipped; invalid names warn and are skipped so one bad
# line never fails a whole sync.
function Read-CPSkillManifest {
    param([string]$Path)
    $names = @()
    try {
        $lines = @(Get-Content -LiteralPath $Path -ErrorAction Stop)
    } catch {
        return $names
    }
    foreach ($line in $lines) {
        $trimmed = $line.Trim()
        if (-not $trimmed) { continue }
        if ($trimmed.StartsWith('#')) { continue }
        if ($trimmed -notmatch '^[A-Za-z0-9_-]+$') {
            $host.UI.WriteErrorLine("claude-profile: skills.conf: ignoring invalid skill name '$trimmed'")
            continue
        }
        $names += $trimmed
    }
    return $names
}

# Returns the names of every skill registered in the pool, including
# dangling registrations (link whose source is gone) so listings can
# report them and sync can warn.
function Get-CPPoolSkills {
    param([string]$PoolDir)
    if (-not (Test-Path -LiteralPath $PoolDir -PathType Container)) { return @() }
    return @(Get-ChildItem -LiteralPath $PoolDir -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.PSIsContainer -or $_.LinkType } |
        ForEach-Object { $_.Name })
}

# Returns the desired skill set for a profile: the manifest names when
# skills.conf exists, every pool skill otherwise.
function Get-CPDesiredSkills {
    param([string]$ProfileDir, [string]$PoolDir)
    $manifest = Join-Path $ProfileDir 'skills.conf'
    if (Test-Path -LiteralPath $manifest -PathType Leaf) {
        return @(Read-CPSkillManifest -Path $manifest)
    }
    return @(Get-CPPoolSkills -PoolDir $PoolDir)
}

# Fails when <data>/skills exists but looks like a Claude Code profile —
# i.e. a profile named 'skills' created before that name was reserved.
# Without this, pool operations would enumerate its internals as skills
# and link them into every profile.
function Test-CPPoolGuard {
    $poolDir = Get-CPSkillPoolDir
    if (-not (Test-Path -LiteralPath $poolDir -PathType Container)) { return $true }
    if ((Test-Path -LiteralPath (Join-Path $poolDir 'settings.json') -PathType Leaf) -or
        (Test-Path -LiteralPath (Join-Path $poolDir '.credentials.json') -PathType Leaf)) {
        $host.UI.WriteErrorLine("claude-profile: $poolDir looks like a Claude Code profile, not a skill pool (the name 'skills' is now reserved). Move that profile aside before using skill pools.")
        return $false
    }
    return $true
}

# Re-materializes managed skill links for profile $Name from its manifest
# (or the whole pool when no manifest).
function Sync-CPProfileSkills {
    param([string]$Name)
    $dataDir = Get-CPDataDir
    $poolDir = Get-CPSkillPoolDir
    $profileDir = Join-Path $dataDir $Name
    $skillsDir = Join-Path $profileDir 'skills'
    if (-not (Test-CPPoolGuard)) { return $false }
    # A manifest that exists but can't be read must abort, not silently
    # become "select nothing" and strip the profile's managed links.
    $manifest = Join-Path $profileDir 'skills.conf'
    if (Test-Path -LiteralPath $manifest -PathType Leaf) {
        try {
            [void](Get-Content -LiteralPath $manifest -ErrorAction Stop)
        } catch {
            $host.UI.WriteErrorLine("claude-profile: cannot read ${manifest}; not syncing")
            return $false
        }
    }
    $desired = @(Get-CPDesiredSkills -ProfileDir $profileDir -PoolDir $poolDir)
    try {
        New-Item -ItemType Directory -Path $skillsDir -Force -ErrorAction Stop | Out-Null
    } catch {
        $host.UI.WriteErrorLine("claude-profile: cannot create $skillsDir")
        return $false
    }

    # Pass 1: drop managed links that are dangling or no longer desired.
    foreach ($entry in @(Get-ChildItem -LiteralPath $skillsDir -Force -ErrorAction SilentlyContinue)) {
        if (-not $entry.LinkType) { continue }
        if (-not (Test-CPManagedSkillLink -Path $entry.FullName -PoolDir $poolDir)) { continue }
        $poolEntry = Join-Path $poolDir $entry.Name
        if (($desired -notcontains $entry.Name) -or
            -not (Test-Path -LiteralPath $poolEntry -PathType Container)) {
            if (-not (Remove-CPSkillLink -Path $entry.FullName)) {
                $host.UI.WriteErrorLine("claude-profile: could not remove $($entry.FullName)")
            }
        }
    }

    # Pass 2: create links missing from the desired set.
    foreach ($want in $desired) {
        $poolEntry = Join-Path $poolDir $want
        if (-not (Test-Path -LiteralPath $poolEntry -PathType Container)) {
            $host.UI.WriteErrorLine("claude-profile: skill '$want' is not in the pool (or its source is gone); skipping")
            continue
        }
        $dest = Join-Path $skillsDir $want
        if (Test-Path -LiteralPath $dest) {
            if (-not (Test-CPManagedSkillLink -Path $dest -PoolDir $poolDir)) {
                $host.UI.WriteErrorLine("claude-profile: skill '$want': unmanaged entry already at $dest; skipping")
            }
            continue
        }
        if (-not (New-CPSkillLink -Source $poolEntry -Dest $dest)) {
            $host.UI.WriteErrorLine("claude-profile: could not link skill '$want'")
        }
    }
    return $true
}

# --- Profile settings helpers (create --init, show, edit, clone) ---

# $true on Windows (PowerShell 5.1 Desktop or pwsh with $IsWindows).
function Test-CPIsWindows {
    return [bool]($IsWindows -or ($PSVersionTable.PSEdition -eq 'Desktop'))
}

# Writes a settings.json skeleton to $Path (UTF-8 without BOM, LF endings,
# byte-identical to the sh and cmd skeletons apart from cmd's CRLF).
function Write-CPSettingsSkeleton {
    param([string]$Path)
    $lines = @(
        '{'
        '  "env": {'
        '    "ANTHROPIC_API_KEY": "YOUR_API_KEY_HERE",'
        '    "ANTHROPIC_BASE_URL": "https://YOUR_ENDPOINT_HERE",'
        '    "CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS": "0"'
        '  },'
        '  "model": "claude-sonnet-4-6",'
        '  "advisorModel": "claude-opus-4-8",'
        '  "fallbackModel": ["claude-haiku-4-5"],'
        '  "effortLevel": "high",'
        '  "alwaysThinkingEnabled": false,'
        '  "permissions": {'
        '    "allow": [],'
        '    "deny": []'
        '  },'
        '  "autoMemoryEnabled": true,'
        '  "autoCompactEnabled": true,'
        '  "fileCheckpointingEnabled": true,'
        '  "cleanupPeriodDays": 30,'
        '  "language": "english",'
        '  "editorMode": "normal",'
        '  "preferredNotifChannel": "auto"'
        '}'
    )
    $text = ($lines -join "`n") + "`n"
    [System.IO.File]::WriteAllText($Path, $text, (New-Object System.Text.UTF8Encoding($false)))
}

# Opens $Path in $env:VISUAL or $env:EDITOR. On Windows, falls back to
# notepad; elsewhere prints a diagnostic, as the sh version does. Returns
# nothing: the editor must keep the console's stdout (callers must not pipe
# this function, or a terminal editor would lose its terminal).
function Open-CPEditor {
    param([string]$Path)
    $editor = $null
    if ($env:VISUAL) {
        $editor = $env:VISUAL
    } elseif ($env:EDITOR) {
        $editor = $env:EDITOR
    } elseif ($IsWindows -or ($PSVersionTable.PSEdition -eq 'Desktop')) {
        $editor = 'notepad.exe'
    }
    if (-not $editor) {
        $host.UI.WriteErrorLine("claude-profile: no `$VISUAL or `$EDITOR set; settings file is at: $Path")
        return
    }
    & $editor $Path
}

# Recursively copies profile directory $Source to $Dest. Links (skill
# junctions/symlinks) are recreated as links to the same target rather
# than followed, so a clone never duplicates a skill source and managed
# links stay managed. Copy-Item -Recurse would follow them.
function Copy-CPProfileTree {
    param([string]$Source, [string]$Dest)
    New-Item -ItemType Directory -Path $Dest -ErrorAction Stop | Out-Null
    foreach ($item in @(Get-ChildItem -LiteralPath $Source -Force -ErrorAction Stop)) {
        $to = Join-Path $Dest $item.Name
        $target = $null
        # Only real links; a hard-linked file reports a LinkType too but is
        # copied as a file.
        if ($item.LinkType -eq 'SymbolicLink' -or $item.LinkType -eq 'Junction') {
            $target = Get-CPLinkTarget -Path $item.FullName
        }
        if ($target -and (Test-CPIsWindows)) {
            # Recreate the same kind of link with the target text verbatim,
            # as robocopy /SJ /SL does: a junction stays a junction, a
            # directory or file symlink stays one, and a relative target
            # stays relative to the link. mklink, unlike New-Item, also
            # accepts a missing target, so a dangling link clones as-is.
            $kind = if ($item.LinkType -eq 'Junction') { '/J ' } elseif ($item.PSIsContainer) { '/D ' } else { '' }
            & cmd.exe /d /c "mklink $kind`"$to`" `"$target`"" *> $null
            if ($LASTEXITCODE -ne 0) {
                throw "could not recreate link '$to' (a symbolic link needs Developer Mode or administrator rights)"
            }
        } elseif ($target -and $item.PSIsContainer) {
            if (-not (New-CPSkillLink -Source $target -Dest $to)) {
                throw "could not recreate link '$to'"
            }
        } elseif ($target) {
            New-Item -ItemType SymbolicLink -Path $to -Target $target -ErrorAction Stop | Out-Null
        } elseif ($item.PSIsContainer) {
            Copy-CPProfileTree -Source $item.FullName -Dest $to
        } else {
            Copy-Item -LiteralPath $item.FullName -Destination $to -Force -ErrorAction Stop
        }
    }
    # Mode last, as cp -R does: a read-only (0555) source directory must
    # still be writable while its contents are copied in.
    if (-not (Test-CPIsWindows)) {
        Copy-CPUnixMode -Source $Source -Dest $Dest
    }
}

# Deletes the tree at $Path without following links: each junction or
# symlink is removed with FileSystemInfo.Delete(), which drops only the
# link. Remove-Item -Recurse would follow junctions on Windows PowerShell
# 5.1 and delete the skill sources they point at.
function Remove-CPTreeNoFollow {
    param([string]$Path)
    $root = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $root) { return }
    # Delete() refuses read-only entries (e.g. git objects in a repo that
    # 'skills install' cloned), so clear the flag first. On Windows a link's
    # attributes are its own; on Unix they describe the target and setting
    # them chmods through the link, so links are left alone there (deleting
    # a link never needs it).
    $isUnixLink = $root.LinkType -and -not (Test-CPIsWindows)
    if (-not $isUnixLink -and ($root.Attributes -band [System.IO.FileAttributes]::ReadOnly)) {
        $root.Attributes = $root.Attributes -band (-bnot [System.IO.FileAttributes]::ReadOnly)
    }
    if ($root.LinkType -or -not $root.PSIsContainer) {
        $root.Delete()
        return
    }
    foreach ($child in @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop)) {
        Remove-CPTreeNoFollow -Path $child.FullName
    }
    $root.Delete()
}

# Gives directory $Dest the Unix permission bits of $Source, as cp -R does.
# New-Item would leave the default (usually 0755), exposing a private 0700
# profile directory to other users. If the mode cannot be copied, falls back
# to 0700 rather than leaving the directory more open than its source.
function Copy-CPUnixMode {
    param([string]$Source, [string]$Dest)
    try {
        $mode = (Get-Item -LiteralPath $Source -Force).UnixFileMode
        if ($null -ne $mode) {
            (Get-Item -LiteralPath $Dest -Force).UnixFileMode = $mode
            return
        }
    } catch { }
    & chmod --reference="$Source" -- "$Dest" 2>$null
    if ($LASTEXITCODE -ne 0) {
        & chmod 700 -- "$Dest" 2>$null
    }
}

# Returns the profile name from the default file, or $null when unset.
function Get-CPDefaultName {
    param([string]$DefaultFile)
    if (-not (Test-Path -LiteralPath $DefaultFile -PathType Leaf)) { return $null }
    $name = (Get-Content -LiteralPath $DefaultFile -Raw)
    if ($null -eq $name) { return $null }
    $name = $name.Trim()
    if (-not $name) { return $null }
    return $name
}

# Returns, for each argument of the function invocation $Invocation, whether
# it was written as an array literal (claude --allowedTools Bash,Edit), or
# $null when the source cannot be matched to $ArgCount arguments (splatting,
# -name:value, an interactive call continued over several lines). Used to
# pass arguments on exactly as a direct native call would: a typed literal
# like Bash,Edit becomes one comma-joined argument, while an array held in a
# variable ($dirs) or produced by an expression becomes separate arguments.
function Get-CPArrayLiteralFlags {
    param([System.Management.Automation.InvocationInfo]$Invocation, [int]$ArgCount)
    try {
        $errors = $null
        $tokens = $null
        $line = 1
        # From a script file, parse the file so a call continued over several
        # lines is seen whole; interactively only the first line is known.
        if ($Invocation.ScriptName -and (Test-Path -LiteralPath $Invocation.ScriptName)) {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($Invocation.ScriptName, [ref]$tokens, [ref]$errors)
            $line = $Invocation.ScriptLineNumber
        } else {
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($Invocation.Line, [ref]$tokens, [ref]$errors)
        }
        $offset = $Invocation.OffsetInLine
        $cmd = $ast.Find({
            param($n)
            ($n -is [System.Management.Automation.Language.CommandAst]) -and
            ($n.Extent.StartLineNumber -eq $line) -and
            ($n.Extent.StartColumnNumber -eq $offset)
        }, $true)
        if (-not $cmd) { return $null }
        $flags = New-Object System.Collections.Generic.List[bool]
        $sawDoubleDash = $false
        $elements = $cmd.CommandElements
        for ($i = 1; $i -lt $elements.Count; $i++) {
            $e = $elements[$i]
            if ($e -is [System.Management.Automation.Language.VariableExpressionAst] -and $e.Splatted) {
                return $null
            }
            # PowerShell drops the first bare -- before the function sees it.
            # Windows PowerShell parses it as a parameter token, pwsh 6+ as a
            # bare word; a quoted '--' is passed through and kept.
            if (-not $sawDoubleDash -and $e.Extent.Text -eq '--' -and
                (($e -is [System.Management.Automation.Language.CommandParameterAst]) -or
                 ($e -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                  $e.StringConstantType -eq 'BareWord'))) {
                $sawDoubleDash = $true
                continue
            }
            if ($e -is [System.Management.Automation.Language.CommandParameterAst]) {
                if ($e.Argument) { return $null }
                $flags.Add($false)
                continue
            }
            $flags.Add($e -is [System.Management.Automation.Language.ArrayLiteralAst])
        }
        if ($flags.Count -ne $ArgCount) { return $null }
        return ,$flags.ToArray()
    } catch {
        return $null
    }
}

# Returns $Arguments (minus the first $Skip) as an array ready to splat into
# a native command, matching what a direct native call would receive (see
# Get-CPArrayLiteralFlags): array literals are joined with commas, any other
# array is expanded into separate arguments. Built in a list and returned
# with the unary comma so neither the pipeline nor an if-expression unrolls
# it (a lone argument would otherwise become a bare string that splatting
# spreads into characters).
function ConvertTo-CPNativeArgs {
    param([object[]]$Arguments, [int]$Skip = 0, [bool[]]$LiteralFlags = $null)
    $list = New-Object System.Collections.Generic.List[object]
    for ($i = $Skip; $i -lt $Arguments.Count; $i++) {
        $a = $Arguments[$i]
        if ($a -is [System.Array]) {
            if ($LiteralFlags -and $LiteralFlags[$i]) {
                $list.Add(($a -join ','))
            } else {
                foreach ($item in $a) { $list.Add($item) }
            }
        } else {
            $list.Add($a)
        }
    }
    return ,$list.ToArray()
}

# --- claude wrapper ---
# Auto-resolves the default profile before calling the real claude binary.
# If CLAUDE_CONFIG_DIR is already set (e.g. via 'claude-profile use'),
# it passes through without overriding.

function claude {
    Invoke-CPUpdateCheck
    # Covers directory changes the hook above may have missed.
    Invoke-CPAutoSwitch
    if (-not $env:CLAUDE_CONFIG_DIR) {
        $DataDir = Get-CPDataDir
        $DefaultFile = Join-Path $DataDir '.default'
        if (Test-Path $DefaultFile) {
            $Name = (Get-Content $DefaultFile -Raw).Trim()
            $ProfilePath = Join-Path $DataDir $Name
            if ($Name -and (Test-Path $ProfilePath -PathType Container)) {
                $env:CLAUDE_CONFIG_DIR = $ProfilePath
                # Mark it auto-managed, not an explicit pin: without this, the
                # first `claude` run would freeze the session on the default
                # profile and later .claude-profile directories would be
                # ignored.
                $env:CLAUDE_PROFILE_AUTO_SET = $ProfilePath
            }
        }
    }
    $ClaudePath = (Get-Command claude -CommandType Application -ErrorAction SilentlyContinue |
                   Select-Object -First 1).Source
    if (-not $ClaudePath) {
        $host.UI.WriteErrorLine("claude-profile: 'claude' binary not found in PATH")
        return
    }
    $Flags = Get-CPArrayLiteralFlags -Invocation $MyInvocation -ArgCount $args.Count
    $Forward = ConvertTo-CPNativeArgs -Arguments $args -LiteralFlags $Flags
    # Forward pipeline input ('text' | claude -p) the way a direct native
    # call would; without it claude would read the console instead.
    if ($MyInvocation.ExpectingInput) {
        $input | & $ClaudePath @Forward
    } else {
        & $ClaudePath @Forward
    }
}

# --- claude-profile management function ---

function claude-profile {
    $ErrorActionPreference = 'Stop'

    # --- Platform-aware data directory ---
    $DataDir = Get-CPDataDir
    $DefaultFile = Join-Path $DataDir '.default'

    # --- Parse $args manually ---
    $Command = if ($args.Count -gt 0) { $args[0] } else { $null }

    # --- Helpers (nested functions, scoped to claude-profile) ---

    function _cp_die {
        param([string]$Message)
        $host.UI.WriteErrorLine("claude-profile: $Message")
    }

    function _cp_validate_name {
        param([string]$Name)
        if ([string]::IsNullOrEmpty($Name)) {
            _cp_die 'profile name must not be empty'
            return $false
        }
        if ($Name.StartsWith('.')) {
            _cp_die "invalid profile name '$Name': must not start with '.'"
            return $false
        }
        if ($Name.Contains('..')) {
            _cp_die "invalid profile name '$Name': must not contain '..'"
            return $false
        }
        if ($Name.Contains('/')) {
            _cp_die "invalid profile name '$Name': must not contain '/'"
            return $false
        }
        if ($Name.Contains('\')) {
            _cp_die "invalid profile name '$Name': must not contain '\'"
            return $false
        }
        if ($Name -notmatch '^[A-Za-z0-9_-]+$') {
            _cp_die "invalid profile name '$Name': use only letters, digits, hyphens, underscores"
            return $false
        }
        if ($Name -eq 'skills') {
            _cp_die "profile name 'skills' is reserved for the skill pool"
            return $false
        }
        return $true
    }

    function _cp_validate_skill_name {
        param([string]$Name)
        if ([string]::IsNullOrEmpty($Name)) {
            _cp_die 'skill name must not be empty'
            return $false
        }
        if ($Name -notmatch '^[A-Za-z0-9_-]+$') {
            _cp_die "invalid skill name '$Name': use only letters, digits, hyphens, underscores"
            return $false
        }
        return $true
    }

    # Resolves the profile a skills command acts on: the explicit argument
    # if given, else the active profile, else the default. Returns the
    # profile name, or $null after printing an error.
    function _cp_skills_profile {
        param([string]$ArgName)
        $name = $null
        if ($ArgName) {
            if (-not (_cp_validate_name $ArgName)) { return $null }
            $name = $ArgName
        } elseif ($env:CLAUDE_CONFIG_DIR) {
            $normalized = $env:CLAUDE_CONFIG_DIR.Replace('\', '/')
            $normalizedData = $DataDir.Replace('\', '/')
            # Case-insensitive on Windows: CLAUDE_CONFIG_DIR may be
            # inherited from a cmd/Git Bash session with different
            # %LOCALAPPDATA% casing.
            $cmp = if ($IsWindows -or ($PSVersionTable.PSEdition -eq 'Desktop')) {
                [System.StringComparison]::OrdinalIgnoreCase
            } else {
                [System.StringComparison]::Ordinal
            }
            if ($normalized.StartsWith("$normalizedData/", $cmp)) {
                $name = Split-Path $env:CLAUDE_CONFIG_DIR -Leaf
            } else {
                _cp_die 'active CLAUDE_CONFIG_DIR is not a managed profile; pass a profile name'
                return $null
            }
        } elseif (Test-Path $DefaultFile) {
            $name = (Get-Content $DefaultFile -Raw).Trim()
            if (-not $name) {
                _cp_die 'no profile specified and no default profile set'
                return $null
            }
        } else {
            _cp_die 'no profile specified and no default profile set'
            return $null
        }
        if (-not (Test-Path (Join-Path $DataDir $name) -PathType Container)) {
            _cp_die "profile '$name' does not exist"
            return $null
        }
        return $name
    }

    # --- Command dispatch ---

    switch ($Command) {
        'use' {
            $ArgName = if ($args.Count -gt 1) { $args[1] } else { $null }
            if ([string]::IsNullOrEmpty($ArgName)) {
                _cp_die 'usage: claude-profile use <name>'
                return
            }
            if ($args.Count -gt 2) {
                _cp_die "unexpected argument after profile name: '$($args[2])'"
                return
            }
            if (-not (_cp_validate_name $ArgName)) { return }
            $ProfileDir = Join-Path $DataDir $ArgName
            if (-not (Test-Path $ProfileDir -PathType Container)) {
                _cp_die "profile '$ArgName' does not exist. Create it with: claude-profile create $ArgName"
                return
            }
            $env:CLAUDE_CONFIG_DIR = $ProfileDir
            # Dropping the auto-set marker pins the session: subsequent
            # directory changes will no longer override this choice.
            Remove-Item Env:\CLAUDE_PROFILE_AUTO_SET -ErrorAction SilentlyContinue
            Write-Host "Switched to profile: $ArgName"
        }

        'auto' {
            # Defaulted to 'status' rather than $null so the inner switch has a
            # real value to match on.
            $Sub = if ($args.Count -gt 1) { $args[1] } else { 'status' }
            switch ($Sub) {
                'on' {
                    $Script:CPAutoOff = $false
                    Remove-Item Env:\CLAUDE_CONFIG_DIR -ErrorAction SilentlyContinue
                    Remove-Item Env:\CLAUDE_PROFILE_AUTO_SET -ErrorAction SilentlyContinue
                    $Script:CPAutoLastPwd = $null
                    Invoke-CPAutoSwitch
                    Write-Host 'Directory-local auto-switching enabled.'
                }
                'off' {
                    $Script:CPAutoOff = $true
                    Write-Host 'Directory-local auto-switching disabled for this session.'
                }
                'status' {
                    if ($env:CLAUDE_PROFILE_NO_AUTO_SWITCH) {
                        Write-Host 'Auto-switching: disabled (CLAUDE_PROFILE_NO_AUTO_SWITCH is set)'
                    } elseif ($Script:CPAutoOff) {
                        Write-Host 'Auto-switching: disabled for this session'
                    } elseif ($env:CLAUDE_CONFIG_DIR -and ($env:CLAUDE_CONFIG_DIR -ne $env:CLAUDE_PROFILE_AUTO_SET)) {
                        Write-Host 'Auto-switching: pinned (an explicit profile is active)'
                        Write-Host "Run 'claude-profile auto on' to resume auto-switching."
                    } else {
                        Write-Host 'Auto-switching: enabled'
                    }
                    $Dotfile = Find-CPDotfile -StartDir (Get-CPCurrentFileSystemPath)
                    if ($Dotfile) {
                        $DotName = Read-CPDotfile -Path $Dotfile
                        if (-not $DotName) { $DotName = '<empty>' }
                        Write-Host "Directory profile: $DotName ($Dotfile)"
                    } else {
                        Write-Host 'Directory profile: none in scope'
                    }
                }
                default {
                    _cp_die 'usage: claude-profile auto [on|off|status]'
                    return
                }
            }
        }

        'local' {
            $Sub = if ($args.Count -gt 1) { $args[1] } else { $null }
            $Cwd = Get-CPCurrentFileSystemPath
            if (-not $Cwd) {
                _cp_die 'the current location is not a filesystem directory'
                return
            }
            $LocalFile = Join-Path $Cwd $Script:CPDotfileName
            if (-not $Sub) {
                $Dotfile = Find-CPDotfile -StartDir $Cwd
                if (-not $Dotfile) {
                    _cp_die "no $($Script:CPDotfileName) found in this directory or any parent"
                    return
                }
                $DotName = Read-CPDotfile -Path $Dotfile
                if (-not $DotName) { $DotName = '<empty>' }
                Write-Host $Dotfile
                Write-Host "Profile: $DotName"
                return
            }
            if ($Sub -eq '--remove' -or $Sub -eq '--clear') {
                if (-not (Test-Path -LiteralPath $LocalFile -PathType Leaf)) {
                    _cp_die "no $($Script:CPDotfileName) in the current directory"
                    return
                }
                Remove-Item -LiteralPath $LocalFile -Force
                Write-Host "Removed $LocalFile"
                $Script:CPAutoLastPwd = $null
                Invoke-CPAutoSwitch
                return
            }
            if ($Sub.StartsWith('-')) {
                _cp_die "unknown option '$Sub'"
                return
            }
            if ($args.Count -gt 2) {
                _cp_die "unexpected argument after profile name: '$($args[2])'"
                return
            }
            if (-not (_cp_validate_name $Sub)) { return }
            $ProfileDir = Join-Path $DataDir $Sub
            if (-not (Test-Path $ProfileDir -PathType Container)) {
                _cp_die "profile '$Sub' does not exist. Create it with: claude-profile create $Sub"
                return
            }
            [System.IO.File]::WriteAllText($LocalFile, "$Sub`n")
            Write-Host "Wrote $LocalFile (profile: $Sub)"
            $Script:CPAutoLastPwd = $null
            Invoke-CPAutoSwitch
        }

        'create' {
            $DoInit = $false
            $ArgName = $null
            foreach ($A in @($args | Select-Object -Skip 1)) {
                $A = [string]$A
                if ($A -eq '--init') {
                    $DoInit = $true
                } elseif ($A.StartsWith('-')) {
                    _cp_die "unknown option '$A'"
                    return
                } elseif ($null -ne $ArgName) {
                    _cp_die "unexpected argument '$A'"
                    return
                } else {
                    $ArgName = $A
                }
            }
            if ([string]::IsNullOrEmpty($ArgName)) {
                _cp_die 'usage: claude-profile create [--init] <name>'
                return
            }
            if (-not (_cp_validate_name $ArgName)) { return }
            $ProfileDir = Join-Path $DataDir $ArgName
            if (Test-Path $ProfileDir -PathType Container) {
                _cp_die "profile '$ArgName' already exists"
                return
            }
            New-Item -ItemType Directory -Path $ProfileDir -Force | Out-Null
            Write-Host "Created profile: $ArgName"
            Write-Host "Config directory: $ProfileDir"
            # A new profile has no manifest, so this links every pool skill
            # (the backward-compatible "all" default). No pool: no-op.
            if (Test-Path (Get-CPSkillPoolDir) -PathType Container) {
                Sync-CPProfileSkills -Name $ArgName | Out-Null
            }
            if ($DoInit) {
                $Settings = Join-Path $ProfileDir 'settings.json'
                Write-CPSettingsSkeleton -Path $Settings
                Write-Host "Config skeleton written to: $Settings"
                Write-Host 'Tip: remove "ANTHROPIC_BASE_URL" if using the default Anthropic endpoint.'
                # Only an explicitly configured editor opens here; the
                # Windows notepad fallback is reserved for 'edit'.
                if ($env:VISUAL -or $env:EDITOR) {
                    Open-CPEditor -Path $Settings
                }
            }
        }

        { $_ -eq 'list' -or $_ -eq 'ls' } {
            if (-not (Test-Path $DataDir -PathType Container)) {
                Write-Host 'No profiles found. Create one with: claude-profile create <name>'
                return
            }
            $CurDefault = ''
            if (Test-Path $DefaultFile) {
                $CurDefault = (Get-Content $DefaultFile -Raw).Trim()
            }
            # Derive active profile name from CLAUDE_CONFIG_DIR
            $Active = ''
            if ($env:CLAUDE_CONFIG_DIR) {
                $Normalized = $env:CLAUDE_CONFIG_DIR.Replace('\', '/')
                $NormalizedData = $DataDir.Replace('\', '/')
                if ($Normalized.StartsWith("$NormalizedData/")) {
                    $Active = Split-Path $env:CLAUDE_CONFIG_DIR -Leaf
                }
            }
            $Entries = @(Get-ChildItem -Path $DataDir -Directory -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -ne 'skills' })
            if (-not $Entries -or $Entries.Count -eq 0) {
                Write-Host 'No profiles found. Create one with: claude-profile create <name>'
                return
            }
            $PoolCount = @(Get-CPPoolSkills -PoolDir (Get-CPSkillPoolDir)).Count
            foreach ($Entry in $Entries) {
                $SkillNote = ''
                $Manifest = Join-Path $Entry.FullName 'skills.conf'
                if (Test-Path -LiteralPath $Manifest -PathType Leaf) {
                    $SkillCount = @(Read-CPSkillManifest -Path $Manifest).Count
                    $SkillNote = " [skills: $SkillCount/$PoolCount]"
                }
                $IsDefault = ($Entry.Name -eq $CurDefault)
                $IsActive = ($Entry.Name -eq $Active)
                if ($IsDefault -and $IsActive) {
                    Write-Host ">* $($Entry.Name) (default, active)$SkillNote"
                } elseif ($IsDefault) {
                    Write-Host " * $($Entry.Name) (default)$SkillNote"
                } elseif ($IsActive) {
                    Write-Host ">  $($Entry.Name) (active)$SkillNote"
                } else {
                    Write-Host "   $($Entry.Name)$SkillNote"
                }
            }
        }

        'default' {
            $ArgName = if ($args.Count -gt 1) { $args[1] } else { $null }
            if ([string]::IsNullOrEmpty($ArgName)) {
                # Get default
                if (Test-Path $DefaultFile) {
                    $CurDefault = (Get-Content $DefaultFile -Raw).Trim()
                    if ($CurDefault) {
                        Write-Host $CurDefault
                    } else {
                        _cp_die 'default profile file is empty. Set one with: claude-profile default <name>'
                        return
                    }
                } else {
                    _cp_die 'no default profile set. Set one with: claude-profile default <name>'
                    return
                }
                return
            }
            # Set default
            if (-not (_cp_validate_name $ArgName)) { return }
            $ProfileDir = Join-Path $DataDir $ArgName
            if (-not (Test-Path $ProfileDir -PathType Container)) {
                _cp_die "profile '$ArgName' does not exist. Create it with: claude-profile create $ArgName"
                return
            }
            if (-not (Test-Path $DataDir -PathType Container)) {
                New-Item -ItemType Directory -Path $DataDir -Force | Out-Null
            }
            [System.IO.File]::WriteAllText($DefaultFile, $ArgName)
            Write-Host "Default profile set to: $ArgName"
        }

        'which' {
            $ArgName = if ($args.Count -gt 1) { $args[1] } else { $null }
            if (-not [string]::IsNullOrEmpty($ArgName)) {
                # Named profile
                if (-not (_cp_validate_name $ArgName)) { return }
                $ProfileDir = Join-Path $DataDir $ArgName
                if (-not (Test-Path $ProfileDir -PathType Container)) {
                    _cp_die "profile '$ArgName' does not exist. Create it with: claude-profile create $ArgName"
                    return
                }
                Write-Host $ProfileDir
            } else {
                # Resolve default
                if (-not (Test-Path $DefaultFile)) {
                    _cp_die 'no default profile set. Use: claude-profile default <name>'
                    return
                }
                $CurDefault = (Get-Content $DefaultFile -Raw).Trim()
                if ([string]::IsNullOrEmpty($CurDefault)) {
                    _cp_die 'default profile file is empty. Set one with: claude-profile default <name>'
                    return
                }
                $ProfileDir = Join-Path $DataDir $CurDefault
                if (-not (Test-Path $ProfileDir -PathType Container)) {
                    _cp_die "profile '$CurDefault' does not exist. Create it with: claude-profile create $CurDefault"
                    return
                }
                Write-Host $ProfileDir
            }
        }

        'delete' {
            $ArgName = if ($args.Count -gt 1) { $args[1] } else { $null }
            if ([string]::IsNullOrEmpty($ArgName)) {
                _cp_die 'usage: claude-profile delete <name>'
                return
            }
            if (-not (_cp_validate_name $ArgName)) { return }
            $ProfileDir = Join-Path $DataDir $ArgName
            if (-not (Test-Path $ProfileDir -PathType Container)) {
                _cp_die "profile '$ArgName' does not exist"
                return
            }
            $Confirm = Read-Host "Delete profile `"$ArgName`" and all its data? [y/N]"
            if ($Confirm -match '^[yY]([eE][sS])?$') {
                Remove-Item -Path $ProfileDir -Recurse -Force
                Write-Host "Deleted profile: $ArgName"
                # Clear default if the deleted profile was the default
                if (Test-Path $DefaultFile) {
                    $CurDefault = (Get-Content $DefaultFile -Raw).Trim()
                    if ($CurDefault -eq $ArgName) {
                        Remove-Item -Path $DefaultFile -Force
                        Write-Host "Cleared default profile (was `"$ArgName`")"
                    }
                }
                # Unset CLAUDE_CONFIG_DIR if the deleted profile was active
                if ($env:CLAUDE_CONFIG_DIR -eq $ProfileDir) {
                    Remove-Item Env:\CLAUDE_CONFIG_DIR
                    Write-Host "Cleared active profile (was `"$ArgName`")"
                }
            } else {
                Write-Host 'Cancelled.'
            }
        }

        { $_ -eq 'rename' -or $_ -eq 'mv' } {
            $Old = if ($args.Count -gt 1) { [string]$args[1] } else { '' }
            $New = if ($args.Count -gt 2) { [string]$args[2] } else { '' }
            if (-not $Old -or -not $New) {
                _cp_die 'usage: claude-profile rename <old> <new>'
                return
            }
            if ($args.Count -gt 3) {
                _cp_die "unexpected argument: '$($args[3])'"
                return
            }
            if (-not (_cp_validate_name $Old)) { return }
            if (-not (_cp_validate_name $New)) { return }
            $OldDir = Join-Path $DataDir $Old
            $NewDir = Join-Path $DataDir $New
            if (-not (Test-Path -LiteralPath $OldDir -PathType Container)) {
                _cp_die "profile '$Old' does not exist"
                return
            }
            # Windows names are case-insensitive: 'rename work Work' targets the
            # same directory, so it is a case change, not a collision.
            $CaseOnly = (Test-CPIsWindows) -and ($Old -ieq $New) -and ($Old -cne $New)
            if (-not $CaseOnly -and (Test-Path -LiteralPath $NewDir)) {
                _cp_die "profile '$New' already exists"
                return
            }
            try {
                if (-not (Test-CPIsWindows)) {
                    # Move-Item compares paths case-insensitively and refuses
                    # 'a' -> 'A' even on a case-sensitive filesystem.
                    [System.IO.Directory]::Move($OldDir, $NewDir)
                } elseif ($CaseOnly) {
                    # Move-Item refuses a case-only rename; go via a temp name,
                    # and put it back rather than strand it there on failure.
                    # The temporary name must not exist: Move-Item would put
                    # the profile INSIDE an existing directory of that name.
                    $TmpN = 0
                    do {
                        $TmpN++
                        $TmpDir = Join-Path $DataDir ".rename-$PID-$TmpN"
                    } while (Test-Path -LiteralPath $TmpDir)
                    Move-Item -LiteralPath $OldDir -Destination $TmpDir -ErrorAction Stop
                    try {
                        Move-Item -LiteralPath $TmpDir -Destination $NewDir -ErrorAction Stop
                    } catch {
                        $MoveError = $_.Exception.Message
                        try {
                            Move-Item -LiteralPath $TmpDir -Destination $OldDir -ErrorAction Stop
                        } catch {
                            # Leaving it under the hidden temporary name without
                            # saying so would make the profile look lost.
                            throw "$MoveError; could not move it back either: its data is now at '$TmpDir' -- rename that folder to '$Old' by hand"
                        }
                        throw
                    }
                } else {
                    Move-Item -LiteralPath $OldDir -Destination $NewDir -ErrorAction Stop
                }
            } catch {
                _cp_die "could not rename profile '$Old': $($_.Exception.Message)"
                return
            }
            # Test-Path is case-insensitive on Windows, so confirm the exact
            # new name is what is actually listed.
            $Listed = @(Get-ChildItem -LiteralPath $DataDir -Directory -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -ceq $New })
            if ($Listed.Count -eq 0) {
                _cp_die "could not rename profile '$Old'"
                return
            }
            Write-Host "Renamed profile: $Old -> $New"
            # Follow the rename through default and active pointers.
            $CurDefault = Get-CPDefaultName -DefaultFile $DefaultFile
            $DefaultMatches = if (Test-CPIsWindows) { $CurDefault -ieq $Old } else { $CurDefault -ceq $Old }
            if ($CurDefault -and $DefaultMatches) {
                [System.IO.File]::WriteAllText($DefaultFile, $New)
                Write-Host "Updated default profile to: $New"
            }
            $ActiveMatches = if (Test-CPIsWindows) { $env:CLAUDE_CONFIG_DIR -ieq $OldDir } else { $env:CLAUDE_CONFIG_DIR -ceq $OldDir }
            if ($env:CLAUDE_CONFIG_DIR -and $ActiveMatches) {
                # Keep an auto-switched session auto-managed: the marker must
                # track the new path or it would read as a manual setting.
                $MarkerMatches = if (Test-CPIsWindows) { $env:CLAUDE_PROFILE_AUTO_SET -ieq $OldDir } else { $env:CLAUDE_PROFILE_AUTO_SET -ceq $OldDir }
                if ($MarkerMatches) {
                    $env:CLAUDE_PROFILE_AUTO_SET = $NewDir
                }
                $env:CLAUDE_CONFIG_DIR = $NewDir
                Write-Host "Updated active profile to: $New"
            }
        }

        { $_ -eq 'clone' -or $_ -eq 'copy' -or $_ -eq 'cp' } {
            $Src = if ($args.Count -gt 1) { [string]$args[1] } else { '' }
            $Dst = if ($args.Count -gt 2) { [string]$args[2] } else { '' }
            if (-not $Src -or -not $Dst) {
                _cp_die 'usage: claude-profile clone <source> <dest>'
                return
            }
            if ($args.Count -gt 3) {
                _cp_die "unexpected argument: '$($args[3])'"
                return
            }
            if (-not (_cp_validate_name $Src)) { return }
            if (-not (_cp_validate_name $Dst)) { return }
            $SrcDir = Join-Path $DataDir $Src
            $DstDir = Join-Path $DataDir $Dst
            if (-not (Test-Path -LiteralPath $SrcDir -PathType Container)) {
                _cp_die "profile '$Src' does not exist"
                return
            }
            if (Test-Path -LiteralPath $DstDir) {
                _cp_die "profile '$Dst' already exists"
                return
            }
            try {
                Copy-CPProfileTree -Source $SrcDir -Dest $DstDir
            } catch {
                $Reason = $_.Exception.Message
                # Never leave a half-built profile behind for list to show.
                try {
                    Remove-CPTreeNoFollow -Path $DstDir
                } catch {
                    _cp_die "could not remove the partial copy at $DstDir`: $($_.Exception.Message)"
                }
                _cp_die "could not clone profile '$Src': $Reason"
                return
            }
            Write-Host "Cloned profile: $Src -> $Dst"
            Write-Host "Config directory: $DstDir"
        }

        { $_ -eq 'exec' -or $_ -eq 'run' } {
            $ArgName = if ($args.Count -gt 1) { [string]$args[1] } else { '' }
            if (-not $ArgName) {
                _cp_die 'usage: claude-profile exec <name> [--] [claude args...]'
                return
            }
            if (-not (_cp_validate_name $ArgName)) { return }
            $ProfileDir = Join-Path $DataDir $ArgName
            if (-not (Test-Path -LiteralPath $ProfileDir -PathType Container)) {
                _cp_die "profile '$ArgName' does not exist. Create it with: claude-profile create $ArgName"
                return
            }
            # No '--' stripping here: PowerShell itself consumes the first
            # bare '--' on any function call, so that one already acted as
            # the separator, and any '--' still in $args is meant for claude.
            $Flags = Get-CPArrayLiteralFlags -Invocation $MyInvocation -ArgCount $args.Count
            $Forward = ConvertTo-CPNativeArgs -Arguments $args -Skip 2 -LiteralFlags $Flags
            $ClaudePath = (Get-Command claude -CommandType Application -ErrorAction SilentlyContinue |
                           Select-Object -First 1).Source
            if (-not $ClaudePath) {
                _cp_die "'claude' binary not found in PATH"
                return
            }
            # Run the real binary with the profile set for this one command
            # only; the session environment is restored afterwards.
            $SavedDir = $env:CLAUDE_CONFIG_DIR
            try {
                $env:CLAUDE_CONFIG_DIR = $ProfileDir
                if ($MyInvocation.ExpectingInput) {
                    $input | & $ClaudePath @Forward
                } else {
                    & $ClaudePath @Forward
                }
            } finally {
                if ($null -eq $SavedDir) {
                    Remove-Item Env:\CLAUDE_CONFIG_DIR -ErrorAction SilentlyContinue
                } else {
                    $env:CLAUDE_CONFIG_DIR = $SavedDir
                }
            }
        }

        { $_ -eq 'show' -or $_ -eq 'cat' -or $_ -eq 'edit' } {
            $Verb = if ($Command -eq 'edit') { 'edit' } else { 'show' }
            $ArgName = if ($args.Count -gt 1) { [string]$args[1] } else { '' }
            if (-not $ArgName) {
                $ArgName = Get-CPDefaultName -DefaultFile $DefaultFile
                if (-not $ArgName) {
                    _cp_die "usage: claude-profile $Verb <name> (no default profile set)"
                    return
                }
            }
            if (-not (_cp_validate_name $ArgName)) { return }
            $ProfileDir = Join-Path $DataDir $ArgName
            if (-not (Test-Path -LiteralPath $ProfileDir -PathType Container)) {
                _cp_die "profile '$ArgName' does not exist. Create it with: claude-profile create $ArgName"
                return
            }
            $Settings = Join-Path $ProfileDir 'settings.json'
            if ($Verb -eq 'show') {
                if (-not (Test-Path -LiteralPath $Settings -PathType Leaf)) {
                    _cp_die "profile '$ArgName' has no settings.json. Create one with: claude-profile create --init $ArgName"
                    return
                }
                # One string on the output stream, so it can be piped
                # (e.g. into ConvertFrom-Json); the host adds the final newline.
                [System.IO.File]::ReadAllText($Settings).TrimEnd("`r", "`n")
                return
            }
            if (-not (Test-Path -LiteralPath $Settings -PathType Leaf)) {
                Write-CPSettingsSkeleton -Path $Settings
                Write-Host "Created config skeleton: $Settings"
            }
            Open-CPEditor -Path $Settings
        }

        'skills' {
            $PoolDir = Get-CPSkillPoolDir
            if (-not (Test-CPPoolGuard)) { return }
            $Sub = if ($args.Count -gt 1) { $args[1] } else { $null }
            switch ($Sub) {
                'register' {
                    $SkillName = if ($args.Count -gt 2) { $args[2] } else { $null }
                    $SkillPath = if ($args.Count -gt 3) { $args[3] } else { $null }
                    if (-not $SkillName -or -not $SkillPath) {
                        _cp_die 'usage: claude-profile skills register <name> <path>'
                        return
                    }
                    if ($args.Count -gt 4) {
                        _cp_die "unexpected argument '$($args[4])'"
                        return
                    }
                    if (-not (_cp_validate_skill_name $SkillName)) { return }
                    if (-not (Test-Path -LiteralPath $SkillPath -PathType Container)) {
                        _cp_die "'$SkillPath' is not a directory"
                        return
                    }
                    if (-not (Test-Path -LiteralPath (Join-Path $SkillPath 'SKILL.md') -PathType Leaf)) {
                        _cp_die "'$SkillPath' does not contain a SKILL.md"
                        return
                    }
                    New-Item -ItemType Directory -Path $PoolDir -Force | Out-Null
                    $PoolEntry = Join-Path $PoolDir $SkillName
                    # Get-Item -Force sees dangling junctions too, which
                    # plain Test-Path resolves (to $false) and would let
                    # fall through to a misleading link-creation failure.
                    if (Get-Item -LiteralPath $PoolEntry -Force -ErrorAction SilentlyContinue) {
                        _cp_die "skill '$SkillName' is already registered"
                        return
                    }
                    $AbsPath = (Resolve-Path -LiteralPath $SkillPath).ProviderPath
                    if (-not (New-CPSkillLink -Source $AbsPath -Dest $PoolEntry)) {
                        _cp_die "could not create pool link for '$SkillName'"
                        return
                    }
                    Write-Host "Registered skill: $SkillName -> $AbsPath"
                    Write-Host "Run 'claude-profile skills sync --all' to link it into unfiltered profiles."
                }

                'unregister' {
                    $Rest = @($args | Select-Object -Skip 2)
                    $Force = $Rest -contains '--force'
                    $Names = @($Rest | Where-Object { $_ -ne '--force' })
                    foreach ($Token in $Names) {
                        if ("$Token".StartsWith('-')) {
                            _cp_die "unknown option '$Token'"
                            return
                        }
                    }
                    if ($Names.Count -ne 1) {
                        _cp_die 'usage: claude-profile skills unregister [--force] <name>'
                        return
                    }
                    $SkillName = $Names[0]
                    if (-not (_cp_validate_skill_name $SkillName)) { return }
                    $PoolEntry = Join-Path $PoolDir $SkillName
                    $Item = Get-Item -LiteralPath $PoolEntry -Force -ErrorAction SilentlyContinue
                    if (-not $Item) {
                        _cp_die "skill '$SkillName' is not registered"
                        return
                    }
                    if ($Item.LinkType) {
                        if (-not (Remove-CPSkillLink -Path $PoolEntry)) {
                            _cp_die "could not remove $PoolEntry"
                            return
                        }
                    } else {
                        if (-not $Force) {
                            _cp_die "'$SkillName' is a real directory in the pool; pass --force to delete it and its contents"
                            return
                        }
                        Remove-Item -LiteralPath $PoolEntry -Recurse -Force
                    }
                    foreach ($ProfileEntry in @(Get-ChildItem -Path $DataDir -Directory -ErrorAction SilentlyContinue |
                        Where-Object { $_.Name -ne 'skills' })) {
                        $Manifest = Join-Path $ProfileEntry.FullName 'skills.conf'
                        if ((Test-Path -LiteralPath $Manifest -PathType Leaf) -and
                            (@(Read-CPSkillManifest -Path $Manifest) -contains $SkillName)) {
                            _cp_die "note: profile '$($ProfileEntry.Name)' still lists '$SkillName' in skills.conf"
                        }
                    }
                    Write-Host "Unregistered skill: $SkillName"
                    Write-Host "Run 'claude-profile skills sync --all' to remove stale links from profiles."
                }

                'install' {
                    $Spec = if ($args.Count -gt 2) { $args[2] } else { $null }
                    $ProfileArg = if ($args.Count -gt 3) { $args[3] } else { $null }
                    if (-not $Spec) {
                        _cp_die 'usage: claude-profile skills install <owner/repo> [profile]'
                        return
                    }
                    if ($args.Count -gt 4) {
                        _cp_die "unexpected argument '$($args[4])'"
                        return
                    }
                    # GitHub shorthand owner/repo (optional .git suffix); the
                    # repo name becomes <profile>\skills\<repo>.
                    if ($Spec -notmatch '^([A-Za-z0-9][A-Za-z0-9-]*)/([^/]+)$') {
                        _cp_die "invalid repository '$Spec': expected GitHub owner/repo (e.g. quinnjr/my-skill)"
                        return
                    }
                    $GhOwner = $Matches[1]
                    $GhRepo = $Matches[2] -replace '\.git$', ''
                    if (-not (_cp_validate_skill_name $GhRepo)) { return }
                    $GhUrl = "https://github.com/$GhOwner/$GhRepo.git"
                    $ProfileName = _cp_skills_profile $ProfileArg
                    if (-not $ProfileName) { return }
                    if (-not (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) {
                        _cp_die "git is required for 'skills install'"
                        return
                    }
                    $SkillsDir = Join-Path (Join-Path $DataDir $ProfileName) 'skills'
                    $Dst = Join-Path $SkillsDir $GhRepo
                    $Existing = Get-Item -LiteralPath $Dst -Force -ErrorAction SilentlyContinue
                    # Non-interactive git: no terminal prompt and no Git
                    # Credential Manager window, so a missing or private repo
                    # fails instead of blocking.
                    $PrevPrompt = $env:GIT_TERMINAL_PROMPT
                    $PrevGcm = $env:GCM_INTERACTIVE
                    $env:GIT_TERMINAL_PROMPT = '0'
                    $env:GCM_INTERACTIVE = 'never'
                    try {
                        if ($Existing) {
                            if ($Existing.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                                _cp_die "$Dst is a link (pool skill or hand-made); remove it first"
                                return
                            }
                            if (-not (Test-Path -LiteralPath (Join-Path $Dst '.git'))) {
                                _cp_die "$Dst already exists and is not a git checkout"
                                return
                            }
                            # Raw config value, not 'remote get-url', so insteadOf
                            # rewrites don't break the comparison. GitHub names are
                            # case-insensitive.
                            $Origin = & git -C $Dst config --get remote.origin.url
                            $Have = "$Origin" -replace '\.git$', ''
                            $Want = $GhUrl -replace '\.git$', ''
                            if (-not [string]::Equals($Have, $Want, [System.StringComparison]::OrdinalIgnoreCase)) {
                                _cp_die "$Dst is a checkout of '$Origin', not $GhUrl"
                                return
                            }
                            Write-Host "Updating skill '$GhRepo'..."
                            & git -c credential.interactive=never -C $Dst pull --ff-only --quiet
                            if ($LASTEXITCODE -ne 0) {
                                _cp_die "could not update $Dst"
                                return
                            }
                            Write-Host "Updated skill '$GhRepo' in profile '$ProfileName'"
                            return
                        }
                        New-Item -ItemType Directory -Path $SkillsDir -Force | Out-Null
                        Write-Host "Cloning $GhUrl..."
                        & git -c credential.interactive=never clone --quiet --depth 1 -- $GhUrl $Dst
                        if ($LASTEXITCODE -ne 0) {
                            if (Test-Path -LiteralPath $Dst) { Remove-Item -LiteralPath $Dst -Recurse -Force }
                            _cp_die "could not clone $GhUrl"
                            return
                        }
                        if (-not (Test-Path -LiteralPath (Join-Path $Dst 'SKILL.md') -PathType Leaf)) {
                            Remove-Item -LiteralPath $Dst -Recurse -Force
                            _cp_die "$GhOwner/$GhRepo has no SKILL.md at its root; not installed"
                            return
                        }
                        Write-Host "Installed skill '$GhRepo' into profile '$ProfileName'"
                    } finally {
                        if ($null -eq $PrevPrompt) {
                            Remove-Item Env:\GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue
                        } else {
                            $env:GIT_TERMINAL_PROMPT = $PrevPrompt
                        }
                        if ($null -eq $PrevGcm) {
                            Remove-Item Env:\GCM_INTERACTIVE -ErrorAction SilentlyContinue
                        } else {
                            $env:GCM_INTERACTIVE = $PrevGcm
                        }
                    }
                }

                { $_ -eq 'add' -or $_ -eq 'remove' } {
                    $Op = $Sub
                    $SkillName = if ($args.Count -gt 2) { $args[2] } else { $null }
                    $ProfileArg = if ($args.Count -gt 3) { $args[3] } else { $null }
                    if (-not $SkillName) {
                        _cp_die "usage: claude-profile skills $Op <skill> [profile]"
                        return
                    }
                    if ($args.Count -gt 4) {
                        _cp_die "unexpected argument '$($args[4])'"
                        return
                    }
                    if (-not (_cp_validate_skill_name $SkillName)) { return }
                    $ProfileName = _cp_skills_profile $ProfileArg
                    if (-not $ProfileName) { return }
                    if ($Op -eq 'add' -and
                        -not (Test-Path -LiteralPath (Join-Path $PoolDir $SkillName) -PathType Container)) {
                        _cp_die "skill '$SkillName' is not in the pool. Register it with: claude-profile skills register $SkillName <path>"
                        return
                    }
                    $Manifest = Join-Path (Join-Path $DataDir $ProfileName) 'skills.conf'
                    # Materialize the implicit "all pool skills" default first
                    # so add/remove edits stay sticky.
                    if (-not (Test-Path -LiteralPath $Manifest -PathType Leaf)) {
                        $All = @(Get-CPPoolSkills -PoolDir $PoolDir)
                        [System.IO.File]::WriteAllLines($Manifest, [string[]]$All)
                    }
                    $Current = @(Read-CPSkillManifest -Path $Manifest)
                    if ($Op -eq 'add') {
                        if ($Current -notcontains $SkillName) { $Current += $SkillName }
                    } else {
                        $Current = @($Current | Where-Object { $_ -ne $SkillName })
                    }
                    [System.IO.File]::WriteAllLines($Manifest, [string[]]$Current)
                    if (-not (Sync-CPProfileSkills -Name $ProfileName)) { return }
                    if ($Op -eq 'add') {
                        Write-Host "Added skill '$SkillName' to profile '$ProfileName'"
                    } else {
                        Write-Host "Removed skill '$SkillName' from profile '$ProfileName'"
                    }
                }

                'set' {
                    $ListArg = if ($args.Count -gt 2) { $args[2] } else { $null }
                    $ProfileArg = if ($args.Count -gt 3) { $args[3] } else { $null }
                    if (-not $ListArg) {
                        _cp_die 'usage: claude-profile skills set <skill1,skill2,...> [profile]'
                        return
                    }
                    if ($args.Count -gt 4) {
                        _cp_die "unexpected argument '$($args[4])'"
                        return
                    }
                    $ProfileName = _cp_skills_profile $ProfileArg
                    if (-not $ProfileName) { return }
                    $Names = @()
                    foreach ($SkillName in ($ListArg -split ',')) {
                        if (-not $SkillName) { continue }
                        if (-not (_cp_validate_skill_name $SkillName)) { return }
                        if (-not (Test-Path -LiteralPath (Join-Path $PoolDir $SkillName) -PathType Container)) {
                            _cp_die "warning: skill '$SkillName' is not in the pool"
                        }
                        $Names += $SkillName
                    }
                    $Manifest = Join-Path (Join-Path $DataDir $ProfileName) 'skills.conf'
                    [System.IO.File]::WriteAllLines($Manifest, [string[]]$Names)
                    if (-not (Sync-CPProfileSkills -Name $ProfileName)) { return }
                    Write-Host "Set skills for profile '$ProfileName'"
                }

                'reset' {
                    $ProfileArg = if ($args.Count -gt 2) { $args[2] } else { $null }
                    if ($args.Count -gt 3) {
                        _cp_die "unexpected argument '$($args[3])'"
                        return
                    }
                    $ProfileName = _cp_skills_profile $ProfileArg
                    if (-not $ProfileName) { return }
                    Remove-Item -LiteralPath (Join-Path (Join-Path $DataDir $ProfileName) 'skills.conf') -Force -ErrorAction SilentlyContinue
                    if (-not (Sync-CPProfileSkills -Name $ProfileName)) { return }
                    Write-Host "Profile '$ProfileName' reset to all pool skills"
                }

                'sync' {
                    $Target = if ($args.Count -gt 2) { $args[2] } else { $null }
                    if ($args.Count -gt 3) {
                        _cp_die "unexpected argument '$($args[3])'"
                        return
                    }
                    if ($Target -eq '--all') {
                        foreach ($ProfileEntry in @(Get-ChildItem -Path $DataDir -Directory -ErrorAction SilentlyContinue |
                            Where-Object { $_.Name -ne 'skills' })) {
                            Sync-CPProfileSkills -Name $ProfileEntry.Name | Out-Null
                            Write-Host "Synced profile '$($ProfileEntry.Name)'"
                        }
                    } else {
                        $ProfileName = _cp_skills_profile $Target
                        if (-not $ProfileName) { return }
                        if (-not (Sync-CPProfileSkills -Name $ProfileName)) { return }
                        Write-Host "Synced profile '$ProfileName'"
                    }
                }

                $null {
                    if (-not (Test-Path -LiteralPath $PoolDir -PathType Container)) {
                        Write-Host 'No skill pool yet. Register a skill with: claude-profile skills register <name> <path>'
                        return
                    }
                    $ProfileName = _cp_skills_profile $null
                    if (-not $ProfileName) { return }
                    $ProfileDir = Join-Path $DataDir $ProfileName
                    if (Test-Path -LiteralPath (Join-Path $ProfileDir 'skills.conf') -PathType Leaf) {
                        Write-Host "Profile '$ProfileName': skills.conf present (filtered)"
                    } else {
                        Write-Host "Profile '$ProfileName': no skills.conf (all pool skills)"
                    }
                    Write-Host "Skill pool: $PoolDir"
                    $Desired = @(Get-CPDesiredSkills -ProfileDir $ProfileDir -PoolDir $PoolDir)
                    $Pool = @(Get-CPPoolSkills -PoolDir $PoolDir)
                    if ($Pool.Count -eq 0) {
                        Write-Host '  (pool is empty)'
                        return
                    }
                    foreach ($SkillName in $Pool) {
                        $PoolEntry = Join-Path $PoolDir $SkillName
                        $Dest = Join-Path (Join-Path $ProfileDir 'skills') $SkillName
                        $DestItem = Get-Item -LiteralPath $Dest -Force -ErrorAction SilentlyContinue
                        $Status = 'not linked'
                        if (-not (Test-Path -LiteralPath $PoolEntry -PathType Container)) {
                            $Status = 'dangling (target missing)'
                        } elseif ($DestItem) {
                            if (Test-CPManagedSkillLink -Path $Dest -PoolDir $PoolDir) {
                                $Status = 'linked'
                            } else {
                                $Status = 'conflict (unmanaged entry)'
                            }
                        } elseif ($Desired -contains $SkillName) {
                            $Status = 'selected, not linked (run sync)'
                        }
                        Write-Host ("  {0,-24} {1}" -f $SkillName, $Status)
                    }
                }

                default {
                    _cp_die "unknown skills command '$Sub'. Run 'claude-profile help' for usage."
                    return
                }
            }
        }

        'version' {
            Write-Host (Get-CPInstalledVersion)
        }

        'update' {
            $Force = $args -contains '--force'

            try {
                $resp = Invoke-RestMethod -Uri "$($Script:CPRepoApi)/releases/latest" -TimeoutSec 10 -ErrorAction Stop
            } catch {
                _cp_die 'update failed: could not reach GitHub'
                return
            }
            $latest = Get-CPTagVersion -Json ($resp | ConvertTo-Json -Compress -Depth 10)
            if (-not $latest) {
                _cp_die 'update failed: could not determine latest version'
                return
            }
            $tag = "v$latest"

            $installed = Get-CPInstalledVersion
            if (-not $Force -and $installed -ne 'unknown' -and -not (Test-CPVersionLessThan -A $installed -B $latest)) {
                _cp_die "already up to date (v$installed); latest is v$latest"
                return
            }

            $installDir = Get-CPInstallDir
            New-Item -ItemType Directory -Path $installDir -Force -ErrorAction SilentlyContinue | Out-Null
            # Temp dir is created INSIDE $installDir (not $env:TEMP) so the
            # final Move-Item below is guaranteed to be a same-volume,
            # atomic rename rather than a possible cross-volume copy+delete.
            $tmpDir = Join-Path $installDir ".update-$PID"
            try {
                New-Item -ItemType Directory -Path $tmpDir -Force -ErrorAction Stop | Out-Null
            } catch {
                _cp_die "update failed: could not create temp directory: $_"
                return
            }
            try {
                $assetBase = "$($Script:CPAssetBase)/$tag"
                try {
                    Invoke-WebRequest -Uri "$assetBase/SHA256SUMS" -OutFile (Join-Path $tmpDir 'SHA256SUMS') -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
                    Invoke-WebRequest -Uri "$assetBase/VERSION" -OutFile (Join-Path $tmpDir 'VERSION') -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
                    Invoke-WebRequest -Uri "$assetBase/claude-profile-init.ps1" -OutFile (Join-Path $tmpDir 'claude-profile-init.ps1') -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop
                } catch {
                    _cp_die "update failed: download error: $_"
                    return
                }

                $sumsFile = Join-Path $tmpDir 'SHA256SUMS'
                if (-not (Test-CPChecksum -FilePath (Join-Path $tmpDir 'VERSION') -SumsPath $sumsFile)) {
                    _cp_die 'update failed: VERSION checksum mismatch'
                    return
                }
                if (-not (Test-CPChecksum -FilePath (Join-Path $tmpDir 'claude-profile-init.ps1') -SumsPath $sumsFile)) {
                    _cp_die 'update failed: claude-profile-init.ps1 checksum mismatch'
                    return
                }

                $downloadedVersion = (Get-Content (Join-Path $tmpDir 'VERSION') -Raw).Trim()
                if ($downloadedVersion -ne $latest) {
                    _cp_die "update failed: downloaded VERSION ($downloadedVersion) does not match release tag ($latest)"
                    return
                }

                try {
                    Move-Item -Path (Join-Path $tmpDir 'claude-profile-init.ps1') -Destination (Join-Path $installDir 'claude-profile-init.ps1') -Force -ErrorAction Stop
                    Move-Item -Path (Join-Path $tmpDir 'VERSION') -Destination (Join-Path $installDir 'VERSION') -Force -ErrorAction Stop
                } catch {
                    _cp_die "update failed: could not replace installed files: $_"
                    return
                }

                $installedDisplay = if ($installed -eq 'unknown') { 'unknown' } else { "v$installed" }
                Write-Host "Updating claude-profile-init.ps1: $installedDisplay -> v$latest"
                Write-Host "Done. Run '. `$PROFILE' (or restart PowerShell) to use the new version."
            } finally {
                Remove-Item -Path $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }

        { $_ -eq 'help' -or $_ -eq '-h' -or $_ -eq '--help' } {
            Write-Host @"
Usage: claude-profile [command] [args...]

Commands:
    (no command)            Show current profile status
    use <name>              Switch session to the named profile (pins it)
    create [--init] <name>  Create a new profile (--init writes a settings.json skeleton)
    list, ls                List all profiles
    default [name]          Get or set the default profile
    local [name]            Show, set (.claude-profile), or --remove the
                            directory-local profile for the current directory
    auto [on|off|status]    Control directory-local auto-switching
    which [name]            Show the resolved config directory path
    skills                  List pool skills and their status for the profile
    skills register <name> <path>
                            Add a skill directory to the shared pool
    skills unregister [--force] <name>
                            Remove a skill from the pool
    skills install <owner/repo> [profile]
                            Clone (or update) a GitHub skill repo into a
                            profile's skills directory
    skills add <skill> [profile]
                            Add a pool skill to a profile
    skills remove <skill> [profile]
                            Remove a pool skill from a profile
    skills set <s1,s2,...> [profile]
                            Replace a profile's skill selection
    skills reset [profile]  Back to the default (all pool skills)
    skills sync [profile|--all]
                            Re-materialize skill links
    version                 Show the installed version
    update [--force]        Update to the latest release
    delete <name>           Delete a profile
    rename <old> <new>      Rename a profile (follows default/active pointers)
    clone <src> <dst>       Duplicate a profile, including its config
    exec <name> [--] [args] Run claude with a profile once, without switching
    show [name]             Print a profile's settings.json (default if omitted)
    edit [name]             Open a profile's settings.json in `$VISUAL/`$EDITOR
                            (notepad on Windows when neither is set)
    help, -h, --help        Show this help message

The claude command automatically uses the default profile. Use
'claude-profile use <name>' to override for the current session.

A directory containing a .claude-profile file (holding a profile name)
switches the session to that profile on Set-Location, and reverts on
leaving. An explicit 'claude-profile use' pins the session and wins over
any .claude-profile until 'claude-profile auto on'. Set
CLAUDE_PROFILE_NO_AUTO_SWITCH=1 to disable, CLAUDE_PROFILE_AUTO_QUIET=1
to switch silently.

Skills: a shared pool at <data-dir>\skills holds registered skills. A
profile's skills.conf (one name per line, # comments) selects the subset
linked into <profile>\skills; without one the profile gets every pool
skill. Hand-made entries in <profile>\skills are never touched;
'skills install' clones GitHub repos there as such entries.

Examples:
    claude-profile create --init work
    claude-profile skills register humanize C:\skills\humanize
    claude-profile skills set humanize,optimize work
    claude-profile skills install quinnjr/my-skill work
    claude-profile default work
    claude-profile use work
    claude                          # runs with "work" profile
    claude-profile exec personal -- --version
    claude-profile clone work work-experiment
    claude-profile                  # shows active/default status
    claude-profile local work       # pin this directory tree to "work"
    claude-profile local --remove   # drop the directory-local profile
"@
        }

        $null {
            # Bare invocation: show status
            $Active = ''
            if ($env:CLAUDE_CONFIG_DIR) {
                $Normalized = $env:CLAUDE_CONFIG_DIR.Replace('\', '/')
                $NormalizedData = $DataDir.Replace('\', '/')
                if ($Normalized.StartsWith("$NormalizedData/")) {
                    $Active = Split-Path $env:CLAUDE_CONFIG_DIR -Leaf
                }
            }
            if ($Active) {
                $Dotfile = $null
                if ($env:CLAUDE_CONFIG_DIR -eq $env:CLAUDE_PROFILE_AUTO_SET) {
                    $Dotfile = Find-CPDotfile -StartDir (Get-CPCurrentFileSystemPath)
                }
                if ($Dotfile) {
                    Write-Host "Active profile: $Active (from $Dotfile)"
                } else {
                    Write-Host "Active profile: $Active"
                }
                Write-Host "Config directory: $env:CLAUDE_CONFIG_DIR"
            } elseif ($env:CLAUDE_CONFIG_DIR) {
                Write-Host "Active config directory: $env:CLAUDE_CONFIG_DIR (not a managed profile)"
            } else {
                Write-Host 'No active profile'
            }
            $CurDefault = ''
            if (Test-Path $DefaultFile) {
                $CurDefault = (Get-Content $DefaultFile -Raw).Trim()
            }
            if ($CurDefault) {
                Write-Host "Default profile: $CurDefault"
            } else {
                Write-Host 'No default profile set'
            }
            # Skills annotation for the active (else default) profile;
            # silent until a skill pool exists.
            $PoolDir = Get-CPSkillPoolDir
            if (Test-Path -LiteralPath $PoolDir -PathType Container) {
                $SkillProfile = if ($Active) { $Active } else { $CurDefault }
                if ($SkillProfile -and (Test-Path (Join-Path $DataDir $SkillProfile) -PathType Container)) {
                    $PoolCount = @(Get-CPPoolSkills -PoolDir $PoolDir).Count
                    $Manifest = Join-Path (Join-Path $DataDir $SkillProfile) 'skills.conf'
                    if (Test-Path -LiteralPath $Manifest -PathType Leaf) {
                        $SkillCount = @(Read-CPSkillManifest -Path $Manifest).Count
                        Write-Host "Skills: $SkillCount of $PoolCount pool skills (filtered)"
                    } else {
                        Write-Host "Skills: all pool skills ($PoolCount)"
                    }
                }
            }
        }

        default {
            _cp_die "unknown command '$Command'. Run 'claude-profile help' for usage."
            return
        }
    }
}

# --- Tab completion ---
# claude-profile parses $args itself (no param block), so a native-style
# completer sees the whole command line: subcommands at the first
# position, profile names for subcommands that take one.

function Get-CPProfileNames {
    $dataDir = Get-CPDataDir
    if (-not (Test-Path -LiteralPath $dataDir -PathType Container)) { return @() }
    # The shared skill pool lives beside the profiles; it is not one.
    return @(Get-ChildItem -LiteralPath $dataDir -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne 'skills' } | ForEach-Object { $_.Name })
}

$Script:CPCompleter = {
    param($wordToComplete, $commandAst, $cursorPosition)
    $words = @($commandAst.CommandElements | ForEach-Object { $_.Extent.Text })
    # Index of the word being completed: an empty current word means the
    # cursor sits after the last element.
    $index = $words.Count
    if ($wordToComplete) { $index = $words.Count - 1 }
    $candidates = @()
    if ($index -le 1) {
        $candidates = @('use', 'create', 'list', 'ls', 'default', 'local', 'auto', 'which',
            'skills', 'delete', 'rename', 'mv', 'clone', 'copy', 'cp', 'exec', 'run',
            'show', 'cat', 'edit', 'version', 'update', 'help')
    } else {
        switch ($words[1]) {
            { $_ -in @('use', 'default', 'which', 'delete', 'rename', 'mv', 'clone', 'copy', 'cp',
                       'exec', 'run', 'show', 'cat', 'edit') } {
                $candidates = Get-CPProfileNames
            }
            'create' { $candidates = @('--init') }
            'local' { $candidates = @('--remove') + (Get-CPProfileNames) }
            'auto' { $candidates = @('on', 'off', 'status') }
            'skills' {
                if ($index -eq 2) {
                    $candidates = @('register', 'unregister', 'install', 'add', 'remove', 'set', 'reset', 'sync')
                }
            }
            'update' { $candidates = @('--force') }
        }
    }
    $candidates | Where-Object { $_ -like "$wordToComplete*" } | ForEach-Object {
        [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterValue', $_)
    }
}
Register-ArgumentCompleter -Native -CommandName claude-profile -ScriptBlock $Script:CPCompleter
