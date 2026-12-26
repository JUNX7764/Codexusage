import pathlib
import platform
import subprocess
import tempfile
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]


class AccountQuotaSchedulerTests(unittest.TestCase):
    def test_offline_scheduler(self):
        scratch = ROOT / ".tmp"
        scratch.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="scheduler-", dir=scratch) as work:
            binary = pathlib.Path(work) / "account-quota-scheduler-test"
            subprocess.run([
                "swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warn-concurrency", "-warnings-as-errors",
                "-target", f"{platform.machine()}-apple-macos13.0",
                ROOT / "Sources" / "RefreshScheduling.swift",
                ROOT / "tests" / "fixtures" / "account_quota_scheduler.swift",
                "-o", binary,
            ], check=True)
            subprocess.run([binary], check=True, timeout=30)
