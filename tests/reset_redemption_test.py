import os
import platform
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class ResetRedemptionTest(unittest.TestCase):
    def run_fixture(self, name, modules):
        scratch = ROOT / ".tmp"
        scratch.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix=name + "-", dir=scratch) as work:
            binary = Path(work) / name
            sources = [ROOT / "Sources" / (module + ".swift") for module in modules]
            fixture = ROOT / "tests" / "fixtures" / name / "main.swift"
            subprocess.run(["swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warn-concurrency", "-warnings-as-errors",
                            "-target", f"{platform.machine()}-apple-macos13.0",
                            *sources, fixture, "-o", binary], check=True)
            env = dict(os.environ, HOME=work, CFFIXED_USER_HOME=work, TMPDIR=work, RESET_TEST_ROOT=work)
            subprocess.run([binary], check=True, env=env, timeout=30)

    def test_isolation_and_legacy_recovery(self):
        self.run_fixture("reset_redemption", ["ResetRedemptionStore"])

    def test_history_acknowledgment_and_restart(self):
        self.run_fixture("reset_history", ["QuotaCycleHistory", "QuotaCycleStore", "QuotaCycleCoordinator"])


if __name__ == "__main__":
    unittest.main()
