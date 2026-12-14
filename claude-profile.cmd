@echo off
setlocal enabledelayedexpansion
set "_CP_SELF=%~f0"
:: A lone double quote, for comparisons in :split_args.
set _CP_Q="
:: Never resolve bare tool names (robocopy, curl, where, git, notepad, ...)
:: from the current directory: cmd checks it before PATH, so a robocopy.bat
:: planted in a cloned repo would run. claude and the editor are resolved
:: to full paths and launched with the caller's own setting restored
:: (_CP_CALLER_NODEF), so their child processes behave as without us.
set "_CP_CALLER_NODEF="
if defined NoDefaultCurrentDirectoryInExePath set "_CP_CALLER_NODEF=!NoDefaultCurrentDirectoryInExePath!"
set "NoDefaultCurrentDirectoryInExePath=1"

:: --- Platform-aware data directory ---
:: Uses %LOCALAPPDATA%\claude-profiles on Windows
set "DATA_DIR=%LOCALAPPDATA%\claude-profiles"
set "DEFAULT_FILE=%DATA_DIR%\.default"

:: --- Version tracking ---
set "_CP_INSTALL_DIR=%LOCALAPPDATA%\claude-profile"
set "_CP_VERSION_FILE=%_CP_INSTALL_DIR%\VERSION"
set "_CP_UPDATE_CACHE=%_CP_INSTALL_DIR%\.update-check"
set "_CP_REPO_API=https://api.github.com/repos/quinnjr/claude-code-profiles"
if defined CLAUDE_PROFILE_UPDATE_API_BASE set "_CP_REPO_API=%CLAUDE_PROFILE_UPDATE_API_BASE%"
set "_CP_ASSET_BASE=https://github.com/quinnjr/claude-code-profiles/releases/download"
if defined CLAUDE_PROFILE_UPDATE_ASSET_BASE set "_CP_ASSET_BASE=%CLAUDE_PROFILE_UPDATE_ASSET_BASE%"
set "_CP_NAME_CHARS=ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"
set "_CP_UPDATE_INTERVAL=86400"
if defined CLAUDE_PROFILE_UPDATE_CHECK_INTERVAL set "_CP_UPDATE_INTERVAL=%CLAUDE_PROFILE_UPDATE_CHECK_INTERVAL%"
call :chars_ok _CP_UPDATE_INTERVAL "0123456789"
if errorlevel 1 set "_CP_UPDATE_INTERVAL=86400"

:: --- Dispatcher ---
call :cp_update_check
:: Arguments are never read through %1..%9: those are substituted into the
:: line BEFORE cmd parses it, so an argument like a"&cmd&"b (its quotes
:: closing the line's own quoting) would run cmd, and a '!' or '^' would be
:: mangled by delayed expansion. Instead %* is captured once WITHOUT a parse
:: pass (jeb's technique: with echo on, cmd echoes a REM line verbatim, after
:: %-expansion but before any special-character handling), read back with
:: set /p (which never expands; both run under code page 65001 so text the
:: console code page cannot represent survives), and split by :split_args
:: the way cmd splits
:: batch parameters. Commands then use only !_aN! (delayed expansion happens
:: after parsing, so the text can never close a block or start a command).
call :make_tempdir
if errorlevel 1 exit /b 1
set "_cp_argdir=!_mt_dir!"
call :utf8_on
:: The REM runs in a FOR body so that echo on prints it; the variable is
:: '#' with the value percent-hash, so FOR substitution over the captured
:: text is the identity (see the same capture in :cmd_exec).
setlocal disabledelayedexpansion
(
    set "prompt=$_"
    echo on
    for %%# in (%%#) do rem # %*#
    @echo off
) > "%_cp_argdir%\raw.txt"
endlocal
set "_cp_raw="
"!SystemRoot!\System32\findstr.exe" /b /c:"rem # " "!_cp_argdir!\raw.txt" > "!_cp_argdir!\line.txt" 2>nul
if exist "!_cp_argdir!\line.txt" set /p _cp_raw=<"!_cp_argdir!\line.txt"
call :utf8_off
rmdir /s /q "!_cp_argdir!" >nul 2>&1
if not defined _cp_raw (
    echo claude-profile: could not read the command-line arguments >&2
    exit /b 1
)
set "_sc_s=!_cp_raw!"
call :strip_capture
set "_sa_in=!_sc_s!"
call :split_args
set "_a0=!_cp_arg0!"
:: No arguments: launch with default profile
if not defined _a0 goto :cmd_launch_default

:: Command dispatch
if "!_a0!"=="create"  goto :dispatch_create
if "!_a0!"=="local"   goto :dispatch_local
if "!_a0!"=="list"    goto :dispatch_list
if "!_a0!"=="ls"      goto :dispatch_list
if "!_a0!"=="default" goto :dispatch_default
if "!_a0!"=="which"   goto :dispatch_which
if "!_a0!"=="use"     goto :dispatch_use
if "!_a0!"=="delete"  goto :dispatch_delete
if "!_a0!"=="help"    goto :usage
if "!_a0!"=="-h"      goto :usage
if "!_a0!"=="--help"  goto :usage
if "!_a0!"=="version" goto :dispatch_version
if "!_a0!"=="update"  goto :dispatch_update
if "!_a0!"=="skills"  goto :dispatch_skills
if "!_a0!"=="rename"  goto :dispatch_rename
if "!_a0!"=="mv"      goto :dispatch_rename
if "!_a0!"=="clone"   goto :dispatch_clone
if "!_a0!"=="copy"    goto :dispatch_clone
if "!_a0!"=="cp"      goto :dispatch_clone
if "!_a0!"=="exec"    goto :dispatch_exec
if "!_a0!"=="run"     goto :dispatch_exec
if "!_a0!"=="show"    goto :dispatch_show
if "!_a0!"=="cat"     goto :dispatch_show
if "!_a0!"=="edit"    goto :dispatch_edit

:: Flags without a subcommand are not supported
if "!_a0:~0,1!"=="-" (
    echo claude-profile: unknown command '!_a0!'. Run 'claude-profile help' for usage. >&2
    exit /b 1
)

:: Unknown command
echo claude-profile: unknown command '!_a0!'. Run 'claude-profile help' for usage. >&2
exit /b 1

:: strip_capture -- _sc_s holds an echoed capture line "rem <marker> #<args>#"
:: (possibly with trailing spaces); leaves just <args>.
:strip_capture
set "_sc_s=!_sc_s:*#=!"
:strip_capture_rtrim
if not defined _sc_s exit /b 0
if "!_sc_s:~-1!"==" " (
    set "_sc_s=!_sc_s:~0,-1!"
    goto :strip_capture_rtrim
)
if "!_sc_s:~-1!"=="#" set "_sc_s=!_sc_s:~0,-1!"
exit /b 0

:: make_tempdir -> _mt_dir, a new private directory (mkdir fails if the name
:: exists, so concurrent runs seeded alike by %RANDOM% never share one).
:: Tries TEMP, then TMP, the install directory and LOCALAPPDATA, so an
:: unusable TEMP does not stop every command.
:make_tempdir
set "_mt_dir="
set "_mt_try=0"
:make_tempdir_next
set /a _mt_try+=1
if !_mt_try! gtr 40 (
    echo claude-profile: could not create a temporary directory ^(TEMP, TMP and LOCALAPPDATA are unusable^) >&2
    exit /b 1
)
set "_mt_base="
set /a "_mt_i=(_mt_try-1)/10"
if !_mt_i!==0 set "_mt_base=!TEMP!"
if !_mt_i!==1 set "_mt_base=!TMP!"
if !_mt_i!==2 set "_mt_base=!LOCALAPPDATA!\claude-profile"
if !_mt_i!==3 set "_mt_base=!LOCALAPPDATA!"
if not defined _mt_base goto :make_tempdir_next
if not exist "!_mt_base!\" goto :make_tempdir_next
set "_mt_dir=!_mt_base!\cp-tmp-!RANDOM!!RANDOM!-!_mt_try!"
mkdir "!_mt_dir!" >nul 2>&1 && exit /b 0
set "_mt_dir="
goto :make_tempdir_next

:: utf8_on / utf8_off -- switch the console to code page 65001 around an
:: argument capture and back: echo writes the captured line, and set /p or
:: for /f read it, in the current code page, so anything the OEM code page
:: cannot represent would come back as '?'. No-ops when chcp is unusable or
:: the code page is already 65001. Uses only percent expansion, as utf8_off
:: also runs where delayed expansion is off.
:utf8_on
set "_cp_oldcp="
for /f "tokens=2 delims=:." %%c in ('"%SystemRoot%\System32\chcp.com"') do set /a "_cp_oldcp=%%c" 2>nul
if not defined _cp_oldcp exit /b 0
if "%_cp_oldcp%"=="65001" (
    set "_cp_oldcp="
    exit /b 0
)
"%SystemRoot%\System32\chcp.com" 65001 >nul
exit /b 0
:utf8_off
if defined _cp_oldcp "%SystemRoot%\System32\chcp.com" %_cp_oldcp% >nul
set "_cp_oldcp="
exit /b 0

:: split_args -- splits _sa_in (the captured argument text) into _cp_arg0..
:: _cp_arg5 the way cmd splits batch parameters: separators are space, tab,
:: ',', ';' and '=' outside double quotes, and surrounding quotes are
:: removed as %~N would. For exec/run only the command word and profile
:: name are needed (the rest is forwarded from exec's own capture), so it
:: stops there instead of walking a long prompt one character at a time.
:: _sa_s is left holding the raw text after the last token taken.
:split_args
for /l %%i in (0,1,5) do set "_cp_arg%%i="
set "_sa_s=!_sa_in!"
set "_sa_n=0"
set "_sa_max=6"
:split_args_skip
if not defined _sa_s goto :eof
set "_sa_c=!_sa_s:~0,1!"
set "_sa_sep=0"
for %%d in (" " "	" "," ";" "=") do if "!_sa_c!"==%%d set "_sa_sep=1"
if "!_sa_sep!"=="1" (
    set "_sa_s=!_sa_s:~1!"
    goto :split_args_skip
)
set "_sa_tok="
set "_sa_inq=0"
:split_args_char
if not defined _sa_s goto :split_args_end
set "_sa_c=!_sa_s:~0,1!"
if "!_sa_c!"=="!_CP_Q!" (
    set /a "_sa_inq=1-_sa_inq"
) else if "!_sa_inq!"=="0" (
    for %%d in (" " "	" "," ";" "=") do if "!_sa_c!"==%%d goto :split_args_end
)
set "_sa_tok=!_sa_tok!!_sa_c!"
set "_sa_s=!_sa_s:~1!"
goto :split_args_char
:split_args_end
if "!_sa_tok:~0,1!"=="!_CP_Q!" (
    set "_sa_tok=!_sa_tok:~1!"
    if "!_sa_tok:~-1!"=="!_CP_Q!" set "_sa_tok=!_sa_tok:~0,-1!"
)
set "_cp_arg!_sa_n!=!_sa_tok!"
set /a _sa_n+=1
if "!_sa_n!"=="1" (
    if "!_sa_tok!"=="exec" set "_sa_max=2"
    if "!_sa_tok!"=="run" set "_sa_max=2"
)
if !_sa_n! lss !_sa_max! goto :split_args_skip
goto :eof

:: --- Dispatch helpers (shift then jump) ---

:: dispatch_shift -- sets _a1.._a4 to the arguments after the command word
:: (split from the raw capture, see the note at the top) and jumps to
:: _cp_target. Commands use !_aN!, never a raw %~N.
:dispatch_shift
set "_a1=!_cp_arg1!"
set "_a2=!_cp_arg2!"
set "_a3=!_cp_arg3!"
set "_a4=!_cp_arg4!"
goto :!_cp_target!

:dispatch_create
set "_cp_target=cmd_create"
goto :dispatch_shift

:dispatch_local
set "_cp_target=cmd_local"
goto :dispatch_shift

:dispatch_list
set "_cp_target=cmd_list"
goto :dispatch_shift

:dispatch_default
set "_cp_target=cmd_default"
goto :dispatch_shift

:dispatch_which
set "_cp_target=cmd_which"
goto :dispatch_shift

:dispatch_use
set "_cp_target=cmd_use"
goto :dispatch_shift

:dispatch_delete
set "_cp_target=cmd_delete"
goto :dispatch_shift

:dispatch_version
set "_cp_target=cmd_version"
goto :dispatch_shift

:dispatch_update
set "_cp_target=cmd_update"
goto :dispatch_shift

:dispatch_skills
set "_cp_target=cmd_skills"
goto :dispatch_shift

:dispatch_rename
set "_cp_target=cmd_rename"
goto :dispatch_shift

:dispatch_clone
set "_cp_target=cmd_clone"
goto :dispatch_shift

:dispatch_exec
set "_cp_target=cmd_exec"
goto :dispatch_shift

:dispatch_show
set "_cp_target=cmd_show"
goto :dispatch_shift

:dispatch_edit
set "_cp_target=cmd_edit"
goto :dispatch_shift

:get_epoch
:: cmd has no native epoch-time support; PowerShell ships with every
:: supported Windows version, so shell out to it rather than reinventing
:: date arithmetic in batch.
set "_cp_epoch="
for /f %%e in ('powershell -NoProfile -Command "[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()" 2^>nul') do set "_cp_epoch=%%e"
if not defined _cp_epoch set "_cp_epoch=0"
goto :eof

:: extract_tag_version <raw findstr line containing "tag_name":"..."> ->
:: sets _cp_tag_version (without leading v) on success, leaves it undefined
:: on failure.
:extract_tag_version
set "_cp_tag_version="
set "_etv_line=%~1"
for /f "tokens=2 delims=:" %%v in ("!_etv_line!") do set "_etv_raw=%%v"
set "_etv_raw=!_etv_raw:"=!"
set "_etv_raw=!_etv_raw: =!"
set "_etv_raw=!_etv_raw:,=!"
if "!_etv_raw:~0,1!"=="v" set "_etv_raw=!_etv_raw:~1!"
call :is_semver _etv_raw
if not errorlevel 1 set "_cp_tag_version=!_etv_raw!"
goto :eof

:: version_lt <a> <b> -> errorlevel 0 if a<b, 1 otherwise.
:: "unknown" is always < any real version, and equal to itself.
:version_lt
set "_vlt_a=%~1"
set "_vlt_b=%~2"
if "!_vlt_a!"=="unknown" (
    if "!_vlt_b!"=="unknown" (exit /b 1) else (exit /b 0)
)
if "!_vlt_b!"=="unknown" exit /b 1
for /f "tokens=1-3 delims=." %%x in ("!_vlt_a!") do (set "_vlt_a1=%%x" & set "_vlt_a2=%%y" & set "_vlt_a3=%%z")
for /f "tokens=1-3 delims=." %%x in ("!_vlt_b!") do (set "_vlt_b1=%%x" & set "_vlt_b2=%%y" & set "_vlt_b3=%%z")
if !_vlt_a1! lss !_vlt_b1! exit /b 0
if !_vlt_a1! gtr !_vlt_b1! exit /b 1
if !_vlt_a2! lss !_vlt_b2! exit /b 0
if !_vlt_a2! gtr !_vlt_b2! exit /b 1
if !_vlt_a3! lss !_vlt_b3! exit /b 0
exit /b 1

:: Rate-limited stderr diagnostic for persistent local cache-file I/O
:: failures (permissions, disk full) -- distinct from transient network
:: failures, which stay silent by design in :cp_update_check. Best-effort:
:: uses a separate marker file so a broken .update-check write doesn't
:: also block this diagnostic; if even the marker can't be written, this
:: degrades to printing every invocation rather than staying silent
:: forever (never worse than the bug being fixed).
::
:: Deliberately reuses _CP_UPDATE_INTERVAL (default 86400s) as a rolling
:: window approximating "at most once per calendar day" -- not a literal
:: calendar-day boundary, and coupled to the same user-tunable
:: CLAUDE_PROFILE_UPDATE_CHECK_INTERVAL override that governs the update
:: check's own polling frequency. This is an accepted simplification, not
:: a separate config knob (matches the sh/ps1 implementations' tradeoff).
::
:: Called from inside :write_update_cache (not from its callers) so the
:: epoch it already received as %~1 is reused directly instead of a
:: second `call :get_epoch` (a second powershell.exe spawn) -- this also
:: means every current and future caller of :write_update_cache gets this
:: diagnostic for free, with no risk of a call site forgetting to check
:: the errorlevel.
:: Usage: call :warn_cache_write_failure <epoch>
:warn_cache_write_failure
set "_wcf_now=%~1"
set "_wcf_marker=!_CP_INSTALL_DIR!\.update-check-diag"
set "_wcf_last=0"
if exist "!_wcf_marker!" set /p _wcf_last=<"!_wcf_marker!"
call :chars_ok _wcf_last "0123456789"
if errorlevel 1 set "_wcf_last=0"
set /a _wcf_elapsed=_wcf_now-_wcf_last
if !_wcf_elapsed! geq !_CP_UPDATE_INTERVAL! (
    echo claude-profile: warning: could not write update-check cache in !_CP_INSTALL_DIR! -- update notifications may not work until this is fixed >&2
    set "_wcf_tmp=!_wcf_marker!.tmp.%RANDOM%"
    2>nul >"!_wcf_tmp!" echo !_wcf_now!
    if exist "!_wcf_tmp!" (
        move /y "!_wcf_tmp!" "!_wcf_marker!" >nul 2>&1
        if errorlevel 1 del /f /q "!_wcf_tmp!" >nul 2>&1
    )
)
goto :eof

:: write_update_cache <epoch> <version> <notified> — atomic via temp+rename.
:: Signals success/failure via errorlevel (exit /b 0/1) so callers can
:: detect persistent local cache I/O failures; on failure it also invokes
:: the rate-limited diagnostic above itself, so callers don't need to.
:write_update_cache
if not exist "!_CP_INSTALL_DIR!" mkdir "!_CP_INSTALL_DIR!" >nul 2>&1
set "_wuc_tmp=!_CP_UPDATE_CACHE!.tmp.%RANDOM%"
(
    echo %~1
    echo %~2
    echo %~3
) 2>nul >"!_wuc_tmp!"
if not exist "!_wuc_tmp!" (
    call :warn_cache_write_failure "%~1"
    exit /b 1
)
:: A disk-full failure mid-write can leave a truncated-but-existing temp
:: file, which `if exist` alone can't detect. Read back the third line
:: and confirm it matches what we tried to write, catching truncation
:: before it gets moved into place as the real cache file.
set "_wuc_verify="
set "_wuc_line=0"
for /f "usebackq delims=" %%L in ("!_wuc_tmp!") do (
    set /a _wuc_line+=1
    if "!_wuc_line!"=="3" set "_wuc_verify=%%L"
)
if not "!_wuc_verify!"=="%~3" (
    del /f /q "!_wuc_tmp!" >nul 2>&1
    call :warn_cache_write_failure "%~1"
    exit /b 1
)
move /y "!_wuc_tmp!" "!_CP_UPDATE_CACHE!" >nul 2>&1
if errorlevel 1 (
    del /f /q "!_wuc_tmp!" >nul 2>&1
    call :warn_cache_write_failure "%~1"
    exit /b 1
)
exit /b 0

:cp_update_check
if defined CLAUDE_PROFILE_NO_UPDATE_CHECK goto :eof
where curl >nul 2>&1
if errorlevel 1 goto :eof

set "_cpu_ts=0"
set "_cpu_ver=unknown"
set "_cpu_notified=0"
if exist "!_CP_UPDATE_CACHE!" (
    set "_cpu_line=0"
    for /f "usebackq delims=" %%L in ("!_CP_UPDATE_CACHE!") do (
        set /a _cpu_line+=1
        if "!_cpu_line!"=="1" set "_cpu_ts=%%L"
        if "!_cpu_line!"=="2" set "_cpu_ver=%%L"
        if "!_cpu_line!"=="3" set "_cpu_notified=%%L"
    )
)

call :get_epoch
set /a _cpu_elapsed=_cp_epoch-_cpu_ts

if !_cpu_elapsed! geq !_CP_UPDATE_INTERVAL! (
    set "_cpu_resp_file=!TEMP!\cp-release-%RANDOM%.json"
    curl -fsSL --connect-timeout 3 --max-time 3 -o "!_cpu_resp_file!" "!_CP_REPO_API!/releases/latest" >nul 2>&1
    set "_cpu_new_ver=!_cpu_ver!"
    if exist "!_cpu_resp_file!" (
        set "_cpu_tagline="
        for /f "usebackq delims=" %%T in (`findstr /R "\"tag_name\"" "!_cpu_resp_file!"`) do set "_cpu_tagline=%%T"
        del /f /q "!_cpu_resp_file!" >nul 2>&1
        if defined _cpu_tagline (
            call :extract_tag_version "!_cpu_tagline!"
            if defined _cp_tag_version set "_cpu_new_ver=!_cp_tag_version!"
        )
    )
    if not "!_cpu_new_ver!"=="!_cpu_ver!" (
        call :write_update_cache "!_cp_epoch!" "!_cpu_new_ver!" "0"
        set "_cpu_ver=!_cpu_new_ver!"
        set "_cpu_notified=0"
    ) else (
        call :write_update_cache "!_cp_epoch!" "!_cpu_ver!" "!_cpu_notified!"
    )
)

if "!_cpu_notified!"=="0" if not "!_cpu_ver!"=="unknown" (
    set "_cpu_installed=unknown"
    if exist "!_CP_VERSION_FILE!" set /p _cpu_installed=<"!_CP_VERSION_FILE!"
    if "!_cpu_installed!"=="" set "_cpu_installed=unknown"
    if not "!_cpu_installed!"=="unknown" (
        call :is_semver _cpu_installed
        if errorlevel 1 set "_cpu_installed=unknown"
    )
    call :version_lt "!_cpu_installed!" "!_cpu_ver!"
    if not errorlevel 1 (
        set "_cpu_installed_display=v!_cpu_installed!"
        if "!_cpu_installed!"=="unknown" set "_cpu_installed_display=unknown"
        echo A new claude-profile version is available ^(!_cpu_installed_display! -^> v!_cpu_ver!^). Run 'claude-profile update' to upgrade. >&2
        call :write_update_cache "!_cp_epoch!" "!_cpu_ver!" "1"
    )
)
goto :eof

:: --- Usage ---

:usage
echo Usage: claude-profile [command] [args...]
echo.
echo Commands:
echo     (no command)            Activate the .claude-profile or default profile
echo     use ^<name^>              Activate the named profile
echo     create [--init] ^<name^>  Create a new profile (--init writes a settings.json skeleton^)
echo     list, ls                List all profiles
echo     default [name]          Get or set the default profile
echo     local [name]            Show, set (.claude-profile), or --remove the
echo                             directory-local profile for this directory
echo     delete ^<name^>           Delete a profile
echo     which [name]            Show the resolved config directory path
echo     skills                  List pool skills and their status for the profile
echo     skills register ^<name^> ^<path^>   Add a skill directory to the shared pool
echo     skills unregister [--force] ^<name^>   Remove a skill from the pool
echo     skills install ^<owner/repo^> [profile]  Clone (or update) a GitHub skill repo
echo                                      into a profile's skills directory
echo     skills add ^<skill^> [profile]     Add a pool skill to a profile
echo     skills remove ^<skill^> [profile]  Remove a pool skill from a profile
echo     skills set ^<s1,s2,...^> [profile] Replace a profile's skill selection
echo     skills reset [profile]           Back to the default (all pool skills^)
echo     skills sync [profile^|--all]      Re-materialize skill links
echo     version                 Show the installed version
echo     update [--force]        Update to the latest release
echo     rename ^<old^> ^<new^>      Rename a profile (follows default/active pointers^)
echo     clone ^<src^> ^<dst^>       Duplicate a profile, including its config
echo     exec ^<name^> [--] [args] Run claude with a profile once, without switching
echo     show [name]             Print a profile's settings.json (default if omitted^)
echo     edit [name]             Open a profile's settings.json in %%VISUAL%%/%%EDITOR%%
echo                             (notepad when neither is set^)
echo     help, -h, --help        Show this help message
echo.
echo Use 'call claude-profile use ^<name^>' to set CLAUDE_CONFIG_DIR in the
echo current cmd session, then run 'claude' separately. 'rename' updates the
echo session's CLAUDE_CONFIG_DIR the same way when run with 'call'.
echo.
echo A directory containing a .claude-profile file (holding a profile name)
echo is preferred over the default profile by a bare 'call claude-profile'.
echo cmd.exe has no cd hook, so this resolves at invocation time rather than
echo automatically on cd as it does in the sh and PowerShell versions.
echo.
echo Skills: a shared pool at %%LOCALAPPDATA%%\claude-profiles\skills holds
echo registered skills. A profile's skills.conf (one name per line, # comments^)
echo selects the subset linked into ^<profile^>\skills; without one the profile
echo gets every pool skill. Hand-made entries are never touched; 'skills install'
echo clones GitHub repos there as such entries.
echo.
echo Examples:
echo     claude-profile create --init work
echo     claude-profile skills install quinnjr/my-skill work
echo     claude-profile default work
echo     call claude-profile use work     # activates "work" profile
echo     claude                           # runs with "work" profile
echo     claude-profile exec personal -- --version
echo     claude-profile clone work work-experiment
echo     claude-profile local work        # write .claude-profile here
echo     call claude-profile              # activates "work" from .claude-profile
exit /b 0

:: --- Validate name ---
:: Expects profile name in %_vn_name%
:: Returns errorlevel 1 on failure

:validate_name

:: Check empty
if not defined _vn_name (
    echo claude-profile: profile name must not be empty >&2
    exit /b 1
)

:: Same checks, order, and messages as the sh/fish/PowerShell versions.
if "!_vn_name:~0,1!"=="." (
    echo claude-profile: invalid profile name '!_vn_name!': must not start with '.' >&2
    exit /b 1
)
if not "!_vn_name:..=!"=="!_vn_name!" (
    echo claude-profile: invalid profile name '!_vn_name!': must not contain '..' >&2
    exit /b 1
)
if not "!_vn_name:/=!"=="!_vn_name!" (
    echo claude-profile: invalid profile name '!_vn_name!': must not contain '/' >&2
    exit /b 1
)
if not "!_vn_name:\=!"=="!_vn_name!" (
    echo claude-profile: invalid profile name '!_vn_name!': must not contain '\' >&2
    exit /b 1
)

:: Check only valid characters (letters, digits, hyphens, underscores)
call :chars_ok _vn_name "%_CP_NAME_CHARS%"
if errorlevel 1 (
    echo claude-profile: invalid profile name '!_vn_name!': use only letters, digits, hyphens, underscores >&2
    exit /b 1
)

:: 'skills' is the skill pool directory inside the data dir
if /i "!_vn_name!"=="skills" (
    echo claude-profile: profile name 'skills' is reserved for the skill pool >&2
    exit /b 1
)

goto :eof

:: chars_ok <var-name> <allowed-chars> -> errorlevel 0 when the variable is
:: non-empty and uses only <allowed-chars>. Never pipe or echo untrusted text
:: to test it: `echo !x!| findstr` re-parses the left side in a child cmd,
:: so a value like "a&calc" (e.g. from a cloned repo's .claude-profile)
:: would run calc, and `echo on`/`echo off` toggle echo instead of printing.
:: for /f with the allowed set as delimiters yields a token only when some
:: other character is present. The value is prefixed with an allowed
:: character so it can never start with for /f's ';' comment marker, and
:: ';' itself is checked separately because it would end the line.
:chars_ok
setlocal enabledelayedexpansion
set "_co_v=!%~1!"
set "_co_a=%~2"
if not defined _co_v exit /b 1
if not "!_co_v:;=!"=="!_co_v!" exit /b 1
for /f "delims=%~2" %%c in ("!_co_a:~0,1!!_co_v!") do exit /b 1
exit /b 0

:: is_semver <var-name> -> errorlevel 0 when the value is exactly N.N.N.
:is_semver
setlocal enabledelayedexpansion
call :chars_ok %~1 "0123456789."
if errorlevel 1 exit /b 1
set "_sv=!%~1!"
if "!_sv:~0,1!"=="." exit /b 1
if "!_sv:~-1!"=="." exit /b 1
if not "!_sv:..=!"=="!_sv!" exit /b 1
:: Leading, trailing, and doubled dots are rejected above, so for /f sees
:: every part; exactly three means N.N.N. (A plain `for %%p in (!x!)` would
:: not work: delayed expansion happens after FOR splits its list.)
set "_sv_ok=0"
for /f "tokens=1-4 delims=." %%a in ("!_sv!") do (
    if not "%%c"=="" if "%%d"=="" set "_sv_ok=1"
)
if "!_sv_ok!"=="1" exit /b 0
exit /b 1

:: --- Skill pool helpers ---
::
:: A central pool at %DATA_DIR%\skills holds registered skills (directories
:: or junctions to skill source directories). Each profile may carry a
:: skills.conf manifest (one pool-skill name per line, # comments) naming
:: the subset it wants; no manifest means every pool skill. Sync
:: materializes the selection as junctions in <profile>\skills. Only
:: junctions pointing at the pool are ever created or removed -- hand-made
:: links, real directories, and files are left alone.

:: validate_skill_name -- expects the name in %_vs_name%, errorlevel 1 on failure
:validate_skill_name
if not defined _vs_name (
    echo claude-profile: skill name must not be empty >&2
    exit /b 1
)
call :chars_ok _vs_name "%_CP_NAME_CHARS%"
if errorlevel 1 (
    echo claude-profile: invalid skill name '!_vs_name!': use only letters, digits, hyphens, underscores >&2
    exit /b 1
)
goto :eof

:: get_link_target (dir in _gl_dir, entry name in _gl_name) -> sets _lt_target to the link
:: target shown by `dir /AL` (empty when the entry is not a link). Names are
:: validated (no spaces or brackets), so " name [" is an exact-entry match.
:get_link_target
set "_lt_target="
for /f "usebackq tokens=*" %%L in (`dir /AL "!_gl_dir!" 2^>nul ^| findstr /C:" !_gl_name! [" 2^>nul`) do (
    set "_lt_line=%%L"
    set "_lt_target=!_lt_line:*[=!"
    if "!_lt_target:~-1!"=="]" set "_lt_target=!_lt_target:~0,-1!"
)
goto :eof

:: read_manifest (path in _rm_file) -> sets _mf_list to a space-delimited list of the
:: valid skill names (with leading/trailing spaces for membership tests).
:: Blank lines and # comments are skipped; invalid names warn and are
:: skipped so one bad line never fails a whole sync.
:read_manifest
call :capture_cr
set "_mf_list= "
if not exist "!_rm_file!" goto :eof
for /f "usebackq eol=# tokens=* delims=	 " %%L in ("!_rm_file!") do (
    set "_mf_line=%%L"
    call :trim_manifest_line
    if defined _mf_line (
        call :chars_ok _mf_line "%_CP_NAME_CHARS%"
        if not errorlevel 1 (
            set "_mf_list=!_mf_list!!_mf_line! "
        ) else (
            echo claude-profile: skills.conf: ignoring invalid skill name '!_mf_line!' >&2
        )
    )
)
goto :eof

:: count_manifest -> sets _mf_count to the number of names in _mf_list.
:count_manifest
set "_mf_count=0"
for %%n in (!_mf_list!) do set /a _mf_count+=1
goto :eof

:trim_manifest_line
if not defined _mf_line goto :eof
if "!_mf_line:~-1!"==" "       (set "_mf_line=!_mf_line:~0,-1!" & goto :trim_manifest_line)
if "!_mf_line:~-1!"=="	"      (set "_mf_line=!_mf_line:~0,-1!" & goto :trim_manifest_line)
if "!_mf_line:~-1!"=="!_CP_CR!" (set "_mf_line=!_mf_line:~0,-1!" & goto :trim_manifest_line)
goto :eof

:: pool_skills -> sets _pl_list to a space-delimited list of every skill
:: registered in the pool (junctions enumerate like directories, dangling
:: ones included) and _pl_count to how many there are.
:pool_skills
set "_pl_list= "
set "_pl_count=0"
if not exist "!DATA_DIR!\skills\" goto :eof
for /d %%d in ("!DATA_DIR!\skills\*") do (
    set "_pl_list=!_pl_list!%%~nxd "
    set /a _pl_count+=1
)
goto :eof

:: desired_skills (profile dir in _ds_pdir) -> sets _ds_list to the space-delimited
:: desired skill set: the manifest names when skills.conf exists, every
:: pool skill otherwise.
:desired_skills
if exist "!_ds_pdir!\skills.conf" (
    set "_rm_file=!_ds_pdir!\skills.conf"
    call :read_manifest
    set "_ds_list=!_mf_list!"
) else (
    call :pool_skills
    set "_ds_list=!_pl_list!"
)
goto :eof

:: skills_profile -> sets _sp_name to the profile a skills command acts on:
:: %_sp_arg% if set (a variable, not a call argument, so 'call' never
:: re-parses the user's text), else the active profile
:: (CLAUDE_CONFIG_DIR under DATA_DIR), else the default. errorlevel 1 on failure.
:skills_profile
set "_sp_name="
if defined _sp_arg (
    set "_vn_name=!_sp_arg!"
    call :validate_name
    if errorlevel 1 exit /b 1
    set "_sp_name=!_sp_arg!"
    goto :skills_profile_check
)
if defined CLAUDE_CONFIG_DIR (
    for %%p in ("!CLAUDE_CONFIG_DIR!") do set "_sp_cand=%%~nxp"
    if /i "!CLAUDE_CONFIG_DIR!"=="!DATA_DIR!\!_sp_cand!" (
        set "_sp_name=!_sp_cand!"
        goto :skills_profile_check
    )
    echo claude-profile: active CLAUDE_CONFIG_DIR is not a managed profile; pass a profile name >&2
    exit /b 1
)
if not exist "!DEFAULT_FILE!" (
    echo claude-profile: no profile specified and no default profile set >&2
    exit /b 1
)
set /p _sp_name=<"!DEFAULT_FILE!"
if "!_sp_name!"=="" (
    echo claude-profile: no profile specified and no default profile set >&2
    exit /b 1
)
:skills_profile_check
if not exist "!DATA_DIR!\!_sp_name!\" (
    echo claude-profile: profile '!_sp_name!' does not exist >&2
    exit /b 1
)
exit /b 0

:: pool_guard -> errorlevel 1 when %DATA_DIR%\skills exists but looks like
:: a Claude Code profile (a profile named 'skills' created before that
:: name was reserved). Without this, pool operations would enumerate its
:: internals as skills and link them into every profile.
:pool_guard
if not exist "!DATA_DIR!\skills\" exit /b 0
if exist "!DATA_DIR!\skills\settings.json" goto :pool_guard_fail
if exist "!DATA_DIR!\skills\.credentials.json" goto :pool_guard_fail
exit /b 0
:pool_guard_fail
echo claude-profile: !DATA_DIR!\skills looks like a Claude Code profile, not a skill pool ^(the name 'skills' is now reserved^). Move that profile aside before using skill pools. >&2
exit /b 1

:: sync_profile <name> -> re-materializes managed skill junctions for the
:: profile from its manifest (or the whole pool when no manifest).
:sync_profile
call :pool_guard
if errorlevel 1 exit /b 1
set "_sy_pool=!DATA_DIR!\skills"
set "_sy_pdir=!DATA_DIR!\%~1"
set "_sy_sdir=!_sy_pdir!\skills"
:: A manifest that exists but can't be read must abort, not silently
:: become "select nothing" and strip the profile's managed links.
if exist "!_sy_pdir!\skills.conf" (
    type "!_sy_pdir!\skills.conf" >nul 2>&1
    if errorlevel 1 (
        echo claude-profile: cannot read !_sy_pdir!\skills.conf; not syncing >&2
        exit /b 1
    )
)
set "_ds_pdir=!_sy_pdir!"
call :desired_skills
if not exist "!_sy_sdir!\" mkdir "!_sy_sdir!" >nul 2>&1
if not exist "!_sy_sdir!\" (
    echo claude-profile: cannot create !_sy_sdir! >&2
    exit /b 1
)

:: Pass 1: drop managed junctions that are dangling or no longer desired.
for /f "usebackq delims=" %%e in (`dir /AL /B "!_sy_sdir!" 2^>nul`) do (
    set "_gl_dir=!_sy_sdir!"
    set "_gl_name=%%e"
    call :get_link_target
    if /i "!_lt_target!"=="!_sy_pool!\%%e" (
        set "_sy_keep=1"
        if "!_ds_list: %%e =!"=="!_ds_list!" set "_sy_keep=0"
        if not exist "!_sy_pool!\%%e\" set "_sy_keep=0"
        if "!_sy_keep!"=="0" (
            rmdir "!_sy_sdir!\%%e" >nul 2>&1
            if exist "!_sy_sdir!\%%e" echo claude-profile: could not remove !_sy_sdir!\%%e >&2
        )
    )
)

:: Pass 2: create junctions missing from the desired set.
for %%n in (!_ds_list!) do (
    if not exist "!_sy_pool!\%%n\" (
        echo claude-profile: skill '%%n' is not in the pool ^(or its source is gone^); skipping >&2
    ) else if exist "!_sy_sdir!\%%n" (
        set "_gl_dir=!_sy_sdir!"
        set "_gl_name=%%n"
        call :get_link_target
        if /i not "!_lt_target!"=="!_sy_pool!\%%n" (
            echo claude-profile: skill '%%n': unmanaged entry already at !_sy_sdir!\%%n; skipping >&2
        )
    ) else (
        mklink /J "!_sy_sdir!\%%n" "!_sy_pool!\%%n" >nul 2>&1
        if not exist "!_sy_sdir!\%%n" echo claude-profile: could not link skill '%%n' >&2
    )
)
exit /b 0

:: --- Directory-local profile (.claude-profile) ---
::
:: A directory may contain a `.claude-profile` file whose first non-empty,
:: non-comment line names a profile. cmd.exe has no cd hook and no way to
:: install a transparent `claude` wrapper, so unlike the sh and PowerShell
:: implementations this cannot switch on cd. Instead, a bare
:: `call claude-profile.cmd` resolves the nearest .claude-profile walking up
:: from the current directory and prefers it over the default profile.

:: Sets _fd_result to the nearest .claude-profile at or above %CD%, or leaves
:: it empty when none is found.
:find_dotfile
set "_fd_result="
set "_fd_dir=!CD!"
:find_dotfile_loop
if exist "!_fd_dir!\.claude-profile" (
    set "_fd_result=!_fd_dir!\.claude-profile"
    goto :eof
)
set "_fd_parent="
for %%p in ("!_fd_dir!\..") do set "_fd_parent=%%~fp"
if not defined _fd_parent goto :eof
if /i "!_fd_parent!"=="!_fd_dir!" goto :eof
set "_fd_dir=!_fd_parent!"
goto :find_dotfile_loop

:: Captures a literal CR into _CP_CR. `for /f` leaves the CR attached to each
:: token when reading a CRLF file, which would otherwise make an otherwise
:: valid profile name fail validation. Resolved lazily (only :read_dotfile
:: needs it) so the common command paths don't pay for the copy.
:capture_cr
if defined _CP_CR goto :eof
for /f %%a in ('copy /Z "!_CP_SELF!" nul') do set "_CP_CR=%%a"
goto :eof

:: read_dotfile (path in _rd_file) -> sets _rd_name to the first non-empty, non-comment
:: line, with surrounding whitespace and any trailing CR stripped.
:read_dotfile
call :capture_cr
set "_rd_name="
for /f "usebackq eol=# tokens=* delims=	 " %%L in ("!_rd_file!") do (
    if not defined _rd_name set "_rd_name=%%L"
)
if not defined _rd_name goto :eof
:read_dotfile_trim
if not defined _rd_name goto :eof
if "!_rd_name:~-1!"==" "       (set "_rd_name=!_rd_name:~0,-1!" & goto :read_dotfile_trim)
if "!_rd_name:~-1!"=="	"      (set "_rd_name=!_rd_name:~0,-1!" & goto :read_dotfile_trim)
if "!_rd_name:~-1!"=="!_CP_CR!" (set "_rd_name=!_rd_name:~0,-1!" & goto :read_dotfile_trim)
goto :eof

:: Resolves the directory-local profile into _dl_name / _dl_file, or leaves
:: _dl_name empty. Reports (to stderr) a dotfile that names something
:: unusable, so a typo isn't silently ignored.
:resolve_dotfile_profile
set "_dl_name="
set "_dl_file="
call :find_dotfile
if not defined _fd_result goto :eof
set "_dl_file=!_fd_result!"
set "_rd_file=!_dl_file!"
call :read_dotfile
if not defined _rd_name (
    echo claude-profile: ignoring !_dl_file!: no profile name in file >&2
    goto :eof
)
set "_vn_name=!_rd_name!"
call :validate_name >nul 2>&1
if errorlevel 1 (
    echo claude-profile: ignoring !_dl_file!: invalid profile name '!_rd_name!' >&2
    goto :eof
)
if not exist "!DATA_DIR!\!_rd_name!\" (
    echo claude-profile: ignoring !_dl_file!: profile '!_rd_name!' does not exist >&2
    goto :eof
)
set "_dl_name=!_rd_name!"
goto :eof

:: --- Commands ---

:cmd_local
if "!_a1!"=="" goto :cmd_local_show
if /i "!_a1!"=="--remove" goto :cmd_local_remove
if /i "!_a1!"=="--clear"  goto :cmd_local_remove
set "_first=!_a1!"
if "!_first:~0,1!"=="-" (
    echo claude-profile: unknown option '!_a1!' >&2
    exit /b 1
)
if not "!_a2!"=="" (
    echo claude-profile: unexpected argument after profile name: '!_a2!' >&2
    exit /b 1
)
set "_vn_name=!_a1!"
call :validate_name
if errorlevel 1 exit /b 1
if not exist "!DATA_DIR!\!_a1!\" (
    echo claude-profile: profile '!_a1!' does not exist. Create it with: claude-profile create !_a1! >&2
    exit /b 1
)
>"!CD!\.claude-profile" echo(!_a1!
if not exist "!CD!\.claude-profile" (
    echo claude-profile: could not write !CD!\.claude-profile >&2
    exit /b 1
)
echo Wrote !CD!\.claude-profile ^(profile: !_a1!^)
echo Run 'call claude-profile.cmd' here to activate it.
exit /b 0

:cmd_local_show
call :resolve_dotfile_profile
if not defined _dl_file (
    echo claude-profile: no .claude-profile found in this directory or any parent >&2
    exit /b 1
)
echo !_dl_file!
if defined _dl_name (
    echo Profile: !_dl_name!
) else (
    exit /b 1
)
exit /b 0

:cmd_local_remove
if not exist "!CD!\.claude-profile" (
    echo claude-profile: no .claude-profile in the current directory >&2
    exit /b 1
)
del /f /q "!CD!\.claude-profile" >nul 2>&1
if exist "!CD!\.claude-profile" (
    echo claude-profile: could not remove !CD!\.claude-profile >&2
    exit /b 1
)
echo Removed !CD!\.claude-profile
exit /b 0

:cmd_create
set "_cc_init=0"
set "_cc_name="
set "_cc_i=0"
:cmd_create_args
set /a _cc_i+=1
set "_cc_arg="
for %%i in (!_cc_i!) do set "_cc_arg=!_cp_arg%%i!"
if not defined _cc_arg goto :cmd_create_parsed
if "!_cc_arg!"=="--init" (
    set "_cc_init=1"
    goto :cmd_create_args
)
if "!_cc_arg:~0,1!"=="-" (
    echo claude-profile: unknown option '!_cc_arg!' >&2
    exit /b 1
)
if defined _cc_name (
    echo claude-profile: unexpected argument '!_cc_arg!' >&2
    exit /b 1
)
set "_cc_name=!_cc_arg!"
goto :cmd_create_args

:cmd_create_parsed
if not defined _cc_name (
    echo claude-profile: usage: claude-profile create [--init] ^<name^> >&2
    exit /b 1
)
set "_vn_name=!_cc_name!"
call :validate_name
if errorlevel 1 exit /b 1

set "_cc_dir=!DATA_DIR!\!_cc_name!"
if exist "!_cc_dir!\" (
    echo claude-profile: profile '!_cc_name!' already exists >&2
    exit /b 1
)
mkdir "!_cc_dir!"
echo Created profile: !_cc_name!
echo Config directory: !_cc_dir!
:: A new profile has no manifest, so this links every pool skill (the
:: backward-compatible "all" default). No pool: no-op.
set "_sk_pool=!DATA_DIR!\skills"
if exist "!DATA_DIR!\skills\" call :sync_profile "!_cc_name!"
if "!_cc_init!"=="0" exit /b 0
set "_cc_settings=!_cc_dir!\settings.json"
set "_ws_path=!_cc_settings!"
call :write_skeleton
echo Config skeleton written to: !_cc_settings!
echo Tip: remove "ANTHROPIC_BASE_URL" if using the default Anthropic endpoint.
:: Only an explicitly configured editor opens here; the notepad fallback is
:: reserved for 'edit'.
if defined VISUAL goto :cmd_create_edit
if defined EDITOR goto :cmd_create_edit
exit /b 0

:cmd_create_edit
set "_oe_path=!_cc_settings!"
call :open_editor
exit /b 0

:: --- Settings helpers (create --init, show, edit) ---

:: write_skeleton (path in _ws_path) -- writes the settings.json skeleton shared with the
:: sh, fish, and PowerShell versions (CRLF here, otherwise identical).
:write_skeleton
> "!_ws_path!" (
echo {
echo   "env": {
echo     "ANTHROPIC_API_KEY": "YOUR_API_KEY_HERE",
echo     "ANTHROPIC_BASE_URL": "https://YOUR_ENDPOINT_HERE",
echo     "CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS": "0"
echo   },
echo   "model": "claude-sonnet-4-6",
echo   "advisorModel": "claude-opus-4-8",
echo   "fallbackModel": ["claude-haiku-4-5"],
echo   "effortLevel": "high",
echo   "alwaysThinkingEnabled": false,
echo   "permissions": {
echo     "allow": [],
echo     "deny": []
echo   },
echo   "autoMemoryEnabled": true,
echo   "autoCompactEnabled": true,
echo   "fileCheckpointingEnabled": true,
echo   "cleanupPeriodDays": 30,
echo   "language": "english",
echo   "editorMode": "normal",
echo   "preferredNotifChannel": "auto"
echo }
)
exit /b 0

:: open_editor (path in _oe_path) -- %VISUAL%, else %EDITOR%, else notepad.
:open_editor
set "_oe_cmd=notepad.exe"
if defined EDITOR set "_oe_cmd=!EDITOR!"
if defined VISUAL set "_oe_cmd=!VISUAL!"
call :resolve_program _oe_cmd
if errorlevel 1 (
    echo claude-profile: editor '!_oe_cmd!' not found in PATH; settings file is at: !_oe_path! >&2
    exit /b 1
)
setlocal
set "NoDefaultCurrentDirectoryInExePath=!_CP_CALLER_NODEF!"
for %%X in ("!_rx_bin!") do set "_oe_ext=%%~xX"
if /i "!_oe_ext!"==".cmd" goto :open_editor_batch
if /i "!_oe_ext!"==".bat" goto :open_editor_batch
"!_rx_bin!" "!_oe_path!"
endlocal & exit /b %errorlevel%
:open_editor_batch
:: A batch editor (code.cmd) runs in a child cmd so that it returns here.
:: 'call' would do that too, but it doubles every caret in the path.
"!SystemRoot!\System32\cmd.exe" /d /c ""!_rx_bin!" "!_oe_path!""
endlocal & exit /b %errorlevel%

:: resolve_program <var-name> -> sets _rx_bin to the full path of the program
:: named by the variable, searching PATH only (never the current directory).
:: A value containing \ / or : is a path and is used as given. Extensions are
:: tried before the bare name so 'code' finds code.cmd, not the sh script.
:resolve_program
set "_rx_bin="
set "_rx_v=!%~1!"
if not "!_rx_v:\=!"=="!_rx_v!" goto :resolve_program_path
if not "!_rx_v:/=!"=="!_rx_v!" goto :resolve_program_path
if not "!_rx_v::=!"=="!_rx_v!" goto :resolve_program_path
set "_pl_name=!_rx_v!"
call :path_lookup
set "_rx_bin=!_pl_bin!"
if defined _rx_bin exit /b 0
exit /b 1
:resolve_program_path
set "_rx_bin=!_rx_v!"
exit /b 0

:: path_lookup -- sets _pl_bin to what typing the bare name _pl_name would
:: run, or clears it: PATH directories in order (never the current
:: directory), and in each one the extensions in default PATHEXT order. A
:: name that already has one of those extensions is tried as-is first. Only
:: .com/.exe/.bat/.cmd count, never an extensionless file. PATH is split in
:: this process: reading a child's output (where.exe) would pass the
:: directories through the OEM code page and lose non-ASCII characters.
:path_lookup
set "_pl_bin="
if not defined _pl_name exit /b 1
set "_pl_q=!_pl_name:"=!"
if not "!_pl_q!"=="!_pl_name!" exit /b 1
for /f "tokens=1 delims=*?" %%X in ("x!_pl_name!x") do if not "%%X"=="x!_pl_name!x" exit /b 1
if not defined PATH exit /b 1
set "_pl_rest=!PATH:"=!"
:path_lookup_next
if not defined _pl_rest exit /b 1
set "_pl_dir="
for /f "tokens=1* eol=* delims=;" %%A in ("!_pl_rest!") do (
    set "_pl_dir=%%A"
    set "_pl_rest=%%B"
)
if not defined _pl_dir exit /b 1
if "!_pl_dir:~-1!"=="\" set "_pl_dir=!_pl_dir:~0,-1!"
for %%E in ("" .com .exe .bat .cmd) do (
    if not defined _pl_bin if exist "!_pl_dir!\!_pl_name!%%~E" if not exist "!_pl_dir!\!_pl_name!%%~E\" (
        for %%Y in ("!_pl_dir!\!_pl_name!%%~E") do (
            for %%Z in (.com .exe .bat .cmd) do if /i "%%~xY"=="%%Z" set "_pl_bin=%%~fY"
        )
    )
)
if defined _pl_bin exit /b 0
goto :path_lookup_next

:cmd_rename
set "_rn_old=!_a1!"
set "_rn_new=!_a2!"
if not defined _rn_old goto :cmd_rename_usage
if not defined _rn_new goto :cmd_rename_usage
if not "!_a3!"=="" (
    echo claude-profile: unexpected argument: '!_a3!' >&2
    exit /b 1
)
set "_vn_name=!_rn_old!"
call :validate_name
if errorlevel 1 exit /b 1
set "_vn_name=!_rn_new!"
call :validate_name
if errorlevel 1 exit /b 1
set "_rn_old_dir=!DATA_DIR!\!_rn_old!"
set "_rn_new_dir=!DATA_DIR!\!_rn_new!"
if not exist "!_rn_old_dir!\" (
    echo claude-profile: profile '!_rn_old!' does not exist >&2
    exit /b 1
)
:: Windows names are case-insensitive: 'rename work Work' targets the same
:: directory, so it is a case change, not a collision. move refuses a
:: case-only rename, so go through a temporary name.
set "_rn_caseonly=0"
if /i "!_rn_old!"=="!_rn_new!" if not "!_rn_old!"=="!_rn_new!" set "_rn_caseonly=1"
if "!_rn_caseonly!"=="0" if exist "!_rn_new_dir!" (
    echo claude-profile: profile '!_rn_new!' already exists >&2
    exit /b 1
)
:: The temporary name must not exist: move would put the profile INSIDE an
:: existing directory of that name.
set "_rn_tmp_dir="
set "_rn_try=0"
if "!_rn_caseonly!"=="0" goto :cmd_rename_tmp_done
:cmd_rename_tmp_pick
set /a _rn_try+=1
if !_rn_try! gtr 100 goto :cmd_rename_failed
set "_rn_tmp_dir=!DATA_DIR!\.rename-!RANDOM!-!_rn_try!"
if exist "!_rn_tmp_dir!" goto :cmd_rename_tmp_pick
:cmd_rename_tmp_done
if "!_rn_caseonly!"=="1" (
    move "!_rn_old_dir!" "!_rn_tmp_dir!" >nul 2>&1
    if errorlevel 1 goto :cmd_rename_failed
    move "!_rn_tmp_dir!" "!_rn_new_dir!" >nul 2>&1
    if errorlevel 1 (
        rem Put it back rather than strand it under the temporary name.
        move "!_rn_tmp_dir!" "!_rn_old_dir!" >nul 2>&1
        if errorlevel 1 goto :cmd_rename_stranded
        goto :cmd_rename_failed
    )
) else (
    move "!_rn_old_dir!" "!_rn_new_dir!" >nul 2>&1
    if errorlevel 1 goto :cmd_rename_failed
)
:: `if exist` is case-insensitive, so confirm the exact new name is listed.
set "_rn_ok=0"
for /f "delims=" %%d in ('dir /b /ad "!DATA_DIR!" 2^>nul') do (
    if "%%d"=="!_rn_new!" set "_rn_ok=1"
)
if "!_rn_ok!"=="0" goto :cmd_rename_failed
echo Renamed profile: !_rn_old! -^> !_rn_new!
:: Follow the rename through the default and active pointers.
set "_rn_cur="
if exist "!DEFAULT_FILE!" set /p _rn_cur=<"!DEFAULT_FILE!"
if /i "!_rn_cur!"=="!_rn_old!" (
    <nul set /p "=!_rn_new!" >"!DEFAULT_FILE!"
    echo Updated default profile to: !_rn_new!
)
if not defined CLAUDE_CONFIG_DIR exit /b 0
if /i not "!CLAUDE_CONFIG_DIR!"=="!_rn_old_dir!" exit /b 0
echo Updated active profile to: !_rn_new!
:: Reaches the caller's session only when invoked with 'call', as with 'use'.
endlocal & set "CLAUDE_CONFIG_DIR=%_rn_new_dir%"
exit /b 0


:cmd_rename_stranded
echo claude-profile: could not rename profile '!_rn_old!', and could not move it back: its data is now at !_rn_tmp_dir! -- rename that folder to '!_rn_old!' by hand >&2
exit /b 1
:cmd_rename_failed
echo claude-profile: could not rename profile '!_rn_old!' >&2
exit /b 1

:cmd_rename_usage
echo claude-profile: usage: claude-profile rename ^<old^> ^<new^> >&2
exit /b 1

:cmd_clone
set "_cn_src=!_a1!"
set "_cn_dst=!_a2!"
if not defined _cn_src goto :cmd_clone_usage
if not defined _cn_dst goto :cmd_clone_usage
if not "!_a3!"=="" (
    echo claude-profile: unexpected argument: '!_a3!' >&2
    exit /b 1
)
set "_vn_name=!_cn_src!"
call :validate_name
if errorlevel 1 exit /b 1
set "_vn_name=!_cn_dst!"
call :validate_name
if errorlevel 1 exit /b 1
set "_cn_src_dir=!DATA_DIR!\!_cn_src!"
set "_cn_dst_dir=!DATA_DIR!\!_cn_dst!"
if not exist "!_cn_src_dir!\" (
    echo claude-profile: profile '!_cn_src!' does not exist >&2
    exit /b 1
)
if exist "!_cn_dst_dir!" (
    echo claude-profile: profile '!_cn_dst!' already exists >&2
    exit /b 1
)
:: /SJ and /SL copy junctions and symlinks as links rather than duplicating
:: their targets, so managed skill links stay managed and a hand-made link
:: to a large repo is not copied in full. Exit codes 8+ mean failure.
robocopy "!_cn_src_dir!" "!_cn_dst_dir!" /E /SJ /SL /R:0 /W:0 /NFL /NDL /NJH /NJS /NP >nul 2>&1
if errorlevel 8 (
    rem Drop the partial copy. rmdir /s removes links without following
    rem them, so skill sources are never touched.
    rmdir /s /q "!_cn_dst_dir!" >nul 2>&1
    echo claude-profile: could not clone profile '!_cn_src!' ^(copying a symbolic link needs Developer Mode or administrator rights^) >&2
    exit /b 1
)
echo Cloned profile: !_cn_src! -^> !_cn_dst!
echo Config directory: !_cn_dst_dir!
exit /b 0

:cmd_clone_usage
echo claude-profile: usage: claude-profile clone ^<source^> ^<dest^> >&2
exit /b 1

:cmd_exec
if not defined _a1 (
    echo claude-profile: usage: claude-profile exec ^<name^> [--] [claude args...] >&2
    exit /b 1
)
set "_vn_name=!_a1!"
call :validate_name
if errorlevel 1 exit /b 1
set "_ex_dir=!DATA_DIR!\!_a1!"
if not exist "!_ex_dir!\" (
    echo claude-profile: profile '!_a1!' does not exist. Create it with: claude-profile create !_a1! >&2
    exit /b 1
)
:: Forward the original argument text rather than re-assembling it: %* is
:: captured again here WITHOUT a parse pass (as at the top, but read with
:: for /f, which takes far longer lines than set /p), and split_args
:: returns the raw text after the command word and profile name, quotes
:: and all, so '^', '&', '!' and quoted arguments arrive as typed.
call :make_tempdir
if errorlevel 1 exit /b 1
set "_ex_tmpdir=!_mt_dir!"
call :utf8_on
setlocal disabledelayedexpansion
:: The REM must run inside a FOR body for echo on to print it, but FOR
:: substitution also runs over the expanded %*, so an argument like "%a"
:: would become the loop value. The variable is '#' and its value is
:: literally percent-hash, so substitution leaves that text unchanged; only
:: the never-typed tilde-modifier form of it changes. (No percent signs in
:: these comments: cmd expands them even on :: lines.)
setlocal
(
    set "prompt=$_"
    echo on
    for %%# in (%%#) do rem * #%*#
    @echo off
) > "%_ex_tmpdir%\args.txt"
endlocal
set "_ex_all="
if exist "%_ex_tmpdir%\args.txt" for /f "usebackq delims=" %%L in ("%_ex_tmpdir%\args.txt") do set "_ex_all=%%L"
call :utf8_off
rmdir /s /q "%_ex_tmpdir%" >nul 2>&1
if not defined _ex_all (
    echo claude-profile: could not read the exec arguments >&2
    exit /b 1
)
setlocal enabledelayedexpansion
set "_sc_s=!_ex_all!"
call :strip_capture
set "_sa_in=!_sc_s!"
call :split_args
set "_ex_rest=!_sa_s!"
:: Drop an optional -- separator.
:cmd_exec_trim
if "!_ex_rest:~0,1!"==" " (
    set "_ex_rest=!_ex_rest:~1!"
    goto :cmd_exec_trim
)
if "!_ex_rest!"=="--" set "_ex_rest="
if "!_ex_rest:~0,3!"=="-- " set "_ex_rest=!_ex_rest:~3!"
if defined _ex_rest set "_ex_rest= !_ex_rest!"
:: Resolve claude from PATH only (see NoDefaultCurrentDirectoryInExePath at
:: the top): a claude.bat planted in a cloned repo must never run with this
:: profile's CLAUDE_CONFIG_DIR (and its credentials).
set "_ex_bin="
set "_pl_name=claude"
call :path_lookup
set "_ex_bin=!_pl_bin!"
if not defined _ex_bin (
    echo claude-profile: 'claude' binary not found in PATH >&2
    exit /b 1
)
:: CLAUDE_CONFIG_DIR is set inside this script's setlocal, so the caller's
:: session is left untouched even when invoked with 'call'.
set "CLAUDE_CONFIG_DIR=!_ex_dir!"
set "NoDefaultCurrentDirectoryInExePath=!_CP_CALLER_NODEF!"
:: Launch with the args in a FOR variable: it is substituted after cmd's
:: special-character pass, so the text reaches claude exactly as the caller's
:: shell handed it over, with no second parse ('^&' stays literal). Delayed
:: expansion is switched off inside the loop body first, so '!' survives and
:: a claude.cmd shim (npm install) does not inherit it. No 'call': it would
:: re-expand '%'. A shim therefore replaces this script, which only ends
:: it. The exit code is passed explicitly: a bare 'exit /b' leaves the
:: errorlevel, but 'cmd /c claude-profile.cmd ...' reports 0. Nothing may follow
:: the launch inside the FOR block: after a chained shim ends, the rest of
:: the block runs in the CALLER's context, where 'exit /b' would end the
:: caller's own script.
if defined _ex_rest goto :cmd_exec_launch_args
setlocal disabledelayedexpansion
"%_ex_bin%"
exit /b %errorlevel%
:cmd_exec_launch_args
for /f "delims=" %%R in ("!_ex_rest!") do (
    setlocal disabledelayedexpansion
    "%_ex_bin%"%%R
)
exit /b %errorlevel%

:cmd_show
set "_sh_verb=show"
goto :cmd_show_resolve

:cmd_edit
set "_sh_verb=edit"

:cmd_show_resolve
set "_sh_name=!_a1!"
if not defined _sh_name if exist "!DEFAULT_FILE!" set /p _sh_name=<"!DEFAULT_FILE!"
if not defined _sh_name (
    echo claude-profile: usage: claude-profile !_sh_verb! ^<name^> ^(no default profile set^) >&2
    exit /b 1
)
set "_vn_name=!_sh_name!"
call :validate_name
if errorlevel 1 exit /b 1
set "_sh_dir=!DATA_DIR!\!_sh_name!"
if not exist "!_sh_dir!\" (
    echo claude-profile: profile '!_sh_name!' does not exist. Create it with: claude-profile create !_sh_name! >&2
    exit /b 1
)
set "_sh_settings=!_sh_dir!\settings.json"
if "!_sh_verb!"=="edit" goto :cmd_edit_open
if not exist "!_sh_settings!" (
    echo claude-profile: profile '!_sh_name!' has no settings.json. Create one with: claude-profile create --init !_sh_name! >&2
    exit /b 1
)
type "!_sh_settings!"
exit /b 0

:cmd_edit_open
if not exist "!_sh_settings!" (
    set "_ws_path=!_sh_settings!"
    call :write_skeleton
    echo Created config skeleton: !_sh_settings!
)
set "_oe_path=!_sh_settings!"
call :open_editor
exit /b !errorlevel!

:cmd_list
if not exist "!DATA_DIR!\" (
    echo No profiles found. Create one with: claude-profile create ^<name^>
    exit /b 0
)

set "_cl_default="
if exist "!DEFAULT_FILE!" (
    set /p _cl_default=<"!DEFAULT_FILE!"
)

:: Active profile = CLAUDE_CONFIG_DIR when it is a direct child of DATA_DIR
:: (case-insensitive, as Windows paths are).
set "_cl_active="
if defined CLAUDE_CONFIG_DIR (
    for %%a in ("!CLAUDE_CONFIG_DIR!") do (
        if /i "%%~dpa"=="!DATA_DIR!\" set "_cl_active=%%~nxa"
    )
)

call :pool_skills
set "_cl_found=0"
for /d %%d in ("!DATA_DIR!\*") do (
    if /i not "%%~nxd"=="skills" (
        set "_cl_found=1"
        set "_cl_name=%%~nxd"
        set "_cl_note="
        if exist "%%d\skills.conf" (
            set "_rm_file=%%d\skills.conf"
            call :read_manifest
            call :count_manifest
            set "_cl_note= [skills: !_mf_count!/!_pl_count!]"
        )
        set "_cl_isdef=0"
        set "_cl_isact=0"
        if "!_cl_name!"=="!_cl_default!" set "_cl_isdef=1"
        if /i "!_cl_name!"=="!_cl_active!" set "_cl_isact=1"
        if "!_cl_isdef!!_cl_isact!"=="11" echo ^>* !_cl_name! ^(default, active^)!_cl_note!
        if "!_cl_isdef!!_cl_isact!"=="10" echo  * !_cl_name! ^(default^)!_cl_note!
        if "!_cl_isdef!!_cl_isact!"=="01" echo ^>  !_cl_name! ^(active^)!_cl_note!
        if "!_cl_isdef!!_cl_isact!"=="00" echo(   !_cl_name!!_cl_note!
    )
)

if "!_cl_found!"=="0" (
    echo No profiles found. Create one with: claude-profile create ^<name^>
)
exit /b 0

:cmd_default
if "!_a1!"=="" (
    if exist "!DEFAULT_FILE!" (
        type "!DEFAULT_FILE!"
        echo.
        exit /b 0
    ) else (
        echo claude-profile: no default profile set. Set one with: claude-profile default ^<name^> >&2
        exit /b 1
    )
)

set "_vn_name=!_a1!"
call :validate_name
if errorlevel 1 exit /b 1

set "_cd_dir=!DATA_DIR!\!_a1!"
if not exist "%_cd_dir%\" (
    echo claude-profile: profile '!_a1!' does not exist. Create it with: claude-profile create !_a1! >&2
    exit /b 1
)
if not exist "!DATA_DIR!\" mkdir "!DATA_DIR!"
:: Write profile name without trailing newline (cmd echo always adds one, but set /p reads the first line)
<nul set /p "=!_a1!" >"!DEFAULT_FILE!"
echo Default profile set to: !_a1!
exit /b 0

:cmd_version
set "_cv_installed=unknown"
if exist "!_CP_VERSION_FILE!" set /p _cv_installed=<"!_CP_VERSION_FILE!"
if "!_cv_installed!"=="" set "_cv_installed=unknown"
echo !_cv_installed!
exit /b 0

:verify_checksum
:: verify_checksum (file in _vc_file, sums file in _vc_sums) -> errorlevel 0
:: on match, 1 otherwise. Paths are passed in variables, never as call
:: arguments: 'call' doubles carets and re-expands percent signs in them.
for %%F in ("!_vc_file!") do set "_vc_name=%%~nxF"
set "_vc_actual="
for /f "skip=1 tokens=* delims=" %%h in ('certutil -hashfile "!_vc_file!" SHA256 2^>nul') do (
    if not defined _vc_actual (
        set "_vc_line=%%h"
        call :chars_ok _vc_line "0123456789abcdefABCDEF"
        if not errorlevel 1 set "_vc_actual=%%h"
    )
)
:: SHA256SUMS lines are "<hash>  <name>" (or "<hash> *<name>"). Match the
:: name field exactly; FOR variables are never re-parsed as commands.
set "_vc_expected="
for /f "usebackq tokens=1,2" %%h in ("!_vc_sums!") do (
    set "_vc_entry=%%i"
    if "!_vc_entry:~0,1!"=="*" set "_vc_entry=!_vc_entry:~1!"
    if /i "!_vc_entry!"=="!_vc_name!" set "_vc_expected=%%h"
)
if not defined _vc_expected exit /b 1
if not defined _vc_actual exit /b 1
if /i "!_vc_expected!"=="!_vc_actual!" (exit /b 0) else (exit /b 1)

:cmd_update
set "_cu_force=0"
if /i "!_a1!"=="--force" set "_cu_force=1"

where curl >nul 2>&1
if errorlevel 1 (
    echo claude-profile: update requires curl >&2
    exit /b 1
)

set "_cu_resp=!TEMP!\cp-update-release-%RANDOM%.json"
curl -fsSL --connect-timeout 10 --max-time 30 -o "!_cu_resp!" "!_CP_REPO_API!/releases/latest" >nul 2>&1
if not exist "!_cu_resp!" (
    echo claude-profile: update failed: could not reach GitHub >&2
    exit /b 1
)
set "_cu_tagline="
for /f "usebackq delims=" %%T in (`findstr /R "\"tag_name\"" "!_cu_resp!"`) do set "_cu_tagline=%%T"
del /f /q "!_cu_resp!" >nul 2>&1
if not defined _cu_tagline (
    echo claude-profile: update failed: could not determine latest version >&2
    exit /b 1
)
call :extract_tag_version "!_cu_tagline!"
if not defined _cp_tag_version (
    echo claude-profile: update failed: could not determine latest version >&2
    exit /b 1
)
set "_cu_latest=!_cp_tag_version!"
set "_cu_tag=v!_cu_latest!"

set "_cu_installed=unknown"
if exist "!_CP_VERSION_FILE!" set /p _cu_installed=<"!_CP_VERSION_FILE!"
if "!_cu_installed!"=="" set "_cu_installed=unknown"
:: Proactive fix (learned from Task 7's cp_update_check fix, commit 0d89002):
:: validate the locally-installed VERSION file's content is a real X.Y.Z
:: triplet before feeding it into version_lt, since a truncated/hand-edited
:: file would otherwise silently mis-compare (version_lt's undefined-segment
:: bug, also fixed in Task 7) instead of honestly falling back to "unknown".
if not "!_cu_installed!"=="unknown" (
    call :is_semver _cu_installed
    if errorlevel 1 set "_cu_installed=unknown"
)

if "!_cu_force!"=="0" if not "!_cu_installed!"=="unknown" (
    call :version_lt "!_cu_installed!" "!_cu_latest!"
    if errorlevel 1 (
        echo claude-profile: already up to date ^(v!_cu_installed!^); latest is v!_cu_latest! >&2
        exit /b 1
    )
)

:: Proactive fix (learned from Task 8/9's same-filesystem-tmpdir fix):
:: create the install directory FIRST, then create the temp directory
:: INSIDE it (not under %TEMP%), so the later `move` calls are guaranteed
:: same-volume, atomic renames rather than a possible cross-volume
:: copy+delete.
if not exist "!_CP_INSTALL_DIR!" mkdir "!_CP_INSTALL_DIR!" >nul 2>&1
set "_cu_tmpdir=!_CP_INSTALL_DIR!\.update-%RANDOM%"
mkdir "!_cu_tmpdir!" >nul 2>&1
if not exist "!_cu_tmpdir!\" (
    echo claude-profile: update failed: could not create temp directory >&2
    exit /b 1
)

set "_cu_asset_base=!_CP_ASSET_BASE!/!_cu_tag!"
curl -fsSL --connect-timeout 10 --max-time 30 -o "!_cu_tmpdir!\SHA256SUMS" "!_cu_asset_base!/SHA256SUMS" >nul 2>&1
curl -fsSL --connect-timeout 10 --max-time 30 -o "!_cu_tmpdir!\VERSION" "!_cu_asset_base!/VERSION" >nul 2>&1
curl -fsSL --connect-timeout 10 --max-time 60 -o "!_cu_tmpdir!\claude-profile.cmd" "!_cu_asset_base!/claude-profile.cmd" >nul 2>&1

if not exist "!_cu_tmpdir!\SHA256SUMS" (
    echo claude-profile: update failed: could not download checksums >&2
    goto :update_fail_cleanup
)
if not exist "!_cu_tmpdir!\VERSION" (
    echo claude-profile: update failed: could not download VERSION >&2
    goto :update_fail_cleanup
)
if not exist "!_cu_tmpdir!\claude-profile.cmd" (
    echo claude-profile: update failed: could not download claude-profile.cmd >&2
    goto :update_fail_cleanup
)

set "_vc_file=!_cu_tmpdir!\VERSION"
set "_vc_sums=!_cu_tmpdir!\SHA256SUMS"
call :verify_checksum
if errorlevel 1 (
    echo claude-profile: update failed: VERSION checksum mismatch >&2
    goto :update_fail_cleanup
)
set "_vc_file=!_cu_tmpdir!\claude-profile.cmd"
set "_vc_sums=!_cu_tmpdir!\SHA256SUMS"
call :verify_checksum
if errorlevel 1 (
    echo claude-profile: update failed: claude-profile.cmd checksum mismatch >&2
    goto :update_fail_cleanup
)

set "_cu_downloaded_version="
set /p _cu_downloaded_version=<"!_cu_tmpdir!\VERSION"
if not "!_cu_downloaded_version!"=="!_cu_latest!" (
    echo claude-profile: update failed: downloaded VERSION ^(!_cu_downloaded_version!^) does not match release tag ^(!_cu_latest!^) >&2
    goto :update_fail_cleanup
)

:: Proactive fix (learned from Task 8's unchecked-second-mv fix, commit
:: 8cf1fca): both moves are now checked; a failure on either one cleans
:: up and reports an error rather than silently reporting success.
set "_cu_installed_display=v!_cu_installed!"
if "!_cu_installed!"=="unknown" set "_cu_installed_display=unknown"
:: Everything from replacing this very file onward runs as ONE parenthesized
:: block: cmd.exe parses a block fully before running it, but otherwise
:: re-reads the batch file by byte offset after every line, so the lines
:: after the move would be read from the new file at a stale offset.
(
    move /y "!_cu_tmpdir!\claude-profile.cmd" "!_CP_INSTALL_DIR!\claude-profile.cmd" >nul 2>&1
    if errorlevel 1 (
        echo claude-profile: update failed: could not replace claude-profile.cmd >&2
        goto :update_fail_cleanup
    )
    move /y "!_cu_tmpdir!\VERSION" "!_CP_VERSION_FILE!" >nul 2>&1
    if errorlevel 1 (
        echo claude-profile: update failed: could not replace VERSION >&2
        rd /s /q "!_cu_tmpdir!" >nul 2>&1
        exit /b 1
    )
    rd /s /q "!_cu_tmpdir!" >nul 2>&1
    echo Updating claude-profile.cmd: !_cu_installed_display! -^> v!_cu_latest!
    echo Done. Open a new cmd window ^(or re-run 'call claude-profile.cmd'^) to use the new version.
    exit /b 0
)

:update_fail_cleanup
if exist "!_cu_tmpdir!" rd /s /q "!_cu_tmpdir!" >nul 2>&1
exit /b 1

:cmd_which
:: Resolve profile dir for optional name argument
set "_rp_name=!_a1!"
if not "!_rp_name!"=="" (
    set "_vn_name=!_rp_name!"
    call :validate_name
    if errorlevel 1 exit /b 1
)
if "!_rp_name!"=="" (
    if not exist "!DEFAULT_FILE!" (
        echo claude-profile: no default profile set. Use: claude-profile default ^<name^> >&2
        exit /b 1
    )
    set /p _rp_name=<"!DEFAULT_FILE!"
    if "!_rp_name!"=="" (
        echo claude-profile: default profile file is empty. Set one with: claude-profile default ^<name^> >&2
        exit /b 1
    )
)
set "_rp_dir=!DATA_DIR!\!_rp_name!"
if not exist "!_rp_dir!\" (
    echo claude-profile: profile '!_rp_name!' does not exist. Create it with: claude-profile create !_rp_name! >&2
    exit /b 1
)
echo !_rp_dir!
exit /b 0

:cmd_use
if "!_a1!"=="" (
    echo claude-profile: usage: claude-profile use ^<name^> >&2
    exit /b 1
)
if not "!_a2!"=="" (
    echo claude-profile: 'use' takes exactly one argument ^(profile name^) >&2
    exit /b 1
)

:: Resolve profile dir
set "_rp_name=!_a1!"
set "_vn_name=!_rp_name!"
call :validate_name
if errorlevel 1 exit /b 1
set "_rp_dir=!DATA_DIR!\!_rp_name!"
if not exist "!_rp_dir!\" (
    echo claude-profile: profile '!_rp_name!' does not exist. Create it with: claude-profile create !_rp_name! >&2
    exit /b 1
)

:: Set CLAUDE_CONFIG_DIR for the calling session (requires 'call' prefix).
:: The message is printed first, with !var!: on the endlocal line a
:: %-expanded name or path would be parsed as commands ('&' in a folder).
echo Switched to profile: !_rp_name!
endlocal & set "CLAUDE_CONFIG_DIR=%_rp_dir%"
exit /b 0

:cmd_delete
if "!_a1!"=="" (
    echo claude-profile: usage: claude-profile delete ^<name^> >&2
    exit /b 1
)
set "_cdel_name=!_a1!"
set "_vn_name=!_cdel_name!"
call :validate_name
if errorlevel 1 exit /b 1

set "_cdel_dir=!DATA_DIR!\!_cdel_name!"
if not exist "!_cdel_dir!\" (
    echo claude-profile: profile '!_cdel_name!' does not exist >&2
    exit /b 1
)

set "_cdel_prompt=Delete profile "!_cdel_name!" and all its data? [y/N] "
set /p _cdel_confirm=!_cdel_prompt!
if /i "!_cdel_confirm!"=="y" goto :do_delete
if /i "!_cdel_confirm!"=="yes" goto :do_delete
echo Cancelled.
exit /b 0

:do_delete
rmdir /s /q "!_cdel_dir!"
echo Deleted profile: !_cdel_name!

if exist "!DEFAULT_FILE!" (
    set /p _cdel_current=<"!DEFAULT_FILE!"
    if "!_cdel_current!"=="!_cdel_name!" (
        del /f "!DEFAULT_FILE!" >nul 2>&1
        echo Cleared default profile (was "!_cdel_name!"^)
    )
)
exit /b 0

:cmd_skills
set "_sk_pool=!DATA_DIR!\skills"
call :pool_guard
if errorlevel 1 exit /b 1
if "!_a1!"=="" goto :cmd_skills_list
if /i "!_a1!"=="register"   goto :cmd_skills_register
if /i "!_a1!"=="unregister" goto :cmd_skills_unregister
if /i "!_a1!"=="install"    goto :cmd_skills_install
if /i "!_a1!"=="add"        goto :cmd_skills_addremove
if /i "!_a1!"=="remove"     goto :cmd_skills_addremove
if /i "!_a1!"=="set"        goto :cmd_skills_set
if /i "!_a1!"=="reset"      goto :cmd_skills_reset
if /i "!_a1!"=="sync"       goto :cmd_skills_sync
echo claude-profile: unknown skills command '!_a1!'. Run 'claude-profile help' for usage. >&2
exit /b 1

:cmd_skills_register
if "!_a2!"=="" (
    echo claude-profile: usage: claude-profile skills register ^<name^> ^<path^> >&2
    exit /b 1
)
if "!_a3!"=="" (
    echo claude-profile: usage: claude-profile skills register ^<name^> ^<path^> >&2
    exit /b 1
)
if not "!_a4!"=="" (
    echo claude-profile: unexpected argument '!_a4!' >&2
    exit /b 1
)
set "_vs_name=!_a2!"
call :validate_skill_name
if errorlevel 1 exit /b 1
if not exist "!_a3!\" (
    echo claude-profile: '!_a3!' is not a directory >&2
    exit /b 1
)
if not exist "!_a3!\SKILL.md" (
    echo claude-profile: '!_a3!' does not contain a SKILL.md >&2
    exit /b 1
)
if not exist "!_sk_pool!\" mkdir "!_sk_pool!" >nul 2>&1
if not exist "!_sk_pool!\" (
    echo claude-profile: cannot create !_sk_pool! >&2
    exit /b 1
)
if exist "!_sk_pool!\!_a2!" (
    echo claude-profile: skill '!_a2!' is already registered >&2
    exit /b 1
)
:: The absolute source path comes from %%~f in a FOR body with delayed
:: expansion switched off: with it on, a '!' in the path would be dropped
:: and the junction would point at a different folder.
for %%L in ("!_sk_pool!\!_a2!") do for %%P in ("!_a3!") do (
    setlocal disabledelayedexpansion
    mklink /J "%%~L" "%%~fP" >nul 2>&1
    if exist "%%~L\" (
        echo Registered skill: %%~nxL -^> %%~fP
        echo Run 'claude-profile skills sync --all' to link it into unfiltered profiles.
    )
    endlocal
)
if not exist "!_sk_pool!\!_a2!\" (
    echo claude-profile: could not create pool link for '!_a2!' >&2
    exit /b 1
)
exit /b 0

:cmd_skills_unregister
if not "!_a4!"=="" (
    echo claude-profile: unexpected argument '!_a4!' >&2
    exit /b 1
)
set "_sk_force=0"
set "_sk_name="
if /i "!_a2!"=="--force" (
    set "_sk_force=1"
) else if not "!_a2!"=="" (
    set "_sk_name=!_a2!"
)
if /i "!_a3!"=="--force" (
    set "_sk_force=1"
) else if not "!_a3!"=="" (
    if defined _sk_name (
        echo claude-profile: unexpected argument '!_a3!' >&2
        exit /b 1
    )
    set "_sk_name=!_a3!"
)
if not defined _sk_name (
    echo claude-profile: usage: claude-profile skills unregister [--force] ^<name^> >&2
    exit /b 1
)
set "_vs_name=!_sk_name!"
call :validate_skill_name
if errorlevel 1 exit /b 1
set "_sk_entry=!_sk_pool!\!_sk_name!"
:: Detect link-ness FIRST (never probe by deleting). `if exist` resolves
:: links, so a dangling junction reads as absent — the dir /AL scan still
:: sees the entry itself and lets it be unregistered.
set "_sk_islink=0"
for /f "usebackq delims=" %%e in (`dir /AL /B "!_sk_pool!" 2^>nul ^| findstr /X /C:"!_sk_name!" 2^>nul`) do set "_sk_islink=1"
if "!_sk_islink!"=="1" (
    rmdir "!_sk_entry!" >nul 2>&1
    if exist "!_sk_entry!\" (
        echo claude-profile: could not remove !_sk_entry! >&2
        exit /b 1
    )
) else if exist "!_sk_entry!\" (
    if "!_sk_force!"=="0" (
        echo claude-profile: '!_sk_name!' is a real directory in the pool; pass --force to delete it and its contents >&2
        exit /b 1
    )
    rmdir /s /q "!_sk_entry!" >nul 2>&1
    if exist "!_sk_entry!\" (
        echo claude-profile: could not remove !_sk_entry! >&2
        exit /b 1
    )
) else (
    echo claude-profile: skill '!_sk_name!' is not registered >&2
    exit /b 1
)
for /d %%d in ("!DATA_DIR!\*") do (
    if /i not "%%~nxd"=="skills" if exist "%%d\skills.conf" (
        set "_rm_file=%%d\skills.conf"
        call :read_manifest
        call :warn_manifest_reference "%%~nxd"
    )
)
echo Unregistered skill: !_sk_name!
echo Run 'claude-profile skills sync --all' to remove stale links from profiles.
exit /b 0

:: warn_manifest_reference <profile-name> -- warns when the manifest just
:: read into _mf_list still lists !_sk_name!. Split out of the loop above
:: because nested delayed expansions of _sk_name inside a for block don't
:: compose with the substring-membership test.
:warn_manifest_reference
if "!_mf_list: %_sk_name% =!"=="!_mf_list!" goto :eof
echo claude-profile: note: profile '%~1' still lists '!_sk_name!' in skills.conf >&2
goto :eof

:: skills install <owner/repo> [profile] -- clones a GitHub repo into
:: <profile>\skills\<repo> as a real directory (so sync never touches it),
:: or fast-forwards an existing checkout of the same repo. A clone without
:: SKILL.md at its root is rolled back.
:cmd_skills_install
if "!_a2!"=="" (
    echo claude-profile: usage: claude-profile skills install ^<owner/repo^> [profile] >&2
    exit /b 1
)
if not "!_a4!"=="" (
    echo claude-profile: unexpected argument '!_a4!' >&2
    exit /b 1
)
set "_si_spec=!_a2!"
set "_si_owner="
set "_si_repo="
set "_si_rest="
for /f "tokens=1,2,* delims=/" %%a in ("!_si_spec!") do (
    set "_si_owner=%%a"
    set "_si_repo=%%b"
    set "_si_rest=%%c"
)
:: for /f merges consecutive delimiters and skips leading ones, so require
:: the spec to round-trip exactly (rejects /x, x/, a//b, a/b/c).
if defined _si_rest goto :cmd_skills_install_badspec
if not defined _si_repo goto :cmd_skills_install_badspec
if not "!_si_spec!"=="!_si_owner!/!_si_repo!" goto :cmd_skills_install_badspec
call :chars_ok _si_owner "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-"
if errorlevel 1 goto :cmd_skills_install_badspec
if "!_si_owner:~0,1!"=="-" goto :cmd_skills_install_badspec
if /i "!_si_repo:~-4!"==".git" set "_si_repo=!_si_repo:~0,-4!"
set "_vs_name=!_si_repo!"
call :validate_skill_name
if errorlevel 1 exit /b 1
set "_si_url=https://github.com/!_si_owner!/!_si_repo!.git"
set "_sp_arg=!_a3!"
call :skills_profile
if errorlevel 1 exit /b 1
where git >nul 2>&1 || (
    echo claude-profile: git is required for 'skills install' >&2
    exit /b 1
)
set "_si_sdir=!DATA_DIR!\!_sp_name!\skills"
set "_si_dst=!_si_sdir!\!_si_repo!"
:: Non-interactive git: no terminal prompt and no Git Credential Manager
:: window, so a missing or private repo fails instead of blocking.
set "GIT_TERMINAL_PROMPT=0"
set "GCM_INTERACTIVE=never"
:: Link check first: `if exist` follows junctions, dir /AL sees the entry.
set "_si_islink=0"
if exist "!_si_sdir!\" (
    for /f "usebackq delims=" %%e in (`dir /AL /B "!_si_sdir!" 2^>nul ^| findstr /I /X /C:"!_si_repo!" 2^>nul`) do set "_si_islink=1"
)
if "!_si_islink!"=="1" (
    echo claude-profile: !_si_dst! is a link ^(pool skill or hand-made^); remove it first >&2
    exit /b 1
)
if exist "!_si_dst!" goto :cmd_skills_install_update
if not exist "!_si_sdir!\" mkdir "!_si_sdir!" >nul 2>&1
if not exist "!_si_sdir!\" (
    echo claude-profile: cannot create !_si_sdir! >&2
    exit /b 1
)
echo Cloning !_si_url!...
git -c credential.interactive=never clone --quiet --depth 1 -- "!_si_url!" "!_si_dst!"
if errorlevel 1 (
    if exist "!_si_dst!\" rmdir /s /q "!_si_dst!" >nul 2>&1
    echo claude-profile: could not clone !_si_url! >&2
    exit /b 1
)
if not exist "!_si_dst!\SKILL.md" (
    rmdir /s /q "!_si_dst!" >nul 2>&1
    echo claude-profile: !_si_owner!/!_si_repo! has no SKILL.md at its root; not installed >&2
    exit /b 1
)
echo Installed skill '!_si_repo!' into profile '!_sp_name!'
exit /b 0

:cmd_skills_install_update
if not exist "!_si_dst!\.git" (
    echo claude-profile: !_si_dst! already exists and is not a git checkout >&2
    exit /b 1
)
:: Raw config value, not `remote get-url`, so insteadOf rewrites don't break
:: the comparison. GitHub names are case-insensitive (if /i).
set "_si_origin="
for /f "usebackq delims=" %%o in (`git -C "!_si_dst!" config --get remote.origin.url 2^>nul`) do set "_si_origin=%%o"
set "_si_have=!_si_origin!"
if /i "!_si_have:~-4!"==".git" set "_si_have=!_si_have:~0,-4!"
if /i not "!_si_have!"=="https://github.com/!_si_owner!/!_si_repo!" (
    echo claude-profile: !_si_dst! is a checkout of '!_si_origin!', not !_si_url! >&2
    exit /b 1
)
echo Updating skill '!_si_repo!'...
git -c credential.interactive=never -C "!_si_dst!" pull --ff-only --quiet
if errorlevel 1 (
    echo claude-profile: could not update !_si_dst! >&2
    exit /b 1
)
echo Updated skill '!_si_repo!' in profile '!_sp_name!'
exit /b 0

:cmd_skills_install_badspec
echo claude-profile: invalid repository '!_si_spec!': expected GitHub owner/repo ^(e.g. quinnjr/my-skill^) >&2
exit /b 1

:cmd_skills_addremove
set "_sk_op=!_a1!"
if "!_a2!"=="" (
    echo claude-profile: usage: claude-profile skills %_sk_op% ^<skill^> [profile] >&2
    exit /b 1
)
if not "!_a4!"=="" (
    echo claude-profile: unexpected argument '!_a4!' >&2
    exit /b 1
)
set "_vs_name=!_a2!"
call :validate_skill_name
if errorlevel 1 exit /b 1
set "_sp_arg=!_a3!"
call :skills_profile
if errorlevel 1 exit /b 1
set "_sk_pdir=!DATA_DIR!\!_sp_name!"
set "_sk_manifest=!_sk_pdir!\skills.conf"
if /i "!_sk_op!"=="add" if not exist "!_sk_pool!\!_a2!\" (
    echo claude-profile: skill '!_a2!' is not in the pool. Register it with: claude-profile skills register !_a2! ^<path^> >&2
    exit /b 1
)
:: Materialize the implicit "all pool skills" default first so add/remove
:: edits stay sticky.
if not exist "!_sk_manifest!" (
    call :pool_skills
    >"!_sk_manifest!" type nul
    for %%n in (!_pl_list!) do >>"!_sk_manifest!" echo %%n
)
if /i "!_sk_op!"=="add" (
    findstr /X /C:"!_a2!" "!_sk_manifest!" >nul 2>&1
    if errorlevel 1 >>"!_sk_manifest!" echo(!_a2!
) else (
    set "_sk_tmp=!_sk_manifest!.tmp.%RANDOM%"
    findstr /V /X /C:"!_a2!" "!_sk_manifest!" >"!_sk_tmp!" 2>nul
    move /y "!_sk_tmp!" "!_sk_manifest!" >nul 2>&1
)
call :sync_profile "!_sp_name!"
if errorlevel 1 exit /b 1
if /i "!_sk_op!"=="add" (
    echo Added skill '!_a2!' to profile '!_sp_name!'
) else (
    echo Removed skill '!_a2!' from profile '!_sp_name!'
)
exit /b 0

:cmd_skills_set
if "!_a2!"=="" (
    echo claude-profile: usage: claude-profile skills set ^<skill1,skill2,...^> [profile] >&2
    exit /b 1
)
if not "!_a4!"=="" (
    echo claude-profile: unexpected argument '!_a4!' >&2
    exit /b 1
)
set "_sp_arg=!_a3!"
call :skills_profile
if errorlevel 1 exit /b 1
set "_sk_listarg=!_a2!"
:: Reject anything but names and commas up front: a bare `for %%n in (...)`
:: would otherwise glob-expand wildcards against the current directory.
call :chars_ok _sk_listarg "%_CP_NAME_CHARS%,"
if errorlevel 1 (
    echo claude-profile: invalid skill list '!_sk_listarg!': use comma-separated names ^(letters, digits, hyphens, underscores^) >&2
    exit /b 1
)
set "_sk_manifest=!DATA_DIR!\!_sp_name!\skills.conf"
set "_sk_tmp=!_sk_manifest!.tmp.%RANDOM%"
set "_sk_bad=0"
>"!_sk_tmp!" type nul
:: cmd's for treats commas as delimiters, so the comma list splits natively.
for %%n in (!_sk_listarg!) do (
    set "_vs_name=%%n"
    call :validate_skill_name
    if errorlevel 1 (
        set "_sk_bad=1"
    ) else (
        if not exist "!_sk_pool!\%%n\" (
            echo claude-profile: warning: skill '%%n' is not in the pool >&2
        )
        >>"!_sk_tmp!" echo %%n
    )
)
if "!_sk_bad!"=="1" (
    del /f /q "!_sk_tmp!" >nul 2>&1
    exit /b 1
)
move /y "!_sk_tmp!" "!_sk_manifest!" >nul 2>&1
call :sync_profile "!_sp_name!"
if errorlevel 1 exit /b 1
echo Set skills for profile '!_sp_name!'
exit /b 0

:cmd_skills_reset
if not "!_a3!"=="" (
    echo claude-profile: unexpected argument '!_a3!' >&2
    exit /b 1
)
set "_sp_arg=!_a2!"
call :skills_profile
if errorlevel 1 exit /b 1
del /f /q "!DATA_DIR!\!_sp_name!\skills.conf" >nul 2>&1
call :sync_profile "!_sp_name!"
if errorlevel 1 exit /b 1
echo Profile '!_sp_name!' reset to all pool skills
exit /b 0

:cmd_skills_sync
if not "!_a3!"=="" (
    echo claude-profile: unexpected argument '!_a3!' >&2
    exit /b 1
)
if /i "!_a2!"=="--all" (
    for /d %%d in ("!DATA_DIR!\*") do (
        if /i not "%%~nxd"=="skills" (
            call :sync_profile "%%~nxd"
            echo Synced profile '%%~nxd'
        )
    )
    exit /b 0
)
set "_sp_arg=!_a2!"
call :skills_profile
if errorlevel 1 exit /b 1
call :sync_profile "!_sp_name!"
if errorlevel 1 exit /b 1
echo Synced profile '!_sp_name!'
exit /b 0

:cmd_skills_list
if not exist "!_sk_pool!\" (
    echo No skill pool yet. Register a skill with: claude-profile skills register ^<name^> ^<path^>
    exit /b 0
)
set "_sp_arg="
call :skills_profile
if errorlevel 1 exit /b 1
set "_sk_pdir=!DATA_DIR!\!_sp_name!"
if exist "!_sk_pdir!\skills.conf" (
    echo Profile '!_sp_name!': skills.conf present ^(filtered^)
) else (
    echo Profile '!_sp_name!': no skills.conf ^(all pool skills^)
)
echo Skill pool: !_sk_pool!
set "_ds_pdir=!_sk_pdir!"
call :desired_skills
set "_sk_found=0"
for /d %%d in ("!_sk_pool!\*") do (
    set "_sk_found=1"
    set "_sk_status=not linked"
    if not exist "!_sk_pool!\%%~nxd\" (
        set "_sk_status=dangling (target missing)"
    ) else if exist "!_sk_pdir!\skills\%%~nxd" (
        set "_gl_dir=!_sk_pdir!\skills"
        set "_gl_name=%%~nxd"
        call :get_link_target
        if /i "!_lt_target!"=="!_sk_pool!\%%~nxd" (
            set "_sk_status=linked"
        ) else (
            set "_sk_status=conflict (unmanaged entry)"
        )
    ) else (
        if not "!_ds_list: %%~nxd =!"=="!_ds_list!" set "_sk_status=selected, not linked (run sync)"
    )
    echo   %%~nxd	!_sk_status!
)
if "!_sk_found!"=="0" echo   (pool is empty)
exit /b 0

:cmd_launch_default
:: A .claude-profile in this directory (or any parent) wins over the default.
call :resolve_dotfile_profile
if defined _dl_name goto :launch_dotfile

:: Resolve default profile
if not exist "!DEFAULT_FILE!" (
    echo claude-profile: no default profile set. Use: claude-profile default ^<name^> >&2
    exit /b 1
)
set /p _rp_name=<"!DEFAULT_FILE!"
if "!_rp_name!"=="" (
    echo claude-profile: default profile file is empty. Set one with: claude-profile default ^<name^> >&2
    exit /b 1
)
set "_vn_name=!_rp_name!"
call :validate_name
if errorlevel 1 exit /b 1
set "_rp_dir=!DATA_DIR!\!_rp_name!"
if not exist "!_rp_dir!\" (
    echo claude-profile: profile '!_rp_name!' does not exist. Create it with: claude-profile create !_rp_name! >&2
    exit /b 1
)

:: Set CLAUDE_CONFIG_DIR for the calling session (requires 'call' prefix).
:: The message is printed first, with !var!: on the endlocal line a
:: %-expanded name or path would be parsed as commands ('&' in a folder).
echo Switched to profile: !_rp_name! ^(default^)
endlocal & set "CLAUDE_CONFIG_DIR=%_rp_dir%"
exit /b 0

:launch_dotfile
:: Kept out of the `if defined` block above: `endlocal & set VAR=%...%`
:: relies on percent-expansion happening after the preceding set lines have
:: run, which a parenthesised block would break.
set "_rp_dir=!DATA_DIR!\!_dl_name!"
echo Switched to profile: !_dl_name! ^(from !_dl_file!^)
endlocal & set "CLAUDE_CONFIG_DIR=%_rp_dir%"
exit /b 0
