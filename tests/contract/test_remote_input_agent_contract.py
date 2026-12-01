import os
from pathlib import Path
import subprocess
import unittest


ROOT = Path(__file__).resolve().parents[2]
MANAGER = ROOT / "scripts" / "target" / "Manage-LanInputQualificationAgent.ps1"
PROVISIONER = ROOT / "scripts" / "target" / "Provision-LanInputQualificationAgent.ps1"
CONFIG_GENERATOR = ROOT / "scripts" / "qualification" / "New-LanInputAgentConfig.ps1"


class RemoteInputAgentContractTests(unittest.TestCase):
    def test_agent_contract_is_explicitly_opt_in_and_outbound_only(self) -> None:
        agent = (ROOT / "src" / "position-agent" / "PositionAgent.cs").read_text(
            encoding="utf-8",
        )
        remote = (ROOT / "src" / "position-agent" / "RemoteInput.cs").read_text(
            encoding="utf-8",
        )
        pinned = (
            ROOT / "src" / "position-agent" / "PinnedHttpsClient.cs"
        ).read_text(encoding="utf-8")
        self.assertIn("EnableRemoteInput", agent)
        self.assertIn('"RequestTimeoutMilliseconds": 3000', (
            ROOT / "src" / "position-agent" / "agent.example.json"
        ).read_text(encoding="utf-8"))
        self.assertIn("RemoteInputStatePath", agent)
        self.assertIn("input_command", agent)
        self.assertIn("input_result", agent)
        self.assertIn("input_lease", agent)
        self.assertIn("input_safety_event", agent)
        self.assertIn("input_state", agent)
        self.assertIn("MaximumResponseBytes", agent)
        self.assertIn("BoundedHttpResponseReader", pinned)
        self.assertNotIn("HttpListener", remote)
        self.assertNotIn("TcpListener", remote)
        self.assertNotIn("WindowsInput", remote)
        self.assertIn("SendInput", remote)
        self.assertIn("FileOptions.WriteThrough", remote)
        self.assertIn("RECOVERED_INDETERMINATE", remote)
        self.assertIn("LEASE_EXPIRED", remote)
        self.assertIn("RenewLease", remote)
        self.assertIn("AcquireExclusiveLock", remote)
        self.assertIn("SAFETY_QUARANTINED", remote)
        self.assertIn("RemoteInputRecoveryRequiredException", remote)
        self.assertIn("safetyReleaseGuard", remote)
        self.assertIn("RemoteInputOwnershipException", remote)
        self.assertIn("COMMAND_EXPIRED", remote)
        self.assertIn("WTSQuerySessionInformation", agent)
        self.assertIn("IsSessionActive", agent)
        self.assertNotIn("WTSGetActiveConsoleSessionId", agent)
        self.assertIn("InputDesktopAvailable", agent)

    def test_qualification_task_is_distinct_limited_and_persistent(self) -> None:
        manager = MANAGER.read_text(encoding="utf-8")
        self.assertIn("MousseControler-LanInput-Qualification", manager)
        self.assertIn("EnableRemoteInput -ne $true", manager)
        self.assertIn("-LogonType Interactive -RunLevel Limited", manager)
        self.assertIn("New-ScheduledTaskTrigger -AtLogOn", manager)
        self.assertIn("journal_exists", manager)
        self.assertIn("journal_safe", manager)
        self.assertIn("Get-ScheduledTaskInfo", manager)
        self.assertIn("LastTaskResult", manager)
        self.assertIn("--initialize-remote-input-state", manager)
        self.assertIn("Test-DurableSafeState", manager)
        self.assertIn("'Update'", manager)
        self.assertIn("Write-UpdateState", manager)
        self.assertIn("mousse-lan-input-update-v2", manager)
        self.assertIn("resume_previous_runtime", manager)
        self.assertIn("Enter-ManagerOperationLock", manager)
        self.assertIn("Another LAN input manager operation is still in progress", manager)
        self.assertIn("mousse-lan-input-manager-stop-v1", manager)
        self.assertIn("manager_stop_requested", manager)
        self.assertIn("update_recovery_required", manager)
        self.assertIn("Durable manager stop intent prevents qualification activation", manager)
        self.assertIn("Refusing to update beside an unmanaged qualification agent process", manager)
        self.assertNotIn("Qualification task must exist before Update", manager)
        self.assertIn("Register-AndStartQualificationTask", manager)
        self.assertIn("RecoverUpdate", manager)
        self.assertIn("Test-FreshReadiness", manager)
        self.assertIn("Test-QualificationReady $config 0 $beforeHash", manager)
        self.assertGreaterEqual(manager.count("Assert-NoIncompleteUpdate"), 4)
        self.assertIn("mousse-remote-input-ready-v1", manager)
        self.assertIn("Get-FileHash -Algorithm SHA256", manager)
        self.assertIn("Refusing to manage an unrelated scheduled task", manager)
        self.assertIn("Request-GracefulStop", manager)
        self.assertIn("RemoteInputStopRequestPath", manager)
        self.assertIn("unexpected principal or trigger", manager)
        self.assertIn("Resolve-IdentitySid", manager)
        self.assertIn("$identitySid", manager)
        self.assertNotIn("$task.Principal.UserId -ne $identity", manager)
        self.assertIn("multiple qualification agent processes", manager)
        self.assertNotIn("RunLevel Highest", manager)
        self.assertNotIn("Remove-Item", manager)
        self.assertIn("RequireNoManagerStopIntent", manager)
        self.assertIn("ExpectedExecutableSha256", manager)
        self.assertIn("ExpectedConfigSha256", manager)
        self.assertIn("Commit-ProvisionState", manager)
        self.assertIn("mousse-lan-input-provision-v1", manager)
        self.assertIn("Assert-ProvisionStartAuthorized", manager)
        self.assertGreaterEqual(manager.count("Assert-NoIncompleteProvision"), 4)
        self.assertIn("LanInputInteractiveSession", manager)
        self.assertIn("WTSQuerySessionInformation", manager)
        self.assertIn("process_session_states", manager)
        self.assertIn("wts_active =", manager)
        self.assertIn("input_desktop_attested", manager)
        self.assertIn("runtimeReady = Test-FreshReadiness", manager)
        self.assertNotIn("interactive =", manager)
        self.assertNotIn("WTSGetActiveConsoleSessionId", manager)

        generic_updater = (
            ROOT / "scripts" / "target" / "Update-InteractivePositionAgent.ps1"
        ).read_text(encoding="utf-8")
        self.assertIn("LAN input qualification updates must use", generic_updater)
        self.assertIn("managedConfig.EnableRemoteInput", generic_updater)

    def test_first_provisioning_is_staged_restricted_and_recoverable(self) -> None:
        provisioner = PROVISIONER.read_text(encoding="utf-8")
        self.assertIn("MousseControler\\LanInputQualification", provisioner)
        self.assertIn("mousse-lan-input-provision-v1", provisioner)
        self.assertIn(".provisioning", provisioner)
        self.assertIn("[IO.Directory]::Move($stage, $installRoot)", provisioner)
        self.assertIn("InstallDirectory must be the canonical", provisioner)
        self.assertIn("Read-SourceConfigSnapshot", provisioner)
        self.assertIn("SetAccessRuleProtection($true, $false)", provisioner)
        self.assertIn("Assert-RestrictedAcl", provisioner)
        self.assertIn("allowSecureInheritance", provisioner)
        self.assertIn("Assert-RestrictedAcl $file.FullName $false $true", provisioner)
        self.assertIn("mousse-lan-input-owned-v1", provisioner)
        self.assertIn("Assert-OwnershipMarker", provisioner)
        self.assertIn("RequireNoManagerStopIntent", provisioner)
        self.assertNotIn("ParentOperationLockOwnerPid", provisioner)
        self.assertIn("($TaskName + '.manager.lock')", provisioner)
        self.assertIn("$sourceConfig.RemoteInputStatePath = $journal", provisioner)
        self.assertIn("$sourceConfig.RemoteInputStopRequestPath = $stopRequest", provisioner)
        self.assertIn("--initialize-remote-input-state", provisioner)
        self.assertIn("Invoke-ProvisionRollback", provisioner)
        self.assertIn("'Plan', 'Install', 'Recover'", provisioner)
        self.assertNotIn("SecretDpapi |", provisioner)

    def test_agent_config_generator_reuses_dpapi_without_disclosure(self) -> None:
        generator = CONFIG_GENERATOR.read_text(encoding="utf-8")
        self.assertIn("remote_input_agent_key_id", generator)
        self.assertIn("agent_keys_dpapi", generator)
        self.assertIn("SecretDpapi = [string]$keyProperty.Value", generator)
        self.assertIn("FileOptions]::WriteThrough", generator)
        self.assertIn("AllowCurrentUserDpapiReuse", generator)
        self.assertIn("ProtectedData]::Unprotect", generator)
        self.assertIn("X509Certificate2]::new", generator)
        self.assertIn("valid X.509 certificate", generator)
        self.assertIn("OutputPath already exists", generator)
        self.assertIn("[ValidateRange(100, 5000)]", generator)
        self.assertIn("[ValidateRange(0, 5000)]", generator)
        self.assertIn("[ValidateRange(250, 5000)]", generator)
        result_block = generator.split("[ordered]@{", maxsplit=3)[-1]
        self.assertNotIn("SecretDpapi", result_block)
        self.assertNotIn("CertificateSha256", result_block)
        self.assertNotIn("clearSecret", result_block)
        self.assertNotIn("protectedSecret", result_block)

    @unittest.skipUnless(os.name == "nt", "PowerShell generator test is Windows-only")
    def test_lan_input_config_generator_on_both_powershells(self) -> None:
        script = ROOT / "scripts" / "qualification" / \
            "Test-LanInputAgentConfigGenerator.ps1"
        engines = [
            "pwsh",
            str(Path(os.environ["SystemRoot"]) / "System32" /
                "WindowsPowerShell" / "v1.0" / "powershell.exe"),
        ]
        for engine in engines:
            completed = subprocess.run(
                [engine, "-NoProfile", "-ExecutionPolicy", "Bypass",
                 "-File", str(script)],
                cwd=ROOT,
                check=True,
                capture_output=True,
                text=True,
            )
            self.assertIn(
                "LAN_INPUT_AGENT_CONFIG_GENERATOR_OK", completed.stdout,
            )

    @unittest.skipUnless(os.name == "nt", "PowerShell provisioning test is Windows-only")
    def test_lan_input_provisioning_primitives_on_both_powershells(self) -> None:
        script = ROOT / "scripts" / "qualification" / \
            "Test-LanInputProvisioningPrimitives.ps1"
        engines = [
            "pwsh",
            str(Path(os.environ["SystemRoot"]) / "System32" /
                "WindowsPowerShell" / "v1.0" / "powershell.exe"),
        ]
        for engine in engines:
            completed = subprocess.run(
                [engine, "-NoProfile", "-ExecutionPolicy", "Bypass",
                 "-File", str(script)],
                cwd=ROOT,
                check=True,
                capture_output=True,
                text=True,
            )
            self.assertIn(
                "LAN_INPUT_PROVISIONING_PRIMITIVES_OK", completed.stdout,
            )

    @unittest.skipUnless(os.name == "nt", "C# processor qualification is Windows-only")
    def test_processor_has_cross_language_dedup_recovery_and_lease_proofs(self) -> None:
        completed = subprocess.run(
            [
                "pwsh", "-NoProfile", "-File",
                str(ROOT / "scripts" / "qualification" /
                    "Test-RemoteInputProcessor.ps1"),
            ],
            cwd=ROOT,
            check=True,
            capture_output=True,
            text=True,
        )
        self.assertIn("REMOTE_INPUT_PROCESSOR_TESTS_OK", completed.stdout)

    @unittest.skipUnless(os.name == "nt", "PowerShell update harness is Windows-only")
    def test_lan_input_update_crash_recovery_on_windows_powershell(self) -> None:
        powershell = Path(os.environ["SystemRoot"]) / "System32" / \
            "WindowsPowerShell" / "v1.0" / "powershell.exe"
        completed = subprocess.run(
            [
                str(powershell), "-NoProfile", "-ExecutionPolicy", "Bypass",
                "-File", str(ROOT / "scripts" / "qualification" /
                    "Test-LanInputUpdatePrimitives.ps1"),
            ],
            cwd=ROOT,
            check=True,
            capture_output=True,
            text=True,
        )
        self.assertIn("LAN_INPUT_UPDATE_PRIMITIVES_OK", completed.stdout)


if __name__ == "__main__":
    unittest.main()
