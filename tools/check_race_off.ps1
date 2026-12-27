# REQ-TELEMETRY-006: "no race" = IsRaceOn 0, or telemetry frozen for 1.5 s of real time (same
# RPM, Power <= 0, and speed < 1 m/s or unchanged). Checks what the LEFT (brake) trigger of a
# RacingDSX exe receives, black box. Exit code 1 on any failure.
#
#   powershell -ExecutionPolicy Bypass -File tools\check_race_off.ps1 -ExePath <path to RacingDSX.exe>
#
# Scenarios run at the same time, each in its own sandbox in %TEMP% with its own config
# (default settings, app check off) and its own ports (game 5320-5325, DSX 6980-6985), so the
# real game, DSX and RacingDSX can stay open. Needs no RacingDSX_exe\. Takes under a minute.
#
#   a   recorded asphalt stop, every packet twice (~175/s): never released while braking locked
#   b60, b170  standing car, constant RPM, Power 0: released after ~1.5 s at 60 and 170 packets/s
#   c   idle RPM, Power 0, wheels locked, speed falling for 4 s: vibration to the end
#   d   identical packets at nonzero speed: released after ~1.5 s
#   e   1.5 s pause, then the same RPM: the first packet after it does not release

param(
    [Parameter(Mandatory = $true)][string]$ExePath,
    # Internal: set when the script starts itself to run one scenario.
    [string]$Scenario = ""
)

$ErrorActionPreference = "Stop"
$tools = Split-Path $MyInvocation.MyCommand.Path -Parent
$root = Split-Path $tools -Parent
$ExePath = (Resolve-Path $ExePath).Path
$recording = "$root\recordings\asphalt_20261011_200450.fzrec"
$names = 'a', 'b60', 'b170', 'c', 'd', 'e'

# ---------------------------------------------------------------- parent: run all at once
if (-not $Scenario) {
    $runDir = Join-Path $env:TEMP ("racingdsx_raceoff_{0}_{1}" -f (Get-Date -Format "HHmmss"), $PID)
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
$gamePort = 5320 + $index
$dsxPort = 6980 + $index
if (Get-NetUDPEndpoint -LocalPort $gamePort, $dsxPort -ErrorAction SilentlyContinue) {
    throw "[$Scenario] UDP $gamePort or $dsxPort is busy (another check still running?)."
}

# Sleep(1) must really be about 1 ms, or the packet rates below are fiction.
Add-Type -Namespace Win32 -Name Timer -MemberDefinition '[DllImport("winmm.dll")] public static extern uint timeBeginPeriod(uint ms);'
[void][Win32.Timer]::timeBeginPeriod(1)

# The schedule: what to send and when (ms). Locked = recorded braking with a locked wheel.
$plan = New-Object System.Collections.Generic.List[object]
function Add-Packet([double]$ms, [byte[]]$bytes, [string]$phase, [bool]$locked = $false) {
    $plan.Add([pscustomobject]@{ Ms = $ms; Bytes = $bytes; Phase = $phase; Locked = $locked; Sent = 0.0 })
}

function New-Packet([float]$rpm, [float]$speed, [float]$power, [int]$brake, [switch]$LockWheels) {
    $b = New-Object byte[] 324
    function F([int]$o, [float]$v) { [BitConverter]::GetBytes($v).CopyTo($b, $o) }
    [BitConverter]::GetBytes([int]1).CopyTo($b, 0)          # IsRaceOn
    F 8 8000; F 12 800; F 16 $rpm
    for ($w = 0; $w -lt 4; $w++) {
        F (68 + 4 * $w) 0.4                                 # wheel on the ground
        F (100 + 4 * $w) $(if ($LockWheels) { 0 } else { $speed / 0.32 })
    }
    F 256 $speed; F 260 $power
    $b[316] = [byte]$brake
    , $b
}

# Half a second of ordinary driving, so every synthetic scenario starts "in race".
function Add-Driving {
    for ($i = 0; $i -lt 50; $i++) { Add-Packet ($i * 10) (New-Packet (4000 + $i * 10) 30 150000 0) 'drive' }
}

# $seconds of packets at $rate, starting at $startMs; $make gets the fraction 0..1.
function Add-Phase([double]$startMs, [double]$seconds, [int]$rate, [string]$phase, [scriptblock]$make) {
    $count = [int]($seconds * $rate)
    for ($i = 0; $i -lt $count; $i++) {
        Add-Packet ($startMs + $i * 1000.0 / $rate) (& $make ($i / $count)) $phase
    }
}

switch -Regex ($Scenario) {
    '^a$' {
        $reader = New-Object System.IO.BinaryReader([System.IO.File]::OpenRead($recording))
        if ([Text.Encoding]::ASCII.GetString($reader.ReadBytes(6)) -ne "FZREC1") { throw "Not a .fzrec file" }
        $recorded = New-Object System.Collections.Generic.List[object]
        $first = $null
        while ($reader.BaseStream.Position -lt $reader.BaseStream.Length) {
            $t = $reader.ReadDouble(); $len = $reader.ReadInt32(); $b = $reader.ReadBytes($len)
            if ($b.Length -ne $len) { break }
            if ($null -eq $first) { $first = $t }
            $t -= $first
            if ($t -ge 48 -and $t -le 59) { $recorded.Add(@(($t - 48), $b)) }
        }
        $reader.Dispose()
        for ($i = 0; $i -lt $recorded.Count; $i++) {
            $ms = $recorded[$i][0] * 1000; $b = $recorded[$i][1]
            $next = if ($i + 1 -lt $recorded.Count) { $recorded[$i + 1][0] * 1000 } else { $ms + 12 }
            $speed = [BitConverter]::ToSingle($b, 256)
            $locked = $false
            if ($speed -ge 3 -and $b[316] -gt 30) {
                for ($w = 0; $w -lt 4; $w++) {
                    if ([Math]::Abs([BitConverter]::ToSingle($b, 100 + 4 * $w)) * 0.32 / $speed -lt 0.35) { $locked = $true }
                }
            }
            # The copy goes halfway to the next packet: back to back, the app would drop it.
            Add-Packet $ms $b 'rec' $locked
            Add-Packet (($ms + $next) / 2) $b 'rec' $locked
        }
    }
    '^b(\d+)$' {
        Add-Driving
        $p = New-Packet 800 0 0 0
        Add-Phase 500 3.5 ([int]$Matches[1]) 'test' { $p }.GetNewClosure()
    }
    '^c$' {
        Add-Driving
        Add-Phase 500 4 170 'test' { param($f) New-Packet 800 ([float](40 - 36 * $f)) 0 200 -LockWheels }
    }
    '^d$' {
        Add-Driving
        $p = New-Packet 800 20 0 100
        Add-Phase 500 3.5 140 'test' { $p }.GetNewClosure()
    }
    '^e$' {
        Add-Driving
        $p = New-Packet 800 0 0 0
        Add-Phase 500 1.0 100 'before' { $p }.GetNewClosure()
        Add-Phase 3000 1.0 100 'after' { $p }.GetNewClosure()
    }
}

$box = Join-Path $env:TEMP ("racingdsx_raceoff_{0}_{1}" -f $Scenario, $PID)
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
$left = New-Object System.Collections.Generic.List[object]   # left trigger: arrival ms, mode
$clock = New-Object System.Diagnostics.Stopwatch

function Read-Dsx {
    while ($dsx.Available -gt 0) {
        $json = [Text.Encoding]::ASCII.GetString($dsx.Receive([ref]$ep))
        $ms = $clock.Elapsed.TotalMilliseconds
        foreach ($ins in ($json | ConvertFrom-Json).instructions) {
            if ($ins.type -eq 1 -and $ins.parameters[1] -eq 1) {
                $left.Add([pscustomobject]@{ Ms = $ms; Mode = [int]$ins.parameters[2] })
            }
        }
    }
}

$app = Start-Process "$box\RacingDSX.exe" -WorkingDirectory $box -PassThru
try {
    $deadline = (Get-Date).AddSeconds(20)
    while (-not (Get-NetUDPEndpoint -LocalPort $gamePort -ErrorAction SilentlyContinue)) {
        if ((Get-Date) -gt $deadline) { throw "[$Scenario] the app never opened UDP $gamePort" }
        Start-Sleep -Milliseconds 200
    }

    $clock.Start()
    foreach ($s in $plan) {
        while ($true) {
            Read-Dsx
            $wait = $s.Ms - $clock.Elapsed.TotalMilliseconds
            if ($wait -le 0) { break }
            if ($wait -gt 2) { [System.Threading.Thread]::Sleep(1) }
        }
        [void]$game.Send($s.Bytes, $s.Bytes.Length)
        $s.Sent = $clock.Elapsed.TotalMilliseconds
    }
    $end = $clock.Elapsed.TotalMilliseconds
    while ($clock.Elapsed.TotalMilliseconds -lt $end + 150) { Read-Dsx; [System.Threading.Thread]::Sleep(1) }
} finally {
    Stop-Process -Id $app.Id -Force   # only our sandboxed copy
    $game.Close(); $dsx.Close()
}

# Verdict. Mode 0 = released, 12 = vibration, 13 = resistance.
$problems = @()
function Get-Phase($name) { @($plan | Where-Object { $_.Phase -eq $name }) }

# A sender that could not keep its schedule invalidates the run.
$late = @($plan | Where-Object { $_.Sent - $_.Ms -gt 50 }).Count
if ($late -gt $plan.Count / 50) { $problems += "sender too slow: $late of $($plan.Count) packets over 50 ms late" }
if (-not $left.Count) { $problems += "nothing received from the app" }
$info = ""

if ($left.Count) {
    switch -Regex ($Scenario) {
        '^a$' {
            # Every 10 ms: braking with locked wheels for the last 100 ms (send slot and latency)
            # and the trigger's current state is "released" = failure.
            $checked = 0; $bad = @(); $i = 0; $k = -1; $since = $null
            for ($t = 0.0; $t -le $plan[$plan.Count - 1].Sent; $t += 10) {
                while ($i -lt $plan.Count -and $plan[$i].Sent -le $t) {
                    if (-not $plan[$i].Locked) { $since = $null } elseif ($null -eq $since) { $since = $plan[$i].Sent }
                    $i++
                }
                while ($k + 1 -lt $left.Count -and $left[$k + 1].Ms -le $t) { $k++ }
                if ($k -lt 0 -or $null -eq $since -or $t - $since -lt 100) { continue }
                $checked++
                if ($left[$k].Mode -eq 0) { $bad += $t }
            }
            $rate = $plan.Count / ($plan[$plan.Count - 1].Sent / 1000)
            $info = "{0:N0} packets/s, {1:N1} s of locked braking checked" -f $rate, ($checked / 100)
            if ($checked -lt 100) { $problems += "less than 1 s of locked braking was checked" }
            if ($bad.Count) { $problems += "released for {0:N2} s while braking locked, from t={1:N2} s of the recording" -f ($bad.Count / 100), (48 + $bad[0] / 1000) }
        }
        '^(b\d+|d)$' {
            $test = Get-Phase 'test'
            $start = $test[0].Sent
            $release = $left | Where-Object { $_.Ms -ge $start -and $_.Mode -eq 0 } | Select-Object -First 1
            $rate = ($test.Count - 1) / (($test[-1].Sent - $start) / 1000)
            if (-not $release) {
                $problems += "never released"
            } else {
                $after = ($release.Ms - $start) / 1000
                $info = "{0:N0} packets/s, released after {1:N2} s" -f $rate, $after
                if ($after -lt 1.4 -or $after -gt 2.0) { $problems += "released after {0:N2} s, expected 1.4-2.0" -f $after }
                if ($left[$left.Count - 1].Mode -ne 0) { $problems += "not released at the end" }
            }
        }
        '^c$' {
            $test = Get-Phase 'test'
            $seen = @($left | Where-Object { $_.Ms -ge $test[0].Sent + 200 })
            $other = @($seen | Where-Object { $_.Mode -ne 12 })
            $info = "{0} left-trigger packets after the onset" -f $seen.Count
            if (-not $seen.Count) { $problems += "no packets during the stop" }
            if ($other.Count) { $problems += "vibration lost after {0:N2} s (mode {1})" -f (($other[0].Ms - $test[0].Sent) / 1000), $other[0].Mode }
        }
        '^e$' {
            $before = Get-Phase 'before'; $after = Get-Phase 'after'
            $resume = $after[0].Sent
            $idle = @($left | Where-Object { $_.Ms -gt $before[-1].Sent + 100 -and $_.Ms -lt $resume -and $_.Mode -eq 0 })
            $seen = @($left | Where-Object { $_.Ms -ge $resume -and $_.Ms -le $resume + 400 })
            if (-not $idle.Count) { $problems += "no idle release during the pause, so the pause was not exercised" }
            if (-not $seen.Count) { $problems += "nothing sent right after the pause" }
            if (@($seen | Where-Object { $_.Mode -eq 0 }).Count) { $problems += "released right after the pause" }
            $info = "{0:N1} s pause" -f (($resume - $before[-1].Sent) / 1000)
        }
    }
}

if ($problems.Count) {
    Write-Output ("FAIL {0,-5} {1}" -f $Scenario, ($problems -join '; '))
    exit 1
}
Write-Output ("PASS {0,-5} {1}" -f $Scenario, $info)
exit 0
