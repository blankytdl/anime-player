param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectRoot
)

$ErrorActionPreference = 'Stop'
$ProjectRoot = [System.IO.Path]::GetFullPath($ProjectRoot)
$OverrideRoot = [System.IO.Path]::GetFullPath($PSScriptRoot)

if (!(Test-Path -LiteralPath $ProjectRoot -PathType Container)) {
    throw "AnimePlayer project root does not exist: $ProjectRoot"
}

# Copy the new helper classes, command bridge, native declaration, and mpv patch
# from this repository folder into the extracted source tree.
Get-ChildItem -LiteralPath $OverrideRoot -File -Recurse |
    Where-Object { $_.FullName -ne $PSCommandPath } |
    ForEach-Object {
        $relative = $_.FullName.Substring($OverrideRoot.Length).TrimStart('\', '/')
        $destination = Join-Path $ProjectRoot $relative
        $destinationDirectory = Split-Path -Parent $destination
        New-Item -ItemType Directory -Force -Path $destinationDirectory | Out-Null
        Copy-Item -LiteralPath $_.FullName -Destination $destination -Force
        Write-Host "[override] $relative"
    }

# Keep the existing MainForm file, changing only the message/input calls and
# the watchdog lifecycle hooks needed by the two new helper classes.
$mainPath = Join-Path $ProjectRoot 'src/MpvNet.Windows/WinForms/MainForm.cs'
$main = [System.IO.File]::ReadAllText($mainPath)

if (!$main.Contains('HangWatchdog.SendNotifyMessage')) {
    $sendPattern = '(?m)^\s*if \(MpvWindowHandle != IntPtr.Zero && !ignore\)\s*\r?\n\s*m\.Result = SendMessage\(MpvWindowHandle, m\.Msg, m\.WParam, m\.LParam\);'
    $sendReplacement = @'
                    if (MpvWindowHandle != IntPtr.Zero && !ignore)
                    {
                        if (m.Msg >= 0x0280 && m.Msg <= 0x0291)
                            m.Result = SendMessage(MpvWindowHandle, m.Msg, m.WParam, m.LParam);
                        else
                            MpvNet.Windows.Anime.HangWatchdog.SendNotifyMessage(MpvWindowHandle, m.Msg, m.WParam, m.LParam);
                    }
'@
    $updated = [regex]::Replace($main, $sendPattern, $sendReplacement, 1)
    if ($updated -eq $main) {
        throw 'Could not locate the original mpv window-message forwarding block in MainForm.cs.'
    }
    $main = $updated
}

if (!$main.Contains('HangWatchdog.CommandAsync("mouse"')) {
    $mousePattern = '(?s)(case 0x200: // WM_MOUSEMOVE\s*if \(Environment\.TickCount - _lastCycleFullscreen > 500\)\s*\{\s*Point pos = PointToClient\(Cursor\.Position\);\s*)Player\.Command\(\$"mouse \{pos\.X\} \{pos\.Y\}[^"]*"\);'
    $updated = [regex]::Replace(
        $main,
        $mousePattern,
        '$1MpvNet.Windows.Anime.HangWatchdog.CommandAsync("mouse", pos.X.ToString(), pos.Y.ToString());',
        1
    )
    if ($updated -eq $main) {
        throw 'Could not locate the original synchronous mouse forwarding call in MainForm.cs.'
    }
    $main = $updated
}

if (!$main.Contains('HangWatchdog.Start(this)')) {
    $needle = '        WasShown = true;'
    if (!$main.Contains($needle)) {
        throw 'Could not locate MainForm.OnShown initialization point.'
    }
    $main = $main.Replace($needle, $needle + [Environment]::NewLine + '        MpvNet.Windows.Anime.HangWatchdog.Start(this);')
}

if (!$main.Contains('HangWatchdog.Stop()')) {
    $needle = '        base.OnFormClosing(e);'
    if (!$main.Contains($needle)) {
        throw 'Could not locate MainForm.OnFormClosing initialization point.'
    }
    $main = $main.Replace($needle, $needle + [Environment]::NewLine + '        MpvNet.Windows.Anime.HangWatchdog.Stop();')
}

[System.IO.File]::WriteAllText($mainPath, $main, [System.Text.UTF8Encoding]::new($true))
Write-Host '[patched] MainForm watchdog + non-blocking mpv forwarding'

# The playlist script already owns the Explorer action. Replace only its
# implementation so the native Windows shell helper handles selection safely.
$queuePath = Join-Path $ProjectRoot 'portable_config/scripts/ap-queue.lua'
$queue = [System.IO.File]::ReadAllText($queuePath)
$newRevealCall = "mp.commandv('script-message-to', 'mpvnet', 'ap-reveal', path)"

if (!$queue.Contains($newRevealCall)) {
    $queuePattern = '(?s)-- ---------- show the file in Windows Explorer \(selected\) ----------.*?mp\.register_script_message\(''ap-show-in-explorer'', show_in_explorer\)'
    $queueReplacement = @'
-- ---------- show the file in Windows Explorer (selected) ----------
local function show_in_explorer(path)
    path = (path and path ~= '') and path or mp.get_property('path')
    if not path or path == '' or is_url(path) then mp.osd_message('Not a local file', 2) return end
    if not path:match('^%a:[\\/]') and not path:match('^[\\/][\\/]') then
        path = utils.join_path(mp.get_property('working-directory') or '', path)
    end
    path = path:gsub('/', '\\')
    -- Send the selected path as a native command argument, not an Explorer command-line string.
    mp.commandv('script-message-to', 'mpvnet', 'ap-reveal', path)
end
mp.register_script_message('ap-show-in-explorer', show_in_explorer)
'@
    $updated = [regex]::Replace($queue, $queuePattern, $queueReplacement, 1)
    if ($updated -eq $queue) {
        throw 'Could not locate the existing Explorer-selection handler in ap-queue.lua.'
    }
    $queue = $updated
}

[System.IO.File]::WriteAllText($queuePath, $queue, [System.Text.UTF8Encoding]::new($false))
Write-Host '[patched] Playlist Explorer reveal handler'

# Apply the uploaded seek-preview startup tuning without replacing the existing freeze/watchdog fixes.
$thumbfastPath = Join-Path $ProjectRoot 'portable_config/scripts-extra/thumbfast.lua'
if (!(Test-Path -LiteralPath $thumbfastPath -PathType Leaf)) {
    throw "Seek-preview script not found: $thumbfastPath"
}
$thumbfast = [System.IO.File]::ReadAllText($thumbfastPath).Replace("`r`n", "`n").Replace("`r", "`n")

$oldSettings = 'local opts = { max_height = 200, max_width = 200, overlay_id = 42, network = false, interval = 0, background = false, refine_delay = 0.2, job_timeout = 3, exact_timeout = 8, prefetch = true, prefetch_max = 64, prefetch_delay = 2 }'
$newSettings = 'local opts = { max_height = 200, max_width = 200, overlay_id = 42, network = false, interval = 0, background = false, refine_delay = 0.2, job_timeout = 3, exact_timeout = 8, prefetch = true, prefetch_max = 48, prefetch_delay = 2 }'
if ($thumbfast.Contains($oldSettings)) {
    $thumbfast = $thumbfast.Replace($oldSettings, $newSettings)
} elseif (!$thumbfast.Contains($newSettings)) {
    throw 'Unexpected thumbfast options: could not find the build-37 prefetch setting.'
}

$oldPlanPattern = '(?m)^    -- a power of two, so every level of the coarse-to-fine order is evenly spread over the whole video\r?\n    local want_n = clampn\(math\.floor\(dur / 20\), 8, math\.max\(8, opts\.prefetch_max\)\)

$newPlan = @'
    -- the number of frames follows the length of the video (prefetch_max is the ceiling)
    local auto = dur < 120 and 8 or dur < 600 and 16 or dur < 2100 and 32 or dur < 4500 and 40 or 48
    local want_n = math.min(auto, math.max(8, opts.prefetch_max))
'@
$updated = [regex]::Replace($thumbfast, $oldPlanPattern, $newPlan, 1)
if ($updated -ne $thumbfast) {
    $thumbfast = $updated
} elseif (!$thumbfast.Contains($newPlan)) {
    throw 'Unexpected thumbfast prefetch plan; refusing a partial patch.'
}

$oldGridPattern = '(?s)    while \(size \* 2 <= want_n\) do size = size \* 2; bits = bits \+ 1 end\r?\n    for k = 0, size - 1 do\r?\n        local r, v = 0, k\r?\n        for _ = 1, bits do r = r \* 2 \+ \(v % 2\); v = math\.floor\(v / 2\) end[^\r\n]*\r?\n        bg\.list\[#bg\.list \+ 1\] = math\.min\(\(r \+ 0\.5\) \* dur / size, dur - 1\)\r?\n    end'
$newGrid = @'
    while size < want_n do size = size * 2; bits = bits + 1 end
    for k = 0, size - 1 do
        local r, v = 0, k
        for _ = 1, bits do r = r * 2 + (v % 2); v = math.floor(v / 2) end      -- bit reversal = coarse-to-fine order
        if r < want_n then bg.list[#bg.list + 1] = math.min((r + 0.5) * dur / want_n, dur - 1) end
    end
'@
$updated = [regex]::Replace($thumbfast, $oldGridPattern, $newGrid, 1)
if ($updated -ne $thumbfast) {
    $thumbfast = $updated
} elseif (!$thumbfast.Contains($newGrid)) {
    throw 'Unexpected thumbfast frame-grid code; refusing a partial patch.'
}

$oldReset = '    clear_overlay(); forget_files(); tw, th = 0, 0'
$newReset = $oldReset + [char]10 + '    bg.list, bg.i = {}, 1'
if ($thumbfast.Contains($oldReset)) {
    $thumbfast = $thumbfast.Replace($oldReset, $newReset)
} elseif (!$thumbfast.Contains('bg.list, bg.i = {}, 1')) {
    throw 'Could not locate thumbfast file-change cleanup.'
}
[System.IO.File]::WriteAllText($thumbfastPath, $thumbfast, [System.Text.UTF8Encoding]::new($false))
Write-Host '[patched] Seek-preview startup prefetch (48-frame ceiling)'

$thumbConfPath = Join-Path $ProjectRoot 'portable_config/script-opts/thumbfast.conf'
$thumbConf = @'
# Seek-bar preview settings. mpv_path is filled in by build.bat / 00-thumbfast-path.lua.
# Needs a STANDALONE mpv.exe (see mpv-exe/PUT_MPV_EXE_HERE.txt) - mpv.net only embeds libmpv.
spawn_first=yes
network=no
hwdec=no

# build 37: background prefetch of a coarse frame grid (hovering shows the nearest frame instantly). prefetch=no switches it off.
prefetch=yes
# ceiling only: the player picks 8-48 frames from the length of the video
prefetch_max=48
prefetch_delay=2
'@
[System.IO.File]::WriteAllText($thumbConfPath, $thumbConf + [char]10, [System.Text.UTF8Encoding]::new($false))

$resumeConfPath = Join-Path $ProjectRoot 'portable_config/script-opts/ap-resume.conf'
$resumeConf = [System.IO.File]::ReadAllText($resumeConfPath)
if (!$resumeConf.Contains('interval=30')) {
    if (!$resumeConf.Contains('auto_resume=yes')) {
        throw 'Could not locate ap-resume.conf auto_resume setting.'
    }
    $resumeConf = $resumeConf.Replace('auto_resume=yes', ('auto_resume=yes' + [Environment]::NewLine + [Environment]::NewLine + '# seconds between saves of the playback position (higher = fewer disk writes)' + [Environment]::NewLine + 'interval=30'))
    [System.IO.File]::WriteAllText($resumeConfPath, $resumeConf, [System.Text.UTF8Encoding]::new($false))
}
Write-Host '[patched] Preview and resume configuration'
