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
    Where-Object { $_.FullName -ne $PSCommandPath -and $_.Name -ne 'preview-update.zip' } |
    ForEach-Object {
        $relative = $_.FullName.Substring($OverrideRoot.Length).TrimStart('\', '/')
        $destination = Join-Path $ProjectRoot $relative
        $destinationDirectory = Split-Path -Parent $destination
        New-Item -ItemType Directory -Force -Path $destinationDirectory | Out-Null
        Copy-Item -LiteralPath $_.FullName -Destination $destination -Force
        Write-Host "[override] $relative"
    }

# Overlay the uploaded preview files verbatim; keep the native freeze fixes above this layer.
$previewArchive = Join-Path $OverrideRoot 'preview-update.zip'
if (Test-Path -LiteralPath $previewArchive -PathType Leaf) {
    $previewExtract = Join-Path ([System.IO.Path]::GetTempPath()) ('anime-player-preview-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $previewExtract | Out-Null
    try {
        Expand-Archive -LiteralPath $previewArchive -DestinationPath $previewExtract -Force
        Get-ChildItem -LiteralPath $previewExtract -File -Recurse |
            ForEach-Object {
                $relative = [System.IO.Path]::GetRelativePath($previewExtract, $_.FullName)
                $destination = Join-Path $ProjectRoot $relative
                $destinationDirectory = Split-Path -Parent $destination
                New-Item -ItemType Directory -Force -Path $destinationDirectory | Out-Null
                Copy-Item -LiteralPath $_.FullName -Destination $destination -Force
                Write-Host "[preview override] $relative"
            }
        $previewLua = [System.IO.File]::ReadAllText((Join-Path $ProjectRoot 'portable_config/scripts-extra/thumbfast.lua'))
        if (!$previewLua.Contains('prefetch_max = 48') -or !$previewLua.Contains('bg.list, bg.i = {}, 1')) {
            throw 'The preview overlay did not apply the expected 48-frame plan and file-change reset.'
        }
    } finally {
        Remove-Item -LiteralPath $previewExtract -Recurse -Force -ErrorAction SilentlyContinue
    }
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
