using RacingDSX.Config;
using RacingDSX.Properties;
using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Threading.Tasks;
using static RacingDSX.RacingDSXWorker;

namespace RacingDSX.GameParsers
{
    internal class ForzaParser : Parser
    {
        // Colors for Light Bar while in menus -> using car's PI colors from Forza
        public static readonly uint CarClassD = 0;
        public static readonly int[] ColorClassD = { 107, 185, 236 };
        public static readonly uint CarClassC = 1;
        public static readonly int[] ColorClassC = { 234, 202, 49 };
        public static readonly uint CarClassB = 2;
        public static readonly int[] ColorClassB = { 211, 90, 37 };
        public static readonly uint CarClassA = 3;
        public static readonly int[] ColorClassA = { 187, 59, 34 };
        public static readonly uint CarClassS1 = 4;
        public static readonly int[] ColorClassS1 = { 128, 54, 243 };
        public static readonly uint CarClassS2 = 5;
        public static readonly int[] ColorClassS2 = { 75, 88, 229 };
        public static readonly int[] ColorClassX = { 105, 182, 72 };

        // Normalized suspension travel at or below this means the wheel is hanging in the air.
        private const float WheelInAirSuspension = 0.02f;
        // Rolling radius per wheel (FL, FR, RL, RR) in metres, to turn rad/s into ground speed.
        // Learned while driving because wheel size varies by car, and forgotten when the car changes.
        // 0.32 m is what the user's recordings measured, a sensible start for most cars. See ADR-0019.
        private const float DefaultWheelRadius = 0.32f;
        private const float MinWheelRadius = 0.15f;
        private const float MaxWheelRadius = 0.8f;
        // Coasting samples after which a wheel's radius is its own and no longer seeded.
        private const int LearnedSamples = 50;
        private readonly float[] wheelRadius = { DefaultWheelRadius, DefaultWheelRadius, DefaultWheelRadius, DefaultWheelRadius };
        private readonly int[] wheelSamples = new int[4];
        private int carOrdinal = 0;

        public ForzaParser(Config.Config settings) : base(settings)
        {
        }

        public override bool IsRaceOn()
        {
            bool bInRace = data.IsRaceOn;
            float currentRPM = data.CurrentEngineRpm;

            long nowMs = raceClock.ElapsedMilliseconds;

            // Unchanged RPM alone is not enough: with locked wheels the engine sits at idle RPM
            // while the car is still braking, so a moving car must also report the same speed.
            bool bFrozen = currentRPM == LastEngineRPM
                && data.Power <= 0
                && (data.Speed < FrozenMaxSpeed || data.Speed == LastSpeed);

            // A pause in the stream says nothing about what happened during it, so start over.
            if (!bFrozen || nowMs - LastPacketMs > TelemetryIdleTimeoutMs)
            {
                FrozenSinceMs = nowMs;
            }
            else if (nowMs - FrozenSinceMs >= FrozenTriggerRaceOffMs)
            {
                bInRace = false;
            }

            LastPacketMs = nowMs;
            LastEngineRPM = currentRPM;
            LastSpeed = data.Speed;
            return bInRace;
        }

        public override ReportableInstruction GetPreRaceInstructions()
        {
            ReportableInstruction reportableInstruction = new ReportableInstruction();

            // Remembered in ParsePacket from every frame: FH6's out-of-race frames are all zeros.
            uint currentClass = LastValidCarClass;
            int currentCPI = LastValidCarCPI;


            RightTrigger.Parameters = new object[] { controllerIndex, Trigger.Right, TriggerMode.Normal, 0, 0 };
            LeftTrigger.Parameters = new object[] { controllerIndex, Trigger.Left, TriggerMode.Normal, 0, 0 };

            #region Light Bar color
            int CPIcolorR = 255;
            int CPIcolorG = 255;
            int CPIcolorB = 255;

            float cpiRatio = currentCPI / MaxCPI;

            if (currentClass <= CarClassD)
            {
                CPIcolorR = (int)Math.Floor(cpiRatio * ColorClassD[0]);
                CPIcolorG = (int)Math.Floor(cpiRatio * ColorClassD[1]);
                CPIcolorB = (int)Math.Floor(cpiRatio * ColorClassD[2]);
            }
            else if (currentClass <= CarClassC)
            {
                CPIcolorR = (int)Math.Floor(cpiRatio * ColorClassC[0]);
                CPIcolorG = (int)Math.Floor(cpiRatio * ColorClassC[1]);
                CPIcolorB = (int)Math.Floor(cpiRatio * ColorClassC[2]);
            }
            else if (currentClass <= CarClassB)
            {
                CPIcolorR = (int)Math.Floor(cpiRatio * ColorClassB[0]);
                CPIcolorG = (int)Math.Floor(cpiRatio * ColorClassB[1]);
                CPIcolorB = (int)Math.Floor(cpiRatio * ColorClassB[2]);
            }
            else if (currentClass <= CarClassA)
            {
                CPIcolorR = (int)Math.Floor(cpiRatio * ColorClassA[0]);
                CPIcolorG = (int)Math.Floor(cpiRatio * ColorClassA[1]);
                CPIcolorB = (int)Math.Floor(cpiRatio * ColorClassA[2]);
            }
            else if (currentClass <= CarClassS1)
            {
                CPIcolorR = (int)Math.Floor(cpiRatio * ColorClassS1[0]);
                CPIcolorG = (int)Math.Floor(cpiRatio * ColorClassS1[1]);
                CPIcolorB = (int)Math.Floor(cpiRatio * ColorClassS1[2]);
            }
            else if (currentClass <= CarClassS2)
            {
                CPIcolorR = (int)Math.Floor(cpiRatio * ColorClassS2[0]);
                CPIcolorG = (int)Math.Floor(cpiRatio * ColorClassS2[1]);
                CPIcolorB = (int)Math.Floor(cpiRatio * ColorClassS2[2]);
            }
            else
            {
                CPIcolorR = ColorClassX[0];
                CPIcolorG = ColorClassX[1];
                CPIcolorB = ColorClassX[2];
            }

            LightBar.Parameters = new object[] { controllerIndex, CPIcolorR, CPIcolorG, CPIcolorB };
            #endregion


                reportableInstruction.RacingDSXReportStructs.Add(new RacingDSXReportStruct(VerboseLevel.Limited, RacingDSXReportStruct.ReportType.NORACE, $"No race going on. Normal Triggers. Car's Class = {currentClass}; CPI = {currentCPI}; CPI Ratio = {cpiRatio}; Color [{CPIcolorR}, {CPIcolorG}, {CPIcolorB}]"));
            

            reportableInstruction.Instructions = new Instruction[] { LightBar, LeftTrigger, RightTrigger };
            return reportableInstruction;
        }


        public override void ParsePacket(byte[] packet)
        {
            data = new DataPacket();



            // sled
            data.IsRaceOn = packet.IsRaceOn();
            data.EngineMaxRpm = packet.EngineMaxRpm();
            data.EngineIdleRpm = packet.EngineIdleRpm();
            data.CurrentEngineRpm = packet.CurrentEngineRpm();
            data.AccelerationX = packet.AccelerationX();
            data.AccelerationZ = packet.AccelerationZ();
         
            data.TireCombinedSlipFrontLeft = packet.TireCombinedSlipFl();
            data.TireCombinedSlipFrontRight = packet.TireCombinedSlipFr();
            data.TireCombinedSlipRearLeft = packet.TireCombinedSlipRl();
            data.TireCombinedSlipRearRight = packet.TireCombinedSlipRr();

            data.CarClass = packet.CarClass();
            data.CarPerformanceIndex = packet.CarPerformanceIndex();
            if (data.CarClass > 0)
            {
                LastValidCarClass = data.CarClass;
            }
            if (data.CarPerformanceIndex > 0)
            {
                LastValidCarCPI = (int)Math.Min(data.CarPerformanceIndex, 255);
            }

            data.Speed = packet.Speed();
            data.Power = packet.Power();

            data.Accelerator = packet.Accelerator();
            data.Brake = packet.Brake();


            data.FourWheelCombinedTireSlip = (Math.Abs(data.TireCombinedSlipFrontLeft) + Math.Abs(data.TireCombinedSlipFrontRight) + Math.Abs(data.TireCombinedSlipRearLeft) + Math.Abs(data.TireCombinedSlipRearRight)) / 4;
           data.FrontWheelsCombinedTireSlip = (Math.Abs(data.TireCombinedSlipFrontLeft) + Math.Abs(data.TireCombinedSlipFrontRight)) / 2;
           data.RearWheelsCombinedTireSlip = (Math.Abs(data.TireCombinedSlipRearLeft) + Math.Abs(data.TireCombinedSlipRearRight)) / 2;

            // 0 is what out-of-race frames carry, not another car.
            int ordinal = packet.CarOrdinal();
            if (ordinal != 0 && ordinal != carOrdinal)
            {
                carOrdinal = ordinal;
                ForgetCar();
            }

            float[] rotation = { packet.WheelRotationSpeedFl(), packet.WheelRotationSpeedFr(), packet.WheelRotationSpeedRl(), packet.WheelRotationSpeedRr() };
            float[] slipRatio = { packet.TireSlipRatioFl(), packet.TireSlipRatioFr(), packet.TireSlipRatioRl(), packet.TireSlipRatioRr() };
            float[] suspension = { packet.NormSuspensionTravelFl(), packet.NormSuspensionTravelFr(), packet.NormSuspensionTravelRl(), packet.NormSuspensionTravelRr() };
            for (int wheel = 0; wheel < 4; wheel++)
            {
                data.WheelInAir[wheel] = suspension[wheel] <= WheelInAirSuspension;
                CalibrateWheelRadius(wheel, rotation[wheel], slipRatio[wheel]);
            }
            SeedWheelRadius(packet, rotation, slipRatio);
            for (int wheel = 0; wheel < 4; wheel++)
            {
                data.WheelGroundSpeed[wheel] = Math.Abs(rotation[wheel]) * wheelRadius[wheel];
            }
            data.HasWheelSpeeds = true;


           /* data.TimestampMS = packet.TimestampMs();
            data.AccelerationY = packet.AccelerationY();

            data.SuspensionTravelMetersFrontLeft = packet.SuspensionTravelMetersFl();
            data.SuspensionTravelMetersFrontRight = packet.SuspensionTravelMetersFr();
            data.SuspensionTravelMetersRearLeft = packet.SuspensionTravelMetersRl();
            data.SuspensionTravelMetersRearRight = packet.SuspensionTravelMetersRr();
            data.CarOrdinal = packet.CarOrdinal();
            data.DrivetrainType = packet.DriveTrain();
            data.NumCylinders = packet.NumCylinders();

            // dash
            data.PositionX = packet.PositionX();
            data.PositionY = packet.PositionY();
            data.PositionZ = packet.PositionZ();
            data.Torque = packet.Torque();
            data.TireTempFl = packet.TireTempFl();
            data.TireTempFr = packet.TireTempFr();
            data.TireTempRl = packet.TireTempRl();
            data.TireTempRr = packet.TireTempRr();
            data.Boost = packet.Boost();
            data.Fuel = packet.Fuel();
            data.Distance = packet.Distance();
            data.BestLapTime = packet.BestLapTime();
            data.LastLapTime = packet.LastLapTime();
            data.CurrentLapTime = packet.CurrentLapTime();
            data.CurrentRaceTime = packet.CurrentRaceTime();
            data.Lap = packet.Lap();
            data.RacePosition = packet.RacePosition();
            data.Clutch = packet.Clutch();
            data.Handbrake = packet.Handbrake();
            data.Gear = packet.Gear();
            data.Steer = packet.Steer();
            data.NormalDrivingLine = packet.NormalDrivingLine();
            data.NormalAiBrakeDifference = packet.NormalAiBrakeDifference();
            data.VelocityX = packet.VelocityX();
            data.VelocityY = packet.VelocityY();
            data.VelocityZ = packet.VelocityZ();
            data.AngularVelocityX = packet.AngularVelocityX();
            data.AngularVelocityY = packet.AngularVelocityY();
            data.AngularVelocityZ = packet.AngularVelocityZ();
            data.Yaw = packet.Yaw();
            data.Pitch = packet.Pitch();
            data.Roll = packet.Roll();
            data.NormalizedSuspensionTravelFrontLeft = packet.NormSuspensionTravelFl();
            data.NormalizedSuspensionTravelFrontRight = packet.NormSuspensionTravelFr();
            data.NormalizedSuspensionTravelRearLeft = packet.NormSuspensionTravelRl();
            data.NormalizedSuspensionTravelRearRight = packet.NormSuspensionTravelRr();
            data.TireSlipRatioFrontLeft = packet.TireSlipRatioFl();
            data.TireSlipRatioFrontRight = packet.TireSlipRatioFr();
            data.TireSlipRatioRearLeft = packet.TireSlipRatioRl();
            data.TireSlipRatioRearRight = packet.TireSlipRatioRr();
            data.WheelRotationSpeedFrontLeft = packet.WheelRotationSpeedFl();
            data.WheelRotationSpeedFrontRight = packet.WheelRotationSpeedFr();
            data.WheelRotationSpeedRearLeft = packet.WheelRotationSpeedRl();
            data.WheelRotationSpeedRearRight = packet.WheelRotationSpeedRr();
            data.WheelOnRumbleStripFrontLeft = packet.WheelOnRumbleStripFl();
            data.WheelOnRumbleStripFrontRight = packet.WheelOnRumbleStripFr();
            data.WheelOnRumbleStripRearLeft = packet.WheelOnRumbleStripRl();
            data.WheelOnRumbleStripRearRight = packet.WheelOnRumbleStripRr();
            data.WheelInPuddleDepthFrontLeft = packet.WheelInPuddleFl();
            data.WheelInPuddleDepthFrontRight = packet.WheelInPuddleFr();
            data.WheelInPuddleDepthRearLeft = packet.WheelInPuddleRl();
            data.WheelInPuddleDepthRearRight = packet.WheelInPuddleRr();
            data.SurfaceRumbleFrontLeft = packet.SurfaceRumbleFl();
            data.SurfaceRumbleFrontRight = packet.SurfaceRumbleFr();
            data.SurfaceRumbleRearLeft = packet.SurfaceRumbleRl();
            data.SurfaceRumbleRearRight = packet.SurfaceRumbleRr();
            data.TireSlipAngleFrontLeft = packet.TireSlipAngleFl();
            data.TireSlipAngleFrontRight = packet.TireSlipAngleFr();
            data.TireSlipAngleRearLeft = packet.TireSlipAngleRl();
            data.TireSlipAngleRearRight = packet.TireSlipAngleRr();
            return data;
            throw new NotImplementedException();*/
        }

        // Nudge a wheel's radius towards speed / rotation whenever that wheel is plainly
        // free-rolling: off the brake, light throttle, on the ground, almost no slip.
        private void CalibrateWheelRadius(int wheel, float rotation, float slipRatio)
        {
            if (data.Brake > 0 || data.Accelerator > 60 || data.Speed < 8
                || data.WheelInAir[wheel] || Math.Abs(slipRatio) > 0.1f || Math.Abs(rotation) < 1)
            {
                return;
            }

            float measured = data.Speed / Math.Abs(rotation);
            if (!float.IsFinite(measured) || measured < MinWheelRadius || measured > MaxWheelRadius)
            {
                return;
            }

            wheelRadius[wheel] = wheelRadius[wheel] * 0.98f + measured * 0.02f;
            if (wheelSamples[wheel] < LearnedSamples)
            {
                wheelSamples[wheel]++;
            }
        }

        // Coasting can be half a minute away, so until then take the radius from the slowest-turning
        // wheel, at any throttle: a spinning wheel measures too small a radius, and an undriven axle
        // rolls freely under power. Nothing is seeded if that wheel is itself sliding.
        private void SeedWheelRadius(byte[] packet, float[] rotation, float[] slipRatio)
        {
            if (data.Brake > 0 || packet.Handbrake() > 0 || data.Speed < 3)
            {
                return;
            }

            float measured = 0;
            int slowest = -1;
            for (int wheel = 0; wheel < 4; wheel++)
            {
                float turn = Math.Abs(rotation[wheel]);
                if (!data.WheelInAir[wheel] && turn >= 1 && data.Speed / turn > measured)
                {
                    measured = data.Speed / turn;
                    slowest = wheel;
                }
            }

            if (slowest < 0 || measured < MinWheelRadius || measured > MaxWheelRadius)
            {
                return;
            }

            float[] slipAngle = { packet.TireSlipAngleFl(), packet.TireSlipAngleFr(), packet.TireSlipAngleRl(), packet.TireSlipAngleRr() };
            // Written so that a NaN rejects the frame.
            if (!(Math.Abs(slipRatio[slowest]) <= 0.03f && Math.Abs(slipAngle[slowest]) < 0.1f))
            {
                return;
            }

            for (int wheel = 0; wheel < 4; wheel++)
            {
                if (wheelSamples[wheel] < LearnedSamples)
                {
                    wheelRadius[wheel] = wheelRadius[wheel] * 0.95f + measured * 0.05f;
                }
            }
        }

        private void ForgetCar()
        {
            Array.Fill(wheelRadius, DefaultWheelRadius);
            Array.Clear(wheelSamples);
            bWheelsSpinning = false;
        }
    }
}
