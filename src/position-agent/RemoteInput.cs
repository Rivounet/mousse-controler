using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

namespace MousseControler.PositionAgent
{
    internal sealed class RemoteInputCommand
    {
        public string schema { get; set; }
        public string command_id { get; set; }
        public string epoch { get; set; }
        public long sequence { get; set; }
        public string agent_instance_id { get; set; }
        public long session_id { get; set; }
        public string kind { get; set; }
        public long issued_at_ms { get; set; }
        public long expires_at_ms { get; set; }
        public int ttl_ms { get; set; }
        public int dx { get; set; }
        public int dy { get; set; }
        public int buttons { get; set; }
        public int wheel { get; set; }
        public string signature { get; set; }
    }

    internal sealed class RemoteInputResult
    {
        public string schema { get; set; }
        public string command_id { get; set; }
        public string epoch { get; set; }
        public long sequence { get; set; }
        public string agent_instance_id { get; set; }
        public long session_id { get; set; }
        public string status { get; set; }
        public string error_code { get; set; }
        public long executed_at_ms { get; set; }
        public int buttons_mask { get; set; }
    }

    internal sealed class RemoteInputLease
    {
        public string schema { get; set; }
        public string epoch { get; set; }
        public string agent_instance_id { get; set; }
        public long session_id { get; set; }
        public int buttons_mask { get; set; }
        public long issued_at_ms { get; set; }
        public int valid_for_ms { get; set; }
        public string signature { get; set; }
    }

    internal sealed class RemoteInputSafetyEvent
    {
        public string schema { get; set; }
        public string event_id { get; set; }
        public string epoch { get; set; }
        public string agent_instance_id { get; set; }
        public long session_id { get; set; }
        public string reason { get; set; }
        public long released_at_ms { get; set; }
        public int previous_buttons_mask { get; set; }
    }

    internal sealed class RemoteInputRuntimeState
    {
        public string schema { get; set; }
        public string agent_instance_id { get; set; }
        public long session_id { get; set; }
        public int buttons_mask { get; set; }
        public string phase { get; set; }
        public bool safety_quarantined { get; set; }
    }

    internal sealed class RemoteInputState
    {
        public string schema { get; set; }
        public string phase { get; set; }
        public string current_epoch { get; set; }
        public long highest_sequence { get; set; }
        public List<string> retired_epochs { get; set; }
        public int buttons_mask { get; set; }
        public int risk_buttons_mask { get; set; }
        public RemoteInputCommand last_command { get; set; }
        public RemoteInputResult last_result { get; set; }
        public RemoteInputResult pending_result { get; set; }
        public RemoteInputSafetyEvent pending_safety_event { get; set; }
        public bool safety_quarantined { get; set; }

        internal static RemoteInputState Empty()
        {
            return new RemoteInputState {
                schema = "mousse-remote-input-state-v1",
                phase = "IDLE",
                retired_epochs = new List<string>(),
            };
        }
    }

    internal sealed class RemoteInputJournal
    {
        private readonly string path;
        private readonly JavaScriptSerializer serializer = new JavaScriptSerializer();

        internal RemoteInputJournal(string path)
        {
            if (string.IsNullOrWhiteSpace(path) || !Path.IsPathRooted(path))
                throw new InvalidDataException("remote input state path must be absolute");
            this.path = Path.GetFullPath(path);
        }

        internal RemoteInputState Load()
        {
            if (!File.Exists(path))
                throw new InvalidDataException(
                    "remote input journal is missing; explicit initialization is required");
            RemoteInputState state;
            try
            {
                state = serializer.Deserialize<RemoteInputState>(
                    File.ReadAllText(path, Encoding.UTF8));
            }
            catch (Exception ex)
            {
                throw new InvalidDataException(
                    "remote input journal is unreadable; refusing replay-unsafe recovery", ex);
            }
            if (state == null || state.schema != "mousse-remote-input-state-v1" ||
                (state.phase != "IDLE" && state.phase != "EXECUTING" && state.phase != "FINAL") ||
                state.highest_sequence < 0 || state.buttons_mask < 0 || state.buttons_mask > 0x1F ||
                state.risk_buttons_mask < 0 || state.risk_buttons_mask > 0x1F)
                throw new InvalidDataException("remote input journal has an invalid shape");
            if (state.retired_epochs == null) state.retired_epochs = new List<string>();
            if (state.phase == "EXECUTING" && state.last_command == null)
                throw new InvalidDataException("executing remote input journal has no command");
            if (state.phase == "FINAL" && (state.last_command == null || state.last_result == null))
                throw new InvalidDataException("final remote input journal has no result");
            if ((state.current_epoch == null) != (state.highest_sequence == 0) ||
                (state.current_epoch != null && !CanonicalGuid(state.current_epoch)) ||
                state.retired_epochs.Count > 64)
                throw new InvalidDataException("remote input journal epoch state is invalid");
            HashSet<string> retired = new HashSet<string>(StringComparer.Ordinal);
            foreach (string epoch in state.retired_epochs)
            {
                if (!CanonicalGuid(epoch) || epoch == state.current_epoch || !retired.Add(epoch))
                    throw new InvalidDataException("remote input retired epoch state is invalid");
            }
            if (state.last_command != null)
            {
                RemoteInputCommand command = state.last_command;
                if (!CanonicalGuid(command.command_id) || !CanonicalGuid(command.epoch) ||
                    !CanonicalGuid(command.agent_instance_id) || command.sequence <= 0 ||
                    command.epoch != state.current_epoch ||
                    command.sequence > state.highest_sequence)
                    throw new InvalidDataException("remote input journal command identity is invalid");
            }
            if (state.last_result != null &&
                (state.last_command == null ||
                 state.last_result.command_id != state.last_command.command_id ||
                 state.last_result.epoch != state.last_command.epoch ||
                 state.last_result.sequence != state.last_command.sequence ||
                 state.last_result.agent_instance_id != state.last_command.agent_instance_id ||
                 state.last_result.session_id != state.last_command.session_id))
                throw new InvalidDataException("remote input journal result identity is invalid");
            if (state.pending_safety_event != null &&
                (!CanonicalGuid(state.pending_safety_event.event_id) ||
                 !CanonicalGuid(state.pending_safety_event.epoch) ||
                 !CanonicalGuid(state.pending_safety_event.agent_instance_id) ||
                 state.pending_safety_event.session_id <= 0 ||
                 state.pending_safety_event.reason != "LEASE_EXPIRED" ||
                 state.pending_safety_event.previous_buttons_mask <= 0 ||
                 state.pending_safety_event.previous_buttons_mask > 0x1F))
                throw new InvalidDataException("remote input safety event is invalid");
            return state;
        }

        internal void Initialize()
        {
            if (File.Exists(path) || File.Exists(path + ".new") ||
                File.Exists(path + ".previous") || File.Exists(path + ".lock") ||
                File.Exists(path + ".recovery.json"))
                throw new InvalidDataException(
                    "remote input journal history exists; refusing destructive initialization");
            string directory = Path.GetDirectoryName(path);
            if (string.IsNullOrEmpty(directory))
                throw new InvalidDataException("remote input state directory is invalid");
            Directory.CreateDirectory(directory);
            try
            {
                using (new FileStream(
                    path + ".lock", FileMode.CreateNew, FileAccess.ReadWrite,
                    FileShare.None, 1, FileOptions.WriteThrough))
                {
                    if (File.Exists(path) || File.Exists(path + ".new") ||
                        File.Exists(path + ".previous") ||
                        File.Exists(path + ".recovery.json"))
                        throw new InvalidDataException(
                            "remote input journal history appeared during initialization");
                    Save(RemoteInputState.Empty());
                }
            }
            catch (IOException ex)
            {
                throw new InvalidDataException(
                    "remote input journal initialization is concurrent or historical", ex);
            }
        }

        internal FileStream AcquireExclusiveLock()
        {
            string directory = Path.GetDirectoryName(path);
            if (string.IsNullOrEmpty(directory))
                throw new InvalidDataException("remote input state directory is invalid");
            Directory.CreateDirectory(directory);
            try
            {
                return new FileStream(
                    path + ".lock", FileMode.OpenOrCreate, FileAccess.ReadWrite,
                    FileShare.None, 1, FileOptions.WriteThrough);
            }
            catch (IOException ex)
            {
                throw new RemoteInputOwnershipException(
                    "remote input journal is already owned by another process", ex);
            }
        }

        internal void WriteRecoveryReceipt(string status, string detail)
        {
            string receipt = path + ".recovery.json";
            string temporary = receipt + ".new";
            Dictionary<string, object> value = new Dictionary<string, object> {
                { "schema", "mousse-remote-input-recovery-v1" },
                { "status", status },
                { "detail", detail },
                { "released_at_ms", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() },
                { "release_mask", 0x1F },
            };
            byte[] data = Encoding.UTF8.GetBytes(serializer.Serialize(value));
            try
            {
                using (FileStream stream = new FileStream(
                    temporary, FileMode.Create, FileAccess.Write, FileShare.None,
                    4096, FileOptions.WriteThrough))
                {
                    stream.Write(data, 0, data.Length);
                    stream.Flush(true);
                }
                if (File.Exists(receipt)) File.Replace(temporary, receipt, null, true);
                else File.Move(temporary, receipt);
            }
            finally
            {
                Array.Clear(data, 0, data.Length);
                if (File.Exists(temporary)) File.Delete(temporary);
            }
        }

        private static bool CanonicalGuid(string value)
        {
            Guid parsed;
            return Guid.TryParse(value, out parsed) && parsed.ToString() == value;
        }

        internal void Save(RemoteInputState state)
        {
            string directory = Path.GetDirectoryName(path);
            if (string.IsNullOrEmpty(directory))
                throw new InvalidDataException("remote input state directory is invalid");
            Directory.CreateDirectory(directory);
            string temporary = path + ".new";
            string previous = path + ".previous";
            byte[] data = Encoding.UTF8.GetBytes(serializer.Serialize(state));
            try
            {
                using (FileStream stream = new FileStream(
                    temporary, FileMode.Create, FileAccess.Write, FileShare.None,
                    4096, FileOptions.WriteThrough))
                {
                    stream.Write(data, 0, data.Length);
                    stream.Flush(true);
                }
                if (File.Exists(path))
                {
                    if (File.Exists(previous)) File.Delete(previous);
                    File.Replace(temporary, path, previous, true);
                }
                else
                {
                    File.Move(temporary, path);
                }
            }
            finally
            {
                Array.Clear(data, 0, data.Length);
                if (File.Exists(temporary)) File.Delete(temporary);
            }
        }
    }

    internal interface IRemoteInputAdapter
    {
        int Apply(RemoteInputCommand command, int currentButtons);
        int ReleaseAll(int currentButtons);
    }

    internal sealed class WindowsMouseAdapter : IRemoteInputAdapter
    {
        private const uint InputMouse = 0;
        private const uint Move = 0x0001;
        private const uint LeftDown = 0x0002;
        private const uint LeftUp = 0x0004;
        private const uint RightDown = 0x0008;
        private const uint RightUp = 0x0010;
        private const uint MiddleDown = 0x0020;
        private const uint MiddleUp = 0x0040;
        private const uint XDown = 0x0080;
        private const uint XUp = 0x0100;
        private const uint Wheel = 0x0800;

        [StructLayout(LayoutKind.Sequential)]
        private struct Input
        {
            internal uint type;
            internal InputUnion data;
        }

        [StructLayout(LayoutKind.Explicit)]
        private struct InputUnion
        {
            [FieldOffset(0)] internal MouseInput mouse;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct MouseInput
        {
            internal int dx;
            internal int dy;
            internal uint mouseData;
            internal uint flags;
            internal uint time;
            internal UIntPtr extraInfo;
        }

        [DllImport("user32.dll", SetLastError = true)]
        private static extern uint SendInput(
            uint inputCount, [In] Input[] inputs, int inputSize);

        private static Input Mouse(int dx, int dy, uint data, uint flags)
        {
            return new Input {
                type = InputMouse,
                data = new InputUnion {
                    mouse = new MouseInput {
                        dx = dx, dy = dy, mouseData = data, flags = flags,
                        time = 0, extraInfo = UIntPtr.Zero,
                    },
                },
            };
        }

        private static void Emit(List<Input> inputs)
        {
            if (inputs.Count == 0) return;
            Input[] batch = inputs.ToArray();
            uint inserted = SendInput((uint)batch.Length, batch, Marshal.SizeOf(typeof(Input)));
            if (inserted != batch.Length)
                throw new InvalidOperationException(string.Format(
                    CultureInfo.InvariantCulture,
                    "SendInput accepted {0} of {1} events (win32={2})",
                    inserted, batch.Length, Marshal.GetLastWin32Error()));
        }

        private static int ApplyButtons(int current, int requested)
        {
            List<Input> inputs = new List<Input>();
            int changed = current ^ requested;
            AddButton(inputs, changed, requested, 0x01, LeftDown, LeftUp, 0);
            AddButton(inputs, changed, requested, 0x02, RightDown, RightUp, 0);
            AddButton(inputs, changed, requested, 0x04, MiddleDown, MiddleUp, 0);
            AddButton(inputs, changed, requested, 0x08, XDown, XUp, 1);
            AddButton(inputs, changed, requested, 0x10, XDown, XUp, 2);
            Emit(inputs);
            return requested;
        }

        private static void AddButton(
            List<Input> inputs, int changed, int requested, int bit,
            uint down, uint up, uint data)
        {
            if ((changed & bit) == 0) return;
            inputs.Add(Mouse(0, 0, data, (requested & bit) != 0 ? down : up));
        }

        public int Apply(RemoteInputCommand command, int currentButtons)
        {
            if (command.kind == "move")
            {
                Emit(new List<Input> { Mouse(command.dx, command.dy, 0, Move) });
                return currentButtons;
            }
            if (command.kind == "scroll")
            {
                uint wheelData = unchecked((uint)(command.wheel * 120));
                Emit(new List<Input> { Mouse(0, 0, wheelData, Wheel) });
                return currentButtons;
            }
            if (command.kind == "buttons") return ApplyButtons(currentButtons, command.buttons);
            if (command.kind == "release") return ApplyButtons(currentButtons, 0);
            throw new InvalidDataException("unsupported remote input command kind");
        }

        public int ReleaseAll(int currentButtons)
        {
            return ApplyButtons(currentButtons, 0);
        }
    }

    internal sealed class RemoteInputProcessor : IDisposable
    {
        private const string CommandSchema = "mousse-remote-input-command-v1";
        private const string ResultSchema = "mousse-remote-input-result-v1";
        private const string LeaseSchema = "mousse-remote-input-lease-v1";
        private const string SafetyEventSchema = "mousse-remote-input-safety-event-v1";
        private readonly object gate = new object();
        private readonly byte[] secret;
        private readonly string agentInstanceId;
        private readonly long sessionId;
        private readonly int clockSkewMilliseconds;
        private readonly int buttonLeaseMilliseconds;
        private readonly RemoteInputJournal journal;
        private readonly IRemoteInputAdapter adapter;
        private readonly Func<long> wallTimeMilliseconds;
        private readonly Func<long> monotonicTimestamp;
        private readonly Timer watchdog;
        private readonly FileStream journalLock;
        private readonly Func<bool> executionGuard;
        private readonly Func<bool> safetyReleaseGuard;
        private RemoteInputState state;
        private long buttonLeaseDeadline;
        private bool disposed;

        internal RemoteInputProcessor(
            byte[] secret, string agentInstanceId, long sessionId, string statePath,
            IRemoteInputAdapter adapter, int clockSkewMilliseconds,
            int buttonLeaseMilliseconds, Func<long> wallTimeMilliseconds,
            Func<long> monotonicTimestamp, Func<bool> executionGuard,
            Func<bool> safetyReleaseGuard, bool startWatchdog)
        {
            if (secret == null || secret.Length < 16) throw new ArgumentException("remote input secret is invalid");
            Guid parsedInstance;
            if (!Guid.TryParse(agentInstanceId, out parsedInstance) ||
                parsedInstance.ToString() != agentInstanceId)
                throw new ArgumentException("remote input agent instance is invalid");
            if (sessionId <= 0 || sessionId > UInt32.MaxValue)
                throw new ArgumentOutOfRangeException("sessionId");
            if (clockSkewMilliseconds < 0 || clockSkewMilliseconds > 5000)
                throw new ArgumentOutOfRangeException("clockSkewMilliseconds");
            if (buttonLeaseMilliseconds < 250 || buttonLeaseMilliseconds > 5000)
                throw new ArgumentOutOfRangeException("buttonLeaseMilliseconds");
            this.secret = (byte[])secret.Clone();
            this.agentInstanceId = agentInstanceId;
            this.sessionId = sessionId;
            this.adapter = adapter ?? throw new ArgumentNullException("adapter");
            this.clockSkewMilliseconds = clockSkewMilliseconds;
            this.buttonLeaseMilliseconds = buttonLeaseMilliseconds;
            this.wallTimeMilliseconds = wallTimeMilliseconds ??
                delegate { return DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(); };
            this.monotonicTimestamp = monotonicTimestamp ?? delegate { return StopwatchTimestamp(); };
            this.executionGuard = executionGuard ?? delegate { return true; };
            this.safetyReleaseGuard = safetyReleaseGuard ?? delegate { return true; };
            journal = new RemoteInputJournal(statePath);
            journalLock = journal.AcquireExclusiveLock();
            try
            {
                state = journal.Load();
                RecoverIndeterminateState();
                journal.Save(state);
            }
            catch (Exception journalFailure)
            {
                Exception releaseFailure = null;
                try
                {
                    if (!SafetyReleaseAllowed())
                        throw new InvalidOperationException(
                            "interactive target is unavailable for conservative release");
                    int remaining = adapter.ReleaseAll(0x1F);
                    if (remaining != 0)
                        throw new InvalidOperationException(
                            "conservative release returned a non-zero button mask");
                    journal.WriteRecoveryReceipt(
                        "RELEASED_ALL", "journal unavailable; all five buttons released");
                }
                catch (Exception ex)
                {
                    releaseFailure = ex;
                    try
                    {
                        journal.WriteRecoveryReceipt(
                            "RELEASE_UNPROVEN", ex.GetType().Name + ": " + ex.Message);
                    }
                    catch { }
                }
                journalLock.Dispose();
                Array.Clear(this.secret, 0, this.secret.Length);
                throw new RemoteInputRecoveryRequiredException(
                    releaseFailure == null
                        ? "remote input journal unavailable; conservative release completed; explicit recovery is required"
                        : "remote input journal unavailable and conservative release is unproven",
                    releaseFailure == null ? journalFailure : releaseFailure);
            }
            watchdog = startWatchdog
                ? new Timer(WatchdogTick, null, 100, 100)
                : null;
        }

        private static long StopwatchTimestamp()
        {
            return System.Diagnostics.Stopwatch.GetTimestamp();
        }

        private long AddMilliseconds(long timestamp, int milliseconds)
        {
            return checked(timestamp + (long)Math.Ceiling(
                milliseconds * (double)System.Diagnostics.Stopwatch.Frequency / 1000.0));
        }

        private void RecoverIndeterminateState()
        {
            if (state.phase != "EXECUTING" && state.buttons_mask == 0 &&
                state.risk_buttons_mask == 0) return;
            int risk = state.buttons_mask | state.risk_buttons_mask;
            if (risk != 0)
            {
                if (!SafetyReleaseAllowed())
                    throw new InvalidOperationException(
                        "interactive target changed before recovery release");
                state.buttons_mask = adapter.ReleaseAll(risk);
            }
            if (state.phase == "EXECUTING")
            {
                state.last_result = Result(state.last_command, "UNKNOWN",
                    "RECOVERED_INDETERMINATE", state.buttons_mask);
                state.pending_result = state.last_result;
                state.phase = "FINAL";
            }
            state.risk_buttons_mask = 0;
            journal.Save(state);
        }

        internal RemoteInputResult PendingResult
        {
            get { lock (gate) return state.pending_result; }
        }

        internal RemoteInputSafetyEvent PendingSafetyEvent
        {
            get { lock (gate) return state.pending_safety_event; }
        }

        internal RemoteInputRuntimeState RuntimeState
        {
            get
            {
                lock (gate)
                {
                    return new RemoteInputRuntimeState {
                        schema = "mousse-remote-input-runtime-state-v1",
                        agent_instance_id = agentInstanceId,
                        session_id = sessionId,
                        buttons_mask = state.buttons_mask,
                        phase = state.phase,
                        safety_quarantined = state.safety_quarantined,
                    };
                }
            }
        }

        internal RemoteInputResult Process(RemoteInputCommand command)
        {
            lock (gate)
            {
                ThrowIfDisposed();
                long receivedAt = monotonicTimestamp();
                try
                {
                    Validate(command);
                }
                catch (RemoteInputRejectedException ex)
                {
                    return PersistRejected(command, ex.Code);
                }

                if (state.safety_quarantined && command.kind != "release")
                    return PersistRejected(command, "SAFETY_QUARANTINED");

                if (SameIdentity(state.last_command, command) && state.last_result != null)
                {
                    state.pending_result = state.last_result;
                    journal.Save(state);
                    return state.last_result;
                }
                if (state.retired_epochs.Contains(command.epoch))
                    return PersistRejected(command, "RETIRED_EPOCH");
                if (state.current_epoch == command.epoch &&
                    command.sequence <= state.highest_sequence)
                    return PersistRejected(command, "SEQUENCE_REPLAY");
                if ((command.kind == "move" || command.kind == "scroll") &&
                    command.buttons != state.buttons_mask)
                    return PersistRejected(command, "BUTTON_STATE_MISMATCH");

                long now = wallTimeMilliseconds();
                long elapsedTicks = monotonicTimestamp() - receivedAt;
                double elapsedMs = elapsedTicks * 1000.0 /
                    System.Diagnostics.Stopwatch.Frequency;
                if (now > command.expires_at_ms + clockSkewMilliseconds ||
                    elapsedMs >= command.ttl_ms)
                    return PersistRejected(command, "COMMAND_EXPIRED");

                if (state.current_epoch != command.epoch)
                {
                    if (!string.IsNullOrEmpty(state.current_epoch))
                    {
                        state.retired_epochs.Add(state.current_epoch);
                        if (state.retired_epochs.Count > 64) state.retired_epochs.RemoveAt(0);
                    }
                    state.current_epoch = command.epoch;
                }

                state.highest_sequence = command.sequence;
                state.phase = "EXECUTING";
                state.last_command = command;
                state.last_result = null;
                state.pending_result = null;
                state.risk_buttons_mask = state.buttons_mask | command.buttons;
                journal.Save(state);

                RemoteInputResult result;
                now = wallTimeMilliseconds();
                elapsedTicks = monotonicTimestamp() - receivedAt;
                elapsedMs = elapsedTicks * 1000.0 /
                    System.Diagnostics.Stopwatch.Frequency;
                if (now > command.expires_at_ms + clockSkewMilliseconds ||
                    elapsedMs >= command.ttl_ms)
                {
                    result = Result(command, "REJECTED", "COMMAND_EXPIRED",
                        state.buttons_mask);
                    state.last_result = result;
                    state.pending_result = result;
                    state.phase = "FINAL";
                    state.risk_buttons_mask = 0;
                    journal.Save(state);
                    return result;
                }
                if (!ExecutionAllowed())
                {
                    result = Result(command, "REJECTED", "TARGET_SESSION_UNAVAILABLE",
                        state.buttons_mask);
                    state.last_result = result;
                    state.pending_result = result;
                    state.phase = "FINAL";
                    state.risk_buttons_mask = 0;
                    journal.Save(state);
                    return result;
                }
                try
                {
                    state.buttons_mask = adapter.Apply(command, state.buttons_mask);
                    if (command.kind == "release" && state.buttons_mask == 0)
                        state.safety_quarantined = false;
                    result = Result(command, "EXECUTED", null, state.buttons_mask);
                }
                catch (Exception)
                {
                    state.buttons_mask |= state.risk_buttons_mask;
                    result = Result(command, "UNKNOWN", "INPUT_OUTCOME_UNCERTAIN",
                        state.buttons_mask);
                }
                state.last_result = result;
                state.pending_result = result;
                state.phase = "FINAL";
                state.risk_buttons_mask = 0;
                if (state.buttons_mask != 0)
                    buttonLeaseDeadline = AddMilliseconds(
                        monotonicTimestamp(), buttonLeaseMilliseconds);
                else
                    buttonLeaseDeadline = 0;
                journal.Save(state);
                return result;
            }
        }

        internal void MarkReported(RemoteInputResult reported)
        {
            if (reported == null) return;
            lock (gate)
            {
                if (state.pending_result != null && SameIdentity(state.pending_result, reported))
                {
                    state.pending_result = null;
                    journal.Save(state);
                }
            }
        }

        internal void RenewLease(RemoteInputLease lease)
        {
            if (lease == null) return;
            lock (gate)
            {
                ThrowIfDisposed();
                Guid parsed;
                if (lease.schema != LeaseSchema ||
                    !Guid.TryParse(lease.epoch, out parsed) || parsed.ToString() != lease.epoch ||
                    !Guid.TryParse(lease.agent_instance_id, out parsed) ||
                        parsed.ToString() != lease.agent_instance_id ||
                    lease.agent_instance_id != agentInstanceId || lease.session_id != sessionId ||
                    lease.epoch != state.current_epoch || state.buttons_mask == 0 ||
                    lease.buttons_mask != state.buttons_mask ||
                    lease.valid_for_ms < 250 || lease.valid_for_ms > 5000 ||
                    lease.issued_at_ms > wallTimeMilliseconds() + clockSkewMilliseconds ||
                    wallTimeMilliseconds() > lease.issued_at_ms + lease.valid_for_ms +
                        clockSkewMilliseconds ||
                    !FixedEquals(SignLease(lease), lease.signature))
                    throw new InvalidDataException("remote input lease is invalid");
                buttonLeaseDeadline = AddMilliseconds(
                    monotonicTimestamp(),
                    Math.Min(buttonLeaseMilliseconds, lease.valid_for_ms));
            }
        }

        internal void MarkSafetyEventReported(RemoteInputSafetyEvent reported)
        {
            if (reported == null) return;
            lock (gate)
            {
                if (state.pending_safety_event != null &&
                    state.pending_safety_event.event_id == reported.event_id)
                {
                    state.pending_safety_event = null;
                    journal.Save(state);
                }
            }
        }

        internal void EnforceSafetyLease()
        {
            lock (gate)
            {
                if (disposed || state.buttons_mask == 0 || buttonLeaseDeadline == 0 ||
                    monotonicTimestamp() < buttonLeaseDeadline) return;
                int previousButtons = state.buttons_mask;
                if (!SafetyReleaseAllowed())
                    throw new InvalidOperationException(
                        "interactive target changed before safety release");
                state.buttons_mask = adapter.ReleaseAll(state.buttons_mask);
                state.risk_buttons_mask = 0;
                buttonLeaseDeadline = 0;
                state.pending_safety_event = new RemoteInputSafetyEvent {
                    schema = SafetyEventSchema,
                    event_id = Guid.NewGuid().ToString(),
                    epoch = state.current_epoch,
                    agent_instance_id = agentInstanceId,
                    session_id = sessionId,
                    reason = "LEASE_EXPIRED",
                    released_at_ms = wallTimeMilliseconds(),
                    previous_buttons_mask = previousButtons,
                };
                state.safety_quarantined = true;
                journal.Save(state);
            }
        }

        private void WatchdogTick(object ignored)
        {
            try { EnforceSafetyLease(); }
            catch (Exception ex)
            {
                Console.Error.WriteLine("[{0:O}] REMOTE INPUT WATCHDOG DEGRADED: {1}",
                    DateTimeOffset.Now, ex.Message);
            }
        }

        private RemoteInputResult PersistRejected(RemoteInputCommand command, string code)
        {
            RemoteInputResult result = Result(command, "REJECTED", code, state.buttons_mask);
            state.pending_result = result;
            journal.Save(state);
            return result;
        }

        private void Validate(RemoteInputCommand command)
        {
            if (command == null) throw new RemoteInputRejectedException("COMMAND_MISSING");
            Guid parsed;
            if (command.schema != CommandSchema ||
                !Guid.TryParse(command.command_id, out parsed) || parsed.ToString() != command.command_id ||
                !Guid.TryParse(command.epoch, out parsed) || parsed.ToString() != command.epoch ||
                !Guid.TryParse(command.agent_instance_id, out parsed) ||
                    parsed.ToString() != command.agent_instance_id ||
                command.sequence <= 0 || command.session_id <= 0)
                throw new RemoteInputRejectedException("COMMAND_IDENTITY_INVALID");
            if (command.agent_instance_id != agentInstanceId || command.session_id != sessionId)
                throw new RemoteInputRejectedException("TARGET_IDENTITY_MISMATCH");
            if (command.issued_at_ms < 0 || command.expires_at_ms < command.issued_at_ms ||
                command.ttl_ms < 100 || command.ttl_ms > 5000 ||
                command.expires_at_ms - command.issued_at_ms != command.ttl_ms)
                throw new RemoteInputRejectedException("COMMAND_TTL_INVALID");
            long now = wallTimeMilliseconds();
            if (command.issued_at_ms > now + clockSkewMilliseconds ||
                now > command.expires_at_ms + clockSkewMilliseconds)
                throw new RemoteInputRejectedException("COMMAND_EXPIRED");
            if (command.dx < Int16.MinValue || command.dx > Int16.MaxValue ||
                command.dy < Int16.MinValue || command.dy > Int16.MaxValue ||
                command.buttons < 0 || command.buttons > 0x1F ||
                command.wheel < -127 || command.wheel > 127)
                throw new RemoteInputRejectedException("COMMAND_BOUNDS_INVALID");
            bool shapeValid =
                (command.kind == "move" && command.wheel == 0) ||
                (command.kind == "buttons" && command.dx == 0 && command.dy == 0 && command.wheel == 0) ||
                (command.kind == "scroll" && command.dx == 0 && command.dy == 0) ||
                (command.kind == "release" && command.dx == 0 && command.dy == 0 &&
                    command.wheel == 0 && command.buttons == 0);
            if (!shapeValid) throw new RemoteInputRejectedException("COMMAND_SHAPE_INVALID");
            string expected = Sign(command);
            if (!FixedEquals(expected, command.signature))
                throw new RemoteInputRejectedException("COMMAND_SIGNATURE_INVALID");
        }

        private string Sign(RemoteInputCommand command)
        {
            string canonical = string.Join("\n", new string[] {
                CommandSchema, command.epoch,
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
            using (HMACSHA256 hmac = new HMACSHA256(secret))
                return Hex(hmac.ComputeHash(Encoding.ASCII.GetBytes(canonical))).ToLowerInvariant();
        }

        private string SignLease(RemoteInputLease lease)
        {
            string canonical = string.Join("\n", new string[] {
                LeaseSchema, lease.epoch, lease.agent_instance_id,
                lease.session_id.ToString(CultureInfo.InvariantCulture),
                lease.buttons_mask.ToString(CultureInfo.InvariantCulture),
                lease.issued_at_ms.ToString(CultureInfo.InvariantCulture),
                lease.valid_for_ms.ToString(CultureInfo.InvariantCulture),
            });
            using (HMACSHA256 hmac = new HMACSHA256(secret))
                return Hex(hmac.ComputeHash(Encoding.ASCII.GetBytes(canonical))).ToLowerInvariant();
        }

        private RemoteInputResult Result(
            RemoteInputCommand command, string status, string errorCode, int buttons)
        {
            return new RemoteInputResult {
                schema = ResultSchema,
                command_id = command.command_id,
                epoch = command.epoch,
                sequence = command.sequence,
                agent_instance_id = command.agent_instance_id,
                session_id = command.session_id,
                status = status,
                error_code = errorCode,
                executed_at_ms = wallTimeMilliseconds(),
                buttons_mask = buttons,
            };
        }

        private static bool SameIdentity(RemoteInputCommand first, RemoteInputCommand second)
        {
            return first != null && second != null && first.command_id == second.command_id &&
                first.epoch == second.epoch && first.sequence == second.sequence &&
                first.agent_instance_id == second.agent_instance_id &&
                first.session_id == second.session_id;
        }

        private static bool SameIdentity(RemoteInputResult first, RemoteInputResult second)
        {
            return first.command_id == second.command_id && first.epoch == second.epoch &&
                first.sequence == second.sequence &&
                first.agent_instance_id == second.agent_instance_id &&
                first.session_id == second.session_id;
        }

        private static bool FixedEquals(string first, string second)
        {
            if (first == null || second == null || first.Length != second.Length) return false;
            int difference = 0;
            for (int index = 0; index < first.Length; index++)
                difference |= char.ToLowerInvariant(first[index]) ^ char.ToLowerInvariant(second[index]);
            return difference == 0;
        }

        private static string Hex(byte[] bytes)
        {
            StringBuilder result = new StringBuilder(bytes.Length * 2);
            foreach (byte value in bytes)
                result.Append(value.ToString("X2", CultureInfo.InvariantCulture));
            return result.ToString();
        }

        private void ThrowIfDisposed()
        {
            if (disposed) throw new ObjectDisposedException("RemoteInputProcessor");
        }

        private bool ExecutionAllowed()
        {
            try { return executionGuard(); }
            catch { return false; }
        }

        private bool SafetyReleaseAllowed()
        {
            try { return safetyReleaseGuard(); }
            catch { return false; }
        }

        public void Dispose()
        {
            Exception failure = null;
            lock (gate)
            {
                if (disposed) return;
                if (watchdog != null) watchdog.Change(Timeout.Infinite, Timeout.Infinite);
                try
                {
                    int risk = state.buttons_mask | state.risk_buttons_mask;
                    if (risk != 0)
                    {
                        if (!SafetyReleaseAllowed())
                            throw new InvalidOperationException(
                                "interactive target changed before shutdown release");
                        state.buttons_mask = adapter.ReleaseAll(risk);
                    }
                    state.risk_buttons_mask = 0;
                    journal.Save(state);
                }
                catch (Exception ex)
                {
                    failure = ex;
                }
                finally
                {
                    disposed = true;
                    Array.Clear(secret, 0, secret.Length);
                }
            }
            if (watchdog != null) watchdog.Dispose();
            journalLock.Dispose();
            if (failure != null)
                throw new InvalidOperationException(
                    "remote input shutdown could not confirm button release", failure);
        }
    }

    internal sealed class RemoteInputRejectedException : Exception
    {
        internal string Code { get; private set; }

        internal RemoteInputRejectedException(string code) : base(code)
        {
            Code = code;
        }
    }

    internal sealed class RemoteInputRecoveryRequiredException : Exception
    {
        internal RemoteInputRecoveryRequiredException(string message, Exception inner)
            : base(message, inner) { }
    }

    internal sealed class RemoteInputOwnershipException : Exception
    {
        internal RemoteInputOwnershipException(string message, Exception inner)
            : base(message, inner) { }
    }

    internal sealed class RemoteInputReadinessException : Exception
    {
        internal RemoteInputReadinessException(string message, Exception inner)
            : base(message, inner) { }
    }
}
