using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Security.Cryptography;
using System.Text;

namespace MousseControler.PositionAgent
{
    internal sealed class FakeInputAdapter : IRemoteInputAdapter
    {
        internal int ApplyCount;
        internal int ReleaseCount;
        internal bool FailApply;

        public int Apply(RemoteInputCommand command, int currentButtons)
        {
            ApplyCount++;
            if (FailApply) throw new InvalidOperationException("injected adapter failure");
            if (command.kind == "buttons") return command.buttons;
            if (command.kind == "release") return 0;
            return currentButtons;
        }

        public int ReleaseAll(int currentButtons)
        {
            ReleaseCount++;
            return 0;
        }
    }

    internal static class RemoteInputProcessorTests
    {
        private static readonly byte[] Secret = Encoding.ASCII.GetBytes(
            "fixture-secret-32-bytes-long!!");
        private const string Instance = "33333333-3333-3333-3333-333333333333";
        private const string Epoch = "11111111-1111-1111-1111-111111111111";
        private const long Session = 7;
        private static long now = 1800000000000L;
        private static long monotonic;

        private static void Assert(bool condition, string message)
        {
            if (!condition) throw new InvalidOperationException(message);
        }

        private static string Sign(RemoteInputCommand command)
        {
            string canonical = string.Join("\n", new string[] {
                "mousse-remote-input-command-v1", command.epoch,
                command.sequence.ToString(CultureInfo.InvariantCulture), command.command_id,
                command.agent_instance_id,
                command.session_id.ToString(CultureInfo.InvariantCulture), command.kind,
                command.issued_at_ms.ToString(CultureInfo.InvariantCulture),
                command.expires_at_ms.ToString(CultureInfo.InvariantCulture),
                command.ttl_ms.ToString(CultureInfo.InvariantCulture),
                command.dx.ToString(CultureInfo.InvariantCulture),
                command.dy.ToString(CultureInfo.InvariantCulture),
                command.buttons.ToString(CultureInfo.InvariantCulture),
                command.wheel.ToString(CultureInfo.InvariantCulture),
            });
            using (HMACSHA256 hmac = new HMACSHA256(Secret))
            {
                StringBuilder hex = new StringBuilder();
                foreach (byte value in hmac.ComputeHash(Encoding.ASCII.GetBytes(canonical)))
                    hex.Append(value.ToString("x2", CultureInfo.InvariantCulture));
                return hex.ToString();
            }
        }

        private static string SignLease(RemoteInputLease lease)
        {
            string canonical = string.Join("\n", new string[] {
                "mousse-remote-input-lease-v1", lease.epoch,
                lease.agent_instance_id,
                lease.session_id.ToString(CultureInfo.InvariantCulture),
                lease.buttons_mask.ToString(CultureInfo.InvariantCulture),
                lease.issued_at_ms.ToString(CultureInfo.InvariantCulture),
                lease.valid_for_ms.ToString(CultureInfo.InvariantCulture),
            });
            using (HMACSHA256 hmac = new HMACSHA256(Secret))
            {
                StringBuilder hex = new StringBuilder();
                foreach (byte value in hmac.ComputeHash(Encoding.ASCII.GetBytes(canonical)))
                    hex.Append(value.ToString("x2", CultureInfo.InvariantCulture));
                return hex.ToString();
            }
        }

        private static RemoteInputLease Lease(int buttons, int validForMilliseconds)
        {
            RemoteInputLease lease = new RemoteInputLease {
                schema = "mousse-remote-input-lease-v1",
                epoch = Epoch,
                agent_instance_id = Instance,
                session_id = Session,
                buttons_mask = buttons,
                issued_at_ms = now,
                valid_for_ms = validForMilliseconds,
            };
            lease.signature = SignLease(lease);
            return lease;
        }

        private static RemoteInputCommand Command(
            long sequence, string kind, int dx, int dy, int buttons, int wheel)
        {
            RemoteInputCommand command = new RemoteInputCommand {
                schema = "mousse-remote-input-command-v1",
                command_id = sequence == 1
                    ? "22222222-2222-2222-2222-222222222222"
                    : Guid.NewGuid().ToString(),
                epoch = Epoch,
                sequence = sequence,
                agent_instance_id = Instance,
                session_id = Session,
                kind = kind,
                issued_at_ms = now,
                expires_at_ms = now + 2000,
                ttl_ms = 2000,
                dx = dx,
                dy = dy,
                buttons = buttons,
                wheel = wheel,
            };
            command.signature = Sign(command);
            return command;
        }

        private static RemoteInputProcessor Processor(string path, FakeInputAdapter adapter)
        {
            if (!File.Exists(path)) new RemoteInputJournal(path).Initialize();
            return new RemoteInputProcessor(
                Secret, Instance, Session, path, adapter, 1000, 500,
                delegate { return now; }, delegate { return monotonic; },
                delegate { return true; }, delegate { return true; }, false);
        }

        private static void MissingJournalFailsClosed(string root)
        {
            string path = Path.Combine(root, "missing.json");
            FakeInputAdapter adapter = new FakeInputAdapter();
            bool rejected = false;
            try
            {
                using (RemoteInputProcessor ignored = new RemoteInputProcessor(
                    Secret, Instance, Session, path, adapter,
                    1000, 500, delegate { return now; },
                    delegate { return monotonic; }, delegate { return true; },
                    delegate { return true; }, false)) { }
            }
            catch (RemoteInputRecoveryRequiredException) { rejected = true; }
            Assert(rejected, "missing journal was silently initialized");
            Assert(adapter.ReleaseCount == 1,
                "missing journal did not conservatively release every button");
            Assert(File.Exists(path + ".recovery.json"),
                "missing journal recovery produced no durable receipt");
        }

        private static void CorruptJournalFailsClosedAfterRelease(string root)
        {
            string path = Path.Combine(root, "corrupt.json");
            File.WriteAllText(path, "not-json", Encoding.UTF8);
            FakeInputAdapter adapter = new FakeInputAdapter();
            bool rejected = false;
            try
            {
                using (RemoteInputProcessor ignored = new RemoteInputProcessor(
                    Secret, Instance, Session, path, adapter,
                    1000, 500, delegate { return now; },
                    delegate { return monotonic; }, delegate { return true; },
                    delegate { return true; }, false)) { }
            }
            catch (RemoteInputRecoveryRequiredException) { rejected = true; }
            Assert(rejected, "corrupt journal was accepted");
            Assert(adapter.ReleaseCount == 1,
                "corrupt journal did not conservatively release every button");
            Assert(File.Exists(path + ".recovery.json"),
                "corrupt journal recovery produced no durable receipt");
        }

        private static void ConcurrentJournalWriterIsRejected(string root)
        {
            string path = Path.Combine(root, "exclusive.json");
            FakeInputAdapter adapter = new FakeInputAdapter();
            using (RemoteInputProcessor owner = Processor(path, adapter))
            {
                bool rejected = false;
                try
                {
                    using (RemoteInputProcessor ignored = Processor(
                        path, new FakeInputAdapter())) { }
                }
                catch (RemoteInputOwnershipException) { rejected = true; }
                Assert(rejected, "concurrent journal writer was accepted");
            }
        }

        private static void HistoricalJournalCannotBeSilentlyReinitialized(string root)
        {
            string path = Path.Combine(root, "history.json");
            FakeInputAdapter adapter = new FakeInputAdapter();
            using (RemoteInputProcessor ignored = Processor(path, adapter)) { }
            File.Delete(path);
            bool rejected = false;
            try { new RemoteInputJournal(path).Initialize(); }
            catch (InvalidDataException) { rejected = true; }
            Assert(rejected,
                "lost historical journal was treated as first provisioning");
        }

        private static void SignatureFixture()
        {
            RemoteInputCommand command = Command(1, "move", 4, -3, 0, 0);
            Assert(command.signature ==
                "f39afee740abfead8308459d2c3bfec786d62ffe6aec90f765d1bfc74ca041e1",
                "Python/C# signature fixture diverged");
        }

        private static void ExecutesAtMostOnceAcrossResponseLossAndRestart(string root)
        {
            string path = Path.Combine(root, "dedup.json");
            RemoteInputCommand command = Command(1, "move", 4, -3, 0, 0);
            FakeInputAdapter firstAdapter = new FakeInputAdapter();
            using (RemoteInputProcessor first = Processor(path, firstAdapter))
            {
                Assert(first.Process(command).status == "EXECUTED", "first command failed");
                Assert(first.Process(command).status == "EXECUTED", "duplicate result changed");
                Assert(firstAdapter.ApplyCount == 1, "duplicate command was reinjected");
            }
            FakeInputAdapter restartedAdapter = new FakeInputAdapter();
            using (RemoteInputProcessor restarted = Processor(path, restartedAdapter))
            {
                Assert(restarted.Process(command).status == "EXECUTED",
                    "durable duplicate result changed");
                Assert(restartedAdapter.ApplyCount == 0,
                    "command was reinjected after processor restart");
            }
        }

        private static void RecoversExecutingStateAsUnknownAndReleases(string root)
        {
            string path = Path.Combine(root, "recovery.json");
            RemoteInputCommand command = Command(1, "buttons", 0, 0, 1, 0);
            RemoteInputState state = RemoteInputState.Empty();
            state.phase = "EXECUTING";
            state.current_epoch = command.epoch;
            state.highest_sequence = command.sequence;
            state.last_command = command;
            state.risk_buttons_mask = 1;
            new RemoteInputJournal(path).Save(state);
            FakeInputAdapter adapter = new FakeInputAdapter();
            using (RemoteInputProcessor recovered = Processor(path, adapter))
            {
                Assert(adapter.ReleaseCount == 1, "indeterminate button state was not released");
                Assert(recovered.PendingResult != null &&
                    recovered.PendingResult.status == "UNKNOWN",
                    "indeterminate command did not become UNKNOWN");
                Assert(adapter.ApplyCount == 0, "indeterminate command was replayed");
            }
        }

        private static void RecoveryReleaseHonorsInteractiveSafetyGuard(string root)
        {
            string path = Path.Combine(root, "guarded-recovery.json");
            RemoteInputCommand command = Command(1, "buttons", 0, 0, 1, 0);
            RemoteInputState state = RemoteInputState.Empty();
            state.phase = "EXECUTING";
            state.current_epoch = command.epoch;
            state.highest_sequence = command.sequence;
            state.last_command = command;
            state.risk_buttons_mask = 1;
            new RemoteInputJournal(path).Save(state);
            FakeInputAdapter adapter = new FakeInputAdapter();
            bool rejected = false;
            try
            {
                using (RemoteInputProcessor ignored = new RemoteInputProcessor(
                    Secret, Instance, Session, path, adapter, 1000, 500,
                    delegate { return now; }, delegate { return monotonic; },
                    delegate { return true; }, delegate { return false; }, false)) { }
            }
            catch (RemoteInputRecoveryRequiredException) { rejected = true; }
            Assert(rejected, "unsafe recovery target was accepted");
            Assert(adapter.ReleaseCount == 0,
                "recovery injected outside the active interactive target");
            Assert(File.ReadAllText(path + ".recovery.json").Contains(
                "RELEASE_UNPROVEN"),
                "guarded recovery did not leave durable NO-GO evidence");
        }

        private static void SafetyLeaseReleasesHeldButtons(string root)
        {
            string path = Path.Combine(root, "lease.json");
            FakeInputAdapter adapter = new FakeInputAdapter();
            using (RemoteInputProcessor processor = Processor(path, adapter))
            {
                RemoteInputCommand press = Command(1, "buttons", 0, 0, 1, 0);
                Assert(processor.Process(press).buttons_mask == 1, "button press was not tracked");
                monotonic += (long)Math.Ceiling(0.6 * Stopwatch.Frequency);
                processor.EnforceSafetyLease();
                Assert(adapter.ReleaseCount == 1, "expired safety lease did not release buttons");
                Assert(processor.PendingSafetyEvent != null &&
                    processor.PendingSafetyEvent.reason == "LEASE_EXPIRED",
                    "safety release was not reported");
            }
        }

        private static void RenewedLeaseSupportsLongHold(string root)
        {
            string path = Path.Combine(root, "renewed-lease.json");
            FakeInputAdapter adapter = new FakeInputAdapter();
            using (RemoteInputProcessor processor = Processor(path, adapter))
            {
                RemoteInputCommand press = Command(1, "buttons", 0, 0, 1, 0);
                Assert(processor.Process(press).buttons_mask == 1, "button press was not tracked");
                for (int count = 0; count < 6; count++)
                {
                    now += 400;
                    monotonic += (long)Math.Ceiling(0.4 * Stopwatch.Frequency);
                    processor.RenewLease(Lease(1, 500));
                    processor.EnforceSafetyLease();
                    Assert(adapter.ReleaseCount == 0,
                        "renewed long hold was released prematurely");
                }
                now += 600;
                monotonic += (long)Math.Ceiling(0.6 * Stopwatch.Frequency);
                processor.EnforceSafetyLease();
                Assert(adapter.ReleaseCount == 1,
                    "hold was not released after lease renewal stopped");
                Assert(processor.PendingSafetyEvent != null,
                    "expired renewed lease produced no safety event");
            }
        }

        private static void SafetyReleaseQuarantinesUntilExplicitRelease(string root)
        {
            string path = Path.Combine(root, "quarantine.json");
            FakeInputAdapter adapter = new FakeInputAdapter();
            using (RemoteInputProcessor processor = Processor(path, adapter))
            {
                Assert(processor.Process(Command(1, "buttons", 0, 0, 1, 0)).status ==
                    "EXECUTED", "button press failed");
                monotonic += (long)Math.Ceiling(0.6 * Stopwatch.Frequency);
                processor.EnforceSafetyLease();
                Assert(processor.RuntimeState.safety_quarantined,
                    "lease release did not quarantine the target lane");
                Assert(processor.Process(Command(2, "buttons", 0, 0, 1, 0)).error_code ==
                    "SAFETY_QUARANTINED",
                    "button was re-applied after the safety release");
                Assert(adapter.ApplyCount == 1,
                    "quarantined command reached the input adapter");
                Assert(processor.Process(Command(3, "release", 0, 0, 0, 0)).status ==
                    "EXECUTED", "explicit release did not clear quarantine");
                Assert(!processor.RuntimeState.safety_quarantined,
                    "explicit release left the target quarantined");
                Assert(processor.Process(Command(4, "move", 1, 0, 0, 0)).status ==
                    "EXECUTED", "lane did not resume after explicit release");
            }
        }

        private static void ExecutionGuardRejectsWithoutInjection(string root)
        {
            string path = Path.Combine(root, "guard.json");
            new RemoteInputJournal(path).Initialize();
            FakeInputAdapter adapter = new FakeInputAdapter();
            using (RemoteInputProcessor processor = new RemoteInputProcessor(
                Secret, Instance, Session, path, adapter, 1000, 500,
                delegate { return now; }, delegate { return monotonic; },
                delegate { return false; }, delegate { return true; }, false))
            {
                RemoteInputResult result = processor.Process(
                    Command(1, "move", 1, 0, 0, 0));
                Assert(result.status == "REJECTED" &&
                    result.error_code == "TARGET_SESSION_UNAVAILABLE",
                    "inactive interactive target was not rejected");
                Assert(adapter.ApplyCount == 0,
                    "inactive interactive target reached the adapter");
            }
        }

        private static void WalDelayCannotExecuteExpiredCommand(string root)
        {
            string path = Path.Combine(root, "wal-expiry.json");
            new RemoteInputJournal(path).Initialize();
            FakeInputAdapter adapter = new FakeInputAdapter();
            int clockReads = 0;
            Func<long> delayedClock = delegate {
                clockReads++;
                return clockReads >= 3 ? 3L * Stopwatch.Frequency : 0L;
            };
            using (RemoteInputProcessor processor = new RemoteInputProcessor(
                Secret, Instance, Session, path, adapter, 1000, 500,
                delegate { return now; }, delayedClock,
                delegate { return true; }, delegate { return true; }, false))
            {
                RemoteInputResult result = processor.Process(
                    Command(1, "move", 1, 0, 0, 0));
                Assert(result.status == "REJECTED" &&
                    result.error_code == "COMMAND_EXPIRED",
                    "command expired during WAL commit was not rejected");
                Assert(adapter.ApplyCount == 0,
                    "expired command reached the adapter after WAL delay");
            }
        }

        private static void StopGuardStillAllowsSafetyRelease(string root)
        {
            string path = Path.Combine(root, "stop-release.json");
            new RemoteInputJournal(path).Initialize();
            FakeInputAdapter adapter = new FakeInputAdapter();
            bool stopped = false;
            RemoteInputProcessor processor = new RemoteInputProcessor(
                Secret, Instance, Session, path, adapter, 1000, 500,
                delegate { return now; }, delegate { return monotonic; },
                delegate { return !stopped; }, delegate { return true; }, false);
            Assert(processor.Process(Command(1, "buttons", 0, 0, 1, 0)).status ==
                "EXECUTED", "button press before stop failed");
            stopped = true;
            processor.Dispose();
            Assert(adapter.ReleaseCount == 1,
                "stop guard prevented the shutdown safety release");
        }

        private static void AdapterFailureIsUnknownAndNeverRetried(string root)
        {
            string path = Path.Combine(root, "adapter-failure.json");
            FakeInputAdapter adapter = new FakeInputAdapter { FailApply = true };
            RemoteInputCommand press = Command(1, "buttons", 0, 0, 1, 0);
            using (RemoteInputProcessor processor = Processor(path, adapter))
            {
                RemoteInputResult result = processor.Process(press);
                Assert(result.status == "UNKNOWN", "partial adapter failure was not UNKNOWN");
                Assert(processor.Process(press).status == "UNKNOWN",
                    "duplicate uncertain result changed");
                Assert(adapter.ApplyCount == 1, "uncertain command was retried");
                monotonic += (long)Math.Ceiling(0.6 * Stopwatch.Frequency);
                processor.EnforceSafetyLease();
                Assert(adapter.ReleaseCount == 1, "uncertain button state was not released");
            }
        }

        private static void AlteredSignatureIsRejected(string root)
        {
            string path = Path.Combine(root, "signature.json");
            FakeInputAdapter adapter = new FakeInputAdapter();
            using (RemoteInputProcessor processor = Processor(path, adapter))
            {
                RemoteInputCommand command = Command(1, "move", 4, -3, 0, 0);
                command.signature = "0" + command.signature.Substring(1);
                Assert(processor.Process(command).status == "REJECTED",
                    "altered command signature was accepted");
                Assert(adapter.ApplyCount == 0, "rejected command reached adapter");
            }
        }

        private static int Main()
        {
            string root = Path.Combine(Path.GetTempPath(),
                "mousse-remote-input-tests-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(root);
            try
            {
                SignatureFixture();
                MissingJournalFailsClosed(root);
                CorruptJournalFailsClosedAfterRelease(root);
                ConcurrentJournalWriterIsRejected(root);
                HistoricalJournalCannotBeSilentlyReinitialized(root);
                ExecutesAtMostOnceAcrossResponseLossAndRestart(root);
                RecoversExecutingStateAsUnknownAndReleases(root);
                RecoveryReleaseHonorsInteractiveSafetyGuard(root);
                SafetyLeaseReleasesHeldButtons(root);
                RenewedLeaseSupportsLongHold(root);
                SafetyReleaseQuarantinesUntilExplicitRelease(root);
                ExecutionGuardRejectsWithoutInjection(root);
                WalDelayCannotExecuteExpiredCommand(root);
                StopGuardStillAllowsSafetyRelease(root);
                AdapterFailureIsUnknownAndNeverRetried(root);
                AlteredSignatureIsRejected(root);
                Console.WriteLine("REMOTE_INPUT_PROCESSOR_TESTS_OK");
                return 0;
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine(ex.ToString());
                return 1;
            }
            finally
            {
                try { Directory.Delete(root, true); }
                catch { }
            }
        }
    }
}
