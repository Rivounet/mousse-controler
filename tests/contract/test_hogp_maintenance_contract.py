import json
from pathlib import Path
import subprocess
import tempfile
from datetime import datetime, timezone
import unittest


ROOT = Path(__file__).resolve().parents[2]
UPDATER = ROOT / "scripts" / "target" / "Invoke-HogpMaintenanceUpdate.ps1"
MANAGER = ROOT / "scripts" / "target" / "Manage-HogpMaintenanceAgent.ps1"
RESOLVER = ROOT / "scripts" / "qualification" / "Resolve-QualificationHost.ps1"


class HogpMaintenanceContractTests(unittest.TestCase):
    def test_privileged_updater_accepts_only_signed_fixed_shape_requests(self) -> None:
        source = UPDATER.read_text(encoding="utf-8")

        for required in (
            "mousse-hogp-maintenance-request-v1",
            "Test-RequestSignature",
            "RSACryptoServiceProvider",
            "VerifyData",
            "request.json",
            "HogpControlAgent.exe.candidate",
            "$requestSequence -ne ($lastSequence + 1)",
            "15-minute horizon",
            "current_config_sha256",
            "target_id",
            "expected_computer_name",
            "File]::Replace",
            "rollback_performed",
            "Global\\MousseControler.HogpMaintenance",
            "RunLevel.ToString() -ne 'Limited'",
        ):
            self.assertIn(required, source)
        for forbidden in (
            "Invoke-Expression",
            "iex ",
            "Start-Process",
            "SourceExecutablePath",
            "PairAsync",
            "UnpairAsync",
            "SendInput",
        ):
            self.assertNotIn(forbidden, source)

    def test_bootstrap_task_is_fixed_elevated_and_execute_only(self) -> None:
        source = MANAGER.read_text(encoding="utf-8")
        control = (
            ROOT / "scripts" / "target" / "Manage-HogpControlAgent.ps1"
        ).read_text(encoding="utf-8")

        self.assertIn("-RunLevel Highest", source)
        self.assertIn(
            "$triggers = @($task.Triggers | Where-Object { $null -ne $_ })",
            source,
        )
        self.assertIn(
            "$actions = @($task.Actions | Where-Object { $null -ne $_ })",
            source,
        )
        self.assertIn("$triggers.Count -ne 0", source)
        self.assertIn("$actions.Count -ne 1", source)
        self.assertNotIn("@($task.Triggers).Count", source)
        for script in (
            MANAGER,
            UPDATER,
            ROOT / "scripts" / "target" / "Manage-HogpControlAgent.ps1",
        ):
            self.assertNotIn(
                "PSIsContainer",
                script.read_text(encoding="utf-8"),
                f"{script.name} must remain safe under caller StrictMode",
            )
        self.assertIn("(A;;GRGX;;;$UserSid)", source)
        self.assertIn("$dangerous = 0x500D0016", source)
        self.assertIn("Assert-MaintenanceTask", source)
        self.assertIn("ExecutionTimeLimit (New-TimeSpan -Minutes 5)", source)
        self.assertIn("Start-ScheduledTask -TaskName $taskName", source)
        self.assertIn("-RunLevel Limited", control)
        self.assertNotIn("-RunLevel Highest", control)

        signer = (
            ROOT / "scripts" / "qualification" / "New-HogpMaintenanceRequest.ps1"
        ).read_text(encoding="utf-8")
        self.assertIn("QualificationSummaryPath", signer)
        self.assertIn("verdict -cne 'PASS'", signer)
        self.assertIn("profile -cne 'full-local'", signer)
        self.assertIn("summary.git.clean", signer)
        self.assertIn("hogp-control-agent-build.json", signer)

    def test_alias_registry_refuses_role_and_hostname_confusion(self) -> None:
        verified = datetime.now(timezone.utc).isoformat().replace("+00:00", "0+00:00")
        registry = {
            "schema": "mousse-qualification-host-registry-v1",
            "hosts": [
                {
                    "canonical_id": "qualification-target",
                    "aliases": ["DESKTOP-NPIHO8K"],
                    "expected_computer_name": "DESKTOP-NPIHO8K",
                    "roles": ["hogp-qualification-target"],
                    "channels": {
                        "codex": {
                            "id": "codex-target", "status": "connected",
                            "verified_at_utc": verified,
                        }
                    },
                },
                {
                    "canonical_id": "monordinateur",
                    "aliases": ["MonOrdinateur"],
                    "expected_computer_name": "MONORDINATEUR",
                    "roles": ["legacy-remote-host"],
                    "channels": {
                        "codex": {
                            "id": "codex-legacy", "status": "offline",
                            "verified_at_utc": verified,
                        },
                        "delegation": {
                            "id": "MonOrdinateur", "status": "online",
                            "verified_at_utc": verified,
                        },
                    },
                },
            ],
        }
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "hosts.json"
            path.write_text(json.dumps(registry), encoding="utf-8")
            accepted = subprocess.run(
                [
                    "pwsh", "-NoProfile", "-File", str(RESOLVER),
                    "-RegistryPath", str(path),
                    "-Alias", "DESKTOP-NPIHO8K",
                    "-ExpectedRole", "hogp-qualification-target",
                    "-ObservedComputerName", "DESKTOP-NPIHO8K",
                    "-RequiredChannel", "codex",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(accepted.returncode, 0, accepted.stderr)
            self.assertEqual(json.loads(accepted.stdout)["canonical_id"], "qualification-target")

            unicode_alias = subprocess.run(
                [
                    "pwsh", "-NoProfile", "-File", str(RESOLVER),
                    "-RegistryPath", str(path),
                    "-Alias", "desktop\u2011npiho8k",
                    "-ExpectedRole", "hogp-qualification-target",
                    "-ObservedComputerName", "desktop-npiho8k",
                    "-RequiredChannel", "codex",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(unicode_alias.returncode, 0, unicode_alias.stderr)
            self.assertEqual(
                json.loads(unicode_alias.stdout)["normalized_alias"],
                "DESKTOP-NPIHO8K",
            )

            canonical_alias = subprocess.run(
                [
                    "pwsh", "-NoProfile", "-File", str(RESOLVER),
                    "-RegistryPath", str(path),
                    "-Alias", "qualification-target",
                    "-ExpectedRole", "hogp-qualification-target",
                    "-ObservedComputerName", "DESKTOP-NPIHO8K",
                    "-RequiredChannel", "codex",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(canonical_alias.returncode, 0, canonical_alias.stderr)

            for alias, role, observed, channel in (
                ("MonOrdinateur", "hogp-qualification-target", "MONORDINATEUR", "delegation"),
                ("DESKTOP-NPIHO8K", "hogp-qualification-target", "MONORDINATEUR", "codex"),
                ("MonOrdinateur", "legacy-remote-host", "MONORDINATEUR", "codex"),
            ):
                refused = subprocess.run(
                    [
                        "pwsh", "-NoProfile", "-File", str(RESOLVER),
                        "-RegistryPath", str(path), "-Alias", alias,
                        "-ExpectedRole", role,
                        "-ObservedComputerName", observed,
                        "-RequiredChannel", channel,
                    ],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertNotEqual(refused.returncode, 0)

            ambiguous = json.loads(json.dumps(registry))
            ambiguous["hosts"][1]["aliases"] = ["desktop\u2011npiho8k"]
            path.write_text(json.dumps(ambiguous), encoding="utf-8")
            refused_alias_collision = subprocess.run(
                [
                    "pwsh", "-NoProfile", "-File", str(RESOLVER),
                    "-RegistryPath", str(path),
                    "-Alias", "DESKTOP-NPIHO8K",
                    "-ExpectedRole", "hogp-qualification-target",
                    "-ObservedComputerName", "DESKTOP-NPIHO8K",
                    "-RequiredChannel", "codex",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(refused_alias_collision.returncode, 0)


if __name__ == "__main__":
    unittest.main()
