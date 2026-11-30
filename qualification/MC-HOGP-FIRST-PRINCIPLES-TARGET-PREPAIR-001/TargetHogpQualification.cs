using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Linq;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using Windows.Devices.Bluetooth;
using Windows.Devices.Bluetooth.Advertisement;
using Windows.Devices.Enumeration;
using Windows.Devices.Radios;
using Windows.Foundation;

internal static class TargetHogpQualification
{
    internal const string Target = "DESKTOP-NPIHO8K";
    internal const string Peer = "MINI-PC-BACKEND";
    private static readonly Guid Hid = new Guid("00001812-0000-1000-8000-00805f9b34fb");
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

    internal static string Mode(string[] args)
    {
        if (args.Length == 1 && args[0] == "--observe") return "observe";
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
            { "application_gatt_connection_requested", false }, { "mouse_effect_observed", false }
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
            var adapter = Await(BluetoothAdapter.GetDefaultAsync(), 8);
            if (adapter == null || !adapter.IsLowEnergySupported || !adapter.IsCentralRoleSupported)
                throw new Refusal("central_unavailable");
            var radio = Await(adapter.GetRadioAsync(), 8);
            if (radio == null || radio.State != RadioState.On) throw new Refusal("radio_not_on");

            if (mode == "verify")
            {
                var endpoint = SelectBond(args[1]);
                SetBondEvidence(report, endpoint);
                if (!IsEncrypted(endpoint.Pairing.ProtectionLevel)) throw new Refusal("bond_encryption_unverified");
                report["status"] = "bond_verified";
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

        RequireNoCompetingClient();
        if (ExactBonds().Length != 0) throw new Refusal("existing_bond_requires_review");
        var aepHash = Hash(id);
        report["resolved_aep_sha256"] = aepHash;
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
        foreach (var name in new[] { "HogpControlAgent", "PairingTool", "GattSessionProbe" })
        {
            var matches = Process.GetProcessesByName(name);
            foreach (var process in matches) process.Dispose();
            if (matches.Length != 0) throw new Refusal("competing_control_process");
        }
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
