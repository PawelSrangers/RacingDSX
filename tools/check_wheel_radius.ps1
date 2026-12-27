# Wheel radius of the Forza parsers (ADR-0019): learned early, without coasting, and forgotten when
# the car changes. Checks what the triggers of a RacingDSX exe receive, black box, synthetic
# telemetry. Exit code 1 on any failure.
#
#   powershell -ExecutionPolicy Bypass -File tools\check_wheel_radius.ps1 -ExePath <path to RacingDSX.exe>
#
# Covers REQ-BRAKE-013 and the car change in REQ-THROTTLE-007 (ADR-0019).
#
# The scenarios run at the same time, each with its own sandbox in %TEMP%, its own config (default
# settings, app check off) and ports (game 5350-5359 without 5353 and 5355, DSX 7010-7015), so the real game, DSX and
# RacingDSX can stay open. Needs no RacingDSX_exe\. Takes under a minute.
#
#   a     learns 0.42 m wheels, then another CarOrdinal with 0.32 m wheels: no throttle vibration
#   b     learns 0.42 m, out-of-race packets (ordinal 0), same car, 25% spin on all wheels: vibration
#   c     fresh start, 0.38 m, never coasts, rear wheels spin 25% at throttle 128: vibration in 2 s
#   c311  as c, with 311-byte Forza Motorsport packets (dash section not shifted)
#   d     as a, with ordinals 4266 and 4522, which share their low byte
#   e     after a car change to 0.32 m: full braking, rolling = no lock vibration, locked = vibration

param(
    [Parameter(Mandatory = $true)][string]$ExePath
)

$ErrorActionPreference = "Stop"
$ExePath = (Resolve-Path $ExePath).Path
$names = 'a', 'b', 'c', 'c311', 'd', 'e'
# 5353 and 5355 are left out: Windows (mDNS, LLMNR) and browsers hold them.
$gamePorts = 5350, 5351, 5352, 5354, 5356, 5359
$dsxPorts = @(for ($n = 0; $n -lt $names.Count; $n++) { 7010 + $n })
if (Get-NetUDPEndpoint -LocalPort ($gamePorts + $dsxPorts) -ErrorAction SilentlyContinue) {
    throw "UDP 5350-5359 / 7010-7015 are busy (another check still running?)."
}

# ---------------------------------------------------------------- the schedule
$plan = New-Object System.Collections.Generic.List[object]
$script:rpm = 0

# $Front / $Rear: wheel surface speed as a share of car speed (1 = rolling, 0 = locked).
function New-Packet([int]$car, [double]$radius, [int]$throttle, [int]$brake = 0,
    [double]$Front = 1, [double]$Rear = 1, [int]$Length = 324) {
    $b = New-Object byte[] $Length
    $dash = if ($Length -eq 324) { 12 } else { 0 }
    $speed = 20
    function F([int]$o, [double]$v) { [BitConverter]::GetBytes([float]$v).CopyTo($b, $o) }
    [BitConverter]::GetBytes([int]1).CopyTo($b, 0)                  # IsRaceOn
    F 8 8000; F 12 800; F 16 (3000 + ($script:rpm++ % 500))         # RPM, never frozen
    for ($w = 0; $w -lt 4; $w++) {
        $share = if ($w -lt 2) { $Front } else { $Rear }
        F (68 + 4 * $w) 0.4                                         # wheel on the ground
        F (84 + 4 * $w) ($share - 1)                                # slip ratio
        F (100 + 4 * $w) ($speed * $share / $radius)                # rad/s
    }
    [BitConverter]::GetBytes([int]$car).CopyTo($b, 212)             # CarOrdinal
    F (244 + $dash) $speed; F (248 + $dash) 50000                   # speed, power
    $b[303 + $dash] = [byte]$throttle
    $b[304 + $dash] = [byte]$brake
    , $b
}

# $seconds of packets at 50/s. $make builds one packet.
function Add-Phase([string]$scenario, [string]$phase, [double]$seconds, [scriptblock]$make) {
    $start = $script:clockMs[$scenario]
    $count = [int]($seconds * 50)
    for ($i = 0; $i -lt $count; $i++) {
        $plan.Add([pscustomobject]@{ Scenario = $scenario; Phase = $phase; Ms = $start + $i * 20; Bytes = (& $make); Sent = 0.0 })
    }
    $script:clockMs[$scenario] = $start + $count * 20
}

$script:clockMs = @{}
foreach ($n in $names) { $script:clockMs[$n] = 0 }

# Coasting on 0.42 m wheels: brake 0, light throttle.
Add-Phase a learn 3 { New-Packet 100 0.42 40 }
Add-Phase a test 2 { New-Packet 200 0.32 128 }

Add-Phase b learn 3 { New-Packet 100 0.42 40 }
Add-Phase b menu 0.5 { , (New-Object byte[] 324) }
Add-Phase b test 1.5 { New-Packet 100 0.42 128 -Front 1.25 -Rear 1.25 }

Add-Phase c test 3 { New-Packet 100 0.38 128 -Rear 1.25 }
Add-Phase c311 test 3 { New-Packet 100 0.38 128 -Rear 1.25 -Length 311 }

Add-Phase d learn 3 { New-Packet 4266 0.42 40 }
Add-Phase d test 2 { New-Packet 4522 0.32 128 }

Add-Phase e learn 3 { New-Packet 100 0.42 40 }
Add-Phase e rolling 1.5 { New-Packet 200 0.32 0 255 }
Add-Phase e locked 1 { New-Packet 200 0.32 0 255 -Front 0 -Rear 0 }

$schedule = @($plan | Sort-Object Ms)

# ---------------------------------------------------------------- run
# Sleep(1) must really be about 1 ms, or the packet rates above are fiction.
Add-Type -Namespace Win32 -Name Timer -MemberDefinition '[DllImport("winmm.dll")] public static extern uint timeBeginPeriod(uint ms);'
[void][Win32.Timer]::timeBeginPeriod(1)

$runDir = Join-Path $env:TEMP ("racingdsx_radius_{0}_{1}" -f (Get-Date -Format "HHmmss"), $PID)
$apps = @()
$dsx = @{}
$game = @{}
$seen = @{}   # per scenario: trigger states received (arrival ms, trigger 1 = left / 2 = right, mode)
$clock = New-Object System.Diagnostics.Stopwatch
$ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
$pattern = [regex]'"type":1,"parameters":\[0,([12]),(\d+)'

function Read-Dsx {
    foreach ($n in $names) {
        while ($dsx[$n].Available -gt 0) {
            $json = [Text.Encoding]::ASCII.GetString($dsx[$n].Receive([ref]$ep))
            $ms = $clock.Elapsed.TotalMilliseconds
            foreach ($m in $pattern.Matches($json)) {
                $seen[$n].Add([pscustomobject]@{ Ms = $ms; Trigger = [int]$m.Groups[1].Value; Mode = [int]$m.Groups[2].Value })
            }
        }
    }
}

try {
    for ($k = 0; $k -lt $names.Count; $k++) {
        $n = $names[$k]
        $seen[$n] = New-Object System.Collections.Generic.List[object]
        $dsx[$n] = New-Object System.Net.Sockets.UdpClient($dsxPorts[$k])
        $game[$n] = New-Object System.Net.Sockets.UdpClient
        $game[$n].Connect("127.0.0.1", $gamePorts[$k])

        $box = "$runDir\$n"
        New-Item -ItemType Directory -Force -Path $box | Out-Null
        Copy-Item $ExePath "$box\RacingDSX.exe"
        Copy-Item (Join-Path (Split-Path $ExePath -Parent) "RacingDSX.dll.config") $box -ErrorAction SilentlyContinue
        # Explicit default settings. TriggerMode 2 = Vibration, GameType 1 = Forza.
        $config = @{
            DisableAppCheck = $true; VerboseLevel = 0; DSXPort = $dsxPorts[$k]; DSXUpdateRateHz = 30; DefaultProfile = "Forza"
            Profiles        = @{ Forza = @{
                    GameType = 1; IsEnabled = $true; Name = "Forza"; gameUDPPort = $gamePorts[$k]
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
        $apps += Start-Process "$box\RacingDSX.exe" -WorkingDirectory $box -PassThru
    }

    $deadline = (Get-Date).AddSeconds(30)
    while (@(Get-NetUDPEndpoint -LocalPort $gamePorts -ErrorAction SilentlyContinue).Count -lt $names.Count) {
        if ((Get-Date) -gt $deadline) { throw "The app never opened all of its game ports" }
        Start-Sleep -Milliseconds 200
    }

    $clock.Start()
    foreach ($s in $schedule) {
        while ($true) {
            Read-Dsx
            $wait = $s.Ms - $clock.Elapsed.TotalMilliseconds
            if ($wait -le 0) { break }
            if ($wait -gt 2) { [System.Threading.Thread]::Sleep(1) }
        }
        [void]$game[$s.Scenario].Send($s.Bytes, $s.Bytes.Length)
        $s.Sent = $clock.Elapsed.TotalMilliseconds
    }
    $end = $clock.Elapsed.TotalMilliseconds
    while ($clock.Elapsed.TotalMilliseconds -lt $end + 150) { Read-Dsx; [System.Threading.Thread]::Sleep(1) }
} finally {
    # Only the sandboxed copies started above.
    foreach ($a in $apps) {
        Stop-Process -Id $a.Id -Force -ErrorAction SilentlyContinue
        [void]$a.WaitForExit(10000)
    }
    foreach ($s in @($dsx.Values) + @($game.Values)) { $s.Close() }
    Remove-Item $runDir -Recurse -Force -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------- verdict. Mode 12 = vibration.
$script:problems = @()

# What a trigger got during a phase, from 100 ms in (send slot and latency) to its end.
function Get-States([string]$n, [string]$phase, [int]$trigger) {
    $packets = @($plan | Where-Object { $_.Scenario -eq $n -and $_.Phase -eq $phase })
    $from = $packets[0].Sent
    $next = $plan | Where-Object { $_.Scenario -eq $n -and $_.Ms -gt $packets[-1].Ms } | Select-Object -First 1
    $to = if ($next) { $next.Sent } else { $packets[-1].Sent + 100 }
    $all = @($seen[$n] | Where-Object { $_.Trigger -eq $trigger })
    $before = @($all | Where-Object { $_.Ms -lt $from + 100 } | Select-Object -Last 1)
    $during = @($all | Where-Object { $_.Ms -ge $from + 100 -and $_.Ms -le $to })
    [pscustomobject]@{ Start = $from; All = @($before + $during); During = $during }
}

function Test-Quiet([string]$n, [string]$phase, [int]$trigger) {
    $s = Get-States $n $phase $trigger
    if (-not $s.During.Count) { $script:problems += "${n}: nothing received during '$phase'"; return }
    $vib = @($s.All | Where-Object { $_.Mode -eq 12 })
    if ($vib.Count) { $script:problems += "{0}: vibration during '{1}', {2:N2} s in" -f $n, $phase, (($vib[0].Ms - $s.Start) / 1000) }
}

function Test-Vibrates([string]$n, [string]$phase, [int]$trigger, [double]$within) {
    $s = Get-States $n $phase $trigger
    $first = $s.All | Where-Object { $_.Mode -eq 12 } | Select-Object -First 1
    if (-not $first) { $script:problems += "${n}: no vibration during '$phase'"; return }
    $after = ($first.Ms - $s.Start) / 1000
    if ($after -gt $within) { $script:problems += "{0}: vibration only after {1:N2} s of '{2}', expected within {3} s" -f $n, $after, $phase, $within }
}

$late = @($plan | Where-Object { $_.Sent - $_.Ms -gt 50 }).Count
if ($late -gt $plan.Count / 50) { $script:problems += "sender too slow: $late of $($plan.Count) packets over 50 ms late" }

Write-Output "exe: $ExePath"
foreach ($n in $names) {
    $count = $script:problems.Count
    switch ($n) {
        { $_ -in 'a', 'd' } { Test-Quiet $n test 2 }
        'b' { Test-Vibrates b test 2 0.5 }
        { $_ -in 'c', 'c311' } { Test-Vibrates $n test 2 2 }
        'e' { Test-Quiet e rolling 1; Test-Vibrates e locked 1 0.5 }
    }
    if ($script:problems.Count -eq $count) { Write-Output "PASS $n" }
}

if ($script:problems.Count) {
    $script:problems | ForEach-Object { Write-Output "FAIL $_" }
    Write-Output "FAILED"
    exit 1
}
Write-Output "PASSED"
exit 0
