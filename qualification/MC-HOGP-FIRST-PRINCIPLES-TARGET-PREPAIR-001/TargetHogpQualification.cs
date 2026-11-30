using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Linq;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using Windows.Devices.Bluetooth;
using Windows.Devices.Bluetooth.Advertisement;
using Windows.Devices.Bluetooth.GenericAttributeProfile;
using Windows.Devices.Enumeration;
using Windows.Devices.Radios;
using Windows.Foundation;
using Windows.Storage.Streams;

internal static class TargetHogpQualification
{
    internal const string Target = "DESKTOP-NPIHO8K";
    internal const string Peer = "MINI-PC-BACKEND";
    internal const string PersistentControlTask = "MousseControler-MC-HOGP-NATIVE-OWNER-001-ControlAgent";
    private static readonly Guid Hid = new Guid("00001812-0000-1000-8000-00805f9b34fb");
    private static readonly Guid Battery = new Guid("0000180f-0000-1000-8000-00805f9b34fb");
    private static readonly Guid DeviceInformationService = new Guid("0000180a-0000-1000-8000-00805f9b34fb");
    private static readonly Guid PnpId = new Guid("00002a50-0000-1000-8000-00805f9b34fb");
    private static readonly string[] Properties =
    {
        "System.Devices.Aep.IsPresent", "System.Devices.Aep.IsConnected",
        "System.Devices.Aep.ContainerId", "System.Devices.Aep.DeviceAddress"
    };

    [DllImport("kernel32.dll")]
    private static extern uint WTSGetActiveConsoleSessionId();

    internal sealed class Refusal : Exception
    {
        internal readonly string Code;
        internal Refusal(string code) { Code = code; }
    }

    internal sealed class Observation
    {
        internal bool ExactName, OtherName, Connectable, Hid;
        internal void Add(string name, bool connectable, bool hid)
        {
            ExactName |= string.Equals(name, Peer, StringComparison.Ordinal);
            OtherName |= !string.IsNullOrEmpty(name) &&
                !string.Equals(name, Peer, StringComparison.Ordinal);
            Connectable |= connectable;
            Hid |= hid;
        }
    }

    internal static T SelectUnique<T>(IEnumerable<KeyValuePair<T, Observation>> observations)
    {
        var matches = observations.Where(row => row.Value.ExactName).ToArray();
        if (matches.Length != 1)
            throw new Refusal(matches.Length == 0 ? "advertisement_absent" : "advertisement_ambiguous");
        var item = matches[0];
        if (item.Value.OtherName || !item.Value.Connectable || !item.Value.Hid)
            throw new Refusal("advertisement_not_verified");
        return item.Key;
    }

    internal static string Hash(string value)
    {
        using (var sha = SHA256.Create())
            return BitConverter.ToString(sha.ComputeHash(Encoding.UTF8.GetBytes(value))).Replace("-", "");
    }

    internal static bool IsHash(string value)
    {
        return value != null && value.Length == 64 &&
            value.All(c => (c >= '0' && c <= '9') || (c >= 'A' && c <= 'F'));
    }

    internal static bool IsTarget(string machine)
    {
        return string.Equals(machine, Target, StringComparison.Ordinal);
    }

    internal static bool IsValidPnpId(byte[] value)
    {
        return value != null && value.Length == 7 && (value[0] == 1 || value[0] == 2);
    }

    internal static bool PersistentTaskBlocksPairing(bool exists, bool enabled, bool hasEnabledTrigger)
    {
        return exists && enabled && hasEnabledTrigger;
    }

    internal static string Mode(string[] args)
    {
        if (args.Length == 1 && args[0] == "--observe") return "observe";
        if (args.Length == 1 && args[0] == "--inspect-pairing-task") return "inspect_pairing_task";
        if (args.Length == 2 && args[0] == "--verify" && IsHash(args[1])) return "verify";
        if (args.Length == 3 && args[0] == "--pair" && IsHash(args[1]) &&
            args[2] == "--approve-interactive-pairing") return "pair";
        throw new Refusal("arguments_invalid_or_approval_missing");
    }

    internal static string Serialize(Dictionary<string, object> fields)
    {
        return new JavaScriptSerializer().Serialize(fields);
    }

    internal static string FailureCode(Exception error)
    {
        var refusal = error as Refusal;
        if (refusal != null) return refusal.Code;
        if (error is OperationCanceledException) return "operation_timed_out";
        return "system_error";
    }

    [STAThread]
    private static int Main(string[] args)
    {
        var report = new Dictionary<string, object>
        {
            { "schema", "native-hogp-target-qualification-v1" },
            { "status", "blocked" }, { "pair_attempted", false },
            { "application_gatt_connection_requested", false },
            { "application_gatt_connection_persistent", false },
            { "application_gatt_connection_released", null }, { "mouse_effect_observed", false }
        };
        try
        {
            if (!IsTarget(Environment.MachineName)) throw new Refusal("wrong_host");
            report["target"] = Target;
            var mode = Mode(args);
            report["mode"] = mode;
            var session = Process.GetCurrentProcess().SessionId;
            if (!Environment.UserInteractive || session <= 0 ||
                (uint)session != WTSGetActiveConsoleSessionId())
                throw new Refusal("not_interactive_console");
            report["session"] = session;
            if (mode == "inspect_pairing_task")
            {
                report["pairing_task_gate"] = InspectPersistentControlTask();
                report["status"] = "task_inspected";
                Console.WriteLine(Serialize(report));
                return 0;
            }
            var adapter = Await(BluetoothAdapter.GetDefaultAsync(), 8);
            if (adapter == null || !adapter.IsLowEnergySupported || !adapter.IsCentralRoleSupported)
                throw new Refusal("central_unavailable");
            var radio = Await(adapter.GetRadioAsync(), 8);
            if (radio == null || radio.State != RadioState.On) throw new Refusal("radio_not_on");

            if (mode == "verify")
            {
                RequireNoCompetingClient();
                var endpoint = SelectBond(args[1]);
                SetBondEvidence(report, endpoint);
                if (!IsEncrypted(endpoint.Pairing.ProtectionLevel)) throw new Refusal("bond_encryption_unverified");
                RequireNoCompetingClient();
                VerifyGattShape(endpoint, report);
                report["status"] = "bond_and_gatt_verified";
            }
            else if (mode == "observe")
            {
                report["window_identity_sha256"] = RadioHash(Observe());
                report["status"] = "advertisement_verified";
            }
            else
            {
                bool acquired;
                using (var mutex = new Mutex(true, @"Local\NativeHogpTargetQualification.Pair", out acquired))
                {
                    if (!acquired) throw new Refusal("pair_already_running");
                    try { Pair(args[1], report); }
                    finally { mutex.ReleaseMutex(); }
                }
            }
            Console.WriteLine(Serialize(report));
            return 0;
        }
        catch (Exception error)
        {
            report["status"] = "blocked";
            report["error_code"] = FailureCode(error);
            report["error_hresult"] = unchecked((uint)error.HResult).ToString("X8", CultureInfo.InvariantCulture);
            Console.WriteLine(Serialize(report));
            return 1;
        }
    }

    private static T Await<T>(IAsyncOperation<T> operation, int seconds)
    {
        using (var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(seconds)))
            return operation.AsTask(timeout.Token).GetAwaiter().GetResult();
    }

    private static Tuple<ulong, BluetoothAddressType> Observe()
    {
        var sync = new object();
        var observations = new Dictionary<Tuple<ulong, BluetoothAddressType>, Observation>();
        var watcher = new BluetoothLEAdvertisementWatcher { ScanningMode = BluetoothLEScanningMode.Active };
        TypedEventHandler<BluetoothLEAdvertisementWatcher, BluetoothLEAdvertisementReceivedEventArgs>
            receive = (sender, frame) =>
        {
            var key = Tuple.Create(frame.BluetoothAddress, frame.BluetoothAddressType);
            lock (sync)
            {
                Observation observed;
                if (!observations.TryGetValue(key, out observed))
                    observations.Add(key, observed = new Observation());
                observed.Add(frame.Advertisement.LocalName,
                    frame.AdvertisementType == BluetoothLEAdvertisementType.ConnectableUndirected,
                    frame.Advertisement.ServiceUuids.Contains(Hid));
            }
        };
        watcher.Received += receive;
        try
        {
            watcher.Start();
            Thread.Sleep(TimeSpan.FromSeconds(15));
            if (watcher.Status != BluetoothLEAdvertisementWatcherStatus.Started)
                throw new Refusal("advertisement_watcher_not_running");
            lock (sync) { return SelectUnique(observations); }
        }
        finally
        {
            watcher.Received -= receive;
            watcher.Stop();
        }
    }

    private static string RadioHash(Tuple<ulong, BluetoothAddressType> observation)
    {
        return Hash(observation.Item1.ToString("X12", CultureInfo.InvariantCulture) + ":" +
            ((int)observation.Item2).ToString(CultureInfo.InvariantCulture));
    }

    private static DeviceInformation[] ExactBonds()
    {
        return Await(DeviceInformation.FindAllAsync(BluetoothLEDevice.GetDeviceSelectorFromPairingState(true),
            Properties, DeviceInformationKind.AssociationEndpoint), 12)
            .Where(item => item.Pairing.IsPaired && string.Equals(item.Name, Peer, StringComparison.Ordinal))
            .ToArray();
    }

    private static DeviceInformation SelectBond(string expectedIdHash)
    {
        var endpoints = ExactBonds();
        if (endpoints.Length != 1) throw new Refusal("paired_endpoint_absent_or_ambiguous");
        if (Hash(endpoints[0].Id) != expectedIdHash) throw new Refusal("paired_endpoint_identity_mismatch");
        return endpoints[0];
    }

    private static bool IsEncrypted(DevicePairingProtectionLevel level)
    {
        return level == DevicePairingProtectionLevel.Encryption ||
            level == DevicePairingProtectionLevel.EncryptionAndAuthentication;
    }

    private static void Pair(string expectedWindowHash, Dictionary<string, object> report)
    {
        RequireNoCompetingClient();
        if (ExactBonds().Length != 0) throw new Refusal("existing_bond_requires_review");
        var observed = Observe();
        if (RadioHash(observed) != expectedWindowHash) throw new Refusal("advertisement_identity_mismatch");
        report["window_identity_sha256"] = expectedWindowHash;
        string id;
        using (var device = Await(BluetoothLEDevice.FromBluetoothAddressAsync(observed.Item1, observed.Item2), 10))
        {
            if (device == null) throw new Refusal("live_endpoint_not_resolved");
            id = device.DeviceId;
        }
        var endpoint = Await(DeviceInformation.CreateFromIdAsync(id, Properties,
            DeviceInformationKind.AssociationEndpoint), 10);
        if (endpoint == null || !string.Equals(endpoint.Name, Peer, StringComparison.Ordinal) ||
            ReadBoolean(endpoint, Properties[0]) != true || !endpoint.Pairing.CanPair || endpoint.Pairing.IsPaired)
            throw new Refusal("live_endpoint_not_pairable");

        if (ExactBonds().Length != 0) throw new Refusal("existing_bond_requires_review");
        var aepHash = Hash(id);
        report["resolved_aep_sha256"] = aepHash;
        RequireNoCompetingClient();
        report["pair_attempted"] = true;
        report["bond_may_remain"] = true;
        var result = Await(endpoint.Pairing.PairAsync(DevicePairingProtectionLevel.Encryption), 165);
        report["pairing_status"] = result.Status.ToString();
        report["pairing_protection_used"] = result.ProtectionLevelUsed.ToString();
        if (result.Status != DevicePairingResultStatus.Paired ||
            result.ProtectionLevelUsed == DevicePairingProtectionLevel.None)
            throw new Refusal("pairing_not_verified");
        var bonded = SelectBond(aepHash);
        SetBondEvidence(report, bonded);
        if (!IsEncrypted(bonded.Pairing.ProtectionLevel)) throw new Refusal("bond_encryption_unverified");
        report["status"] = "paired";
    }

    private static void RequireNoCompetingClient()
    {
        RequireNoPersistentCompetingTask();
        foreach (var name in new[] { "HogpControlAgent", "PairingTool", "GattSessionProbe" })
        {
            var matches = Process.GetProcessesByName(name);
            foreach (var process in matches) process.Dispose();
            if (matches.Length != 0) throw new Refusal("competing_control_process");
        }
    }

    private static void RequireNoPersistentCompetingTask()
    {
        var state = InspectPersistentControlTask();
        if (PersistentTaskBlocksPairing(
            Convert.ToBoolean(state["exists"], CultureInfo.InvariantCulture),
            Convert.ToBoolean(state["task_enabled"], CultureInfo.InvariantCulture),
            Convert.ToInt32(state["enabled_trigger_count"], CultureInfo.InvariantCulture) > 0))
            throw new Refusal("persistent_competing_control_task");
    }

    private static Dictionary<string, object> InspectPersistentControlTask()
    {
        object scheduler = null;
        object folder = null;
        object task = null;
        object definition = null;
        object triggers = null;
        try
        {
            var schedulerType = Type.GetTypeFromProgID("Schedule.Service", true);
            scheduler = Activator.CreateInstance(schedulerType);
            InvokeCom(scheduler, "Connect");
            folder = InvokeCom(scheduler, "GetFolder", @"\");
            bool exists;
            try
            {
                task = InvokeCom(folder, "GetTask", PersistentControlTask);
                exists = true;
            }
            catch (Exception error)
            {
                if (!IsMissingScheduledTask(error)) throw;
                exists = false;
            }
            var enabled = exists && Convert.ToBoolean(GetComProperty(task, "Enabled"), CultureInfo.InvariantCulture);
            var enabledTriggerCount = 0;
            if (exists)
            {
                definition = GetComProperty(task, "Definition");
                triggers = GetComProperty(definition, "Triggers");
                var count = Convert.ToInt32(GetComProperty(triggers, "Count"), CultureInfo.InvariantCulture);
                for (var index = 1; index <= count; index++)
                {
                    var trigger = GetComIndexedProperty(triggers, "Item", index);
                    try
                    {
                        if (Convert.ToBoolean(GetComProperty(trigger, "Enabled"), CultureInfo.InvariantCulture))
                            enabledTriggerCount++;
                    }
                    finally { ReleaseCom(trigger); }
                }
            }
            return new Dictionary<string, object>
            {
                { "exists", exists }, { "task_enabled", enabled },
                { "enabled_trigger_count", enabledTriggerCount },
                { "verdict", PersistentTaskBlocksPairing(exists, enabled, enabledTriggerCount > 0) ? "BLOCKED" : "CLEAR" }
            };
        }
        catch (Refusal) { throw; }
        catch { throw new Refusal("persistent_task_inventory_failed"); }
        finally
        {
            ReleaseCom(triggers);
            ReleaseCom(definition);
            ReleaseCom(task);
            ReleaseCom(folder);
            ReleaseCom(scheduler);
        }
    }

    private static object InvokeCom(object target, string member, params object[] arguments)
    {
        return target.GetType().InvokeMember(member, BindingFlags.InvokeMethod, null, target, arguments,
            CultureInfo.InvariantCulture);
    }

    private static object GetComProperty(object target, string member)
    {
        return target.GetType().InvokeMember(member, BindingFlags.GetProperty, null, target, null,
            CultureInfo.InvariantCulture);
    }

    private static object GetComIndexedProperty(object target, string member, params object[] arguments)
    {
        return target.GetType().InvokeMember(member, BindingFlags.GetProperty, null, target, arguments,
            CultureInfo.InvariantCulture);
    }

    private static bool IsMissingScheduledTask(Exception error)
    {
        while (error is TargetInvocationException && error.InnerException != null) error = error.InnerException;
        return error is COMException && unchecked((uint)error.HResult) == 0x80070002U;
    }

    private static void ReleaseCom(object value)
    {
        if (value != null && Marshal.IsComObject(value)) Marshal.FinalReleaseComObject(value);
    }

    internal static void RequireGattServiceCounts(int hid, int battery, int deviceInformation)
    {
        if (hid != 1 || battery != 1 || deviceInformation != 1)
            throw new Refusal("gatt_required_service_shape_unverified");
    }

    internal sealed class GattProbe
    {
        private readonly TimeSpan operationBudget;
        private readonly TimeSpan cleanupBudget;
        private readonly Func<TimeSpan, Task> delay;
        private readonly Func<TimeSpan> elapsed;
        internal bool Released = true;

        internal GattProbe() : this(TimeSpan.FromSeconds(28), TimeSpan.FromSeconds(30),
            Task.Delay, StartElapsedClock()) { }

        internal GattProbe(TimeSpan operationBudget, TimeSpan cleanupBudget, Func<TimeSpan, Task> delay)
            : this(operationBudget, cleanupBudget, delay, StartElapsedClock()) { }

        internal GattProbe(TimeSpan operationBudget, TimeSpan cleanupBudget, Func<TimeSpan, Task> delay,
            Func<TimeSpan> elapsed)
        {
            if (operationBudget <= TimeSpan.Zero || cleanupBudget < operationBudget || delay == null ||
                elapsed == null)
                throw new ArgumentOutOfRangeException("operationBudget");
            this.operationBudget = operationBudget;
            this.cleanupBudget = cleanupBudget;
            this.delay = delay;
            this.elapsed = elapsed;
        }

        private static Func<TimeSpan> StartElapsedClock()
        {
            var clock = Stopwatch.StartNew();
            return () => clock.Elapsed;
        }

        internal T Wait<T>(Func<IAsyncOperation<T>> start, Action<T> disposeLate = null)
        {
            IAsyncOperation<T> operation = null;
            return WaitTaskFactory(() =>
            {
                operation = start();
                return operation.AsTask();
            }, () => operation.Cancel(), disposeLate);
        }

        internal T WaitTaskFactory<T>(Func<Task<T>> start, Action cancel, Action<T> disposeLate = null)
        {
            if (operationBudget - elapsed() <= TimeSpan.Zero)
                throw new Refusal("gatt_diagnostic_timed_out");
            return WaitTask(start(), cancel, disposeLate);
        }

        internal T WaitTask<T>(Task<T> task, Action cancel, Action<T> disposeLate = null)
        {
            var remaining = operationBudget - elapsed();
            if (remaining > TimeSpan.Zero &&
                Task.WhenAny(task, delay(remaining)).GetAwaiter().GetResult() == task)
                return task.GetAwaiter().GetResult();

            try { cancel(); }
            catch { Released = false; }
            remaining = cleanupBudget - elapsed();
            if (task.IsCompleted || (remaining > TimeSpan.Zero &&
                Task.WhenAny(task, delay(remaining)).GetAwaiter().GetResult() == task))
            {
                DisposeLateResult(task, disposeLate);
            }
            else
            {
                Released = false;
                task.ContinueWith(completed => DisposeLateResult(completed, disposeLate),
                    CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
            }
            throw new Refusal("gatt_diagnostic_timed_out");
        }

        private static void DisposeLateResult<T>(Task<T> completed, Action<T> disposeLate)
        {
            if (completed.Exception == null && completed.Status == TaskStatus.RanToCompletion &&
                disposeLate != null)
                disposeLate(completed.Result);
        }

        internal void Dispose(IDisposable item)
        {
            if (item == null) return;
            try { item.Dispose(); }
            catch { Released = false; }
        }

        internal void DisposeServices(GattDeviceServicesResult result)
        {
            if (result == null) return;
            try
            {
                if (result.Services != null)
                    foreach (var service in result.Services) Dispose(service);
            }
            catch { Released = false; }
        }
    }

    private static void VerifyGattShape(DeviceInformation endpoint, Dictionary<string, object> report)
    {
        var probe = new GattProbe();
        BluetoothLEDevice device = null;
        GattDeviceServicesResult discovery = null;
        report["application_gatt_connection_requested"] = true;
        try
        {
            device = probe.Wait(() => BluetoothLEDevice.FromIdAsync(endpoint.Id), probe.Dispose);
            if (device == null || !string.Equals(device.DeviceId, endpoint.Id, StringComparison.Ordinal))
                throw new Refusal("gatt_endpoint_unavailable");
            discovery = probe.Wait(() => device.GetGattServicesAsync(BluetoothCacheMode.Uncached),
                probe.DisposeServices);
            report["gatt_services_status"] = discovery.Status.ToString();
            if (discovery.Status != GattCommunicationStatus.Success)
                throw new Refusal("gatt_service_discovery_failed");
            var services = discovery.Services;
            var hid = services.Where(item => item.Uuid == Hid).ToArray();
            var battery = services.Where(item => item.Uuid == Battery).ToArray();
            var information = services.Where(item => item.Uuid == DeviceInformationService).ToArray();
            report["gatt_hid_service_count"] = hid.Length;
            report["gatt_battery_service_count"] = battery.Length;
            report["gatt_device_information_service_count"] = information.Length;
            RequireGattServiceCounts(hid.Length, battery.Length, information.Length);

            var characteristicResult = probe.Wait(() =>
                information[0].GetCharacteristicsForUuidAsync(PnpId, BluetoothCacheMode.Uncached));
            if (characteristicResult.Status != GattCommunicationStatus.Success)
                throw new Refusal("pnp_id_discovery_failed");
            var characteristics = characteristicResult.Characteristics.ToArray();
            report["gatt_pnp_id_characteristic_count"] = characteristics.Length;
            if (characteristics.Length != 1 ||
                (characteristics[0].CharacteristicProperties & GattCharacteristicProperties.Read) == 0)
                throw new Refusal("pnp_id_characteristic_unverified");
            var read = probe.Wait(() => characteristics[0].ReadValueAsync(BluetoothCacheMode.Uncached));
            if (read.Status != GattCommunicationStatus.Success || read.Value == null || read.Value.Length != 7)
                throw new Refusal("pnp_id_read_failed");
            var value = new byte[7];
            using (var reader = DataReader.FromBuffer(read.Value)) reader.ReadBytes(value);
            if (!IsValidPnpId(value)) throw new Refusal("pnp_id_value_invalid");
            report["gatt_pnp_id_valid"] = true;
            report["gatt_shape_verified"] = true;
        }
        finally
        {
            try { probe.DisposeServices(discovery); }
            finally
            {
                probe.Dispose(device);
                report["application_gatt_connection_released"] = probe.Released;
            }
        }
        if (!probe.Released) throw new Refusal("gatt_release_unverified");
    }

    private static bool? ReadBoolean(DeviceInformation endpoint, string key)
    {
        object value;
        return endpoint.Properties.TryGetValue(key, out value) && value is bool ? (bool)value : (bool?)null;
    }

    private static void SetBondEvidence(Dictionary<string, object> report, DeviceInformation endpoint)
    {
        report["paired_aep_sha256"] = Hash(endpoint.Id);
        report["bond_paired"] = endpoint.Pairing.IsPaired;
        report["bond_protection"] = endpoint.Pairing.ProtectionLevel.ToString();
        report["link_connected"] = ReadBoolean(endpoint, Properties[1]);
        report["aep_present"] = ReadBoolean(endpoint, Properties[0]);
        object value;
        Guid container;
        report["container_sha256"] = endpoint.Properties.TryGetValue(Properties[2], out value) &&
            Guid.TryParse(Convert.ToString(value, CultureInfo.InvariantCulture), out container) &&
            container != Guid.Empty ? Hash(container.ToString("D").ToUpperInvariant()) : null;
        var address = endpoint.Properties.TryGetValue(Properties[3], out value) ? value as string : null;
        var canonical = (address ?? "").Replace(":", "").Replace("-", "").ToUpperInvariant();
        report["peer_address_sha256"] = canonical.Length == 12 && canonical.All(Uri.IsHexDigit)
            ? Hash(canonical) : null;
    }
}
