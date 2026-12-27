# "App Check" Off/On works any number of times in one session, and "Set Active" keeps its profile.
# REQ-APP-003 (turning the check off and on), REQ-APP-005 (clicking the active state changes
# nothing), REQ-APP-001/002 and REQ-OUTPUT-010 (On with no game: worker stops, triggers released).
# Black box: drives the real menu of its own window (UI Automation and window messages to that
# window, never the mouse or keyboard) and looks at what the exe sends to DSX. Exit code 1 on
# any failure.
#
#   powershell -ExecutionPolicy Bypass -File tools\check_app_check_toggle.ps1 -ExePath <path to RacingDSX.exe>
#
# Sandbox in %TEMP% with its own config and ports (game 5360/5361, DSX 7020). The profiles list
# only an invented process name, so a running game, DSX or RacingDSX makes no difference. The
# window is moved off screen; the app's drop-down menus can flash up for a moment. Needs no
# RacingDSX_exe\. Takes under a minute.

param([Parameter(Mandatory = $true)][string]$ExePath)

$ErrorActionPreference = "Stop"
$ExePath = (Resolve-Path $ExePath).Path
$gamePort = 5360      # default profile "Forza"
$otherPort = 5361     # profile "Other", for Set Active
$dsxPort = 7020
if (Get-NetUDPEndpoint -LocalPort $gamePort, $otherPort, $dsxPort -ErrorAction SilentlyContinue) {
    throw "UDP $gamePort, $otherPort or $dsxPort is busy (another check still running?)."
}

Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
Add-Type @"
using System; using System.Runtime.InteropServices;
public class ToggleWin {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern IntPtr SendMessageTimeout(IntPtr h, uint msg, IntPtr w, IntPtr l, uint flags, uint ms, out IntPtr result);
}
"@
[void][ToggleWin]::SetProcessDPIAware()

$release = '{"instructions":[{"type":1,"parameters":[0,1,0,0,0]},{"type":1,"parameters":[0,2,0,0,0]}]}'
$fakeName = "racingdsx-check-" + [guid]::NewGuid().ToString("N")

$box = Join-Path $env:TEMP ("racingdsx_toggle_{0}" -f $PID)
New-Item -ItemType Directory -Force -Path $box | Out-Null
Copy-Item $ExePath "$box\RacingDSX.exe"
Copy-Item (Join-Path (Split-Path $ExePath -Parent) "RacingDSX.dll.config") $box -ErrorAction SilentlyContinue

function New-Profile([string]$name, [int]$port) {
    @{ GameType = 1; IsEnabled = $true; Name = $name; gameUDPPort = $port; executableNames = @($fakeName) }
}
@{
    DisableAppCheck = $false; VerboseLevel = 0; DSXPort = $dsxPort; DSXUpdateRateHz = 30; DefaultProfile = "Forza"
    Profiles        = [ordered]@{ Forza = (New-Profile "Forza" $gamePort); Other = (New-Profile "Other" $otherPort) }
} | ConvertTo-Json -Depth 6 | Out-File "$box\RacingDSX.json" -Encoding utf8

# Telemetry for both profiles all the time, from its own thread: UI Automation calls block this one.
$stopFeed = New-Object System.Threading.ManualResetEventSlim
$feeder = [PowerShell]::Create()
[void]$feeder.AddScript({
    param($stop, $ports)
    $udp = New-Object System.Net.Sockets.UdpClient
    $b = New-Object byte[] 324
    function F([int]$o, [float]$v) { [BitConverter]::GetBytes($v).CopyTo($b, $o) }
    [BitConverter]::GetBytes([int]1).CopyTo($b, 0)          # IsRaceOn
    F 8 8000; F 12 800
    for ($w = 0; $w -lt 4; $w++) { F (68 + 4 * $w) 0.4; F (100 + 4 * $w) (30 / 0.32) }
    F 256 30; F 260 150000
    $b[316] = 200                                           # brake held
    $i = 0
    while (-not $stop.Wait(15)) {
        F 16 (4000 + 10 * ($i++ % 100))                     # moving RPM, so commands keep changing
        foreach ($p in $ports) { [void]$udp.Send($b, $b.Length, "127.0.0.1", $p) }
    }
    $udp.Close()
}).AddArgument($stopFeed).AddArgument(@($gamePort, $otherPort))

$dsx = New-Object System.Net.Sockets.UdpClient($dsxPort)
$ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
$script:last = ""
$script:problems = @()
$app = $null

# Reads DSX for $ms; returns how many datagrams arrived, releases included.
function Read-Dsx([int]$ms) {
    $n = 0
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    do {
        while ($dsx.Available -gt 0) {
            $script:last = [Text.Encoding]::ASCII.GetString($dsx.Receive([ref]$ep))
            $n++
        }
        Start-Sleep -Milliseconds 20
    } while ($clock.ElapsedMilliseconds -lt $ms)
    $n
}

function Fail([string]$step, [string]$what) {
    $script:problems += "$step : $what"
    Write-Output "FAIL  $step : $what"
}

# The worker runs: commands (not just a release) arrive $afterMs from now.
function Assert-Commands([string]$step, [int]$afterMs = 1500) {
    [void](Read-Dsx $afterMs)
    $n = Read-Dsx 1000
    if ($n -lt 10 -or $script:last -eq $release) { Fail $step "no commands ($n datagrams in 1 s)" }
    else { Write-Output "ok    $step : commands ($n datagrams/s)" }
}

# The worker stops: the release is the last datagram and nothing follows it.
function Assert-Stopped([string]$step) {
    [void](Read-Dsx 2000)
    $n = Read-Dsx 2000
    if ($n) { Fail $step "still $n datagrams after 2 s" }
    elseif ($script:last -ne $release) { Fail $step "the last datagram is not the release" }
    else { Write-Output "ok    $step : released, then silence" }
}

function Find-Named($root, [string]$name) {
    $root.FindFirst("Descendants", (New-Object System.Windows.Automation.PropertyCondition(
                [System.Windows.Automation.AutomationElement]::NameProperty, $name)))
}

function Get-Json { Get-Content "$box\RacingDSX.json" -Raw | ConvertFrom-Json }

# Opens the App Check drop-down on the status bar and clicks "On" or "Off".
function Click-AppCheck([string]$item) {
    $button = Find-Named $window "App Check Enabled"
    if (-not $button) { $button = Find-Named $window "App Check Disabled" }
    if (-not $button) { throw "the App Check button was not found" }
    $button.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
    $menuItem = $null
    for ($i = 0; $i -lt 20 -and -not $menuItem; $i++) {
        $menuItem = Find-Named $button $item
        if (-not $menuItem) { Start-Sleep -Milliseconds 50 }
    }
    if (-not $menuItem) { throw "menu item '$item' was not found" }
    # Times the click until the window answers again.
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $menuItem.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 100
    $result = [IntPtr]::Zero
    [void][ToggleWin]::SendMessageTimeout($hwnd, 0, [IntPtr]::Zero, [IntPtr]::Zero, 0, 5000, [ref]$result)
    $script:blockedMs = $sw.ElapsedMilliseconds
}

function Assert-Saved([string]$step, [bool]$disabled) {
    Start-Sleep -Milliseconds 200
    $saved = (Get-Json).DisableAppCheck
    if ($saved -ne $disabled) { Fail $step "DisableAppCheck saved as $saved, expected $disabled" }
}

# Right-clicks a profile in the list and picks "Set Active".
function Set-Active([string]$name) {
    $lists = $window.FindAll("Descendants", (New-Object System.Windows.Automation.PropertyCondition(
                [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
                [System.Windows.Automation.ControlType]::List)))
    $item = $null
    foreach ($list in $lists) {
        $item = $list.FindAll("Children", [System.Windows.Automation.Condition]::TrueCondition) |
            Where-Object { $_.Current.Name -like "$name*" } | Select-Object -First 1
        if ($item) { break }
    }
    if (-not $item) { throw "profile '$name' was not found in the list" }
    $r = $item.Current.BoundingRectangle
    $origin = $list.Current.BoundingRectangle
    $point = [IntPtr](([int]($r.Y + $r.Height / 2 - $origin.Y) -shl 16) -bor [int]($r.X + 20 - $origin.X))
    $handle = [IntPtr]$list.Current.NativeWindowHandle
    [void][ToggleWin]::PostMessage($handle, 0x204, [IntPtr]2, $point)   # WM_RBUTTONDOWN
    [void][ToggleWin]::PostMessage($handle, 0x205, [IntPtr]0, $point)   # WM_RBUTTONUP
    # The context menu is a window of its own, so look through this process's top-level windows.
    $mine = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $app.Id)
    $menuItem = $null
    for ($i = 0; $i -lt 30 -and -not $menuItem; $i++) {
        Start-Sleep -Milliseconds 100
        foreach ($top in [System.Windows.Automation.AutomationElement]::RootElement.FindAll("Children", $mine)) {
            $menuItem = Find-Named $top "Set Active"
            if ($menuItem) { break }
        }
    }
    if (-not $menuItem) { throw "'Set Active' did not appear" }
    $menuItem.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

# The worker's telemetry socket tells which profile is running.
function Assert-Port([string]$step, [int]$port) {
    $bound = @(Get-NetUDPEndpoint -OwningProcess $app.Id -ErrorAction SilentlyContinue |
            Where-Object { $_.LocalPort -in $gamePort, $otherPort } | ForEach-Object { $_.LocalPort })
    if ($bound.Count -ne 1 -or $bound[0] -ne $port) { Fail $step "listening on '$bound', expected $port" }
}

try {
    $feed = $feeder.BeginInvoke()
    $app = Start-Process "$box\RacingDSX.exe" -WorkingDirectory $box -WindowStyle Minimized -PassThru
    $deadline = (Get-Date).AddSeconds(20)
    while ($app.MainWindowHandle -eq 0) {
        if ($app.HasExited -or (Get-Date) -gt $deadline) { throw "the app did not come up" }
        Start-Sleep -Milliseconds 200
        $app.Refresh()
    }
    Start-Sleep -Milliseconds 1000
    $app.Refresh()
    $hwnd = $app.MainWindowHandle
    # Restore without activating and push off screen: a minimized window has no UI tree.
    [void][ToggleWin]::ShowWindow($hwnd, 4)                                       # SW_SHOWNOACTIVATE
    [void][ToggleWin]::SetWindowPos($hwnd, [IntPtr]1, -4000, -4000, 0, 0, 0x11)   # bottom, no size, no activate
    Start-Sleep -Milliseconds 500
    $window = [System.Windows.Automation.AutomationElement]::FromHandle($hwnd)

    $n = Read-Dsx 2500
    if ($n) { Fail "start, check on" "$n datagrams with no game running" }
    else { Write-Output "ok    start, check on : no commands" }

    Click-AppCheck "Off"; Assert-Saved "Off #1" $true
    Assert-Commands "Off #1" 500

    Click-AppCheck "On"
    # The window must answer at once (upstream slept 1.1 s on the UI thread).
    if ($script:blockedMs -gt 800) { Fail "On #1" "window blocked for $($script:blockedMs) ms" }
    else { Write-Output "ok    On #1 : window answered after $($script:blockedMs) ms" }
    Assert-Saved "On #1" $false
    Assert-Stopped "On #1"

    Click-AppCheck "Off"; Assert-Saved "Off #2" $true
    Assert-Commands "Off #2, 4 s later" 4000

    Click-AppCheck "Off"                                   # already off
    Assert-Commands "Off while off" 500

    Click-AppCheck "On"; Assert-Saved "On #2" $false
    Assert-Stopped "On #2"
    $written = (Get-Item "$box\RacingDSX.json").LastWriteTimeUtc
    Click-AppCheck "On"                                    # already on
    Start-Sleep -Milliseconds 300
    if ((Get-Item "$box\RacingDSX.json").LastWriteTimeUtc -ne $written) { Fail "On while on" "config rewritten" }

    Click-AppCheck "Off"; Assert-Saved "Off #3" $true
    Assert-Commands "Off #3" 500

    Click-AppCheck "On"; Click-AppCheck "Off"; Click-AppCheck "On"; Click-AppCheck "Off"; Assert-Saved "quick clicks, Off last" $true
    Assert-Commands "quick clicks, Off last, 3 s later" 3000
    Click-AppCheck "On"; Click-AppCheck "Off"; Click-AppCheck "On"; Assert-Saved "quick clicks, On last" $false
    Assert-Stopped "quick clicks, On last"

    Set-Active "Other"; Assert-Saved "Set Active" $true
    Assert-Commands "Set Active, 3 s later" 3000
    Assert-Port "Set Active" $otherPort
    Click-AppCheck "Off"                                   # already off: the chosen profile stays
    Start-Sleep -Milliseconds 500
    Assert-Port "Off after Set Active" $otherPort
    Click-AppCheck "On"; Assert-Saved "On after Set Active" $false
    Assert-Stopped "On after Set Active"
}
catch {
    Fail "run" $_.Exception.Message
}
finally {
    $stopFeed.Set()
    if ($feed) { [void]$feeder.EndInvoke($feed) }
    $feeder.Dispose()
    if ($app -and -not $app.HasExited) {
        # Only our sandboxed copy, by id; killed only if it does not close by itself.
        [void]$app.CloseMainWindow()
        if (-not $app.WaitForExit(5000)) { Stop-Process -Id $app.Id -Force; $app.WaitForExit() }
    }
    $dsx.Close()
    Start-Sleep -Milliseconds 300
    Remove-Item $box -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output ""
if ($script:problems.Count) { Write-Output "FAILED: $($script:problems.Count) problems"; exit 1 }
Write-Output "PASSED"
exit 0
