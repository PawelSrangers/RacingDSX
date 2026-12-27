using RacingDSX.Config;
using RacingDSX.Properties;
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Text;
using System.Threading.Tasks;
using static RacingDSX.RacingDSXWorker;
using static System.Runtime.InteropServices.JavaScript.JSType;

namespace RacingDSX.GameParsers
{
    public abstract class Parser
    {
       // Packet p = new Packet();
        protected Instruction RightTrigger = new Instruction(InstructionType.TriggerUpdate);
        protected Instruction LeftTrigger = new Instruction(InstructionType.TriggerUpdate);
        protected Instruction LightBar = new Instruction(InstructionType.RGBUpdate);
        protected int controllerIndex = 0;
        protected DataPacket data;
        protected RacingDSX.Config.Config settings;
        protected RacingDSX.Config.Profile activeProfile;


        protected int lastThrottleResistance = 1;
        protected int lastThrottleFreq = 0;
        protected int lastBrakeResistance = 200;
        protected int lastBrakeFreq = 0;
        // Vibration stiffness has its own filter state: it lives on a different scale from the
        // plain resistance above and used to leak into it after every lock.
        protected int lastBrakeStiffness = 0;
        protected bool bBrakeLockedLastFrame = false;

        // Wheelspin detection, see ADR-0018. A wheel's excess is how much faster than the car its
        // surface moves, as a share of the car's speed: about 0 while rolling, on any surface.
        protected const float SpinOnset = 0.2f;      // excess that starts wheelspin
        protected const float SpinEnd = 0.15f;       // wheelspin lasts until the excess drops below this
        protected const float SpinFull = 1.0f;       // excess at MaxVibration
        protected const float SpinMinSpeed = 3.0f;   // m/s; floor for the divisor, so a standing start counts
        protected bool bWheelsSpinning = false;
        protected int lastSpinFreq = 0;

        // Brake lock detection, see ADR-0009. A wheel's rolling ratio is its ground speed over the
        // car's speed: about 1 while rolling, about 0 when locked, on any surface.
        protected const float LockRatioFull = 0.1f;   // at or below: wheel fully locked
        protected const float LockRatioNone = 0.6f;   // at or above: wheel rolling
        protected const float LockOnset = 0.5f;       // per-wheel lock amount that starts vibration
        protected const float LockMinSpeed = 3.0f;    // m/s; below this the ratio is just noise
        // The minimum brake input for lock vibration is BrakeSettings.VibrationModeStart (0-255),
        // the same meaning that setting has on the throttle; it also ignores handbrake-only locks.

        protected uint LastValidCarClass = 0;
        protected int LastValidCarCPI = 0;
        protected float MaxCPI = 255;

        protected float LastEngineRPM = 0;
        protected float LastSpeed = 0;
        // FH does not always correctly set IsRaceOn, so we must also check if the telemetry has been
        // frozen for a certain amount of time. Real time, not a packet count: FH6 sends at frame rate.
        protected const long FrozenTriggerRaceOffMs = 1500;
        protected const float FrozenMaxSpeed = 1.0f;  // m/s; below this the car counts as standing
        protected readonly Stopwatch raceClock = Stopwatch.StartNew();  // monotonic
        protected long FrozenSinceMs = 0;
        protected long LastPacketMs = long.MinValue / 2;  // no packet yet: the first one starts the timer


        protected Parser(RacingDSX.Config.Config settings) {
            this.settings = settings;
            activeProfile = settings.ActiveProfile;
        }
        public virtual bool IsRaceOn()
        {
            return true;
        }

        public virtual ReportableInstruction GetPreRaceInstructions()
        {
            ReportableInstruction p = new ReportableInstruction();
            RightTrigger.Parameters = new object[] { controllerIndex, Trigger.Right, TriggerMode.Normal, 0, 0 };
            LeftTrigger.Parameters = new object[] { controllerIndex, Trigger.Left, TriggerMode.Normal, 0, 0 };
            LightBar.Parameters = new object[] { controllerIndex, 220, 120, 220};
            p.Instructions = new Instruction[] { LightBar, LeftTrigger, RightTrigger };

            return p;
        }

        public virtual ReportableInstruction GetInRaceLightbarInstruction()
        {
            ReportableInstruction reportableInstruction = new ReportableInstruction();

            // Calculate RPM ratio
            float engineRange = data.EngineMaxRpm - data.EngineIdleRpm;
            // Both RPM fields read 0 until a car is actually loaded, which used to divide by
            // zero and turn the light bar colours into garbage.
            float CurrentRPMRatio = engineRange > 0
                ? Math.Clamp((data.CurrentEngineRpm - data.EngineIdleRpm) / engineRange, 0f, 1f)
                : 0f;

            // Calculate color based on RPM
            int RedChannel = (int)Math.Floor(CurrentRPMRatio * 255);
            int GreenChannel = Math.Max((int)Math.Floor((1 - CurrentRPMRatio) * 255), 50);
            int BlueChannel = 0;
            int Brightness = 255;

            // Check for redline
            if (CurrentRPMRatio >= activeProfile.RPMRedlineRatio)
            {
                RedChannel = 255;
                GreenChannel = 0;
                BlueChannel = 0;
            }

            // Set LightBar instruction
            LightBar.Parameters = new object[] { controllerIndex, RedChannel, GreenChannel, BlueChannel, Brightness };

            // Add report for verbose output
            reportableInstruction.RacingDSXReportStructs.Add(new RacingDSXReportStruct(
                VerboseLevel.Full, 
                $"Engine RPM: {data.CurrentEngineRpm}; Engine Max RPM: {data.EngineMaxRpm}; Engine Idle RPM: {data.EngineIdleRpm}; " +
                $"RPM Ratio: {CurrentRPMRatio:F2}; Light Color: R{RedChannel} G{GreenChannel} B{BlueChannel}"
            ));

            // Set instructions
            reportableInstruction.Instructions = new Instruction[] { LightBar };

            return reportableInstruction;
        }
        public virtual ReportableInstruction GetInRaceLeftTriggerInstruction()
        {
            ReportableInstruction reportableInstruction = new ReportableInstruction();

            int resistance = 0;
            int filteredResistance = 0;
            float avgAccel = 0;
            int freq = 0;
            int filteredFreq = 0;
            //Update the left(Brake) trigger
            BrakeSettings brakeSettings = activeProfile.brakeSettings;
            // Locks are detected from wheel speed against car speed, not from tyre slip: Forza
            // reports slip relative to the surface's grip, so a fully locked wheel reads ~5.6 on
            // asphalt but only ~3.15 on gravel, and the old slip test (vibrate above ~4, zero
            // resistance below) gave no feedback at all on gravel.
            float lockAmount = GetBrakeLock(brakeSettings.VibrationModeStart, out float worstWheel);
            bool bWheelsLocked = worstWheel >= LockOnset;

            if (brakeSettings.TriggerMode == Config.TriggerMode.Off)
            {
                LeftTrigger.Parameters = new object[] { controllerIndex, Trigger.Left, TriggerMode.Normal, 0, 0 };
                bWheelsLocked = false;
            }
            // Wheels locked: vibrate, faster the more wheels are locked
            else if (bWheelsLocked && brakeSettings.TriggerMode == Config.TriggerMode.Vibration)
            {
                freq = (int)Math.Floor(Map(lockAmount, 0, 1, brakeSettings.MinVibration, brakeSettings.MaxVibration));
                resistance = (int)Math.Floor(Map(data.Brake, 0, 255, brakeSettings.MaxStiffness, brakeSettings.MinStiffness));

                // Start each lock at full strength instead of ramping up from the previous one.
                if (!bBrakeLockedLastFrame)
                {
                    lastBrakeStiffness = resistance;
                    lastBrakeFreq = freq;
                }
                filteredResistance = (int)EWMA(resistance, lastBrakeStiffness, brakeSettings.ResistanceSmoothing);
                filteredFreq = (int)EWMA(freq, lastBrakeFreq, brakeSettings.VibrationSmoothing);

                lastBrakeStiffness = filteredResistance;
                lastBrakeFreq = filteredFreq;

                LeftTrigger.Parameters = new object[] { controllerIndex, Trigger.Left, TriggerMode.CustomTriggerValue, CustomTriggerValueMode.VibrateResistance,
                        filteredFreq * brakeSettings.EffectIntensity, filteredResistance * brakeSettings.EffectIntensity, brakeSettings.VibrationStart, 0, 0, 0, 0 };
                //Set left trigger to the custom mode VibrateResitance with values of Frequency = freq, Stiffness = 104, startPostion = 76.
                reportableInstruction.RacingDSXReportStructs.Add(new RacingDSXReportStruct(VerboseLevel.Limited, RacingDSXReportStruct.ReportType.RACING, RacingDSXReportStruct.RacingReportType.BRAKE_VIBRATION, $"Wheels locked ({lockAmount:P0}): vibration freq {filteredFreq}\r\n Resistance: {filteredResistance}"));

            }
            else
            {
                //By default, Increasingly resistant to force
                resistance = (int)Math.Floor(Map(data.Brake, 0, 255, brakeSettings.MinResistance, brakeSettings.MaxResistance));
                filteredResistance = (int)EWMA(resistance, lastBrakeResistance, brakeSettings.ResistanceSmoothing);
                lastBrakeResistance = filteredResistance;

                LeftTrigger.Parameters = new object[] { controllerIndex, Trigger.Left, TriggerMode.Resistance, 0, filteredResistance * brakeSettings.EffectIntensity };

                reportableInstruction.RacingDSXReportStructs.Add(new RacingDSXReportStruct(VerboseLevel.Limited, RacingDSXReportStruct.ReportType.RACING, RacingDSXReportStruct.RacingReportType.BRAKE_VIBRATION, ""));
                
            }


               reportableInstruction.RacingDSXReportStructs.Add(new RacingDSXReportStruct(VerboseLevel.Limited, RacingDSXReportStruct.ReportType.RACING, RacingDSXReportStruct.RacingReportType.BRAKE, $"Brake: {data.Brake}\r\n Brake Resistance: {filteredResistance}\r\n Tire Slip: {data.FourWheelCombinedTireSlip} \r\n FLCPS: {data.frontLeftContactPatchV} \r\n speed: {data.Speed}"));
            
            bBrakeLockedLastFrame = bWheelsLocked && brakeSettings.TriggerMode == Config.TriggerMode.Vibration;
            reportableInstruction.Instructions = new Instruction[] { LeftTrigger };
            return reportableInstruction;

        }
        public virtual ReportableInstruction GetInRaceRightTriggerInstruction()
        {

            ReportableInstruction reportableInstruction = new ReportableInstruction();
            int resistance = 0;
            int filteredResistance = 0;
            float avgAccel = 0;
            int freq = 0;
            int filteredFreq = 0;

            //Set the updates for the right Trigger(Throttle)
            ThrottleSettings throttleSettings = activeProfile.throttleSettings;
            avgAccel = (float)Math.Sqrt((throttleSettings.TurnAccelerationScale * (data.AccelerationX * data.AccelerationX)) + (throttleSettings.ForwardAccelerationScale * (data.AccelerationZ * data.AccelerationZ)));

            // Define losing grip as front tires slipping or rear tires slipping while accelerating a fair ammount.
            // Only counts with the throttle pressed: front slip under braking used to make the throttle
            // trigger stiff (stiffness 175-255) on every stop.
            bool bLosingAccelGrip =
            data.Accelerator > throttleSettings.VibrationModeStart
            && (data.FrontWheelsCombinedTireSlip > throttleSettings.GripLossValue
            || (data.RearWheelsCombinedTireSlip > throttleSettings.GripLossValue && data.Accelerator > 200));

            // Real wheelspin, from wheel speed against car speed. Slip alone misses it: it is relative
            // to the surface's grip, and rear slip only counts near full throttle.
            float spin = GetWheelSpin();
            bool bWasSpinning = bWheelsSpinning;
            bWheelsSpinning = data.Accelerator > throttleSettings.VibrationModeStart
                && spin >= (bWasSpinning ? SpinEnd : SpinOnset);

            if (throttleSettings.TriggerMode == Config.TriggerMode.Off)
            {
                RightTrigger.Parameters = new object[] { controllerIndex, Trigger.Right, TriggerMode.Normal, 0, 0 };
            }
            // If losing grip or spinning the wheels, start to "vibrate"
            else if ((bLosingAccelGrip || bWheelsSpinning) && throttleSettings.TriggerMode == Config.TriggerMode.Vibration)
            {
                resistance = (int)Math.Floor(Map(avgAccel, 0, throttleSettings.AccelerationLimit, throttleSettings.MinStiffness, throttleSettings.MaxStiffness));
                filteredResistance = (int)EWMA(resistance, lastThrottleResistance, throttleSettings.ResistanceSmoothing);
                lastThrottleResistance = filteredResistance;

                if (bLosingAccelGrip)
                {
                    freq = (int)Math.Floor(Map(data.FourWheelCombinedTireSlip, throttleSettings.GripLossValue, 5, 0, throttleSettings.MaxVibration));
                    filteredFreq = (int)EWMA(freq, lastThrottleFreq, throttleSettings.VibrationSmoothing);
                    lastThrottleFreq = filteredFreq;

                    // Slight slip is too weak to vibrate
                    if (filteredFreq <= throttleSettings.MinVibration)
                    {
                        filteredFreq = 0;
                    }
                }

                // Spin always vibrates: MinVibration is its lowest frequency, not a cut-off.
                if (bWheelsSpinning)
                {
                    int spinFreq = (int)Math.Floor(Map(spin, SpinOnset, SpinFull, throttleSettings.MinVibration, throttleSettings.MaxVibration));
                    // Start each spin at its own frequency instead of ramping up from the previous one.
                    if (!bWasSpinning)
                    {
                        lastSpinFreq = spinFreq;
                    }
                    lastSpinFreq = (int)EWMA(spinFreq, lastSpinFreq, throttleSettings.VibrationSmoothing);
                    filteredFreq = Math.Max(filteredFreq, lastSpinFreq);
                }

                if (filteredFreq == 0 && !bWheelsSpinning)
                {
                    RightTrigger.Parameters = new object[] { controllerIndex, Trigger.Right, TriggerMode.Resistance, 0, filteredResistance * throttleSettings.EffectIntensity };

                    filteredResistance = 0;
                }
                else
                {
                    RightTrigger.Parameters = new object[] {
                            controllerIndex, Trigger.Right, TriggerMode.CustomTriggerValue, CustomTriggerValueMode.VibrateResistance,
                            filteredFreq * throttleSettings.EffectIntensity, filteredResistance * throttleSettings.EffectIntensity,throttleSettings.VibrationModeStart, 0, 0, 0, 0 };
                }

                reportableInstruction.RacingDSXReportStructs.Add(new RacingDSXReportStruct(VerboseLevel.Limited, RacingDSXReportStruct.ReportType.RACING, RacingDSXReportStruct.RacingReportType.THROTTLE_VIBRATION, $"Setting Throttle to vibration mode with freq: {filteredFreq}\r\n Resistance: {filteredResistance}"));
                
            }
            else
            {
                //It should probably always be uniformly stiff
                resistance = (int)Math.Floor(Map(avgAccel, 0, throttleSettings.AccelerationLimit, throttleSettings.MinResistance, throttleSettings.MaxResistance));
                filteredResistance = (int)EWMA(resistance, lastThrottleResistance, throttleSettings.ResistanceSmoothing);

                lastThrottleResistance = filteredResistance;
                RightTrigger.Parameters = new object[] { controllerIndex, Trigger.Right, TriggerMode.Resistance, 0, filteredResistance * throttleSettings.EffectIntensity };

                reportableInstruction.RacingDSXReportStructs.Add(new RacingDSXReportStruct(VerboseLevel.Limited, RacingDSXReportStruct.ReportType.RACING, RacingDSXReportStruct.RacingReportType.THROTTLE_VIBRATION, ""));
                
            }
            reportableInstruction.RacingDSXReportStructs.Add(new RacingDSXReportStruct(VerboseLevel.Limited, RacingDSXReportStruct.ReportType.RACING, RacingDSXReportStruct.RacingReportType.THROTTLE, $"Average Acceleration: {avgAccel}\r\n Throttle Resistance: {filteredResistance}\r\n Accelerator: {data.Accelerator}"));
            

            reportableInstruction.Instructions = new Instruction[] { RightTrigger };

            return reportableInstruction;
        }

        // How locked the wheels are under braking: 0 = all rolling, 1 = all four locked. worstWheel
        // is the most locked single wheel. Airborne wheels are skipped: a braked wheel stops the
        // moment it leaves the ground, which is not a lock worth feeling.
        protected float GetBrakeLock(int minBrake, out float worstWheel)
        {
            worstWheel = 0;
            if (!data.HasWheelSpeeds || data.Speed < LockMinSpeed || data.Brake <= minBrake)
            {
                return 0;
            }

            float total = 0;
            for (int wheel = 0; wheel < 4; wheel++)
            {
                if (data.WheelInAir[wheel])
                {
                    continue;
                }

                float ratio = data.WheelGroundSpeed[wheel] / data.Speed;
                float amount = (LockRatioNone - ratio) / (LockRatioNone - LockRatioFull);
                if (float.IsNaN(amount))
                {
                    continue;
                }

                amount = Math.Clamp(amount, 0f, 1f);
                total += amount;
                worstWheel = Math.Max(worstWheel, amount);
            }

            return total / 4;
        }

        // How fast the fastest wheel spins: the largest excess of any grounded wheel over the car's
        // speed, so one spinning wheel on any drivetrain counts. 0 = nothing faster than the car.
        protected float GetWheelSpin()
        {
            float spin = 0;
            if (!data.HasWheelSpeeds)
            {
                return spin;
            }

            for (int wheel = 0; wheel < 4; wheel++)
            {
                if (data.WheelInAir[wheel])
                {
                    continue;
                }

                float excess = (data.WheelGroundSpeed[wheel] - data.Speed) / Math.Max(data.Speed, SpinMinSpeed);
                if (excess > spin)  // false for NaN
                {
                    spin = excess;
                }
            }

            return spin;
        }

        public float Map(float x, float in_min, float in_max, float out_min, float out_max)
        {
            if (float.IsNaN(x))
            {
                x = in_min;
            }

            // An empty input range (e.g. AccelerationLimit set to 0) would divide by zero
            // and push a NaN all the way into the packet we hand DSX.
            if (in_max == in_min)
            {
                return out_min;
            }

            if (x > in_max)
            {
                x = in_max;
            }
            else if (x < in_min)
            {
                x = in_min;
            }
            return (x - in_min) * (out_max - out_min) / (in_max - in_min) + out_min;
        }

        static float EWMA(float input, float last, float alpha)
        {
            return (alpha * input) + (1 - alpha) * last;
        }
        static int EWMA(int input, int last, float alpha)
        {
            return (int)Math.Floor(EWMA((float)input, (float)last, alpha));
        }

        public abstract void ParsePacket(byte[] packet);

    }
}
