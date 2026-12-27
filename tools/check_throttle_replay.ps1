# Throttle vibration from real wheelspin (ADR-0018). Replays four real recordings through a
# RacingDSX exe and checks what the RIGHT (throttle) trigger receives, black box. Exit code 1
# on any failure.
#
#   powershell -ExecutionPolicy Bypass -File tools\check_throttle_replay.ps1 -ExePath <path to RacingDSX.exe>
#
# Covers ADR-0018 R1-R4 (spec IDs REQ-THROTTLE-003/004/005 as changed by the matching spec PR).
#
# The exe starts from a 0.32 m wheel radius and learns the real one only while cruising (off the
# brake, light throttle), which a recording of hard driving may not contain for half a minute.
# So each replay is preceded by 1 s of synthetic cruise with the recording's own radius: the app
# as it is after some ordinary driving. -ColdStart skips it and shows a freshly started app
# (gravel then fails, see ADR-0018).
#
# Spin is computed here from the recording, independently of the exe: wheel radius = median of
# speed / wheel rotation while free-rolling, excess = (wheel ground speed - speed) / max(speed, 3),
# largest over grounded wheels; spin starts at 0.20, ends below 0.15, needs throttle > 5.
# Shares are time-weighted. Up to 50 ms after a spin starts (send slot and latency) and 100 ms
# after it ends (held vibration) are not counted.
#
# Pass: vibration >= 95% of spin time in every recording; bwm_halfthrottle_asphalt: vibration
# outside spin <= 2%; bmw_corner_asphalt: front slide (mean front combined slip > 0.6) with
# throttle and no spin gives a stiff or vibrating trigger >= 95% of the time.
#
# The four replays run at the same time, each with its own sandbox in %TEMP%, its own config
# (default settings, app check off) and ports (game 5340-5343, DSX 7000-7003), so the real game,
# DSX and RacingDSX can stay open. Needs no RacingDSX_exe\. Takes about 90 s.

param(
    [Parameter(Mandatory = $true)][string]$ExePath,
    [switch]$ColdStart
)

$ErrorActionPreference = "Stop"
$tools = Split-Path $MyInvocation.MyCommand.Path -Parent
$root = Split-Path $tools -Parent
$ExePath = (Resolve-Path $ExePath).Path
$names = 'bmw_fullthrottle_gravel', 'bmw_halfthrottle_gravel', 'bwm_halfthrottle_asphalt', 'bmw_corner_asphalt'
$recordings = foreach ($n in $names) {
    $f = @(Get-ChildItem "$root\recordings\${n}_*.fzrec")
    if ($f.Count -ne 1) { throw "Expected one recording recordings\${n}_*.fzrec, found $($f.Count)" }
    $f[0].FullName
}

Add-Type -ReferencedAssemblies System -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

public class ThrottleReplay
{
    [DllImport("winmm.dll")] static extern uint timeBeginPeriod(uint ms);

    class Packet { public double Ms; public byte[] Bytes; public double Sent; }
    class State { public double Ms; public int Kind; }   // 0 = soft, 1 = stiff, 2 = vibration

    readonly List<Packet> packets = new List<Packet>();
    readonly List<State> states = new List<State>();
    public int GamePort, DsxPort;
    public string Error;
    UdpClient dsx;

    public double SpinSec, SpinVib, SpinStiff, SpinSoft;
    public double OutSec, OutVib, OutStiff, OutSoft;
    public double SlideSec, SlideHard;
    public int Late, Received, Count;
    int warmup;
    public float[] Radius = new float[4];

    static float F(byte[] b, int o) { return BitConverter.ToSingle(b, o); }

    public ThrottleReplay(string path, int gamePort, int dsxPort, bool warmUp)
    {
        GamePort = gamePort; DsxPort = dsxPort;
        using (var r = new BinaryReader(File.OpenRead(path)))
        {
            if (Encoding.ASCII.GetString(r.ReadBytes(6)) != "FZREC1") throw new InvalidDataException("Not a .fzrec file: " + path);
            double first = double.NaN;
            while (r.BaseStream.Position < r.BaseStream.Length)
            {
                double t = r.ReadDouble(); int len = r.ReadInt32(); byte[] b = r.ReadBytes(len);
                if (b.Length != len) break;
                if (double.IsNaN(first)) first = t;
                if (len == 324) packets.Add(new Packet { Ms = (t - first) * 1000, Bytes = b });
            }
        }
        Count = packets.Count;
        MeasureRadius();
        if (warmUp) WarmUp();
    }

    // 200 free-rolling packets at 30 m/s, light throttle, 5 ms apart, ahead of the recording.
    void WarmUp()
    {
        warmup = 200;
        foreach (var p in packets) p.Ms += warmup * 5;
        var cruise = new List<Packet>();
        for (int n = 0; n < warmup; n++)
        {
            var b = new byte[324];
            Action<int, float> put = (o, v) => BitConverter.GetBytes(v).CopyTo(b, o);
            BitConverter.GetBytes(1).CopyTo(b, 0);              // IsRaceOn
            put(8, 8000); put(12, 800); put(16, 3000 + n);      // RPM
            for (int w = 0; w < 4; w++)
            {
                put(68 + 4 * w, 0.4f);                          // wheel on the ground
                put(100 + 4 * w, 30f / Radius[w]);
            }
            put(256, 30); put(260, 50000);                      // speed, power
            b[315] = 40;                                        // throttle
            cruise.Add(new Packet { Ms = n * 5, Bytes = b });
        }
        packets.InsertRange(0, cruise);
    }

    void MeasureRadius()
    {
        var samples = new List<float>[4];
        var all = new List<float>();
        for (int w = 0; w < 4; w++) samples[w] = new List<float>();
        foreach (var p in packets)
        {
            byte[] b = p.Bytes;
            float speed = F(b, 256);
            if (b[316] > 0 || b[315] > 60 || speed < 8) continue;
            for (int w = 0; w < 4; w++)
            {
                float rot = Math.Abs(F(b, 100 + 4 * w));
                if (F(b, 68 + 4 * w) <= 0.02f || Math.Abs(F(b, 84 + 4 * w)) > 0.1f || rot < 1) continue;
                float radius = speed / rot;
                if (radius < 0.15f || radius > 0.8f) continue;
                samples[w].Add(radius); all.Add(radius);
            }
        }
        if (all.Count < 50) throw new InvalidDataException("Too little free rolling to measure the wheel radius");
        all.Sort();
        for (int w = 0; w < 4; w++)
        {
            samples[w].Sort();
            Radius[w] = samples[w].Count >= 50 ? samples[w][samples[w].Count / 2] : all[all.Count / 2];
        }
    }

    public void Bind()
    {
        dsx = new UdpClient(DsxPort);
        dsx.Client.ReceiveBufferSize = 1 << 20;
    }

    static readonly Regex Right = new Regex("\"type\":1,\"parameters\":\\[0,2,([^\\]]*)\\]");

    void Read(Stopwatch clock)
    {
        var from = new IPEndPoint(IPAddress.Any, 0);
        while (dsx.Available > 0)
        {
            string json = Encoding.ASCII.GetString(dsx.Receive(ref from));
            double ms = clock.Elapsed.TotalMilliseconds;
            Match m = Right.Match(json);
            if (!m.Success) continue;
            string[] p = m.Groups[1].Value.Split(',');
            int mode = int.Parse(p[0], CultureInfo.InvariantCulture);
            int kind = 0;
            if (mode == 12) kind = 2;
            else if (mode == 13 && double.Parse(p[2], CultureInfo.InvariantCulture) >= 100) kind = 1;
            states.Add(new State { Ms = ms, Kind = kind });
            Received++;
        }
    }

    void Play()
    {
        try
        {
            using (var game = new UdpClient())
            {
                game.Connect("127.0.0.1", GamePort);
                var clock = Stopwatch.StartNew();
                foreach (var p in packets)
                {
                    while (true)
                    {
                        Read(clock);
                        double wait = p.Ms - clock.Elapsed.TotalMilliseconds;
                        if (wait <= 0) break;
                        if (wait > 2) Thread.Sleep(1);
                    }
                    game.Send(p.Bytes, p.Bytes.Length);
                    p.Sent = clock.Elapsed.TotalMilliseconds;
                    if (p.Sent - p.Ms > 50) Late++;
                }
                double end = clock.Elapsed.TotalMilliseconds + 150;
                while (clock.Elapsed.TotalMilliseconds < end) { Read(clock); Thread.Sleep(1); }
            }
        }
        catch (Exception e) { Error = e.Message; }
        finally { dsx.Close(); }
    }

    public static void PlayAll(ThrottleReplay[] replays)
    {
        timeBeginPeriod(1);
        var threads = new List<Thread>();
        foreach (var r in replays) { var t = new Thread(r.Play); t.Start(); threads.Add(t); }
        foreach (var t in threads) t.Join();
    }

    // How long a condition has held, or not held, at each moment.
    class Since
    {
        bool value; double since = double.NegativeInfinity;
        public void Set(bool v, double ms) { if (v != value) { value = v; since = ms; } }
        public bool HeldFor(double t, double ms) { return value && t - since >= ms; }
        public bool AbsentFor(double t, double ms) { return !value && t - since >= ms; }
    }

    public void Analyze()
    {
        const double step = 0.005;
        var spin = new Since(); var slide = new Since();
        bool spinning = false, raceOn = false;
        int i = 0, k = -1;
        double lastPacket = 0;
        for (double t = packets[warmup].Sent; t <= packets[packets.Count - 1].Sent; t += step * 1000)
        {
            while (i < packets.Count && packets[i].Sent <= t)
            {
                byte[] b = packets[i].Bytes;
                double ms = packets[i].Sent;
                raceOn = BitConverter.ToInt32(b, 0) > 0;
                float speed = F(b, 256);
                float excess = 0;
                for (int w = 0; w < 4; w++)
                {
                    if (F(b, 68 + 4 * w) <= 0.02f) continue;
                    float e = (Math.Abs(F(b, 100 + 4 * w)) * Radius[w] - speed) / Math.Max(speed, 3f);
                    if (e > excess) excess = e;
                }
                bool throttle = b[315] > 5;
                spinning = raceOn && throttle && excess >= (spinning ? 0.15f : 0.20f);
                float front = (Math.Abs(F(b, 180)) + Math.Abs(F(b, 184))) / 2;
                spin.Set(spinning, ms);
                slide.Set(raceOn && throttle && !spinning && front > 0.6f, ms);
                lastPacket = ms;
                i++;
            }
            while (k + 1 < states.Count && states[k + 1].Ms <= t) k++;
            // Out of race and pauses in the stream are not judged.
            if (k < 0 || !raceOn || t - lastPacket > 100) continue;
            int kind = states[k].Kind;

            if (spin.HeldFor(t, 50))
            {
                SpinSec += step;
                if (kind == 2) SpinVib += step; else if (kind == 1) SpinStiff += step; else SpinSoft += step;
            }
            else if (spin.AbsentFor(t, 100))
            {
                OutSec += step;
                if (kind == 2) OutVib += step; else if (kind == 1) OutStiff += step; else OutSoft += step;
                if (slide.HeldFor(t, 50))
                {
                    SlideSec += step;
                    if (kind != 0) SlideHard += step;
                }
            }
        }
    }
}
'@

$gamePorts = 5340..5343
$dsxPorts = 7000..7003
if (Get-NetUDPEndpoint -LocalPort ($gamePorts + $dsxPorts) -ErrorAction SilentlyContinue) {
    throw "UDP 5340-5343 / 7000-7003 are busy (another check still running?)."
}

$runDir = Join-Path $env:TEMP ("racingdsx_throttle_{0}_{1}" -f (Get-Date -Format "HHmmss"), $PID)
$apps = @()
$replays = @()
try {
    for ($n = 0; $n -lt $names.Count; $n++) {
        $replay = New-Object ThrottleReplay($recordings[$n], $gamePorts[$n], $dsxPorts[$n], (-not $ColdStart))
        $replay.Bind()
        $replays += $replay

        $box = "$runDir\$($names[$n])"
        New-Item -ItemType Directory -Force -Path $box | Out-Null
        Copy-Item $ExePath "$box\RacingDSX.exe"
        Copy-Item (Join-Path (Split-Path $ExePath -Parent) "RacingDSX.dll.config") $box -ErrorAction SilentlyContinue
        # Explicit default settings. TriggerMode 2 = Vibration, GameType 1 = Forza.
        $config = @{
            DisableAppCheck = $true; VerboseLevel = 0; DSXPort = $dsxPorts[$n]; DSXUpdateRateHz = 30; DefaultProfile = "Forza"
            Profiles        = @{ Forza = @{
                    GameType = 1; IsEnabled = $true; Name = "Forza"; gameUDPPort = $gamePorts[$n]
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
        if ((Get-Date) -gt $deadline) { throw "The app never opened all of UDP 5340-5343" }
        Start-Sleep -Milliseconds 200
    }

    [ThrottleReplay]::PlayAll($replays)
} finally {
    # Only the sandboxed copies started above.
    foreach ($a in $apps) {
        Stop-Process -Id $a.Id -Force -ErrorAction SilentlyContinue
        [void]$a.WaitForExit(10000)
    }
    Remove-Item $runDir -Recurse -Force -ErrorAction SilentlyContinue
}

function Share($part, $whole) { if ($whole -gt 0) { $part / $whole } else { 0 } }

Write-Output ("exe: $ExePath" + $(if ($ColdStart) { "  (cold start)" } else { "" }))
$problems = @()
for ($n = 0; $n -lt $names.Count; $n++) {
    $r = $replays[$n]; $name = $names[$n]
    if ($r.Error) { $problems += "${name}: replay failed: $($r.Error)"; continue }
    if ($r.Late -gt $r.Count / 50) { $problems += "${name}: sender too slow, $($r.Late) of $($r.Count) packets over 50 ms late" }
    if (-not $r.Received) { $problems += "${name}: nothing received from the app"; continue }
    $r.Analyze()

    Write-Output ""
    Write-Output ("{0}  ({1} packets, {2} DSX packets; wheel radius {3})" -f $name, $r.Count, $r.Received,
        (($r.Radius | ForEach-Object { $_.ToString('0.000') }) -join ' / '))
    Write-Output ("  during spin   {0,5:N1} s: vibration {1,4:P0}, stiff {2,4:P0}, soft {3,4:P0}" -f $r.SpinSec,
        (Share $r.SpinVib $r.SpinSec), (Share $r.SpinStiff $r.SpinSec), (Share $r.SpinSoft $r.SpinSec))
    Write-Output ("  outside spin  {0,5:N1} s: vibration {1,4:P0}, stiff {2,4:P0}, soft {3,4:P0}" -f $r.OutSec,
        (Share $r.OutVib $r.OutSec), (Share $r.OutStiff $r.OutSec), (Share $r.OutSoft $r.OutSec))

    if ($r.SpinSec -le 0) { $problems += "${name}: no spin was checked" }
    elseif ((Share $r.SpinVib $r.SpinSec) -lt 0.95) {
        $problems += "{0}: vibration only {1:P1} of spin time, expected >= 95%" -f $name, (Share $r.SpinVib $r.SpinSec)
    }
    if ($name -eq 'bwm_halfthrottle_asphalt' -and (Share $r.OutVib $r.OutSec) -gt 0.02) {
        $problems += "{0}: vibration {1:P1} of the time outside spin, expected <= 2%" -f $name, (Share $r.OutVib $r.OutSec)
    }
    if ($name -eq 'bmw_corner_asphalt') {
        Write-Output ("  front slide without spin {0:N1} s: stiff or vibrating {1:P1}" -f $r.SlideSec, (Share $r.SlideHard $r.SlideSec))
        if ($r.SlideSec -le 0) { $problems += "${name}: no front slide was checked" }
        elseif ((Share $r.SlideHard $r.SlideSec) -lt 0.95) {
            $problems += "{0}: stiff or vibrating only {1:P1} of front slide, expected >= 95%" -f $name, (Share $r.SlideHard $r.SlideSec)
        }
    }
}

Write-Output ""
if ($problems.Count) {
    $problems | ForEach-Object { Write-Output "FAIL $_" }
    exit 1
}
Write-Output "PASSED"
exit 0
