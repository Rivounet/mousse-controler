from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]
FIREWALL = (
    ROOT / "scripts" / "qualification" /
    "Manage-LanInputQualificationFirewall.ps1"
)


class LanInputFirewallContractTests(unittest.TestCase):
    def test_rule_is_persistent_narrow_and_reversible(self) -> None:
        source = FIREWALL.read_text(encoding="utf-8")

        self.assertIn("MousseControler-LanInput-Qualification", source)
        self.assertIn("-PolicyStore PersistentStore", source)
        self.assertIn("-Direction Inbound -Action Allow", source)
        self.assertIn("-Profile Private", source)
        self.assertIn("-Protocol TCP", source)
        self.assertIn("-LocalAddress $LocalAddress", source)
        self.assertIn("-LocalPort $LocalPort", source)
        self.assertIn("-RemoteAddress $RemoteAddress", source)
        self.assertIn("-EdgeTraversalPolicy Block", source)
        self.assertIn("Remove-NetFirewallRule -PolicyStore PersistentStore", source)
        self.assertIn("Refusing to manage", source)
        self.assertIn("requires an elevated administrator token", source)
        self.assertNotIn("-Profile Any", source)
        self.assertNotIn("-LocalAddress Any", source)
        self.assertNotIn("-RemoteAddress Any", source)
        self.assertNotIn("Set-NetFirewallProfile", source)
        self.assertNotIn("Disable-NetFirewallRule", source)

    def test_defaults_bind_only_the_qualification_peers(self) -> None:
        source = FIREWALL.read_text(encoding="utf-8")

        self.assertIn("[string]$LocalAddress = '192.168.1.32'", source)
        self.assertIn("[string]$RemoteAddress = '192.168.1.23'", source)
        self.assertIn("[int]$LocalPort = 8765", source)
        self.assertIn("endpoints must be distinct", source)


if __name__ == "__main__":
    unittest.main()
