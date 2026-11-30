from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]


class HogpControlAgentContractTests(unittest.TestCase):
    def test_control_agent_only_uses_a_bounded_disposable_gatt_probe(self) -> None:
        source = (ROOT / "src" / "hogp-control-agent" / "HogpControlAgent.cs").read_text(
            encoding="utf-8"
        )

        for forbidden in (
            "BluetoothLEDevice.FromBluetoothAddressAsync",
            "GattSession",
            "MaintainConnection",
            "PairAsync",
            "UnpairAsync",
            "SendInput",
            "SetCursorPos",
            "mouse_event",
        ):
            self.assertNotIn(forbidden, source)
        self.assertIn("BluetoothLEDevice.FromIdAsync", source)
        self.assertIn("GetGattServicesForUuidAsync", source)
        self.assertIn("GattServiceUuids.HumanInterfaceDevice", source)
        self.assertIn("BluetoothCacheMode.Uncached", source)
        self.assertIn("foreach (GattDeviceService service in services.Services)", source)
        self.assertIn("service.Dispose()", source)
        self.assertIn("AwaitBluetoothDevice", source)
        self.assertIn("AwaitGattServices", source)
        self.assertIn("TaskContinuationOptions.ExecuteSynchronously", source)
        self.assertIn('"probe_hid_service"', source)
        self.assertIn("/v1/hogp-control", source)
        self.assertIn("Windows.Devices.Radios", source)
        self.assertIn("Win32_PnPEntity", source)
        self.assertIn('"System32", "pnputil.exe"', source)
        self.assertIn("expected exactly one enrolled PnP instance", source)
        self.assertIn("IsInRole(WindowsBuiltInRole.Administrator)", source)
        self.assertIn("DataProtectionScope.CurrentUser", source)
        self.assertIn("HMACSHA256", source)
        self.assertIn("response correlation mismatch", source)
        self.assertIn("response.last_acknowledgment.command_id", source)
        self.assertIn("response.last_acknowledgment.state", source)
        self.assertIn("response acknowledgment is invalid", source)
        self.assertLess(
            source.index("pendingAcknowledgment = null"),
            source.index("HandleCommand(response.command, token)"),
        )
        self.assertIn("--inspect-identities", source)
        self.assertIn("outcome_unknown", source)
        self.assertIn("persisted acknowledgment is not linked to command history", source)
        self.assertIn("not_required", source)
        self.assertIn("restart precondition is no longer satisfied", source)
        self.assertIn("File.Replace(temporary, statePath, null)", source)
        self.assertIn("another HOGP control agent owns this state", source)
        self.assertIn('"BTHLE\\\\DEV_"', source)
        self.assertIn('"BTHLEDEVICE\\\\"', source)
        self.assertIn('StartsWith("USB\\\\"', source)
        self.assertIn('StartsWith("PCI\\\\"', source)
        self.assertIn("expected exactly one enrolled PnP instance for role", source)
        self.assertIn("Task.WhenAny", source)
        self.assertIn("BluetoothLEDevice.GetDeviceSelectorFromPairingState(true)", source)
        self.assertIn("DeviceInformationCollection FindPairedAeps()", source)
        self.assertIn("paired Bluetooth AEP enumeration", source)
        self.assertIn("PairedAepEnumerationTimeout = TimeSpan.FromSeconds(30)", source)
        self.assertIn("HidServiceProbeTimeout = TimeSpan.FromSeconds(120)", source)
        self.assertIn("RemainingTimeout(HidServiceProbeTimeout", source)
        self.assertIn('"hid_service_probe_timeout"', source)
        for detail in (
            "hid_service_endpoint_mismatch",
            "hid_service_access_denied",
            "hid_service_enumeration_failed",
            "hid_service_connection_failed",
            "hid_service_connection_unavailable",
            "hid_service_discovery_failed",
            "hid_service_unreachable",
            "hid_service_protocol_error",
            "hid_service_count_mismatch",
        ):
            self.assertIn('"' + detail + '"', source)
        self.assertIn("for (int attempt = 1; attempt <= 3; attempt++)", source)
        self.assertIn("FindPairedAeps(enumerationTimeout)", source)
        self.assertIn("response.last_acknowledgment.detail", source)
        self.assertIn("searcher.Options.Timeout", source)
        self.assertIn("Environment.SpecialFolder.LocalApplicationData", source)
        self.assertNotIn("Environment.SpecialFolder.CommonApplicationData", source)
        self.assertIn("current-user qualification root", source)

        probe_start = source.index('else if (command.action == "probe_hid_service")')
        probe_end = source.index("else\n                {", probe_start)
        self.assertNotIn("IsElevated()", source[probe_start:probe_end])
        adapter_start = source.index('if (command.action == "restart_bluetooth_adapter")')
        endpoint_start = source.index('else if (command.action == "restart_paired_endpoint")')
        self.assertIn("if (!IsElevated())", source[adapter_start:endpoint_start])
        self.assertIn("if (!IsElevated())", source[endpoint_start:probe_start])

    def test_agent_build_is_separate_and_uses_windows_metadata(self) -> None:
        source = (ROOT / "scripts" / "build" / "Build-HogpControlAgent.ps1").read_text(
            encoding="utf-8"
        )

        self.assertIn("Resolve-MousseBuildTools -RequireWindowsSdk", source)
        self.assertIn("HogpControlAgent.exe", source)
        self.assertIn("System.Management.dll", source)
        self.assertIn("/deterministic+", source)
        self.assertIn("New-BuildInputRecord", source)
        self.assertIn("references = $references", source)
        self.assertIn("compiler = New-BuildInputRecord 'csc.exe'", source)
        self.assertNotIn("PositionAgent.exe", source)

    def test_deployed_control_agent_is_a_distinct_limited_probe_task(self) -> None:
        source = (ROOT / "scripts" / "target" / "Manage-HogpControlAgent.ps1").read_text(
            encoding="utf-8"
        )

        self.assertIn("MousseControler-MC-HOGP-NATIVE-OWNER-001-ControlAgent", source)
        self.assertIn("-RunLevel Limited", source)
        self.assertNotIn("-RunLevel Highest", source)
        self.assertIn("New-ScheduledTaskTrigger -AtLogOn", source)
        self.assertIn("$env:ProgramFiles", source)
        self.assertIn("$env:ProgramData", source)
        self.assertIn("$env:LOCALAPPDATA", source)
        self.assertIn("Set-UserStateDirectoryAcl", source)
        self.assertIn("Assert-UserStateDirectory", source)
        self.assertIn("Assert-ReadAccessRule", source)
        self.assertIn("$legacyStatePath", source)
        self.assertIn("-ReadPrincipalSid $userIdentity.User.Value", source)
        self.assertIn("PnP recovery requires a separate privileged helper", source)
        self.assertIn("Set-ProtectedDirectoryAcl", source)
        self.assertIn("AreAccessRulesProtected", source)
        self.assertIn("unexpected principal", source)
        self.assertIn("required full-control principal", source)
        dangerous = source[
            source.index("$dangerousRights = ("):
            source.index("$allowedWriteSids =", source.index("$dangerousRights = ("))
        ]
        for required in (
            "WriteData", "AppendData", "WriteExtendedAttributes", "WriteAttributes",
            "DeleteSubdirectoriesAndFiles", "ChangePermissions", "TakeOwnership",
        ):
            self.assertIn(required, dangerous)
        for aggregate in ("::Write -bor", "::Modify -bor", "::FullControl -bor"):
            self.assertNotIn(aggregate, dangerous)
        self.assertIn("ExpectedExecutableSha256", source)
        self.assertIn("mousse-hogp-control-install-v2", source)
        self.assertIn("Assert-InstallationIntegrity", source)
        self.assertIn("principal_sid", source)
        self.assertIn("Resolve-PrincipalSid", source)
        self.assertIn("MSFT_TaskLogonTrigger", source)
        self.assertIn("LogonType.ToString() -ne 'Interactive'", source)
        self.assertIn("action.WorkingDirectory", source)
        self.assertNotIn("PositionAgent", source)
        self.assertNotIn("PairingTool", source)

    def test_backend_control_plane_is_separate_from_mouse_commands(self) -> None:
        source = (ROOT / "src" / "mousse_controler" / "hogp_control.py").read_text(
            encoding="utf-8"
        )

        self.assertIn('"restart_bluetooth_adapter"', source)
        self.assertIn('"restart_paired_endpoint"', source)
        self.assertIn('"probe_hid_service"', source)
        for forbidden in ("move(", "buttons(", "scroll(", "PairAsync", "GattSession"):
            self.assertNotIn(forbidden, source)

        application = (ROOT / "src" / "mousse_controler" / "app.py").read_text(
            encoding="utf-8"
        )
        controller = (ROOT / "src" / "mousse_controler" / "controller.py").read_text(
            encoding="utf-8"
        )
        self.assertIn("lifecycle.run_if_active", application)
        self.assertIn("controller.run_if_running", application)
        self.assertIn("def run_if_running", controller)


if __name__ == "__main__":
    unittest.main()
