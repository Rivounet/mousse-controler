from __future__ import annotations

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from mousse_controler.api_catalog import build_catalog


class SimulationCatalogExportTests(unittest.TestCase):
    def test_export_matches_public_catalog(self) -> None:
        root = Path(__file__).resolve().parents[1]
        script = root / "scripts" / "qualification" / "export_e2e_simulation_catalog.py"
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "catalog.json"
            completed = subprocess.run(
                [sys.executable, "-B", str(script), str(output)],
                cwd=root,
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)
            self.assertEqual(
                json.loads(output.read_text(encoding="utf-8")),
                build_catalog(availability={"actions": True, "captures": True}),
            )
            exported = json.loads(output.read_text(encoding="utf-8"))
            public_catalog = json.loads((
                root / "tools" / "e2e-simulation-console" / "public" / "api-catalog.json"
            ).read_text(encoding="utf-8"))
            self.assertEqual(
                public_catalog,
                exported,
                "committed browser catalog must match the canonical generated contract",
            )
            self.assertEqual(exported["endpoint"]["network"], "loopback only")
            self.assertIn(
                "move_relative_confirmed",
                {item["name"] for item in exported["action_types"]},
            )
