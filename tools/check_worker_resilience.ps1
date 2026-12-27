# The worker releases the triggers when it stops, and survives bad packets and a busy port.
# REQ-OUTPUT-007 (release message, also on stop), REQ-TELEMETRY-005 (not repeated after the idle
# release), REQ-TELEMETRY-007 (a packet that cannot be processed), REQ-APP-004 (stopping is
# prompt). Black box, looks at what a RacingDSX exe sends to DSX. Exit code 1 on any failure.
#
#   powershell -ExecutionPolicy Bypass -File tools\check_worker_resilience.ps1 -ExePath <path to RacingDSX.exe>
#
# Scenarios run at the same time, each in its own sandbox in %TEMP% with its own config
# (default settings, app check off) and its own ports (game 5330-5335, DSX 6990-6995), so the
# real game, DSX and RacingDSX can stay open. Windows are closed the normal way, never killed
# unless they fail to exit. Needs no RacingDSX_exe\. Takes under a minute.
#
#   a   telemetry flowing, window closed: the release is the last datagram, sent once
#   b   started and closed without telemetry: nothing is sent
#   c   telemetry stops, idle release, window closed: no second release
#   d   264-byte packets mixed into Forza telemetry: commands keep coming
#   e1  telemetry port busy at start, freed later: commands arrive within 3 s, no restart
#   e2  window closed while the port is still busy: the process ends promptly

param(
    [Parameter(Mandatory = $true)][string]$ExePath,
    # Internal: set when the script starts itself to run one scenario.
    [string]$Scenario = ""
)

$ErrorActionPreference = "Stop"
$ExePath = (Resolve-Path $ExePath).Path
$names = 'a', 'b', 'c', 'd', 'e1', 'e2'

# ---------------------------------------------------------------- parent: run all at once
if (-not $Scenario) {
    $runDir = Join-Path $env:TEMP ("racingdsx_resilience_{0}_{1}" -f (Get-Date -Format "HHmmss"), $PID)
    New-Item -ItemType Directory -Force -Path $runDir | Out-Null
    Write-Output "exe: $ExePath"
    $children = foreach ($n in $names) {
        $p = Start-Process powershell -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput "$runDir\$n.out" -RedirectStandardError "$runDir\$n.err" `
            -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$($MyInvocation.MyCommand.Path)`"",
                "-ExePath", "`"$ExePath`"", "-Scenario", $n)
        $null = $p.Handle   # without this PowerShell 5.1 loses the exit code
        [pscustomobject]@{ Name = $n; Process = $p }
    }
    $failed = 0
    foreach ($c in $children) {
        if (-not $c.Process.WaitForExit(120000)) { Stop-Process -Id $c.Process.Id -Force }
        $c.Process.WaitForExit()
        Get-Content "$runDir\$($c.Name).out", "$runDir\$($c.Name).err"
        if ($c.Process.ExitCode -ne 0) { $failed++ }
    }
    Write-Output ""
    if ($failed) { Write-Output "FAILED: $failed of $($names.Count) scenarios"; exit 1 }
    Write-Output "PASSED: all $($names.Count) scenarios"
    exit 0
}

# ---------------------------------------------------------------- child: one scenario
$index = [Array]::IndexOf($names, $Scenario)
if ($index -lt 0) { throw "Unknown scenario '$Scenario'" }
$gamePort = 5330 + $index
$dsxPort = 6990 + $index
if (Get-NetUDPEndpoint -LocalPort $gamePort, $dsxPort -ErrorAction SilentlyContinue) {
    throw "[$Scenario] UDP $gamePort or $dsxPort is busy (another check still running?)."
}

$release = '{"instructions":[{"type":1,"parameters":[0,1,0,0,0]},{"type":1,"parameters":[0,2,0,0,0]}]}'

# Ordinary driving with the brake held, so the brake trigger is never in its released state.
function New-Packet([int]$i) {
    $b = New-Object byte[] 324
    function F([int]$o, [float]$v) { [BitConverter]::GetBytes($v).CopyTo($b, $o) }
    [BitConverter]::GetBytes([int]1).CopyTo($b, 0)          # IsRaceOn
    F 8 8000; F 12 800; F 16 (4000 + 10 * ($i % 100))
    for ($w = 0; $w -lt 4; $w++) {
        F (68 + 4 * $w) 0.4                                 # wheel on the ground
        F (100 + 4 * $w) (30 / 0.32)
    }
    F 256 30; F 260 150000
    $b[316] = 200
    , $b
}
$packets = 0..99 | ForEach-Object { , (New-Packet $_) }
$dirtPacket = New-Object byte[] 264

$box = Join-Path $env:TEMP ("racingdsx_resilience_{0}_{1}" -f $Scenario, $PID)
New-Item -ItemType Directory -Force -Path $box | Out-Null
Copy-Item $ExePath "$box\RacingDSX.exe"
Copy-Item (Join-Path (Split-Path $ExePath -Parent) "RacingDSX.dll.config") $box -ErrorAction SilentlyContinue

# Explicit default settings. TriggerMode 2 = Vibration, GameType 1 = Forza.
$config = @{
    DisableAppCheck = $true; VerboseLevel = 0; DSXPort = $dsxPort; DSXUpdateRateHz = 30; DefaultProfile = "Forza"
    Profiles        = @{ Forza = @{
            GameType = 1; IsEnabled = $true; Name = "Forza"; gameUDPPort = $gamePort
            executableNames = @("ForzaHorizon6"); RPMRedlineRatio = 0.9
            throttleSettings = @{
                TriggerMode = 2; GripLossValue = 0.6; EffectIntensity = 1.0; TurnAccelerationScale = 0.25
                ForwardAccelerationScale = 1.0; AccelerationLimit = 10; VibrationModeStart = 5; MinVibration = 5
                MaxVibration = 55; VibrationSmoothing = 1.0; MinStiffness = 255; MaxStiffness = 175
                MinResistance = 0; MaxResistance = 3; ResistanceSmoothing = 0.9
            }
            brakeSettings = @{
                TriggerMode = 2; EffectIntensity = 1.0; GripLossValue = 0.05; VibrationStart = 0
                VibrationModeStart = 30; MinVibration = 15; MaxVibration = 20; VibrationSmoothing = 1.0
                MinStiffness = 150; MaxStiffness = 5; MinResistance = 0; MaxResistance = 7; ResistanceSmoothing = 0.4
            }
        }
    }
}
$config | ConvertTo-Json -Depth 6 | Out-File "$box\RacingDSX.json" -Encoding utf8

$dsx = New-Object System.Net.Sockets.UdpClient($dsxPort)
$ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
$game = New-Object System.Net.Sockets.UdpClient
$game.Connect("127.0.0.1", $gamePort)
$received = New-Object System.Collections.Generic.List[object]   # arrival ms, json
$clock = [System.Diagnostics.Stopwatch]::StartNew()
$problems = @()
$info = ""
$app = $null
$blocker = $null

function Now { $clock.Elapsed.TotalMilliseconds }

function Read-Dsx {
    while ($dsx.Available -gt 0) {
        $json = [Text.Encoding]::ASCII.GetString($dsx.Receive([ref]$ep))
        $received.Add([pscustomobject]@{ Ms = (Now); Json = $json })
    }
}

# Reads DSX for $ms; with -Telemetry also streams ~60 packets/s, every $dirtEvery-th one a
# 264-byte Dirt packet. Ends early once -Until returns true.
function Invoke-For([double]$ms, [switch]$Telemetry, [int]$dirtEvery = 0, [scriptblock]$Until = $null) {
    $end = (Now) + $ms
    $i = 0
    while ((Now) -lt $end) {
        if ($Telemetry) {
            $i++
            $b = if ($dirtEvery -and $i % $dirtEvery -eq 0) { $dirtPacket } else { $packets[$i % 100] }
            [void]$game.Send($b, $b.Length)
        }
        Start-Sleep -Milliseconds 15
        Read-Dsx
        if ($Until -and (& $Until)) { return }
    }
}

function Start-App {
    $script:app = Start-Process "$box\RacingDSX.exe" -WorkingDirectory $box -WindowStyle Minimized -PassThru
    $deadline = (Get-Date).AddSeconds(20)
    while ($true) {
        $app.Refresh()
        # With the port taken by the test, the window is all there is to wait for.
        if ($app.MainWindowHandle -ne 0 -and ($blocker -or
                (Get-NetUDPEndpoint -LocalPort $gamePort -ErrorAction SilentlyContinue))) { break }
        if ($app.HasExited -or (Get-Date) -gt $deadline) { throw "[$Scenario] the app did not come up" }
        Start-Sleep -Milliseconds 200
    }
    Invoke-For 1000
}

# Closes the window the way the user does, keeping telemetry flowing if asked to.
function Close-App([switch]$Telemetry, [double]$limitMs = 3000) {
    $start = Now
    if (-not $app.CloseMainWindow()) { $script:problems += "the window could not be asked to close"; return }
    Invoke-For 10000 -Telemetry:$Telemetry -Until { $app.HasExited }
    $took = (Now) - $start
    if (-not $app.HasExited) { $script:problems += "the process did not exit" }
    elseif ($took -gt $limitMs) { $script:problems += "took {0:N0} ms to exit, limit {1:N0}" -f $took, $limitMs }
    Invoke-For 500
    $script:info += "closed in {0:N0} ms, " -f $took
}

function Test-ReleaseOnceAndLast {
    $count = @($received | Where-Object { $_.Json -eq $release }).Count
    if ($count -ne 1) { $script:problems += "release sent $count times, expected once" }
    if ($received.Count -and $received[$received.Count - 1].Json -ne $release) {
        $script:problems += "the last datagram is not the release"
    }
}

try {
    if ($Scenario -like 'e*') { $blocker = New-Object System.Net.Sockets.UdpClient($gamePort) }
    Start-App

    switch ($Scenario) {
        'a' {
            Invoke-For 2000 -Telemetry
            if (-not $received.Count) { $problems += "no commands while driving" }
            elseif (($received[$received.Count - 1].Json | ConvertFrom-Json).instructions[1].parameters[2] -eq 0) {
                $problems += "brake trigger already released while driving, nothing to test"
            }
            Close-App -Telemetry
            Test-ReleaseOnceAndLast
        }
        'b' {
            Close-App
            if ($received.Count) { $problems += "$($received.Count) datagrams sent without telemetry" }
        }
        'c' {
            Invoke-For 1000 -Telemetry
            Invoke-For 2000
            if (-not @($received | Where-Object { $_.Json -eq $release }).Count) { $problems += "no idle release, so nothing to test" }
            Close-App
            Test-ReleaseOnceAndLast
        }
        'd' {
            Invoke-For 1000 -Telemetry
            $mixed = Now
            Invoke-For 3000 -Telemetry -dirtEvery 5
            $clean = Now
            Invoke-For 2000 -Telemetry
            $inMixed = @($received | Where-Object { $_.Ms -gt $mixed + 1000 -and $_.Ms -le $clean }).Count
            $after = @($received | Where-Object { $_.Ms -gt $clean + 500 }).Count
            if (-not $inMixed) { $problems += "no commands while Dirt packets were mixed in" }
            if (-not $after) { $problems += "no commands after the Dirt packets" }
            $info = "$inMixed datagrams during the mix, $after after it, "
            Close-App
        }
        'e1' {
            Invoke-For 4000 -Telemetry   # still busy: the telemetry goes to the test's own socket
            if ($received.Count) { $problems += "commands while the port was busy" }
            $blocker.Close(); $blocker = $null
            $freed = Now
            Invoke-For 6000 -Telemetry -Until { $received.Count -gt 0 }
            if (-not $received.Count) {
                $problems += "nothing within 6 s of freeing the port"
            } else {
                $after = ($received[0].Ms - $freed) / 1000
                $info = "commands {0:N1} s after the port was freed, " -f $after
                if ($after -gt 3.0) { $problems += "first command {0:N1} s after the port was freed, limit 3" -f $after }
            }
            Close-App -Telemetry
        }
        'e2' {
            Invoke-For 3000
            # Below the 1.5 s the window waits for the worker, or a stuck worker would pass.
            Close-App -limitMs 1200
            if ($received.Count) { $problems += "$($received.Count) datagrams sent without telemetry" }
        }
    }
} finally {
    if ($app -and -not $app.HasExited) { Stop-Process -Id $app.Id -Force }   # only our sandboxed copy
    if ($blocker) { $blocker.Close() }
    $game.Close(); $dsx.Close()
}

if ($problems.Count) {
    Write-Output ("FAIL {0,-3} {1}" -f $Scenario, ($problems -join '; '))
    exit 1
}
Write-Output ("PASS {0,-3} {1}{2} datagrams" -f $Scenario, $info, $received.Count)
exit 0
