import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from datetime import datetime, timezone
import unittest


ROOT = Path(__file__).resolve().parents[2]
UPDATER = ROOT / "scripts" / "target" / "Invoke-HogpMaintenanceUpdate.ps1"
MANAGER = ROOT / "scripts" / "target" / "Manage-HogpMaintenanceAgent.ps1"
RESOLVER = ROOT / "scripts" / "qualification" / "Resolve-QualificationHost.ps1"


def powershell_engines() -> list[str]:
    engines = [shutil.which("pwsh")]
    if os.name == "nt":
        engines.append(
            str(
                Path(os.environ["SystemRoot"])
                / "System32"
                / "WindowsPowerShell"
                / "v1.0"
                / "powershell.exe"
            )
        )
    available = list(dict.fromkeys(value for value in engines if value))
    if not available:
        raise AssertionError("A PowerShell runtime is required")
    return available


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
            "Replace-FileAtomicNoBackup",
            "Wait-ScheduledTaskState",
            "Assert-MaintenanceTriplet",
            "Invoke-MaintenanceTransaction",
            "rollback_performed",
            "failure_stage",
            "rollback_errors",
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
            "File]::Replace($temporary, $Path, $null)",
            "File]::Replace($backupManifest, $installManifest, $null)",
            "File]::Replace($backupExe, $controlExe, $null)",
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
        self.assertIn(
            "O:BAG:SYD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;GRGX;;;$sid)", source
        )
        self.assertIn("$TASK_DONT_ADD_PRINCIPAL_ACE = 0x10", source)
        self.assertIn("TASK_DONT_ADD_PRINCIPAL_ACE", source)
        self.assertIn(
            "SetSecurityDescriptor($sddl, $TASK_DONT_ADD_PRINCIPAL_ACE)", source
        )
        self.assertIn("Assert-MaintenanceTaskSecurityDescriptor", source)
        self.assertIn("0x001200A9 after Task Scheduler task-file mapping", source)
        self.assertNotIn("SetSecurityDescriptor($sddl, 0)", source)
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

    def test_exact_task_descriptor_rejects_added_or_dangerous_aces(self) -> None:
        harness = ROOT / "tests" / "support" / "hogp_maintenance_acl_harness.ps1"
        for engine in powershell_engines():
            completed = subprocess.run(
                [
                    engine,
                    "-NoLogo",
                    "-NoProfile",
                    "-NonInteractive",
                    "-ExecutionPolicy",
                    "Bypass",
                    "-File",
                    str(harness),
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=30,
            )
            self.assertEqual(
                completed.returncode, 0, completed.stderr or completed.stdout
            )
            evidence = json.loads(completed.stdout)
            self.assertEqual(evidence["exact"], "accepted")
            self.assertEqual(evidence["reordered_allow_aces"], "accepted")
            self.assertEqual(evidence["task_scheduler_mapped"], "accepted")
            for name, outcome in evidence.items():
                if name not in {
                    "exact",
                    "reordered_allow_aces",
                    "task_scheduler_mapped",
                }:
                    self.assertEqual(outcome, "rejected", name)

    def test_atomic_replace_and_state_write_are_powershell_5_safe(self) -> None:
        harness = ROOT / "tests" / "support" / "hogp_maintenance_atomic_harness.ps1"
        for engine in powershell_engines():
            completed = subprocess.run(
                [
                    engine,
                    "-NoLogo",
                    "-NoProfile",
                    "-NonInteractive",
                    "-ExecutionPolicy",
                    "Bypass",
                    "-File",
                    str(harness),
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=30,
            )
            self.assertEqual(
                completed.returncode, 0, completed.stderr or completed.stdout
            )
            self.assertEqual(
                json.loads(completed.stdout),
                {
                    "atomic_replace": "passed",
                    "json_replace": "passed",
                    "discard_files": 0,
                },
            )

    def test_transaction_rolls_back_each_phase_and_fails_closed(self) -> None:
        harness = (
            ROOT / "tests" / "support" / "hogp_maintenance_transaction_harness.ps1"
        )
        for engine in powershell_engines():
            completed = subprocess.run(
                [
                    engine,
                    "-NoLogo",
                    "-NoProfile",
                    "-NonInteractive",
                    "-ExecutionPolicy",
                    "Bypass",
                    "-File",
                    str(harness),
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=30,
            )
            self.assertEqual(
                completed.returncode, 0, completed.stderr or completed.stdout
            )
            self.assertEqual(
                json.loads(completed.stdout),
                {
                    "successful_transaction": "passed",
                    "injected_phases": 5,
                    "verified_rollbacks": 5,
                    "incomplete_rollbacks_stopped": 2,
                },
            )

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
