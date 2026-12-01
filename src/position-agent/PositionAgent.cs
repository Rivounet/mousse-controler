using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.Security;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using Windows.Devices.Bluetooth;
using Windows.Devices.Bluetooth.GenericAttributeProfile;
using Windows.Devices.Enumeration;

namespace MousseControler.PositionAgent
{
    internal sealed class AgentConfig
    {
        public string Endpoint { get; set; }
        public string KeyId { get; set; }
        public string SecretDpapi { get; set; }
        public string CertificateSha256 { get; set; }
        public int IntervalMilliseconds { get; set; }
        public int RequestTimeoutMilliseconds { get; set; }
        public bool EnableRemoteInput { get; set; }
        public string RemoteInputStatePath { get; set; }
        public int RemoteInputClockSkewMilliseconds { get; set; }
        public int RemoteInputButtonLeaseMilliseconds { get; set; }
        public string RemoteInputStopRequestPath { get; set; }
    }

    internal sealed class CaptureRequest
    {
        public string capture_id { get; set; }
        public string action_id { get; set; }
        public string moment { get; set; }
        public long expires_at_ms { get; set; }
        public int max_bytes { get; set; }
        public string format { get; set; }
    }

    internal sealed class PositionResponse
    {
        public long accepted_seq { get; set; }
        public CaptureRequest capture_request { get; set; }
        public RemoteInputCommand input_command { get; set; }
        public RemoteInputLease input_lease { get; set; }
    }

    internal sealed class CapturePoint
    {
        public int x { get; set; }
        public int y { get; set; }
    }

    internal sealed class CaptureMonitor
    {
        public int x { get; set; }
        public int y { get; set; }
        public int width { get; set; }
        public int height { get; set; }
        public bool primary { get; set; }
    }

    internal sealed class CaptureUpload
    {
        public string capture_id { get; set; }
        public string action_id { get; set; }
        public string moment { get; set; }
        public string state { get; set; }
        public long captured_at_ms { get; set; }
        public CapturePoint cursor { get; set; }
        public CaptureMonitor monitor { get; set; }
        public string image_base64 { get; set; }
        public string error { get; set; }
    }

    internal sealed class HogpReconnectMonitor : IDisposable
    {
        private const string Selector =
            "System.Devices.Aep.ProtocolId:=\"{BB7BB05E-5972-42B5-94FC-76EAA7084D49}\"";
        private static readonly string[] RequestedProperties = new string[0];
        private readonly string exactName;
        private readonly CancellationTokenSource cancellation = new CancellationTokenSource();
        private readonly Thread worker;
        private BluetoothLEDevice device;
        private IReadOnlyList<GattDeviceService> services;
        private GattSession session;
        private GattSessionStatus? observedSessionStatus;

        private readonly string expectedPairedAepIdSha256;

        internal HogpReconnectMonitor(string exactName, string expectedPairedAepIdSha256)
        {
            this.exactName = exactName;
            this.expectedPairedAepIdSha256 = NormalizeSha256(expectedPairedAepIdSha256);
            worker = new Thread(Run) { IsBackground = true, Name = "HOGP reconnect monitor" };
        }

        internal void Start()
        {
            Console.WriteLine("HOGP reconnect monitor: paired endpoint '" + exactName + "'.");
            worker.Start();
        }

        public void Dispose()
        {
            cancellation.Cancel();
            bool stopped = !worker.IsAlive || worker.Join(35000);
            ReleaseConnection();
            if (stopped) cancellation.Dispose();
        }

        private void Run()
        {
            while (!cancellation.IsCancellationRequested)
            {
                try
                {
                    if (device == null || session == null)
                    {
                        ReleaseConnection();
                        ConnectOnce();
                    }
                    else
                    {
                        ObserveSessionStatus();
                    }
                }
                catch (Exception ex)
                {
                    ReleaseConnection();
                    Console.Error.WriteLine("[{0:O}] HOGP reconnect pending: {1}",
                        DateTimeOffset.Now, ex.Message);
                }
                cancellation.Token.WaitHandle.WaitOne(2000);
            }
        }

        private void ConnectOnce()
        {
            DeviceInformationCollection candidates = DeviceInformation.FindAllAsync(
                Selector, RequestedProperties, DeviceInformationKind.AssociationEndpoint)
                .AsTask().GetAwaiter().GetResult();
            DeviceInformation selected = null;
            foreach (DeviceInformation candidate in candidates)
            {
                if (!string.Equals(candidate.Name, exactName, StringComparison.Ordinal) ||
                    !string.Equals(Hash(candidate.Id), expectedPairedAepIdSha256, StringComparison.Ordinal) ||
                    !candidate.Pairing.IsPaired)
                    continue;
                selected = candidate;
                break;
            }
            if (selected == null) throw new InvalidOperationException("paired HOGP endpoint is not connectable");

            BluetoothLEDevice candidateDevice = BluetoothLEDevice.FromIdAsync(selected.Id)
                .AsTask().GetAwaiter().GetResult();
            if (candidateDevice == null) throw new InvalidOperationException("BluetoothLEDevice creation returned null");
            GattDeviceServicesResult result = candidateDevice.GetGattServicesForUuidAsync(
                GattServiceUuids.HumanInterfaceDevice, BluetoothCacheMode.Uncached)
                .AsTask().GetAwaiter().GetResult();
            if (result.Status != GattCommunicationStatus.Success || result.Services.Count != 1)
            {
                foreach (GattDeviceService service in result.Services) service.Dispose();
                candidateDevice.Dispose();
                throw new InvalidOperationException("HOGP service connection status: " + result.Status);
            }
            GattSession candidateSession = result.Services[0].Session;
            if (candidateSession == null || !candidateSession.CanMaintainConnection)
            {
                if (candidateSession != null) candidateSession.Dispose();
                foreach (GattDeviceService service in result.Services) service.Dispose();
                candidateDevice.Dispose();
                throw new InvalidOperationException("HOGP session cannot maintain the connection");
            }
            try
            {
                candidateSession.MaintainConnection = true;
            }
            catch
            {
                candidateSession.Dispose();
                foreach (GattDeviceService service in result.Services) service.Dispose();
                candidateDevice.Dispose();
                throw;
            }
            if (cancellation.IsCancellationRequested)
            {
                DisposeSession(candidateSession);
                foreach (GattDeviceService service in result.Services) service.Dispose();
                candidateDevice.Dispose();
                return;
            }
            device = candidateDevice;
            services = result.Services;
            session = candidateSession;
            observedSessionStatus = candidateSession.SessionStatus;
            Console.WriteLine("[{0:O}] HOGP link connected; native HID service active.", DateTimeOffset.Now);
        }

        private void ObserveSessionStatus()
        {
            GattSessionStatus current = session.SessionStatus;
            if (observedSessionStatus == current) return;
            GattSessionStatus? previous = observedSessionStatus;
            observedSessionStatus = current;
            Console.WriteLine("[{0:O}] HOGP session status: {1}.", DateTimeOffset.Now, current);
            if (previous == GattSessionStatus.Closed && current == GattSessionStatus.Active)
                Console.WriteLine("[{0:O}] HOGP link reconnected; maintained GATT session active.",
                    DateTimeOffset.Now);
        }

        private static string NormalizeSha256(string value)
        {
            string normalized = (value ?? "").Trim().ToUpperInvariant();
            if (normalized.Length != 64 || normalized.Any(character =>
                !((character >= '0' && character <= '9') ||
                  (character >= 'A' && character <= 'F'))))
                throw new ArgumentException("HOGP device identity must contain 64 hex characters");
            return normalized;
        }

        private static string Hash(string value)
        {
            using (SHA256 sha = SHA256.Create())
                return string.Concat(sha.ComputeHash(Encoding.UTF8.GetBytes(value))
                    .Select(part => part.ToString("X2", CultureInfo.InvariantCulture)));
        }

        private void ReleaseConnection()
        {
            GattSession sessionToDispose = session;
            session = null;
            observedSessionStatus = null;
            if (sessionToDispose != null) DisposeSession(sessionToDispose);
            if (services != null)
            {
                foreach (GattDeviceService service in services) service.Dispose();
                services = null;
            }
            if (device != null)
            {
                device.Dispose();
                device = null;
            }
        }

        private static void DisposeSession(GattSession current)
        {
            try { current.MaintainConnection = false; }
            catch { }
            current.Dispose();
        }
    }

    internal sealed class DisplayInfo
    {
        public int X;
        public int Y;
        public int Width;
        public int Height;
        public uint DpiX;
        public uint DpiY;
        public bool Primary;

        public string Canonical()
        {
            return string.Format(CultureInfo.InvariantCulture, "{0},{1},{2},{3},{4},{5},{6}",
                X, Y, Width, Height, DpiX, DpiY, Primary ? 1 : 0);
        }

        public string Json()
        {
            return string.Format(CultureInfo.InvariantCulture,
                "{{\"x\":{0},\"y\":{1},\"width\":{2},\"height\":{3},\"dpi_x\":{4},\"dpi_y\":{5},\"primary\":{6}}}",
                X, Y, Width, Height, DpiX, DpiY, Primary ? "true" : "false");
        }
    }

    internal static class NativeMethods
    {
        [StructLayout(LayoutKind.Sequential)]
        internal struct Point { public int X; public int Y; }

        [StructLayout(LayoutKind.Sequential)]
        internal struct Rect { public int Left; public int Top; public int Right; public int Bottom; }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
        internal struct MonitorInfo
        {
            public int Size;
            public Rect Monitor;
            public Rect Work;
            public uint Flags;
        }

        internal delegate bool MonitorEnumProc(IntPtr monitor, IntPtr hdc, ref Rect rect, IntPtr data);

        [DllImport("user32.dll")]
        internal static extern bool GetPhysicalCursorPos(out Point point);

        [DllImport("user32.dll")]
        internal static extern bool SetProcessDpiAwarenessContext(IntPtr value);

        [DllImport("user32.dll")]
        internal static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr clip, MonitorEnumProc callback, IntPtr data);

        [DllImport("user32.dll", CharSet = CharSet.Auto)]
        internal static extern bool GetMonitorInfo(IntPtr monitor, ref MonitorInfo info);

        [DllImport("shcore.dll")]
        internal static extern int GetDpiForMonitor(IntPtr monitor, int dpiType, out uint dpiX, out uint dpiY);

        [DllImport("kernel32.dll")]
        internal static extern bool ProcessIdToSessionId(uint processId, out uint sessionId);

        [DllImport("kernel32.dll")]
        internal static extern uint WTSGetActiveConsoleSessionId();

        [DllImport("user32.dll", SetLastError = true)]
        internal static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint desiredAccess);

        [DllImport("user32.dll", SetLastError = true)]
        internal static extern bool CloseDesktop(IntPtr desktop);

        internal const uint DesktopReadObjects = 0x0001;
        internal const uint MonitorPrimary = 0x00000001;
    }

    internal sealed class Agent : IDisposable
    {
        private const int MaximumResponseBytes = 64 * 1024;
        private readonly AgentConfig config;
        private readonly byte[] secret;
        private readonly string certificatePin;
        private readonly HttpClient httpClient;
        private long sequence;
        private string previousTopology;
        private uint previousSession = uint.MaxValue;
        private string agentInstanceId = Guid.NewGuid().ToString();
        private uint remoteInputSession = UInt32.MaxValue;
        private RemoteInputProcessor remoteInput;
        private volatile bool localStopRequested;
        private bool readinessWritten;
        private long lastReadinessWrittenAtMs;

        internal Agent(AgentConfig config)
        {
            this.config = config;
            sequence = checked(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() * 1000L);
            secret = ProtectedData.Unprotect(Convert.FromBase64String(config.SecretDpapi), null,
                DataProtectionScope.CurrentUser);
            certificatePin = NormalizeHex(config.CertificateSha256);
            if (certificatePin.Length != 64) throw new InvalidDataException("certificate SHA-256 must contain 64 hex characters");
            HttpClientHandler handler = new HttpClientHandler {
                UseProxy = false,
                Proxy = null,
                UseCookies = false,
                AllowAutoRedirect = false,
                UseDefaultCredentials = false,
            };
            handler.ServerCertificateCustomValidationCallback = ValidateCertificate;
            httpClient = new HttpClient(handler, true) { Timeout = Timeout.InfiniteTimeSpan };
            if (config.EnableRemoteInput) DeleteReadinessMarker(true);
        }

        public void Dispose()
        {
            DeleteReadinessMarker(false);
            if (remoteInput != null)
            {
                remoteInput.Dispose();
                remoteInput = null;
            }
            if (httpClient != null) httpClient.Dispose();
            if (secret != null) Array.Clear(secret, 0, secret.Length);
        }

        internal void Run(CancellationToken token)
        {
            Console.WriteLine("Mousse Position Agent — visible, outbound-only. Ctrl+C to stop.");
            Console.WriteLine("Endpoint: " + config.Endpoint);
            Console.WriteLine(config.EnableRemoteInput
                ? "Remote input qualification: ENABLED (local adapter, durable journal, safety lease)."
                : "Remote input qualification: disabled.");
            while (!token.IsCancellationRequested)
            {
                if (ObserveRemoteStopRequest()) break;
                Stopwatch cycle = Stopwatch.StartNew();
                try
                {
                    NativeMethods.Point point;
                    long cursorStarted = Stopwatch.GetTimestamp();
                    if (!NativeMethods.GetPhysicalCursorPos(out point))
                        throw new InvalidOperationException("GetPhysicalCursorPos failed: " + Marshal.GetLastWin32Error());
                    long cursorReadMicroseconds = (Stopwatch.GetTimestamp() - cursorStarted) * 1000000L /
                        Stopwatch.Frequency;
                    uint session;
                    if (!NativeMethods.ProcessIdToSessionId((uint)Process.GetCurrentProcess().Id, out session))
                        throw new InvalidOperationException("ProcessIdToSessionId failed");
                    EnsureRemoteInput(session);
                    bool inputDesktop = InputDesktopAvailable();
                    bool activeConsole = NativeMethods.WTSGetActiveConsoleSessionId() == session;
                    List<DisplayInfo> displays = ReadDisplays();
                    string topology = TopologyHash(displays);
                    if (session != previousSession || topology != previousTopology)
                    {
                        Console.WriteLine("[{0:O}] session={1}, topology={2}, inputDesktop={3}",
                            DateTimeOffset.Now, session, topology.Substring(0, 12),
                            inputDesktop && activeConsole);
                        previousSession = session;
                        previousTopology = topology;
                    }
                    if (!inputDesktop || !activeConsole)
                        throw new InvalidOperationException(
                            "agent session is not the active interactive console");
                    long seq = Interlocked.Increment(ref sequence);
                    long timestamp = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                    RemoteInputResult resultToReport = remoteInput == null
                        ? null : remoteInput.PendingResult;
                    RemoteInputSafetyEvent safetyEventToReport = remoteInput == null
                        ? null : remoteInput.PendingSafetyEvent;
                    RemoteInputRuntimeState inputState = remoteInput == null
                        ? null : remoteInput.RuntimeState;
                    string body = BuildBody(
                        point, session, topology, displays, timestamp,
                        cursorReadMicroseconds, resultToReport, safetyEventToReport,
                        inputState);
                    string response = Post(seq, timestamp, "/v1/position", Encoding.UTF8.GetBytes(body));
                    PositionResponse accepted = new JavaScriptSerializer().Deserialize<PositionResponse>(response);
                    if (accepted == null || accepted.accepted_seq != seq)
                        throw new InvalidDataException("position response correlation mismatch");
                    long responseAcceptedAt = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                    if (remoteInput != null && (!readinessWritten ||
                            responseAcceptedAt - lastReadinessWrittenAtMs >= 1000))
                        WriteReadinessMarker(session, responseAcceptedAt);
                    if (resultToReport != null && remoteInput != null)
                        remoteInput.MarkReported(resultToReport);
                    if (safetyEventToReport != null && remoteInput != null)
                        remoteInput.MarkSafetyEventReported(safetyEventToReport);
                    if (ObserveRemoteStopRequest()) break;
                    if (accepted.input_lease != null)
                    {
                        if (remoteInput == null)
                            throw new InvalidDataException(
                                "server returned input lease while remote input is disabled");
                        remoteInput.RenewLease(accepted.input_lease);
                    }
                    if (accepted.input_command != null)
                    {
                        if (remoteInput == null)
                            throw new InvalidDataException(
                                "server returned input command while remote input is disabled");
                        RemoteInputResult executed = remoteInput.Process(accepted.input_command);
                        Console.WriteLine("[{0:O}] remote input {1}: {2}",
                            DateTimeOffset.Now, executed.status, accepted.input_command.kind);
                    }
                    else if (accepted.capture_request != null)
                        HandleCapture(accepted.capture_request);
                }
                catch (RemoteInputRecoveryRequiredException)
                {
                    throw;
                }
                catch (RemoteInputOwnershipException)
                {
                    throw;
                }
                catch (RemoteInputReadinessException)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    Console.Error.WriteLine("[{0:O}] DEGRADED: {1}", DateTimeOffset.Now, ex.Message);
                }
                int remaining = config.IntervalMilliseconds - (int)cycle.ElapsedMilliseconds;
                if (remaining > 0) token.WaitHandle.WaitOne(remaining);
            }
            Console.WriteLine("Agent stopped; local input state released.");
        }

        private bool ObserveRemoteStopRequest()
        {
            if (localStopRequested) return true;
            if (!config.EnableRemoteInput ||
                !File.Exists(config.RemoteInputStopRequestPath)) return false;
            localStopRequested = true;
            try { File.Delete(config.RemoteInputStopRequestPath); }
            catch (Exception ex)
            {
                Console.Error.WriteLine(
                    "Remote input stop marker could not be removed: " + ex.Message);
            }
            Console.WriteLine("Remote input qualification stop requested locally.");
            return true;
        }

        private bool RemoteInputExecutionAllowed(uint expectedSession)
        {
            return !ObserveRemoteStopRequest() &&
                RemoteInputSafetyReleaseAllowed(expectedSession);
        }

        private static bool RemoteInputSafetyReleaseAllowed(uint expectedSession)
        {
            uint actualSession;
            return NativeMethods.ProcessIdToSessionId(
                       (uint)Process.GetCurrentProcess().Id, out actualSession) &&
                actualSession == expectedSession &&
                NativeMethods.WTSGetActiveConsoleSessionId() == expectedSession &&
                InputDesktopAvailable();
        }

        private void EnsureRemoteInput(uint session)
        {
            if (!config.EnableRemoteInput) return;
            if (remoteInput != null && remoteInputSession == session) return;
            DeleteReadinessMarker(true);
            if (remoteInput != null) remoteInput.Dispose();
            readinessWritten = false;
            lastReadinessWrittenAtMs = 0;
            agentInstanceId = Guid.NewGuid().ToString();
            remoteInputSession = session;
            remoteInput = new RemoteInputProcessor(
                secret, agentInstanceId, session, config.RemoteInputStatePath,
                new WindowsMouseAdapter(),
                config.RemoteInputClockSkewMilliseconds,
                config.RemoteInputButtonLeaseMilliseconds,
                null, null,
                delegate { return RemoteInputExecutionAllowed(session); },
                delegate { return RemoteInputSafetyReleaseAllowed(session); }, true);
        }

        private string ReadinessPath
        {
            get { return config.RemoteInputStatePath + ".ready.json"; }
        }

        private void DeleteReadinessMarker(bool failClosed)
        {
            if (!config.EnableRemoteInput) return;
            try
            {
                if (File.Exists(ReadinessPath)) File.Delete(ReadinessPath);
            }
            catch (Exception ex)
            {
                if (failClosed)
                    throw new RemoteInputReadinessException(
                        "remote input readiness marker could not be cleared", ex);
                Console.Error.WriteLine(
                    "Remote input readiness marker cleanup failed: " + ex.Message);
            }
            readinessWritten = false;
            lastReadinessWrittenAtMs = 0;
        }

        private void WriteReadinessMarker(uint session, long readyAtMs)
        {
            string executablePath;
            int processId;
            using (Process current = Process.GetCurrentProcess())
            {
                processId = current.Id;
                executablePath = current.MainModule.FileName;
            }
            string executableHash;
            using (SHA256 sha = SHA256.Create())
            using (FileStream stream = File.OpenRead(executablePath))
                executableHash = Hex(sha.ComputeHash(stream));
            Dictionary<string, object> marker = new Dictionary<string, object> {
                { "schema", "mousse-remote-input-ready-v1" },
                { "process_id", processId },
                { "agent_instance_id", agentInstanceId },
                { "session_id", session },
                { "executable_sha256", executableHash },
                { "ready_at_ms", readyAtMs },
            };
            byte[] data = Encoding.UTF8.GetBytes(
                new JavaScriptSerializer().Serialize(marker));
            string temporary = ReadinessPath + ".new";
            string previous = ReadinessPath + ".previous";
            try
            {
                using (FileStream output = new FileStream(
                    temporary, FileMode.Create, FileAccess.Write, FileShare.None,
                    4096, FileOptions.WriteThrough))
                {
                    output.Write(data, 0, data.Length);
                    output.Flush(true);
                }
                if (File.Exists(ReadinessPath))
                {
                    if (File.Exists(previous)) File.Delete(previous);
                    File.Replace(temporary, ReadinessPath, previous, true);
                    File.Delete(previous);
                }
                else File.Move(temporary, ReadinessPath);
                readinessWritten = true;
                lastReadinessWrittenAtMs = readyAtMs;
            }
            finally
            {
                Array.Clear(data, 0, data.Length);
                if (File.Exists(temporary)) File.Delete(temporary);
            }
        }

        private static bool InputDesktopAvailable()
        {
            IntPtr desktop = NativeMethods.OpenInputDesktop(0, false, NativeMethods.DesktopReadObjects);
            if (desktop == IntPtr.Zero) return false;
            NativeMethods.CloseDesktop(desktop);
            return true;
        }

        private static List<DisplayInfo> ReadDisplays()
        {
            List<DisplayInfo> displays = new List<DisplayInfo>();
            NativeMethods.MonitorEnumProc callback = delegate(IntPtr monitor, IntPtr hdc, ref NativeMethods.Rect rect, IntPtr data)
            {
                NativeMethods.MonitorInfo info = new NativeMethods.MonitorInfo();
                info.Size = Marshal.SizeOf(typeof(NativeMethods.MonitorInfo));
                if (!NativeMethods.GetMonitorInfo(monitor, ref info)) return true;
                uint dpiX = 96, dpiY = 96;
                try { NativeMethods.GetDpiForMonitor(monitor, 0, out dpiX, out dpiY); }
                catch (DllNotFoundException) { }
                displays.Add(new DisplayInfo {
                    X = info.Monitor.Left,
                    Y = info.Monitor.Top,
                    Width = info.Monitor.Right - info.Monitor.Left,
                    Height = info.Monitor.Bottom - info.Monitor.Top,
                    DpiX = dpiX,
                    DpiY = dpiY,
                    Primary = (info.Flags & NativeMethods.MonitorPrimary) != 0,
                });
                return true;
            };
            if (!NativeMethods.EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, callback, IntPtr.Zero) || displays.Count == 0)
                throw new InvalidOperationException("display topology enumeration failed");
            displays.Sort((a, b) => string.CompareOrdinal(a.Canonical(), b.Canonical()));
            return displays;
        }

        private static string TopologyHash(List<DisplayInfo> displays)
        {
            StringBuilder canonical = new StringBuilder();
            foreach (DisplayInfo display in displays) canonical.Append(display.Canonical()).Append(';');
            using (SHA256 sha = SHA256.Create()) return Hex(sha.ComputeHash(Encoding.UTF8.GetBytes(canonical.ToString())));
        }

        private string BuildBody(NativeMethods.Point point, uint session, string topology,
            List<DisplayInfo> displays, long observedAt, long cursorReadMicroseconds,
            RemoteInputResult inputResult, RemoteInputSafetyEvent safetyEvent,
            RemoteInputRuntimeState inputState)
        {
            StringBuilder json = new StringBuilder();
            json.AppendFormat(CultureInfo.InvariantCulture,
                "{{\"x\":{0},\"y\":{1},\"session_id\":{2},\"session_active\":true,\"agent_instance_id\":\"{3}\",\"topology_generation\":\"{4}\",\"observed_at_unix_ms\":{5},\"cursor_read_us\":{6},\"displays\":[",
                point.X, point.Y, session, agentInstanceId, topology, observedAt,
                cursorReadMicroseconds);
            for (int i = 0; i < displays.Count; i++)
            {
                if (i != 0) json.Append(',');
                json.Append(displays[i].Json());
            }
            json.Append(']');
            if (inputState != null)
            {
                json.Append(",\"input_state\":");
                json.Append(new JavaScriptSerializer().Serialize(inputState));
            }
            if (inputResult != null)
            {
                json.Append(",\"input_result\":");
                json.Append(new JavaScriptSerializer().Serialize(inputResult));
            }
            if (safetyEvent != null)
            {
                json.Append(",\"input_safety_event\":");
                json.Append(new JavaScriptSerializer().Serialize(safetyEvent));
            }
            return json.Append('}').ToString();
        }

        private void HandleCapture(CaptureRequest request)
        {
            Guid captureGuid;
            if (request == null || !Guid.TryParse(request.capture_id, out captureGuid) ||
                string.IsNullOrWhiteSpace(request.action_id) || request.action_id.Length > 128 ||
                (request.moment != "before" && request.moment != "after") ||
                request.format != "png" || request.max_bytes < 1024 || request.max_bytes > 16 * 1024 * 1024)
                throw new InvalidDataException("capture request is invalid or outside bounds");
            if (DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() > request.expires_at_ms)
                throw new InvalidDataException("capture request expired");

            NativeMethods.Point point;
            if (!NativeMethods.GetPhysicalCursorPos(out point))
                throw new InvalidOperationException("GetPhysicalCursorPos failed before capture");
            List<DisplayInfo> displays = ReadDisplays();
            DisplayInfo selected = null;
            foreach (DisplayInfo display in displays)
            {
                if (point.X >= display.X && point.X < display.X + display.Width &&
                    point.Y >= display.Y && point.Y < display.Y + display.Height)
                {
                    selected = display;
                    break;
                }
            }
            if (selected == null) throw new InvalidOperationException("cursor is outside every enumerated monitor");

            string previousTitle = null;
            try
            {
                try { previousTitle = Console.Title; Console.Title = "Mousse — CAPTURE VISIBLE"; }
                catch (IOException) { }
                Console.WriteLine("[{0:O}] CAPTURE VISIBLE: {1} action={2} monitor={3}x{4} at ({5},{6})",
                    DateTimeOffset.Now, request.moment, request.action_id, selected.Width, selected.Height,
                    selected.X, selected.Y);
                byte[] image;
                using (Bitmap bitmap = new Bitmap(selected.Width, selected.Height, PixelFormat.Format24bppRgb))
                {
                    using (Graphics graphics = Graphics.FromImage(bitmap))
                        graphics.CopyFromScreen(selected.X, selected.Y, 0, 0,
                            new Size(selected.Width, selected.Height), CopyPixelOperation.SourceCopy);
                    using (MemoryStream stream = new MemoryStream())
                    {
                        bitmap.Save(stream, ImageFormat.Png);
                        image = stream.ToArray();
                    }
                }
                if (image.Length > request.max_bytes)
                    throw new InvalidDataException("captured monitor exceeds configured byte limit");
                CaptureUpload upload = new CaptureUpload {
                    capture_id = request.capture_id,
                    action_id = request.action_id,
                    moment = request.moment,
                    state = "CAPTURED",
                    captured_at_ms = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
                    cursor = new CapturePoint { x = point.X, y = point.Y },
                    monitor = new CaptureMonitor {
                        x = selected.X, y = selected.Y, width = selected.Width, height = selected.Height,
                        primary = selected.Primary,
                    },
                    image_base64 = Convert.ToBase64String(image),
                };
                Array.Clear(image, 0, image.Length);
                PostCapture(upload);
                Console.WriteLine("[{0:O}] Capture uploaded: {1}", DateTimeOffset.Now, request.capture_id);
            }
            catch (Exception ex)
            {
                CaptureUpload failed = new CaptureUpload {
                    capture_id = request.capture_id,
                    action_id = request.action_id,
                    moment = request.moment,
                    state = "FAILED",
                    captured_at_ms = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
                    error = ex.Message,
                };
                try { PostCapture(failed); }
                catch (Exception reportError)
                {
                    Console.Error.WriteLine("[{0:O}] Capture failure could not be reported: {1}",
                        DateTimeOffset.Now, reportError.Message);
                }
                throw;
            }
            finally
            {
                if (previousTitle != null) try { Console.Title = previousTitle; } catch (IOException) { }
            }
        }

        private void PostCapture(CaptureUpload upload)
        {
            JavaScriptSerializer serializer = new JavaScriptSerializer { MaxJsonLength = int.MaxValue };
            byte[] body = Encoding.UTF8.GetBytes(serializer.Serialize(upload));
            if (body.Length > 24 * 1024 * 1024) throw new InvalidDataException("capture envelope exceeds limit");
            long seq = Interlocked.Increment(ref sequence);
            long timestamp = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            Post(seq, timestamp, "/v1/capture", body);
        }

        private string Post(long seq, long timestamp, string path, byte[] body)
        {
            Uri endpoint = new Uri(new Uri(config.Endpoint), path);
            using (CancellationTokenSource timeout = new CancellationTokenSource(
                config.RequestTimeoutMilliseconds))
            using (HttpRequestMessage request = new HttpRequestMessage(HttpMethod.Post, endpoint))
            using (ByteArrayContent content = new ByteArrayContent(body))
            {
                content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
                request.Content = content;
                request.Headers.TryAddWithoutValidation("X-Agent-Key", config.KeyId);
                request.Headers.TryAddWithoutValidation(
                    "X-Timestamp", timestamp.ToString(CultureInfo.InvariantCulture));
                request.Headers.TryAddWithoutValidation(
                    "X-Sequence", seq.ToString(CultureInfo.InvariantCulture));
                request.Headers.TryAddWithoutValidation(
                    "X-Signature", Sign(seq, timestamp, path, body));
                try
                {
                    using (HttpResponseMessage response = httpClient.SendAsync(
                            request, HttpCompletionOption.ResponseHeadersRead,
                            timeout.Token).GetAwaiter().GetResult())
                    {
                        if (response.StatusCode != HttpStatusCode.Accepted)
                            throw new HttpRequestException(
                                "agent receiver returned " + (int)response.StatusCode);
                        long? length = response.Content.Headers.ContentLength;
                        if (length.HasValue && length.Value > MaximumResponseBytes)
                            throw new InvalidDataException("agent receiver response exceeds limit");
                        using (Stream stream = response.Content.ReadAsStreamAsync()
                                .GetAwaiter().GetResult())
                            return ReadBoundedResponse(stream, timeout.Token);
                    }
                }
                catch (OperationCanceledException ex)
                {
                    throw new TimeoutException("agent HTTPS request timed out", ex);
                }
            }
        }

        private static string ReadBoundedResponse(Stream stream, CancellationToken token)
        {
            byte[] buffer = new byte[4096];
            using (MemoryStream output = new MemoryStream())
            {
                while (true)
                {
                    int count = stream.ReadAsync(buffer, 0, buffer.Length, token)
                        .GetAwaiter().GetResult();
                    if (count == 0) break;
                    if (output.Length + count > MaximumResponseBytes)
                        throw new InvalidDataException("agent receiver response exceeds limit");
                    output.Write(buffer, 0, count);
                }
                return new UTF8Encoding(false, true).GetString(output.ToArray());
            }
        }

        private bool ValidateCertificate(HttpRequestMessage request,
            X509Certificate2 certificate, X509Chain chain, SslPolicyErrors errors)
        {
            if (certificate == null) return false;
            using (SHA256 sha = SHA256.Create())
                return FixedEquals(certificatePin, Hex(sha.ComputeHash(certificate.RawData)));
        }

        private string Sign(long seq, long timestamp, string path, byte[] body)
        {
            string bodyHash;
            using (SHA256 sha = SHA256.Create()) bodyHash = Hex(sha.ComputeHash(body));
            string canonical = string.Format(CultureInfo.InvariantCulture,
                "POST\n{0}\n{1}\n{2}\n{3}", path, timestamp, seq, bodyHash.ToLowerInvariant());
            using (HMACSHA256 hmac = new HMACSHA256(secret))
                return Hex(hmac.ComputeHash(Encoding.ASCII.GetBytes(canonical))).ToLowerInvariant();
        }

        private static bool FixedEquals(string a, string b)
        {
            if (a.Length != b.Length) return false;
            int difference = 0;
            for (int i = 0; i < a.Length; i++) difference |= a[i] ^ b[i];
            return difference == 0;
        }

        private static string NormalizeHex(string value)
        {
            return (value ?? "").Replace(":", "").Replace(" ", "").ToUpperInvariant();
        }

        private static string Hex(byte[] bytes)
        {
            StringBuilder value = new StringBuilder(bytes.Length * 2);
            foreach (byte item in bytes) value.Append(item.ToString("X2", CultureInfo.InvariantCulture));
            return value.ToString();
        }
    }

    internal static class Program
    {
        private static int Main(string[] args)
        {
            try
            {
                NativeMethods.SetProcessDpiAwarenessContext(new IntPtr(-4)); // Per-monitor v2
                if (args.Length == 1 && args[0] == "--protect-secret")
                {
                    string plain = Console.In.ReadLine();
                    if (string.IsNullOrEmpty(plain)) throw new InvalidDataException("secret was empty");
                    byte[] clear = Encoding.UTF8.GetBytes(plain);
                    try
                    {
                        Console.WriteLine(Convert.ToBase64String(ProtectedData.Protect(clear, null,
                            DataProtectionScope.CurrentUser)));
                    }
                    finally { Array.Clear(clear, 0, clear.Length); }
                    return 0;
                }
                if ((args.Length == 3 || args.Length == 4) && args[0] == "--hogp-reconnect")
                {
                    if (string.IsNullOrWhiteSpace(args[1]))
                        throw new InvalidDataException("HOGP device name was empty");
                    if (args.Length == 4)
                    {
                        StreamWriter log = new StreamWriter(args[3], true, new UTF8Encoding(false));
                        log.AutoFlush = true;
                        Console.SetOut(log);
                        Console.SetError(log);
                    }
                    using (CancellationTokenSource cancellation = new CancellationTokenSource())
                    using (HogpReconnectMonitor monitor = new HogpReconnectMonitor(args[1], args[2]))
                    {
                        Console.CancelKeyPress += delegate(object sender, ConsoleCancelEventArgs eventArgs) {
                            eventArgs.Cancel = true;
                            cancellation.Cancel();
                        };
                        monitor.Start();
                        cancellation.Token.WaitHandle.WaitOne();
                    }
                    return 0;
                }
                if (args.Length == 2 && args[0] == "--initialize-remote-input-state")
                {
                    new RemoteInputJournal(args[1]).Initialize();
                    Console.WriteLine("Remote input journal initialized.");
                    return 0;
                }
                if (args.Length != 2 || args[0] != "--config")
                {
                    Console.Error.WriteLine("Usage: PositionAgent.exe --config <agent.json>");
                    Console.Error.WriteLine("       PositionAgent.exe --hogp-reconnect <exact-device-name> <paired-aep-id-sha256> [log-path]");
                    Console.Error.WriteLine("       PositionAgent.exe --protect-secret  (reads one line from stdin)");
                    Console.Error.WriteLine("       PositionAgent.exe --initialize-remote-input-state <absolute-path>");
                    return 2;
                }
                AgentConfig config = new JavaScriptSerializer().Deserialize<AgentConfig>(File.ReadAllText(args[1]));
                ValidateConfig(config);
                ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12;
                using (CancellationTokenSource cancellation = new CancellationTokenSource())
                {
                    Console.CancelKeyPress += delegate(object sender, ConsoleCancelEventArgs eventArgs) {
                        eventArgs.Cancel = true;
                        cancellation.Cancel();
                    };
                    using (Agent agent = new Agent(config)) agent.Run(cancellation.Token);
                }
                return 0;
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine("FATAL: " + ex.Message);
                return 1;
            }
        }

        private static void ValidateConfig(AgentConfig config)
        {
            Uri endpoint;
            if (config == null || !Uri.TryCreate(config.Endpoint, UriKind.Absolute, out endpoint)
                || endpoint.Scheme != Uri.UriSchemeHttps || endpoint.AbsolutePath != "/v1/position")
                throw new InvalidDataException("endpoint must be HTTPS /v1/position");
            if (string.IsNullOrWhiteSpace(config.KeyId) || string.IsNullOrWhiteSpace(config.SecretDpapi))
                throw new InvalidDataException("key id and DPAPI secret are required");
            if (config.IntervalMilliseconds < 20 || config.IntervalMilliseconds > 1000)
                throw new InvalidDataException("interval must be between 20 and 1000 ms");
            if (config.RequestTimeoutMilliseconds < 100 || config.RequestTimeoutMilliseconds > 5000)
                throw new InvalidDataException("request timeout must be between 100 and 5000 ms");
            if (config.EnableRemoteInput)
            {
                if (string.IsNullOrWhiteSpace(config.RemoteInputStatePath) ||
                    !Path.IsPathRooted(config.RemoteInputStatePath))
                    throw new InvalidDataException(
                        "remote input state path must be absolute when enabled");
                if (string.IsNullOrWhiteSpace(config.RemoteInputStopRequestPath) ||
                    !Path.IsPathRooted(config.RemoteInputStopRequestPath) ||
                    Path.GetFullPath(config.RemoteInputStopRequestPath) ==
                        Path.GetFullPath(config.RemoteInputStatePath))
                    throw new InvalidDataException(
                        "remote input stop request path must be absolute and distinct");
                if (config.RemoteInputClockSkewMilliseconds < 0 ||
                    config.RemoteInputClockSkewMilliseconds > 5000)
                    throw new InvalidDataException(
                        "remote input clock skew must be between 0 and 5000 ms");
                if (config.RemoteInputButtonLeaseMilliseconds < 250 ||
                    config.RemoteInputButtonLeaseMilliseconds > 5000)
                    throw new InvalidDataException(
                        "remote input button lease must be between 250 and 5000 ms");
            }
        }
    }
}
