import os
import platform
import plistlib
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "tests/fixtures/notification-delivery"


class NotificationDeliveryTest(unittest.TestCase):
    def test_offline_authorization_delivery_and_clicks(self):
        # 用独立入口和内存通知中心编译实际应用模块，不运行应用启动代码。
        with tempfile.TemporaryDirectory(prefix="notification-delivery-") as work:
            base = Path(work)
            contents = base / "OfflineProbe.app/Contents"
            binary = contents / "MacOS/OfflineProbe"
            binary.parent.mkdir(parents=True)
            # 正式代码对裸可执行文件禁用通知。使用独立的测试 Bundle，不改动该判断。
            (contents / "Info.plist").write_bytes(plistlib.dumps({
                "CFBundleExecutable": binary.name,
                "CFBundlePackageType": "APPL",
                "CFBundleIdentifier": "test.local.CodexUsageOfflineProbe",
            }))
            target = f"{platform.machine()}-apple-macos13.0"
            obj = base / "zstd.o"
            subprocess.run(["/usr/bin/cc", "-target", target, "-I", "vendor", "-c", "vendor/zstd_bridge.c",
                            "-o", obj], cwd=ROOT, check=True)
            subprocess.run([
                "swiftc", "-j", "4", "-swift-version", "6", "-target", target,
                "-strict-concurrency=complete", "-warn-concurrency", "-warnings-as-errors",
                "-import-objc-header", "vendor/zstd_bridge.h", "-o", binary, obj,
                *sorted(FIXTURE.glob("*.swift")), *sorted((ROOT / "Sources").glob("*.swift")),
            ], cwd=ROOT, check=True)
            env = dict(os.environ, HOME=work, CFFIXED_USER_HOME=work, TMPDIR=work)
            subprocess.run([binary], cwd=base, env=env, timeout=30, check=True)
