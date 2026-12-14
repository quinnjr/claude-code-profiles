# claude-profile.fish — Source this in ~/.config/fish/config.fish
#
#   source "$HOME/.local/share/claude-profile/claude-profile.fish"
#
# Native fish port of claude-profile.sh. Fish is NOT POSIX-compatible, so the
# .sh file cannot be sourced here — it fails at parse time. This file is the
# fish equivalent and shares the same on-disk profile layout, so profiles
# created from bash/zsh are visible here and vice versa.
#
# Provides:
#   claude           — runs Claude Code with the active/default profile
#   claude-profile   — manage profiles (use, create, list, default, local,
#                      auto, which, skills, delete, rename, clone, exec,
#                      show, edit, version, update)
#
# Supported on Linux, macOS, and WSL. (Fish does not run under Git Bash/MSYS,
# so the cygpath handling from the POSIX version is intentionally omitted.)

# --- Internal helpers ---

function _cp_die --description 'Print a claude-profile error to stderr'
    printf 'claude-profile: %s\n' "$argv[1]" >&2
end

# Resolves the profile data directory, matching the POSIX implementation's
# $XDG_DATA_HOME/claude-profiles (default ~/.local/share/claude-profiles).
function _cp_data_dir --description 'Resolve the claude-profile data directory'
    if set -q XDG_DATA_HOME; and test -n "$XDG_DATA_HOME"
        printf '%s\n' "$XDG_DATA_HOME/claude-profiles"
    else
        printf '%s\n' "$HOME/.local/share/claude-profiles"
    end
end

# Shared name validation for profiles and skills; $argv[2] is the noun used in
# error messages so both validators stay rule-identical by construction.
function _cp_validate_name_core --description 'Validate a profile or skill name (mirrors the POSIX rules)'
    set -l name $argv[1]
    set -l noun $argv[2]
    if test -z "$name"
        _cp_die "$noun name must not be empty"
        return 1
    end
    if string match -rq '^\.' -- $name
        _cp_die "invalid $noun name '$name': must not start with '.'"
        return 1
    end
    if string match -q '*..*' -- $name
        _cp_die "invalid $noun name '$name': must not contain '..'"
        return 1
    end
    if string match -q '*/*' -- $name
        _cp_die "invalid $noun name '$name': must not contain '/'"
        return 1
    end
    if string match -q '*\\\\*' -- $name
        _cp_die "invalid $noun name '$name': must not contain '\\'"
        return 1
    end
    if string match -rq '[^A-Za-z0-9_-]' -- $name
        _cp_die "invalid $noun name '$name': use only letters, digits, hyphens, underscores"
        return 1
    end
    return 0
end

function _cp_validate_name --description 'Validate a profile name'
    _cp_validate_name_core "$argv[1]" profile; or return 1
    # Case-insensitive: on Windows filesystems 'SKILLS' resolves to the same
    # directory as the pool, and the other implementations reject it too.
    if test (string lower -- "$argv[1]") = skills
        _cp_die "profile name 'skills' is reserved for the skill pool"
        return 1
    end
    return 0
end

function _cp_validate_skill_name --description 'Validate a skill name'
    _cp_validate_name_core "$argv[1]" skill
end

# Succeeds when path $argv[2] lies strictly under directory $argv[1]. A literal
# prefix test, so glob characters in either path are not special.
function _cp_under --description 'Succeed if a path lies under a directory'
    set -l prefix (string escape --style=regex -- "$argv[1]/")
    string match -qr -- "^$prefix" "$argv[2]"
end

# Resolves a profile name to its directory, erroring if it does not exist.
# Echoes the directory on success.
function _cp_require_profile --description 'Validate a name and require its directory to exist'
    set -l name $argv[1]
    _cp_validate_name "$name"; or return 1
    set -l dir (_cp_data_dir)/$name
    if not test -d "$dir"
        _cp_die "profile '$name' does not exist. Create it with: claude-profile create $name"
        return 1
    end
    printf '%s\n' "$dir"
end

# Derives the managed-profile name from CLAUDE_CONFIG_DIR, if it points inside
# the data directory. Echoes nothing when no managed profile is active.
function _cp_active_name --description 'Echo the active managed profile name, if any'
    set -q CLAUDE_CONFIG_DIR; or return 0
    test -n "$CLAUDE_CONFIG_DIR"; or return 0
    if _cp_under (_cp_data_dir) "$CLAUDE_CONFIG_DIR"
        basename -- "$CLAUDE_CONFIG_DIR"
    end
end

# --- Skill pool helpers ---
#
# A central pool at <data-root>/skills holds registered skills (directories
# or links to skill source directories). Each profile may carry a
# skills.conf manifest (one pool-skill name per line, # comments) naming the
# subset it wants; no manifest means every pool skill. Sync materializes the
# selection as links in <profile>/skills. Only links whose target lies under
# the pool are ever created or removed — hand-made links, real directories,
# and files are left alone.

# Prints the literal target of link $argv[1]; fails if it is not a link.
function _cp_link_target --description 'Print the target of a symlink'
    set -l target (readlink "$argv[1]" 2>/dev/null)
    or return 1
    test -n "$target[1]"; or return 1
    printf '%s\n' $target[1]
end

function _cp_make_link --description 'Link a directory (argv[2] -> argv[1])'
    ln -s "$argv[1]" "$argv[2]" 2>/dev/null
end

function _cp_remove_link --description 'Remove a link without touching its target'
    rm -f "$argv[1]" 2>/dev/null; or rmdir "$argv[1]" 2>/dev/null
end

# Prints the valid skill names from manifest $argv[1], one per line. Blank
# lines and # comments are skipped; invalid names warn and are skipped so one
# bad line never fails a whole sync. CRLF manifests written by the
# cmd/PowerShell implementations are accepted.
function _cp_read_manifest --description 'Print the skill names listed in a skills.conf'
    while read -l line
        set line (string replace -r '\r$' '' -- "$line" | string trim)
        if test -z "$line"; or string match -q '#*' -- "$line"
            continue
        end
        if not string match -qr '^[A-Za-z0-9_-]+$' -- "$line"
            _cp_die "skills.conf: ignoring invalid skill name '$line'"
            continue
        end
        printf '%s\n' "$line"
    end <$argv[1]
    return 0
end

# Prints every skill registered in pool directory $argv[1], including
# dangling registrations (link whose source is gone) so listings can report
# them and sync can warn.
function _cp_pool_skills --description 'List the skills registered in the pool'
    test -d "$argv[1]"; or return 0
    for entry in $argv[1]/*
        if test -d "$entry"; or test -L "$entry"
            basename -- "$entry"
        end
    end
    return 0
end

# Prints the desired skill set for profile directory $argv[1] against pool
# $argv[2]: the manifest names when skills.conf exists, every pool skill
# otherwise.
function _cp_desired_skills --description 'List the skills a profile should have linked'
    if test -f "$argv[1]/skills.conf"
        _cp_read_manifest "$argv[1]/skills.conf"
    else
        _cp_pool_skills "$argv[2]"
    end
end

# Ensures profile directory $argv[1] has a concrete skills.conf, materializing
# the implicit "all pool skills" default first so add/remove edits stay
# sticky instead of silently narrowing "all" to one skill.
function _cp_skills_materialize_manifest --description 'Write the implicit skill list to skills.conf'
    test -f "$argv[1]/skills.conf"; and return 0
    _cp_pool_skills "$argv[2]" >"$argv[1]/skills.conf"
end

# Fails when <data>/skills exists but looks like a Claude Code profile — a
# profile named 'skills' created before that name was reserved. Without this,
# pool operations would treat its internals as skills.
function _cp_pool_guard --description 'Refuse to use a pool directory that is really a profile'
    set -l pool "$argv[1]/skills"
    test -d "$pool"; or return 0
    if test -f "$pool/settings.json"; or test -f "$pool/.credentials.json"
        _cp_die "$pool looks like a Claude Code profile, not a skill pool (the name 'skills' is now reserved). Move that profile aside before using skill pools."
        return 1
    end
    return 0
end

# Re-materializes managed skill links for profile $argv[2] under data
# directory $argv[1] from its manifest (or the whole pool when no manifest).
function _cp_skills_sync_one --description 'Sync a profile skill links with its selection'
    set -l data $argv[1]
    set -l pool "$data/skills"
    set -l pdir "$data/$argv[2]"
    set -l sdir "$pdir/skills"
    _cp_pool_guard "$data"; or return 1
    # A manifest that exists but can't be read must abort, not silently become
    # "select nothing" and strip the profile's managed links.
    if test -f "$pdir/skills.conf"; and not test -r "$pdir/skills.conf"
        _cp_die "cannot read $pdir/skills.conf; not syncing"
        return 1
    end
    set -l desired (_cp_desired_skills "$pdir" "$pool")
    if not mkdir -p "$sdir" 2>/dev/null
        _cp_die "cannot create $sdir"
        return 1
    end

    # Pass 1: drop managed links that are dangling or no longer desired.
    for entry in $sdir/*
        test -L "$entry"; or continue
        set -l target (_cp_link_target "$entry"); or continue
        _cp_under "$pool" "$target"; or continue
        set -l base (basename -- "$entry")
        if not test -d "$pool/$base"; or not contains -- "$base" $desired
            _cp_remove_link "$entry"; or _cp_die "could not remove $entry"
        end
    end

    # Pass 2: create links missing from the desired set.
    for want in $desired
        test -n "$want"; or continue
        if not test -d "$pool/$want"
            _cp_die "skill '$want' is not in the pool (or its source is gone); skipping"
            continue
        end
        set -l dst "$sdir/$want"
        if test -L "$dst"
            set -l target (_cp_link_target "$dst")
            if _cp_under "$pool" "$target[1]"
                continue
            end
            _cp_die "skill '$want': unmanaged entry already at $dst; skipping"
            continue
        end
        if test -e "$dst"
            _cp_die "skill '$want': unmanaged entry already at $dst; skipping"
            continue
        end
        _cp_make_link "$pool/$want" "$dst"; or _cp_die "could not link skill '$want'"
    end
    return 0
end

# Parses GitHub shorthand "owner/repo" (optional ".git" suffix). Prints the
# owner, the repo (also the skill name) and the clone URL, one per line. The
# repo must be a valid skill name since it becomes <profile>/skills/<repo>.
function _cp_github_skill --description 'Parse a GitHub owner/repo skill spec'
    set -l parts (string split / -- "$argv[1]")
    set -l owner ""
    set -l repo ""
    if test (count $parts) -eq 2
        set owner $parts[1]
        set repo (string replace -r '\.git$' '' -- "$parts[2]")
    end
    if not string match -qr '^[A-Za-z0-9][A-Za-z0-9-]*$' -- "$owner"
        _cp_die "invalid repository '$argv[1]': expected GitHub owner/repo (e.g. quinnjr/my-skill)"
        return 1
    end
    _cp_validate_skill_name "$repo"; or return 1
    printf '%s\n' $owner $repo "https://github.com/$owner/$repo.git"
end

# Clones URL $argv[4] into <profile dir $argv[1]>/skills/<repo $argv[3]> as a
# git checkout, or fast-forwards it when that checkout already exists. The
# result is a real directory, so sync treats it as unmanaged and never
# removes it. A clone without SKILL.md at its root is rolled back. Git runs
# non-interactively so a missing or private repo fails instead of prompting.
# argv: profile-dir owner repo url profile-name
function _cp_skills_install --description 'Clone or update a GitHub skill into a profile'
    set -l pdir $argv[1]
    set -l owner $argv[2]
    set -l repo $argv[3]
    set -l url $argv[4]
    set -l pname $argv[5]
    set -l dst "$pdir/skills/$repo"
    if not command -q git
        _cp_die "git is required for 'skills install'"
        return 1
    end
    if test -L "$dst"
        _cp_die "$dst is a link (pool skill or hand-made); remove it first"
        return 1
    end
    if test -e "$dst"
        if not test -d "$dst/.git"
            _cp_die "$dst already exists and is not a git checkout"
            return 1
        end
        # Raw config value, not 'remote get-url', so a user's insteadOf
        # rewrites (e.g. GitHub over SSH) don't break the comparison. GitHub
        # owner/repo names are case-insensitive.
        set -l origin (git -C "$dst" config --get remote.origin.url 2>/dev/null)
        set -l have (string lower -- (string replace -r '\.git$' '' -- "$origin[1]"))
        set -l want (string lower -- (string replace -r '\.git$' '' -- "$url"))
        if test "$have" != "$want"
            _cp_die "$dst is a checkout of '$origin[1]', not $url"
            return 1
        end
        printf "Updating skill '%s'...\n" "$repo"
        if not env GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never git -c credential.interactive=never -C "$dst" pull --ff-only --quiet
            _cp_die "could not update $dst"
            return 1
        end
        printf "Updated skill '%s' in profile '%s'\n" "$repo" "$pname"
        return 0
    end
    if not mkdir -p "$pdir/skills"
        _cp_die "cannot create $pdir/skills"
        return 1
    end
    printf 'Cloning %s...\n' "$url"
    if not env GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never git -c credential.interactive=never clone --quiet --depth 1 -- "$url" "$dst"
        rm -rf -- "$dst"
        _cp_die "could not clone $url"
        return 1
    end
    if not test -f "$dst/SKILL.md"
        rm -rf -- "$dst"
        _cp_die "$owner/$repo has no SKILL.md at its root; not installed"
        return 1
    end
    printf "Installed skill '%s' into profile '%s'\n" "$repo" "$pname"
end

# Prints the profile a skills command acts on: the explicit name $argv[3] if
# given, else the active profile, else the default. argv: data default-file [name]
function _cp_skills_profile --description 'Resolve the profile a skills command targets'
    set -l data $argv[1]
    set -l default_file $argv[2]
    set -l name $argv[3]
    if test -n "$name"
        _cp_validate_name "$name"; or return 1
    else if set -q CLAUDE_CONFIG_DIR; and test -n "$CLAUDE_CONFIG_DIR"
        if not _cp_under "$data" "$CLAUDE_CONFIG_DIR"
            _cp_die "active CLAUDE_CONFIG_DIR is not a managed profile; pass a profile name"
            return 1
        end
        set name (basename -- "$CLAUDE_CONFIG_DIR")
    else if test -f "$default_file"
        set name (cat "$default_file")
        if test -z "$name[1]"
            _cp_die "no profile specified and no default profile set"
            return 1
        end
        set name $name[1]
    else
        _cp_die "no profile specified and no default profile set"
        return 1
    end
    if not test -d "$data/$name"
        _cp_die "profile '$name' does not exist"
        return 1
    end
    printf '%s\n' "$name"
end

# Prints the profile-list annotation for profile dir $argv[1]: " [skills: n/m]"
# when it has a skills.conf, nothing otherwise. $argv[2] is the pool size.
function _cp_skills_note --description 'Print the skills annotation for list'
    test -f "$argv[1]/skills.conf"; or return 0
    set -l n (count (_cp_read_manifest "$argv[1]/skills.conf" 2>/dev/null))
    printf ' [skills: %s/%s]' $n $argv[2]
end

# --- Directory-local profile (.claude-profile) auto-switching ---
#
# A directory may contain a `.claude-profile` file whose first non-empty,
# non-comment line names a profile. Entering that directory (or any
# descendant) switches CLAUDE_CONFIG_DIR to it; leaving reverts to the
# default. Explicit `claude-profile use <name>` pins the session and
# suppresses auto-switching until `claude-profile auto on`.
#
# Environment knobs:
#   CLAUDE_PROFILE_NO_AUTO_SWITCH=1   disable auto-switching entirely
#   CLAUDE_PROFILE_AUTO_QUIET=1       switch silently (no stderr notices)
#
# CLAUDE_PROFILE_AUTO_SET is exported so nested shells (fish or POSIX) know
# the current CLAUDE_CONFIG_DIR came from auto-switching and may be
# re-managed, rather than from an explicit `use`.

set -g _CP_DOTFILE .claude-profile

function _cp_auto_notice --description 'Print an auto-switch notice unless quiet'
    if set -q CLAUDE_PROFILE_AUTO_QUIET; and test -n "$CLAUDE_PROFILE_AUTO_QUIET"
        return 0
    end
    printf 'claude-profile: %s\n' "$argv[1]" >&2
end

# Prints the nearest .claude-profile at or above directory $argv[1]; fails
# when there is none.
function _cp_find_dotfile --description 'Find the nearest .claude-profile file'
    set -l dir $argv[1]
    while true
        if test -z "$dir"
            set dir /
        end
        set -l base (string replace -r '/$' '' -- "$dir")
        if test -f "$base/$_CP_DOTFILE"
            printf '%s\n' "$base/$_CP_DOTFILE"
            return 0
        end
        if test "$dir" = /
            break
        end
        set dir (string replace -r '/[^/]*$' '' -- "$dir")
    end
    return 1
end

# Prints the first non-empty, non-comment line of file $argv[1], trimmed and
# with any trailing CR stripped (so a file authored on Windows still resolves).
function _cp_read_dotfile --description 'Read the profile name from a .claude-profile file'
    while read -l line
        set line (string replace -r '\r$' '' -- "$line" | string trim)
        if test -z "$line"; or string match -q '#*' -- "$line"
            continue
        end
        printf '%s\n' "$line"
        return 0
    end <$argv[1]
    return 1
end

# Resolves and applies the directory-local profile for $PWD. Safe to call
# repeatedly: it short-circuits when the directory hasn't changed, which also
# rate-limits the warnings below to once per directory entry.
function _cp_auto_switch --description 'Apply the directory-local profile for $PWD'
    if set -q CLAUDE_PROFILE_NO_AUTO_SWITCH; and test -n "$CLAUDE_PROFILE_NO_AUTO_SWITCH"
        return 0
    end
    if test "$_CP_AUTO_OFF" = 1
        return 0
    end
    if test "$PWD" = "$_CP_AUTO_LAST_PWD"
        return 0
    end
    set -g _CP_AUTO_LAST_PWD $PWD

    # An explicitly-chosen profile (claude-profile use, or a CLAUDE_CONFIG_DIR
    # inherited from outside) wins over any .claude-profile file.
    if set -q CLAUDE_CONFIG_DIR; and test -n "$CLAUDE_CONFIG_DIR"; and test "$CLAUDE_CONFIG_DIR" != "$CLAUDE_PROFILE_AUTO_SET"
        return 0
    end

    set -l dotfile (_cp_find_dotfile "$PWD")
    set -l dotname ""
    if test -n "$dotfile"
        set dotname (_cp_read_dotfile "$dotfile")
    end

    if test -z "$dotname[1]"
        if set -q CLAUDE_PROFILE_AUTO_SET; and test -n "$CLAUDE_PROFILE_AUTO_SET"
            set -eg CLAUDE_CONFIG_DIR
            set -eg CLAUDE_PROFILE_AUTO_SET
            _cp_auto_notice "directory profile cleared; using the default profile"
        end
        if test -n "$dotfile"
            _cp_die "ignoring $dotfile: no profile name in file"
        end
        return 0
    end
    set dotname $dotname[1]

    if test (string lower -- "$dotname") = skills; or not string match -qr '^[A-Za-z0-9_-]+$' -- "$dotname"
        _cp_die "ignoring $dotfile: invalid profile name '$dotname'"
        return 1
    end

    set -l dir (_cp_data_dir)/$dotname
    if not test -d "$dir"
        _cp_die "ignoring $dotfile: profile '$dotname' does not exist"
        return 1
    end

    if test "$CLAUDE_CONFIG_DIR" = "$dir"
        set -gx CLAUDE_PROFILE_AUTO_SET "$dir"
        return 0
    end
    set -gx CLAUDE_CONFIG_DIR "$dir"
    set -gx CLAUDE_PROFILE_AUTO_SET "$dir"
    _cp_auto_notice "switched to profile '$dotname' (from $dotfile)"
    return 0
end

# fish's PWD variable event covers cd, pushd/popd, prevd/nextd and any other
# directory change.
function _cp_on_pwd --on-variable PWD --description 'Auto-switch profile on directory change'
    _cp_auto_switch
end

# --- Version and self-update ---
# Mirrors claude-profile.sh's `version` / `update`. The install directory and
# its VERSION file are shared with the POSIX script, so an update refreshes
# every script installed there; otherwise VERSION would name a release that
# one of the installed scripts is not on.

function _cp_install_dir --description 'Resolve the claude-profile install directory'
    if set -q XDG_DATA_HOME; and test -n "$XDG_DATA_HOME"
        printf '%s\n' "$XDG_DATA_HOME/claude-profile"
    else
        printf '%s\n' "$HOME/.local/share/claude-profile"
    end
end

function _cp_installed_version --description 'Print the installed version, or unknown'
    set -l file (_cp_install_dir)/VERSION
    if test -f "$file"
        set -l ver (cat "$file" | string trim)
        if test -n "$ver[1]"
            printf '%s\n' "$ver[1]"
            return 0
        end
    end
    printf 'unknown\n'
end

# Numeric MAJOR.MINOR.PATCH comparison: succeeds if $argv[1] < $argv[2].
# "unknown" sorts below every real version and equals itself.
function _cp_version_lt --description 'Succeed if the first version is older than the second'
    set -l a $argv[1]
    set -l b $argv[2]
    if test "$a" = unknown
        if test "$b" = unknown
            return 1
        end
        return 0
    end
    if test "$b" = unknown
        return 1
    end
    set -l pa (string split . -- $a)
    set -l pb (string split . -- $b)
    for i in 1 2 3
        set -l x 0
        set -l y 0
        if set -q pa[$i]; and string match -qr '^[0-9]+$' -- $pa[$i]
            set x $pa[$i]
        end
        if set -q pb[$i]; and string match -qr '^[0-9]+$' -- $pb[$i]
            set y $pb[$i]
        end
        if test $x -lt $y
            return 0
        end
        if test $x -gt $y
            return 1
        end
    end
    return 1
end

function _cp_sha256 --description 'Print the SHA-256 of a file'
    if command -q sha256sum
        sha256sum -- $argv[1] | string split -f1 ' '
    else
        shasum -a 256 -- $argv[1] | string split -f1 ' '
    end
end

# Checks a file against the entry for its basename in a SHA256SUMS file.
function _cp_verify_checksum --description 'Verify a file against a SHA256SUMS file'
    set -l name (basename -- $argv[1])
    set -l expected ""
    while read -l line
        set -l parts (string match -r '^([0-9a-fA-F]{64}) [ *](.+)$' -- $line)
        if test (count $parts) -eq 3; and test "$parts[3]" = "$name"
            set expected (string lower -- $parts[2])
            break
        end
    end <$argv[2]
    if test -z "$expected"
        return 1
    end
    set -l actual (_cp_sha256 $argv[1])
    test "$expected" = (string lower -- "$actual[1]")
end

# Fetches, checksum-verifies and replaces the installed scripts and VERSION
# from the latest GitHub release. Nothing is replaced unless every file
# downloaded and verified.
function _cp_do_update --description 'Update claude-profile from the latest GitHub release'
    set -l force 0
    if test (count $argv) -gt 1
        _cp_die "usage: claude-profile update [--force]"
        return 1
    end
    switch "$argv[1]"
        case --force
            set force 1
        case ''
        case '*'
            _cp_die "usage: claude-profile update [--force]"
            return 1
    end

    if not command -q curl
        _cp_die "update requires curl"
        return 1
    end
    if not command -q sha256sum; and not command -q shasum
        _cp_die "update requires sha256sum or shasum"
        return 1
    end

    set -l resp (curl -fsSL --connect-timeout 10 --max-time 30 (_cp_api_base)/releases/latest 2>/dev/null)
    if test $status -ne 0
        _cp_die "update failed: could not reach GitHub"
        return 1
    end
    set -l latest (_cp_extract_tag_version $resp)
    if test -z "$latest[1]"
        _cp_die "update failed: could not determine latest version"
        return 1
    end
    set latest $latest[1]

    set -l installed (_cp_installed_version)
    if test $force -eq 0; and test "$installed" != unknown; and not _cp_version_lt $installed $latest
        _cp_die "already up to date (v$installed); latest is v$latest"
        return 1
    end

    set -l install (_cp_install_dir)
    if not mkdir -p "$install"
        _cp_die "update failed: could not create install directory"
        return 1
    end
    set -l tmp (mktemp -d "$install/.update.XXXXXX")
    if test $status -ne 0
        _cp_die "update failed: could not create temp directory"
        return 1
    end
    set -l base (_cp_asset_base)/v$latest

    # The fish port is always refreshed; the POSIX script too when installed.
    set -l scripts claude-profile.fish
    if test -f "$install/claude-profile.sh"
        set -a scripts claude-profile.sh
    end

    if not curl -fsSL --connect-timeout 10 --max-time 30 -o "$tmp/SHA256SUMS" "$base/SHA256SUMS" 2>/dev/null
        _cp_die "update failed: could not download checksums"
        rm -rf -- "$tmp"
        return 1
    end
    for f in VERSION $scripts
        if not curl -fsSL --connect-timeout 10 --max-time 60 -o "$tmp/$f" "$base/$f" 2>/dev/null
            _cp_die "update failed: could not download $f"
            rm -rf -- "$tmp"
            return 1
        end
        if not _cp_verify_checksum "$tmp/$f" "$tmp/SHA256SUMS"
            _cp_die "update failed: $f checksum mismatch"
            rm -rf -- "$tmp"
            return 1
        end
    end

    set -l got (cat "$tmp/VERSION" | string trim)
    if test "$got[1]" != "$latest"
        _cp_die "update failed: downloaded VERSION ($got[1]) does not match release tag ($latest)"
        rm -rf -- "$tmp"
        return 1
    end

    # VERSION goes last so an interrupted update never claims the new release.
    for f in $scripts VERSION
        if not mv -f "$tmp/$f" "$install/$f"
            _cp_die "update failed: could not replace $f"
            rm -rf -- "$tmp"
            return 1
        end
    end
    rm -rf -- "$tmp"

    set -l shown unknown
    if test "$installed" != unknown
        set shown "v$installed"
    end
    printf 'Updated claude-profile: %s -> v%s\n' "$shown" "$latest"
    printf "Done. Run 'source %s' (or restart fish) to use the new version.\n" "$install/claude-profile.fish"
end

function _cp_api_base --description 'GitHub API base for release lookups'
    if set -q CLAUDE_PROFILE_UPDATE_API_BASE; and test -n "$CLAUDE_PROFILE_UPDATE_API_BASE"
        printf '%s\n' "$CLAUDE_PROFILE_UPDATE_API_BASE"
    else
        printf '%s\n' https://api.github.com/repos/quinnjr/claude-code-profiles
    end
end

function _cp_asset_base --description 'Base URL for release assets'
    if set -q CLAUDE_PROFILE_UPDATE_ASSET_BASE; and test -n "$CLAUDE_PROFILE_UPDATE_ASSET_BASE"
        printf '%s\n' "$CLAUDE_PROFILE_UPDATE_ASSET_BASE"
    else
        printf '%s\n' https://github.com/quinnjr/claude-code-profiles/releases/download
    end
end

# Prints X.Y.Z from a releases-API JSON body (given as one or more lines);
# prints nothing when tag_name is missing or not vX.Y.Z.
function _cp_extract_tag_version --description 'Extract the release version from a GitHub API response'
    string replace -rf '.*"tag_name"\s*:\s*"v?([0-9]+\.[0-9]+\.[0-9]+)".*' '$1' -- $argv | head -n 1
end

# --- Passive update check ---
# Mirrors claude-profile.sh: at most once per CLAUDE_PROFILE_UPDATE_CHECK_INTERVAL
# seconds (default 24h) `claude` asks GitHub for the latest release and prints
# a one-time stderr notice when it is newer. It shares the .update-check
# cache with the POSIX script. Every failure is a silent no-op so it can
# never block or break `claude`.

function _cp_update_interval --description 'Update-check interval in seconds'
    if set -q CLAUDE_PROFILE_UPDATE_CHECK_INTERVAL; and string match -qr '^[0-9]+$' -- "$CLAUDE_PROFILE_UPDATE_CHECK_INTERVAL"
        printf '%s\n' $CLAUDE_PROFILE_UPDATE_CHECK_INTERVAL
    else
        printf '86400\n'
    end
end

# Prints the cached timestamp, latest-seen version and notified flag.
function _cp_read_update_cache --description 'Read the update-check cache'
    set -l ts 0
    set -l ver unknown
    set -l notified 0
    set -l file (_cp_install_dir)/.update-check
    if test -f "$file"
        set -l lines (head -n 3 "$file" 2>/dev/null)
        if string match -qr '^[0-9]+$' -- "$lines[1]"
            set ts $lines[1]
        end
        if test -n "$lines[2]"
            set ver $lines[2]
        end
        if contains -- "$lines[3]" 0 1
            set notified $lines[3]
        end
    end
    printf '%s\n' $ts $ver $notified
end

# Writes lines $argv[2..] to file $argv[1] without any diagnostics. fish
# reports a failed redirection itself, before a 2>/dev/null applies (and a
# function can then still return success), so the write runs in a child sh.
function _cp_write_lines --description 'Write lines to a file quietly'
    command sh -c 'f=$1; shift; printf "%s\n" "$@" > "$f"' sh $argv 2>/dev/null
end

# Writes value $argv[2] to file $argv[1] via temp file + rename.
function _cp_atomic_write --description 'Write a file atomically'
    set -l tmp "$argv[1].tmp.$fish_pid"
    if not _cp_write_lines "$tmp" "$argv[2]"
        rm -f -- "$tmp" 2>/dev/null
        return 1
    end
    if not mv -f -- "$tmp" "$argv[1]" 2>/dev/null
        rm -f -- "$tmp" 2>/dev/null
        return 1
    end
end

# Rate-limited warning for persistent cache write failures (permissions, full
# disk), using a separate marker file. argv: install-dir epoch
function _cp_warn_cache_write_failure --description 'Warn that the update-check cache cannot be written'
    set -l marker "$argv[1]/.update-check-diag"
    set -l last 0
    if test -f "$marker"
        set -l seen (cat "$marker" 2>/dev/null)
        if string match -qr '^[0-9]+$' -- "$seen[1]"
            set last $seen[1]
        end
    end
    if test (math "$argv[2] - $last") -ge (_cp_update_interval)
        printf 'claude-profile: warning: could not write update-check cache in %s -- update notifications may not work until this is fixed\n' "$argv[1]" >&2
        _cp_atomic_write "$marker" "$argv[2]"
    end
    return 0
end

# argv: timestamp version notified
function _cp_write_update_cache --description 'Write the update-check cache'
    set -l dir (_cp_install_dir)
    if not mkdir -p "$dir" 2>/dev/null
        _cp_warn_cache_write_failure "$dir" "$argv[1]"
        return 1
    end
    set -l file "$dir/.update-check"
    set -l tmp "$file.tmp.$fish_pid"
    if not _cp_write_lines "$tmp" $argv[1] $argv[2] $argv[3]
        rm -f -- "$tmp" 2>/dev/null
        _cp_warn_cache_write_failure "$dir" "$argv[1]"
        return 1
    end
    if not mv -f -- "$tmp" "$file" 2>/dev/null
        rm -f -- "$tmp" 2>/dev/null
        _cp_warn_cache_write_failure "$dir" "$argv[1]"
        return 1
    end
end

function _cp_update_check --description 'Notify once when a newer release exists'
    if set -q CLAUDE_PROFILE_NO_UPDATE_CHECK; and test -n "$CLAUDE_PROFILE_NO_UPDATE_CHECK"
        return 0
    end
    command -q curl; or return 0

    set -l cache (_cp_read_update_cache)
    set -l ts $cache[1]
    set -l ver $cache[2]
    set -l notified $cache[3]

    set -l now (date +%s 2>/dev/null)
    or return 0
    string match -qr '^[0-9]+$' -- "$now[1]"; or return 0
    set now $now[1]

    if test (math "$now - $ts") -ge (_cp_update_interval)
        set -l resp (curl -fsSL --connect-timeout 3 --max-time 3 (_cp_api_base)/releases/latest 2>/dev/null)
        set -l new_ver $ver
        if test -n "$resp"
            set -l extracted (_cp_extract_tag_version $resp)
            if test -n "$extracted[1]"
                set new_ver $extracted[1]
            end
        end
        if test "$new_ver" != "$ver"
            _cp_write_update_cache $now $new_ver 0
            set ver $new_ver
            set notified 0
        else
            _cp_write_update_cache $now $ver $notified
        end
    end

    if test "$notified" = 0; and test "$ver" != unknown
        set -l installed (_cp_installed_version)
        if _cp_version_lt $installed $ver
            set -l shown unknown
            if test "$installed" != unknown
                set shown "v$installed"
            end
            printf "A new claude-profile version is available (%s -> v%s). Run 'claude-profile update' to upgrade.\n" $shown $ver >&2
            _cp_write_update_cache $now $ver 1
        end
    end
    return 0
end

# Resolve once at source time so a shell started inside a .claude-profile
# tree is already on the right profile.
_cp_auto_switch

# --- claude() wrapper ---
# Auto-resolves the default profile before calling the real claude binary.
# If CLAUDE_CONFIG_DIR is already set (e.g. via 'claude-profile use'), it
# passes through without overriding.

function claude --description 'Run Claude Code with the active/default profile'
    _cp_update_check
    # Covers directory changes the PWD hook could not see; cheap and idempotent.
    _cp_auto_switch
    if not set -q CLAUDE_CONFIG_DIR; or test -z "$CLAUDE_CONFIG_DIR"
        set -l data (_cp_data_dir)
        set -l deffile "$data/.default"
        if test -f "$deffile"
            set -l name (cat "$deffile")
            if test -n "$name[1]"; and test -d "$data/$name[1]"
                set -gx CLAUDE_CONFIG_DIR "$data/$name[1]"
                # Mark it auto-managed, not an explicit pin: otherwise the first
                # `claude` run would freeze the session on the default profile
                # and later .claude-profile directories would be ignored.
                set -gx CLAUDE_PROFILE_AUTO_SET "$CLAUDE_CONFIG_DIR"
            end
        end
    end
    command claude $argv
end

# --- claude-profile() management function ---

function claude-profile --description 'Manage Claude Code profiles'
    set -l data (_cp_data_dir)
    set -l default_file "$data/.default"
    set -l cmd $argv[1]
    # Remaining args after the subcommand.
    set -l rest $argv[2..-1]

    switch "$cmd"
        case use
            set -l name $rest[1]
            if test -z "$name"
                _cp_die "usage: claude-profile use <name>"
                return 1
            end
            if test (count $rest) -gt 1
                _cp_die "unexpected argument after profile name: '$rest[2]'"
                return 1
            end
            set -l dir (_cp_require_profile "$name"); or return 1
            set -gx CLAUDE_CONFIG_DIR "$dir"
            # Dropping the auto-set marker pins the session: later directory
            # changes no longer override this choice.
            set -eg CLAUDE_PROFILE_AUTO_SET
            printf 'Switched to profile: %s\n' "$name"

        case auto
            switch "$rest[1]"
                case on
                    set -eg _CP_AUTO_OFF
                    set -eg CLAUDE_CONFIG_DIR
                    set -eg CLAUDE_PROFILE_AUTO_SET
                    set -g _CP_AUTO_LAST_PWD ""
                    _cp_auto_switch
                    printf 'Directory-local auto-switching enabled.\n'
                case off
                    set -g _CP_AUTO_OFF 1
                    printf 'Directory-local auto-switching disabled for this session.\n'
                case '' status
                    if set -q CLAUDE_PROFILE_NO_AUTO_SWITCH; and test -n "$CLAUDE_PROFILE_NO_AUTO_SWITCH"
                        printf 'Auto-switching: disabled (CLAUDE_PROFILE_NO_AUTO_SWITCH is set)\n'
                    else if test "$_CP_AUTO_OFF" = 1
                        printf 'Auto-switching: disabled for this session\n'
                    else if set -q CLAUDE_CONFIG_DIR; and test -n "$CLAUDE_CONFIG_DIR"; and test "$CLAUDE_CONFIG_DIR" != "$CLAUDE_PROFILE_AUTO_SET"
                        printf 'Auto-switching: pinned (an explicit profile is active)\n'
                        printf "Run 'claude-profile auto on' to resume auto-switching.\n"
                    else
                        printf 'Auto-switching: enabled\n'
                    end
                    set -l dotfile (_cp_find_dotfile "$PWD")
                    if test -n "$dotfile"
                        set -l dotname (_cp_read_dotfile "$dotfile")
                        if test -z "$dotname[1]"
                            set dotname '<empty>'
                        end
                        printf 'Directory profile: %s (%s)\n' $dotname[1] $dotfile
                    else
                        printf 'Directory profile: none in scope\n'
                    end
                case '*'
                    _cp_die "usage: claude-profile auto [on|off|status]"
                    return 1
            end

        case local
            switch "$rest[1]"
                case ''
                    set -l dotfile (_cp_find_dotfile "$PWD")
                    if test -z "$dotfile"
                        _cp_die "no $_CP_DOTFILE found in this directory or any parent"
                        return 1
                    end
                    set -l dotname (_cp_read_dotfile "$dotfile")
                    if test -z "$dotname[1]"
                        set dotname '<empty>'
                    end
                    printf '%s\n' $dotfile
                    printf 'Profile: %s\n' $dotname[1]
                case --remove --clear
                    if not test -f "./$_CP_DOTFILE"
                        _cp_die "no $_CP_DOTFILE in the current directory"
                        return 1
                    end
                    rm -f "./$_CP_DOTFILE"; or return 1
                    printf 'Removed %s\n' "$PWD/$_CP_DOTFILE"
                    set -g _CP_AUTO_LAST_PWD ""
                    _cp_auto_switch
                case '-*'
                    _cp_die "unknown option '$rest[1]'"
                    return 1
                case '*'
                    set -l name $rest[1]
                    if test (count $rest) -gt 1
                        _cp_die "unexpected argument after profile name: '$rest[2]'"
                        return 1
                    end
                    _cp_require_profile "$name" >/dev/null; or return 1
                    printf '%s\n' "$name" >"./$_CP_DOTFILE"; or return 1
                    printf 'Wrote %s (profile: %s)\n' "$PWD/$_CP_DOTFILE" "$name"
                    set -g _CP_AUTO_LAST_PWD ""
                    _cp_auto_switch
            end

        case skills
            set -l pool "$data/skills"
            _cp_pool_guard "$data"; or return 1
            set -l sub $rest[1]
            set -l args $rest[2..-1]
            switch "$sub"
                case register
                    set -l name $args[1]
                    set -l path $args[2]
                    if test -z "$name"; or test -z "$path"
                        _cp_die "usage: claude-profile skills register <name> <path>"
                        return 1
                    end
                    if test (count $args) -gt 2
                        _cp_die "unexpected argument '$args[3]'"
                        return 1
                    end
                    _cp_validate_skill_name "$name"; or return 1
                    if not test -d "$path"
                        _cp_die "'$path' is not a directory"
                        return 1
                    end
                    if not test -f "$path/SKILL.md"
                        _cp_die "'$path' does not contain a SKILL.md"
                        return 1
                    end
                    if not mkdir -p "$pool"
                        _cp_die "cannot create $pool"
                        return 1
                    end
                    if test -e "$pool/$name"; or test -L "$pool/$name"
                        _cp_die "skill '$name' is already registered"
                        return 1
                    end
                    # Logical absolute path, as `cd && pwd` gives in the POSIX
                    # version; a subshell keeps this shell's PWD (and its
                    # auto-switch hook) untouched.
                    set -l abs (sh -c 'CDPATH= cd -- "$1" 2>/dev/null && pwd' sh "$path")
                    if test -z "$abs[1]"
                        _cp_die "could not resolve '$path' to an absolute path"
                        return 1
                    end
                    if not _cp_make_link "$abs[1]" "$pool/$name"
                        _cp_die "could not create pool link for '$name'"
                        return 1
                    end
                    printf 'Registered skill: %s -> %s\n' "$name" "$abs[1]"
                    printf "Run 'claude-profile skills sync --all' to link it into unfiltered profiles.\n"

                case unregister
                    set -l force 0
                    set -l name ""
                    for arg in $args
                        switch "$arg"
                            case --force
                                set force 1
                            case '-*'
                                _cp_die "unknown option '$arg'"
                                return 1
                            case '*'
                                if test -n "$name"
                                    _cp_die "unexpected argument '$arg'"
                                    return 1
                                end
                                set name "$arg"
                        end
                    end
                    if test -z "$name"
                        _cp_die "usage: claude-profile skills unregister [--force] <name>"
                        return 1
                    end
                    _cp_validate_skill_name "$name"; or return 1
                    set -l entry "$pool/$name"
                    if test -L "$entry"
                        if not _cp_remove_link "$entry"
                            _cp_die "could not remove $entry"
                            return 1
                        end
                    else if test -d "$entry"
                        if test $force -eq 0
                            _cp_die "'$name' is a real directory in the pool; pass --force to delete it and its contents"
                            return 1
                        end
                        if not rm -rf -- "$entry"
                            _cp_die "could not remove $entry"
                            return 1
                        end
                    else
                        _cp_die "skill '$name' is not registered"
                        return 1
                    end
                    for p in $data/*/
                        set -l pn (basename -- "$p")
                        if test "$pn" = skills
                            continue
                        end
                        if test -f "$p/skills.conf"; and contains -- "$name" (_cp_read_manifest "$p/skills.conf" 2>/dev/null)
                            _cp_die "note: profile '$pn' still lists '$name' in skills.conf"
                        end
                    end
                    printf 'Unregistered skill: %s\n' "$name"
                    printf "Run 'claude-profile skills sync --all' to remove stale links from profiles.\n"

                case install
                    if test -z "$args[1]"
                        _cp_die "usage: claude-profile skills install <owner/repo> [profile]"
                        return 1
                    end
                    if test (count $args) -gt 2
                        _cp_die "unexpected argument '$args[3]'"
                        return 1
                    end
                    set -l gh (_cp_github_skill "$args[1]"); or return 1
                    set -l pname (_cp_skills_profile "$data" "$default_file" "$args[2]"); or return 1
                    _cp_skills_install "$data/$pname" $gh "$pname"; or return 1

                case add remove
                    set -l name $args[1]
                    if test -z "$name"
                        _cp_die "usage: claude-profile skills $sub <skill> [profile]"
                        return 1
                    end
                    if test (count $args) -gt 2
                        _cp_die "unexpected argument '$args[3]'"
                        return 1
                    end
                    _cp_validate_skill_name "$name"; or return 1
                    set -l pname (_cp_skills_profile "$data" "$default_file" "$args[2]"); or return 1
                    set -l pdir "$data/$pname"
                    if test "$sub" = add; and not test -d "$pool/$name"
                        _cp_die "skill '$name' is not in the pool. Register it with: claude-profile skills register $name <path>"
                        return 1
                    end
                    if not _cp_skills_materialize_manifest "$pdir" "$pool"
                        _cp_die "could not write skills.conf"
                        return 1
                    end
                    set -l file "$pdir/skills.conf"
                    # Membership and removal trim CR/whitespace so CRLF
                    # manifests written by cmd/PowerShell still match.
                    if test "$sub" = add
                        if not contains -- "$name" (_cp_read_manifest "$file" 2>/dev/null)
                            printf '%s\n' "$name" >>"$file"; or return 1
                        end
                        _cp_skills_sync_one "$data" "$pname"; or return 1
                        printf "Added skill '%s' to profile '%s'\n" "$name" "$pname"
                    else
                        set -l tmp "$file.tmp.$fish_pid"
                        awk -v n="$name" '{
                            l = $0
                            sub(/\r$/, "", l)
                            gsub(/^[ \t]+/, "", l); gsub(/[ \t]+$/, "", l)
                            if (l == n) next
                            print
                        }' "$file" >"$tmp" 2>/dev/null
                        if not mv -f -- "$tmp" "$file"
                            rm -f -- "$tmp"
                            return 1
                        end
                        _cp_skills_sync_one "$data" "$pname"; or return 1
                        printf "Removed skill '%s' from profile '%s'\n" "$name" "$pname"
                    end

                case set
                    if test -z "$args[1]"
                        _cp_die "usage: claude-profile skills set <skill1,skill2,...> [profile]"
                        return 1
                    end
                    if test (count $args) -gt 2
                        _cp_die "unexpected argument '$args[3]'"
                        return 1
                    end
                    set -l pname (_cp_skills_profile "$data" "$default_file" "$args[2]"); or return 1
                    set -l file "$data/$pname/skills.conf"
                    set -l tmp "$file.tmp.$fish_pid"
                    if not printf '' >"$tmp"
                        _cp_die "could not write skills.conf"
                        return 1
                    end
                    for name in (string split , -- "$args[1]")
                        if test -z "$name"
                            continue
                        end
                        if not _cp_validate_skill_name "$name"
                            rm -f -- "$tmp"
                            return 1
                        end
                        if not test -d "$pool/$name"
                            _cp_die "warning: skill '$name' is not in the pool"
                        end
                        printf '%s\n' "$name" >>"$tmp"
                    end
                    if not mv -f -- "$tmp" "$file"
                        rm -f -- "$tmp"
                        return 1
                    end
                    _cp_skills_sync_one "$data" "$pname"; or return 1
                    printf "Set skills for profile '%s'\n" "$pname"

                case reset
                    if test (count $args) -gt 1
                        _cp_die "unexpected argument '$args[2]'"
                        return 1
                    end
                    set -l pname (_cp_skills_profile "$data" "$default_file" "$args[1]"); or return 1
                    set -l manifest "$data/$pname/skills.conf"
                    if test -f "$manifest"
                        rm -f -- "$manifest"
                    end
                    _cp_skills_sync_one "$data" "$pname"; or return 1
                    printf "Profile '%s' reset to all pool skills\n" "$pname"

                case sync
                    if test (count $args) -gt 1
                        _cp_die "unexpected argument '$args[2]'"
                        return 1
                    end
                    if test "$args[1]" = --all
                        for p in $data/*/
                            set -l pn (basename -- "$p")
                            if test "$pn" = skills
                                continue
                            end
                            _cp_skills_sync_one "$data" "$pn"
                            printf "Synced profile '%s'\n" "$pn"
                        end
                    else
                        set -l pname (_cp_skills_profile "$data" "$default_file" "$args[1]"); or return 1
                        _cp_skills_sync_one "$data" "$pname"; or return 1
                        printf "Synced profile '%s'\n" "$pname"
                    end

                case ''
                    if not test -d "$pool"
                        printf 'No skill pool yet. Register a skill with: claude-profile skills register <name> <path>\n'
                        return 0
                    end
                    set -l pname (_cp_skills_profile "$data" "$default_file"); or return 1
                    set -l pdir "$data/$pname"
                    if test -f "$pdir/skills.conf"
                        printf "Profile '%s': skills.conf present (filtered)\n" "$pname"
                    else
                        printf "Profile '%s': no skills.conf (all pool skills)\n" "$pname"
                    end
                    printf 'Skill pool: %s\n' "$pool"
                    set -l desired (_cp_desired_skills "$pdir" "$pool")
                    set -l found 0
                    for entry in $pool/*
                        if not test -d "$entry"; and not test -L "$entry"
                            continue
                        end
                        set found 1
                        set -l n (basename -- "$entry")
                        set -l dst "$pdir/skills/$n"
                        set -l state 'not linked'
                        if not test -d "$entry"
                            set state 'dangling (target missing)'
                        else if test -L "$dst"
                            set -l target (_cp_link_target "$dst")
                            if _cp_under "$pool" "$target[1]"
                                set state linked
                            else
                                set state 'conflict (unmanaged entry)'
                            end
                        else if test -e "$dst"
                            set state 'conflict (unmanaged entry)'
                        else if contains -- "$n" $desired
                            set state 'selected, not linked (run sync)'
                        end
                        printf '  %-24s %s\n' "$n" "$state"
                    end
                    if test $found -eq 0
                        printf '  (pool is empty)\n'
                    end

                case '*'
                    _cp_die "unknown skills command '$sub'. Run 'claude-profile help' for usage."
                    return 1
            end

        case create
            set -l do_init 0
            set -l name ""
            for arg in $rest
                switch "$arg"
                    case --init
                        set do_init 1
                    case '-*'
                        _cp_die "unknown option '$arg'"
                        return 1
                    case '*'
                        if test -n "$name"
                            _cp_die "unexpected argument '$arg'"
                            return 1
                        end
                        set name "$arg"
                end
            end
            if test -z "$name"
                _cp_die "usage: claude-profile create [--init] <name>"
                return 1
            end
            _cp_validate_name "$name"; or return 1
            set -l dir "$data/$name"
            if test -d "$dir"
                _cp_die "profile '$name' already exists"
                return 1
            end
            mkdir -p "$dir"; or return 1
            printf 'Created profile: %s\n' "$name"
            printf 'Config directory: %s\n' "$dir"
            # A new profile has no manifest, so this links every pool skill
            # (the backward-compatible "all" default). No pool: no-op.
            if test -d "$data/skills"
                _cp_skills_sync_one "$data" "$name"
            end
            if test "$do_init" -eq 1
                set -l settings "$dir/settings.json"
                _cp_write_skeleton "$settings"
                printf 'Config skeleton written to: %s\n' "$settings"
                printf 'Tip: remove "ANTHROPIC_BASE_URL" if using the default Anthropic endpoint.\n'
                if set -q VISUAL; and test -n "$VISUAL"
                    eval $VISUAL "$settings"
                else if set -q EDITOR; and test -n "$EDITOR"
                    eval $EDITOR "$settings"
                end
            end

        case list ls
            if not test -d "$data"
                printf 'No profiles found. Create one with: claude-profile create <name>\n'
                return 0
            end
            set -l cur_default ""
            if test -f "$default_file"
                set cur_default (cat "$default_file")
            end
            set -l active (_cp_active_name)
            set -l found 0
            set -l pool_n (count (_cp_pool_skills "$data/skills"))
            for entry in "$data"/*/
                test -d "$entry"; or continue
                set -l name (basename "$entry")
                if test "$name" = skills
                    continue
                end
                set found 1
                set -l note (_cp_skills_note "$entry" $pool_n)
                set -l is_default 0
                set -l is_active 0
                test "$name" = "$cur_default"; and set is_default 1
                test "$name" = "$active"; and set is_active 1
                if test "$is_default" -eq 1; and test "$is_active" -eq 1
                    printf '>* %s (default, active)%s\n' "$name" "$note"
                else if test "$is_default" -eq 1
                    printf ' * %s (default)%s\n' "$name" "$note"
                else if test "$is_active" -eq 1
                    printf '>  %s (active)%s\n' "$name" "$note"
                else
                    printf '   %s%s\n' "$name" "$note"
                end
            end
            if test "$found" -eq 0
                printf 'No profiles found. Create one with: claude-profile create <name>\n'
            end

        case default
            set -l name $rest[1]
            if test -z "$name"
                if test -f "$default_file"
                    set -l cur (cat "$default_file")
                    if test -n "$cur"
                        printf '%s\n' "$cur"
                    else
                        _cp_die "default profile file is empty. Set one with: claude-profile default <name>"
                        return 1
                    end
                else
                    _cp_die "no default profile set. Set one with: claude-profile default <name>"
                    return 1
                end
                return 0
            end
            _cp_require_profile "$name" >/dev/null; or return 1
            mkdir -p "$data"; or return 1
            printf '%s' "$name" >"$default_file"
            printf 'Default profile set to: %s\n' "$name"

        case which
            set -l name $rest[1]
            if test -n "$name"
                set -l dir (_cp_require_profile "$name"); or return 1
                printf '%s\n' "$dir"
            else
                if not test -f "$default_file"
                    _cp_die "no default profile set. Use: claude-profile default <name>"
                    return 1
                end
                set -l cur (cat "$default_file")
                if test -z "$cur"
                    _cp_die "default profile file is empty. Set one with: claude-profile default <name>"
                    return 1
                end
                set -l dir (_cp_require_profile "$cur"); or return 1
                printf '%s\n' "$dir"
            end

        case delete rm
            set -l name $rest[1]
            if test -z "$name"
                _cp_die "usage: claude-profile delete <name>"
                return 1
            end
            _cp_validate_name "$name"; or return 1
            set -l dir "$data/$name"
            if not test -d "$dir"
                _cp_die "profile '$name' does not exist"
                return 1
            end
            read -l -P "Delete profile \"$name\" and all its data? [y/N] " confirm
            switch "$confirm"
                case y Y yes YES Yes
                    rm -rf "$dir"
                    printf 'Deleted profile: %s\n' "$name"
                    if test -f "$default_file"
                        set -l cur (cat "$default_file")
                        if test "$cur" = "$name"
                            rm -f "$default_file"
                            printf 'Cleared default profile (was "%s")\n' "$name"
                        end
                    end
                    if set -q CLAUDE_CONFIG_DIR; and test "$CLAUDE_CONFIG_DIR" = "$dir"
                        set -e CLAUDE_CONFIG_DIR
                        printf 'Cleared active profile (was "%s")\n' "$name"
                    end
                case '*'
                    printf 'Cancelled.\n'
            end

        case rename mv
            set -l old $rest[1]
            set -l new $rest[2]
            if test -z "$old"; or test -z "$new"
                _cp_die "usage: claude-profile rename <old> <new>"
                return 1
            end
            if test (count $rest) -gt 2
                _cp_die "unexpected argument: '$rest[3]'"
                return 1
            end
            set -l old_dir (_cp_require_profile "$old"); or return 1
            _cp_validate_name "$new"; or return 1
            set -l new_dir "$data/$new"
            if test -d "$new_dir"
                _cp_die "profile '$new' already exists"
                return 1
            end
            mv "$old_dir" "$new_dir"; or return 1
            printf 'Renamed profile: %s -> %s\n' "$old" "$new"
            # Follow the rename through default and active pointers.
            if test -f "$default_file"
                set -l cur (cat "$default_file")
                if test "$cur[1]" = "$old"
                    printf '%s' "$new" >"$default_file"
                    printf 'Updated default profile to: %s\n' "$new"
                end
            end
            if set -q CLAUDE_CONFIG_DIR; and test "$CLAUDE_CONFIG_DIR" = "$old_dir"
                # Keep an auto-switched session auto-managed: the marker must
                # track the new path or it would read as a manual setting.
                if test "$CLAUDE_PROFILE_AUTO_SET" = "$old_dir"
                    set -gx CLAUDE_PROFILE_AUTO_SET "$new_dir"
                end
                set -gx CLAUDE_CONFIG_DIR "$new_dir"
                printf 'Updated active profile to: %s\n' "$new"
            end

        case clone copy cp
            set -l src $rest[1]
            set -l dst $rest[2]
            if test -z "$src"; or test -z "$dst"
                _cp_die "usage: claude-profile clone <source> <dest>"
                return 1
            end
            if test (count $rest) -gt 2
                _cp_die "unexpected argument: '$rest[3]'"
                return 1
            end
            set -l src_dir (_cp_require_profile "$src"); or return 1
            _cp_validate_name "$dst"; or return 1
            set -l dst_dir "$data/$dst"
            if test -d "$dst_dir"
                _cp_die "profile '$dst' already exists"
                return 1
            end
            cp -R "$src_dir" "$dst_dir"; or return 1
            printf 'Cloned profile: %s -> %s\n' "$src" "$dst"
            printf 'Config directory: %s\n' "$dst_dir"

        case exec run
            set -l name $rest[1]
            if test -z "$name"
                _cp_die "usage: claude-profile exec <name> [--] [claude args...]"
                return 1
            end
            set -l dir (_cp_require_profile "$name"); or return 1
            set -l fwd $rest[2..-1]
            # Allow an optional -- separator before the claude args.
            if test (count $fwd) -gt 0; and test "$fwd[1]" = "--"
                set fwd $fwd[2..-1]
            end
            # `env` invokes the real binary (not this wrapper) with the profile
            # set for this one command only — the session env is untouched.
            env CLAUDE_CONFIG_DIR="$dir" claude $fwd

        case show cat
            set -l name $rest[1]
            if test -z "$name"
                if not test -f "$default_file"
                    _cp_die "usage: claude-profile show <name> (no default profile set)"
                    return 1
                end
                set name (cat "$default_file")
            end
            set -l dir (_cp_require_profile "$name"); or return 1
            set -l settings "$dir/settings.json"
            if not test -f "$settings"
                _cp_die "profile '$name' has no settings.json. Create one with: claude-profile create --init $name"
                return 1
            end
            cat "$settings"

        case edit
            set -l name $rest[1]
            if test -z "$name"
                if not test -f "$default_file"
                    _cp_die "usage: claude-profile edit <name> (no default profile set)"
                    return 1
                end
                set name (cat "$default_file")
            end
            set -l dir (_cp_require_profile "$name"); or return 1
            set -l settings "$dir/settings.json"
            if not test -f "$settings"
                _cp_write_skeleton "$settings"
                printf 'Created config skeleton: %s\n' "$settings"
            end
            if set -q VISUAL; and test -n "$VISUAL"
                eval $VISUAL "$settings"
            else if set -q EDITOR; and test -n "$EDITOR"
                eval $EDITOR "$settings"
            else
                _cp_die "no \$VISUAL or \$EDITOR set; settings file is at: $settings"
                return 1
            end

        case version
            _cp_installed_version

        case update
            _cp_do_update $rest

        case help -h --help
            _cp_help

        case ""
            # Bare invocation: show status.
            set -l active (_cp_active_name)
            if test -n "$active"
                set -l dotfile ""
                if test "$CLAUDE_CONFIG_DIR" = "$CLAUDE_PROFILE_AUTO_SET"
                    set dotfile (_cp_find_dotfile "$PWD")
                end
                if test -n "$dotfile"
                    printf 'Active profile: %s (from %s)\n' "$active" "$dotfile"
                else
                    printf 'Active profile: %s\n' "$active"
                end
                printf 'Config directory: %s\n' "$CLAUDE_CONFIG_DIR"
            else if set -q CLAUDE_CONFIG_DIR; and test -n "$CLAUDE_CONFIG_DIR"
                printf 'Active config directory: %s (not a managed profile)\n' "$CLAUDE_CONFIG_DIR"
            else
                printf 'No active profile\n'
            end
            set -l cur_default ""
            if test -f "$default_file"
                set cur_default (cat "$default_file")
            end
            if test -n "$cur_default"
                printf 'Default profile: %s\n' "$cur_default"
            else
                printf 'No default profile set\n'
            end
            # Skills annotation for the active (else default) profile; silent
            # until a skill pool exists.
            if test -d "$data/skills"
                set -l prof "$active"
                if test -z "$prof"
                    set prof "$cur_default"
                end
                if test -n "$prof"; and test -d "$data/$prof"
                    set -l pool_n (count (_cp_pool_skills "$data/skills"))
                    if test -f "$data/$prof/skills.conf"
                        set -l n (count (_cp_read_manifest "$data/$prof/skills.conf" 2>/dev/null))
                        printf 'Skills: %s of %s pool skills (filtered)\n' $n $pool_n
                    else
                        printf 'Skills: all pool skills (%s)\n' $pool_n
                    end
                end
            end

        case '*'
            _cp_die "unknown command '$cmd'. Run 'claude-profile help' for usage."
            return 1
    end
end

function _cp_write_skeleton --description 'Write a settings.json skeleton to the given path'
    printf '%s\n' '{
  "env": {
    "ANTHROPIC_API_KEY": "YOUR_API_KEY_HERE",
    "ANTHROPIC_BASE_URL": "https://YOUR_ENDPOINT_HERE",
    "CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS": "0"
  },
  "model": "claude-sonnet-4-6",
  "advisorModel": "claude-opus-4-8",
  "fallbackModel": ["claude-haiku-4-5"],
  "effortLevel": "high",
  "alwaysThinkingEnabled": false,
  "permissions": {
    "allow": [],
    "deny": []
  },
  "autoMemoryEnabled": true,
  "autoCompactEnabled": true,
  "fileCheckpointingEnabled": true,
  "cleanupPeriodDays": 30,
  "language": "english",
  "editorMode": "normal",
  "preferredNotifChannel": "auto"
}' >"$argv[1]"
end

function _cp_help --description 'Print claude-profile usage'
    printf '%s\n' 'Usage: claude-profile [command] [args...]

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
                            profile\'s skills directory
    skills add <skill> [profile]
                            Add a pool skill to a profile
    skills remove <skill> [profile]
                            Remove a pool skill from a profile
    skills set <s1,s2,...> [profile]
                            Replace a profile\'s skill selection
    skills reset [profile]  Back to the default (all pool skills)
    skills sync [profile|--all]
                            Re-materialize skill links
    version                 Show the installed version
    update [--force]        Update to the latest release
    delete <name>           Delete a profile
    rename <old> <new>      Rename a profile (follows default/active pointers)
    clone <src> <dst>       Duplicate a profile, including its config
    exec <name> [--] [args] Run claude with a profile once, without switching
    show [name]             Print a profile\'s settings.json (default if omitted)
    edit [name]             Open a profile\'s settings.json in $VISUAL/$EDITOR
    help, -h, --help        Show this help message

The claude command automatically uses the default profile. Use
\'claude-profile use <name>\' to override for the current session.

A directory containing a .claude-profile file (holding a profile name)
switches the shell to that profile on cd, and reverts on leaving. An
explicit \'claude-profile use\' pins the session and wins over any
.claude-profile until \'claude-profile auto on\'. Set
CLAUDE_PROFILE_NO_AUTO_SWITCH=1 to disable, CLAUDE_PROFILE_AUTO_QUIET=1
to switch silently.

Skills: a shared pool at <data-dir>/skills holds registered skills. A
profile\'s skills.conf (one name per line, # comments) selects the subset
linked into <profile>/skills; without one the profile gets every pool
skill. Hand-made entries in <profile>/skills are never touched;
\'skills install\' clones GitHub repos there as such entries.

Examples:
    claude-profile create --init work
    claude-profile skills register humanize ~/skills/humanize
    claude-profile skills set humanize,optimize work
    claude-profile skills install quinnjr/my-skill work
    claude-profile default work
    claude-profile use work
    claude                          # runs with "work" profile
    claude-profile exec personal -- --version
    claude-profile clone work work-experiment
    claude-profile                  # shows active/default status
    claude-profile local work       # pin this directory tree to "work"
    claude-profile local --remove   # drop the directory-local profile'
end

# --- Completions ---

function __cp_complete_profiles --description 'List profile names for completion'
    set -l data (_cp_data_dir)
    test -d "$data"; or return 0
    for entry in "$data"/*/
        test -d "$entry"; or continue
        set -l name (basename "$entry")
        # The shared skill pool lives beside the profiles; it is not one.
        if test "$name" != skills
            printf '%s\n' $name
        end
    end
end

function __cp_complete_skills --description 'List pool skill names for completion'
    _cp_pool_skills (_cp_data_dir)/skills
end

complete -c claude-profile -f
complete -c claude-profile -n __fish_use_subcommand -a use -d 'Switch session to a profile'
complete -c claude-profile -n __fish_use_subcommand -a create -d 'Create a new profile'
complete -c claude-profile -n __fish_use_subcommand -a 'list ls' -d 'List all profiles'
complete -c claude-profile -n __fish_use_subcommand -a default -d 'Get or set the default profile'
complete -c claude-profile -n __fish_use_subcommand -a local -d 'Show, set or remove the directory-local profile'
complete -c claude-profile -n __fish_use_subcommand -a auto -d 'Control directory-local auto-switching'
complete -c claude-profile -n __fish_use_subcommand -a which -d 'Show a profile config directory'
complete -c claude-profile -n __fish_use_subcommand -a skills -d 'Manage the shared skill pool'
complete -c claude-profile -n __fish_use_subcommand -a 'delete rm' -d 'Delete a profile'
complete -c claude-profile -n __fish_use_subcommand -a 'rename mv' -d 'Rename a profile'
complete -c claude-profile -n __fish_use_subcommand -a 'clone copy cp' -d 'Duplicate a profile'
complete -c claude-profile -n __fish_use_subcommand -a 'exec run' -d 'Run claude with a profile once'
complete -c claude-profile -n __fish_use_subcommand -a 'show cat' -d 'Print a profile settings.json'
complete -c claude-profile -n __fish_use_subcommand -a edit -d 'Edit a profile settings.json'
complete -c claude-profile -n __fish_use_subcommand -a version -d 'Show the installed version'
complete -c claude-profile -n __fish_use_subcommand -a update -d 'Update to the latest release'
complete -c claude-profile -n __fish_use_subcommand -a help -d 'Show help'
complete -c claude-profile -n '__fish_seen_subcommand_from use default which delete rm rename mv clone copy cp exec run show cat edit' -a '(__cp_complete_profiles)'
complete -c claude-profile -n '__fish_seen_subcommand_from create' -l init -d 'Write a settings.json skeleton'
complete -c claude-profile -n '__fish_seen_subcommand_from update' -l force -d 'Reinstall even if up to date'
complete -c claude-profile -n '__fish_seen_subcommand_from local' -a '(__cp_complete_profiles)'
complete -c claude-profile -n '__fish_seen_subcommand_from local' -l remove -d 'Remove the .claude-profile here'
complete -c claude-profile -n '__fish_seen_subcommand_from auto' -a 'on off status'
complete -c claude-profile -n '__fish_seen_subcommand_from skills; and not __fish_seen_subcommand_from register unregister install add remove set reset sync' -a 'register unregister install add remove set reset sync'
complete -c claude-profile -n '__fish_seen_subcommand_from skills; and __fish_seen_subcommand_from unregister add remove' -a '(__cp_complete_skills)'
complete -c claude-profile -n '__fish_seen_subcommand_from skills; and __fish_seen_subcommand_from add remove set reset sync install' -a '(__cp_complete_profiles)'
complete -c claude-profile -n '__fish_seen_subcommand_from skills; and __fish_seen_subcommand_from sync' -l all -d 'Sync every profile'
complete -c claude-profile -n '__fish_seen_subcommand_from skills; and __fish_seen_subcommand_from unregister' -l force -d 'Delete a real pool directory'
complete -c claude-profile -n '__fish_seen_subcommand_from skills; and __fish_seen_subcommand_from register' -F
