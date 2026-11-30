from pathlib import Path
import json
import unittest


ROOT = Path(__file__).resolve().parents[2]
ENGINE = ROOT / "src" / "hogp-powershell" / "hogp.ps1"
PROBE = ROOT / "scripts" / "bluetooth" / "probe-gatt-shape.ps1"
POSITION_AGENT = ROOT / "src" / "position-agent" / "PositionAgent.cs"
POSITION_MANAGER = ROOT / "scripts" / "target" / "Manage-InteractivePositionAgent.ps1"
MANIFEST = ROOT / "packaging" / "hogp-qualification" / "AppxManifest.xml"
EVIDENCE = (
    ROOT
    / "qualification"
    / "MC-HOGP-FIRST-PRINCIPLES-001"
    / "evidence"
    / "local-prepair-summary.json"
)


class HogpFirstPrinciplesContractTests(unittest.TestCase):
    def test_provider_defines_report_hid_and_battery_shape(self) -> None:
        source = ENGINE.read_text(encoding="utf-8").lower()
        for uuid in (
            "00001812-0000-1000-8000-00805f9b34fb",
            "0000180f-0000-1000-8000-00805f9b34fb",
            "00002a4a-0000-1000-8000-00805f9b34fb",
            "00002a4b-0000-1000-8000-00805f9b34fb",
            "00002a4c-0000-1000-8000-00805f9b34fb",
            "00002a4d-0000-1000-8000-00805f9b34fb",
            "00002908-0000-1000-8000-00805f9b34fb",
        ):
            self.assertIn(uuid, source)
        self.assertIn("encryptionrequired", source)
        self.assertIn("isconnectable = $true", source)
        self.assertIn("isdiscoverable = $true", source)

    def test_reserved_device_information_service_is_a_measured_gate(self) -> None:
        engine = ENGINE.read_text(encoding="utf-8").lower()
        probe = PROBE.read_text(encoding="utf-8").lower()
        self.assertNotIn("0000180a-0000-1000-8000-00805f9b34fb", engine)
        self.assertIn("device_information_reserved_service", probe)
        self.assertIn("0000180a-0000-1000-8000-00805f9b34fb", probe)
        evidence = json.loads(EVIDENCE.read_text(encoding="utf-8"))
        self.assertEqual(
            evidence["ephemeral_provider_probe"]["device_information_service"],
            "DisabledByPolicy",
        )
        self.assertIn("PnP ID", evidence["open_gate"])

    def test_target_runtime_never_owns_a_persistent_hogp_client(self) -> None:
        combined = POSITION_AGENT.read_text(encoding="utf-8") + POSITION_MANAGER.read_text(
            encoding="utf-8"
        )
        for forbidden in (
            "--hogp-reconnect",
            "HogpReconnectMonitor",
            "GattSession",
            "MaintainConnection",
            "BluetoothLEDevice",
        ):
            self.assertNotIn(forbidden, combined)

    def test_qualification_package_has_a_distinct_identity_and_version(self) -> None:
        manifest = MANIFEST.read_text(encoding="utf-8")
        self.assertIn('Name="Rivounet.MousseControler.Hogp.Qualification"', manifest)
        self.assertIn('Version="1.0.0.2"', manifest)
        self.assertIn('Alias="mousse-hogp-qualification.exe"', manifest)


if __name__ == "__main__":
    unittest.main()
