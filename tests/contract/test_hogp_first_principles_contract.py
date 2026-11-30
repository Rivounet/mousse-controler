from pathlib import Path
import json
import re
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
BACKEND_ADVERTISEMENT_EVIDENCE = EVIDENCE.with_name(
    "backend-advertisement-summary.json"
)
TARGET_TASK_ACL_EVIDENCE = EVIDENCE.with_name("target-task-acl-summary.json")
TARGET_PAIRING_TASK_GATE_EVIDENCE = EVIDENCE.with_name(
    "target-pairing-task-gate-summary.json"
)
TARGET_EVIDENCE = (
    ROOT
    / "qualification"
    / "MC-HOGP-FIRST-PRINCIPLES-TARGET-PREPAIR-001"
    / "evidence"
)
TARGET_QUALIFICATION = TARGET_EVIDENCE.parent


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

    def test_real_advertisement_gate_preserves_product_separation(self) -> None:
        backend = json.loads(BACKEND_ADVERTISEMENT_EVIDENCE.read_text(encoding="utf-8"))
        target = json.loads(
            (TARGET_EVIDENCE / "advertisement-summary.json").read_text(
                encoding="utf-8"
            )
        )
        self.assertEqual(backend["qualification_package"]["version_installed"], "1.0.0.2")
        self.assertFalse(backend["production_package"]["modified"])
        self.assertFalse(backend["production_package"]["started"])
        self.assertEqual(backend["provider"]["subscriber_count"], 0)
        self.assertFalse(backend["provider"]["report_emitted"])
        self.assertTrue(backend["pre_pair_recreation"]["prepared"])
        self.assertTrue(backend["pre_pair_recreation"]["clean_stop"])
        self.assertFalse(backend["pre_pair_recreation"]["advertising"])
        self.assertEqual(target["status"], "ADVERTISEMENT_OBSERVED")
        self.assertEqual(target["windows"][0]["exit_code"], 0)
        self.assertTrue(target["advertisement_checks"]["same_address_and_type"])
        self.assertEqual(
            backend["target_observation"]["window_identity_sha256"],
            target["windows"][0]["window_identity_sha256"],
        )

    def test_target_evidence_is_redacted_and_records_persistent_blocker(self) -> None:
        evidence = json.loads(
            (TARGET_EVIDENCE / "exclusivity-summary.json").read_text(encoding="utf-8")
        )
        self.assertEqual(evidence["verdict"], "BLOCKED")
        self.assertEqual(evidence["final"]["control_running_instances"], 0)
        self.assertTrue(evidence["final"]["control_enabled"])
        self.assertFalse(evidence["rollback"]["executed"])
        serialized = json.dumps(evidence, ensure_ascii=False)
        self.assertIsNone(
            re.search(
                r"[A-Za-z]:[\\/](?:Users|Program Files|Windows|ProgramData)[\\/]",
                serialized,
            )
        )

    def test_task_acl_diagnosis_requires_normal_scoped_elevation(self) -> None:
        evidence = json.loads(TARGET_TASK_ACL_EVIDENCE.read_text(encoding="utf-8"))
        self.assertEqual(evidence["verdict"], "TASK_ACL_DIAGNOSED")
        self.assertFalse(evidence["authorization"]["write_allowed"])
        self.assertFalse(evidence["authorization"]["write_dac_allowed"])
        self.assertEqual(
            evidence["recommended_remediation"]["method"],
            "one normal elevated Windows intervention",
        )
        self.assertIn("UAC bypass", evidence["prohibited"])
        serialized = json.dumps(evidence, ensure_ascii=False)
        self.assertNotRegex(
            serialized,
            r"[A-Za-z]:[\\/](?:Users|Program Files|Windows|ProgramData)[\\/]",
        )

    def test_post_pair_gate_requires_complete_hogp_shape_and_real_pnp_id(self) -> None:
        verifier = (TARGET_QUALIFICATION / "Verify-NativeHogpTarget.ps1").read_text(
            encoding="utf-8"
        )
        evidence = (TARGET_QUALIFICATION / "TargetHogpEvidence.ps1").read_text(
            encoding="utf-8"
        )
        script_tests = (
            TARGET_QUALIFICATION / "Test-TargetHogpQualification.ps1"
        ).read_text(encoding="utf-8")
        pnp = (TARGET_QUALIFICATION / "NativeHogpPnp.ps1").read_text(
            encoding="utf-8"
        )
        target = (TARGET_QUALIFICATION / "TargetHogpQualification.cs").read_text(
            encoding="utf-8"
        )
        for required in (
            "gatt_hid_service_count",
            "gatt_battery_service_count",
            "gatt_device_information_service_count",
            "gatt_pnp_id_characteristic_count",
            "gatt_pnp_id_valid",
            "application_gatt_connection_released",
        ):
            self.assertIn(required, verifier)
            self.assertIn(required, target)
        self.assertIn("00002a50-0000-1000-8000-00805f9b34fb", target.lower())
        self.assertIn("native_hogp_present_healthy", verifier)
        self.assertIn("native_hogp_present_healthy", pnp)
        self.assertIn("target_diagnostic", verifier)
        self.assertIn("ConvertTo-SafeTargetDiagnostic", verifier)
        self.assertIn("[TypeCode]::Int64", evidence)
        self.assertIn("ignored_untrusted_field", script_tests)
        self.assertNotIn("endpoint_pnp_id_sha256", pnp)
        self.assertIn("endpoint_instance_id_sha256", pnp)
        self.assertNotIn("gatt_pnp_id_sha256", target)
        self.assertNotIn("gatt_pnp_id_vendor_source", target)
        self.assertNotRegex(target, r"\bGattSession\b")
        self.assertNotRegex(target, r"\bMaintainConnection\b")
        verify_block = target[
            target.index('if (mode == "verify")') : target.index('else if (mode == "observe")')
        ]
        self.assertLess(
            verify_block.rindex("RequireNoCompetingClient();"),
            verify_block.index("VerifyGattShape(endpoint, report);"),
        )
        self.assertGreater(
            verify_block.rindex("RequireNoCompetingClient();"),
            verify_block.index("SelectBond(args[1])"),
        )

    def test_pairing_refuses_enabled_persistent_control_task(self) -> None:
        target = (TARGET_QUALIFICATION / "TargetHogpQualification.cs").read_text(
            encoding="utf-8"
        )
        self.assertIn(
            "MousseControler-MC-HOGP-NATIVE-OWNER-001-ControlAgent", target
        )
        self.assertIn("RequireNoPersistentCompetingTask();", target)
        self.assertIn("persistent_competing_control_task", target)
        self.assertIn('Type.GetTypeFromProgID("Schedule.Service", true)', target)
        self.assertIn("if (exists)\n", target)
        self.assertNotIn("if (exists && enabled)", target)
        self.assertIn('args[0] == "--inspect-pairing-task"', target)
        self.assertLess(
            target.index('if (mode == "inspect_pairing_task")'),
            target.index("BluetoothAdapter.GetDefaultAsync"),
        )
        evidence = json.loads(TARGET_PAIRING_TASK_GATE_EVIDENCE.read_text(encoding="utf-8"))
        self.assertEqual(evidence["status"], "BLOCKED")
        self.assertTrue(evidence["inspection"]["task_enabled"])
        self.assertGreaterEqual(evidence["inspection"]["enabled_trigger_count"], 1)
        self.assertTrue(evidence["inspection"]["completed_before_bluetooth_access"])
        self.assertTrue(all(value == 0 for value in evidence["actions"].values()))


if __name__ == "__main__":
    unittest.main()
