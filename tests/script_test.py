import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
UPDATE = ROOT / "scripts" / "update.sh"
RELEASE = ROOT / "scripts" / "release.sh"
BUILD = ROOT / "build.sh"


def setting(name, source=UPDATE):
    match = re.search(rf'^{name}="?([^"\n]+)"?$', source.read_text(), re.MULTILINE)
    if not match:
        raise AssertionError(f"missing {name} in {source}")
    return match.group(1)


REPO = setting("REPO")
APP_NAME = setting("APP_NAME")
EXECUTABLE = setting("EXECUTABLE")
LABEL = setting("LABEL")
OTHER_LABELS = {"com.local.codex-usage", "com.local.glm-usage", "com.local.kimi-usage"} - {LABEL}


class ScriptTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.base = Path(self.tmp.name).resolve()
        self.home = self.base / "home"
        self.apps = self.home / "Applications"
        self.apps.mkdir(parents=True)
        self.bin = self.base / "mock-bin"
        self.bin.mkdir()
        self.log = self.base / "commands.log"
        self.log.write_text("")
        self.state = self.base / "process.state"
        self.unhealthy_marker = self.base / "unhealthy.once"
        self.real_cp = shutil.which("cp")
        self.real_mv = shutil.which("mv")
        self._write_mocks()
        zip_url = f"https://github.com/{REPO}/releases/download/v2.0.0/{EXECUTABLE}.zip"
        releases = [{
            "tag_name": "v2.0.0", "draft": False, "prerelease": False,
            "assets": [
                {"name": f"{EXECUTABLE}.zip", "browser_download_url": zip_url},
                {"name": f"{EXECUTABLE}.zip.sha256", "browser_download_url": zip_url + ".sha256"},
            ],
        }]
        self.env = os.environ.copy()
        self.env.update({
            "HOME": str(self.home),
            "PATH": f"{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin",
            "MOCK_LOG": str(self.log),
            "MOCK_STATE": str(self.state),
            "MOCK_UNHEALTHY_MARKER": str(self.unhealthy_marker),
            "MOCK_ORIGIN_REPO": REPO,
            "MOCK_APP_NAME": APP_NAME,
            "MOCK_EXECUTABLE_NAME": EXECUTABLE,
            "MOCK_RELEASES_JSON": json.dumps(releases),
            "REAL_CP": self.real_cp,
            "REAL_MV": self.real_mv,
        })

    def tearDown(self):
        self.tmp.cleanup()

    def _mock(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/bash\n" + body)
        path.chmod(0o755)

    def _write_mocks(self):
        self._mock("mktemp", r'''
echo "mktemp $*" >> "$MOCK_LOG"
if [ "${MOCK_MKTEMP_STAGE_FAIL:-0}" = 1 ]; then
    case "$*" in *".${MOCK_APP_NAME}.update."*) exit 46 ;; esac
fi
exec /usr/bin/mktemp "$@"
''')
        self._mock("curl", r'''
echo "curl $*" >> "$MOCK_LOG"
out=""
while [ "$#" -gt 0 ]; do
    if [ "$1" = "-o" ]; then out="$2"; shift 2; else shift; fi
done
case "$out" in
    *releases.json)
        printf '%s' "$MOCK_RELEASES_JSON" > "$out"
        ;;
    *.sha256)
        if [ "${MOCK_SHA256_BAD:-0}" = 1 ]; then
            printf '%064d  %s\n' 0 "${MOCK_EXECUTABLE_NAME}.zip" > "$out"
        elif [ "${MOCK_OTHER_MANIFEST:-0}" = 1 ]; then
            (cd "$(dirname "$out")" && /usr/bin/shasum -a 256 releases.json > "$out")
        else
            (cd "$(dirname "$out")" && /usr/bin/shasum -a 256 "$(basename "${out%.sha256}")" > "$out")
        fi
        ;;
    *.zip)
        # 模拟网络层失败（传输中断/超时），校验 update.sh 的失败路径
        if [ "${MOCK_CURL_ZIP_FAIL:-0}" = 1 ]; then exit 22; fi
        : > "$out"
        ;;
    *) : > "$out" ;;
esac
''')
        self._mock("unzip", r'''
echo "unzip $*" >> "$MOCK_LOG"
if [ "${MOCK_UNZIP_FAIL:-0}" = 1 ]; then exit 48; fi
if [ "$1" = "-t" ]; then exit 0; fi
dest=""
while [ "$#" -gt 0 ]; do
    if [ "$1" = "-d" ]; then dest="$2"; shift 2; else shift; fi
done
"$REAL_CP" -R "$MOCK_PAYLOAD" "$dest/"
''')
        self._mock("codesign", r'''
echo "codesign $*" >> "$MOCK_LOG"
if [ "${MOCK_CODESIGN_FAIL:-0}" = 1 ]; then
    case " $* " in *" --sign "*) exit 41 ;; esac
fi
if [ "${MOCK_CODESIGN_VERIFY_FAIL:-0}" = 1 ]; then
    case " $* " in *" --verify "*) exit 47 ;; esac
fi
exit 0
''')
        self._mock("launchctl", r'''
echo "launchctl $*" >> "$MOCK_LOG"
case "$1" in
    print)
        if [ -f "$MOCK_STATE.job" ]; then
            program="$(cat "$MOCK_STATE.job")"
            [ -n "$program" ] || exit 1
        else
            [ "${MOCK_AGENT_ACTIVE:-0}" = 1 ] || exit 1
            program="${MOCK_LOADED_BINARY:-$MOCK_TARGET/Contents/MacOS/$MOCK_EXECUTABLE}"
        fi
        printf "\tprogram = %s\n" "$program"
        ;;
    bootout)
        if [ "${MOCK_BOOTOUT_FAIL:-0}" = 1 ]; then exit 42; fi
        : > "$MOCK_STATE.job"
        rm -f "$MOCK_STATE"
        ;;
    bootstrap)
        if [ "${MOCK_FOREIGN_JOB:-0}" = 1 ]; then echo "/other/CodexUsage" > "$MOCK_STATE.job"; exit 49; fi
        if [ "${MOCK_BOOTSTRAP_FAIL:-0}" = 1 ]; then exit 49; fi
        echo "$MOCK_TARGET/Contents/MacOS/$MOCK_EXECUTABLE" > "$MOCK_STATE.job"
        if [ "${MOCK_UNHEALTHY_ONCE:-0}" = 1 ] && [ ! -e "$MOCK_UNHEALTHY_MARKER" ]; then
            : > "$MOCK_UNHEALTHY_MARKER"
            exit 0
        fi
        : > "$MOCK_STATE"
        ;;
esac
''')
        self._mock("open", r'''
echo "open $*" >> "$MOCK_LOG"
if [ "$1" = "-R" ]; then exit 0; fi
if [ "${MOCK_UNHEALTHY_ONCE:-0}" = 1 ] && [ ! -e "$MOCK_UNHEALTHY_MARKER" ]; then : > "$MOCK_UNHEALTHY_MARKER"; exit 0; fi
: > "$MOCK_STATE"
''')
        # Never return a valid macOS PID to the updater's shell-builtin kill.
        self._mock("ps", r'''
if [ -e "$MOCK_STATE" ]; then echo "2147483646 $MOCK_TARGET/Contents/MacOS/$MOCK_EXECUTABLE"; fi
if [ "${MOCK_OTHER_COPY:-0}" = 1 ]; then echo "2147483645 /other/${MOCK_APP_NAME}/Contents/MacOS/$MOCK_EXECUTABLE"; fi
''')
        self._mock("pgrep", '[ -e "$MOCK_STATE" ]\n')
        self._mock("pkill", 'echo "pkill $*" >> "$MOCK_LOG"\nrm -f "$MOCK_STATE"\n')
        # Keep tests fast, but give a background self-test process time to be scheduled;
        # a zero-delay 120-iteration poll can otherwise report a spurious timeout.
        self._mock("sleep", "exec /bin/sleep 0.01\n")
        self._mock("cp", r'''
echo "cp $*" >> "$MOCK_LOG"
if [ "${MOCK_CP_FAIL:-0}" = 1 ]; then
    case "$*" in *"/new/"*) exit 43 ;; esac
fi
if [ "${MOCK_JOB_CHANGED_DURING_STAGE:-0}" = 1 ]; then echo "/other/CodexUsage" > "$MOCK_STATE.job"; fi
if [ "${MOCK_PLIST_CHANGED_DURING_STAGE:-0}" = 1 ]; then
    /usr/libexec/PlistBuddy -c 'Set :ProgramArguments:0 /other/CodexUsage' "$MOCK_PLIST"
fi
if [ "${MOCK_VERSION_CHANGED_DURING_STAGE:-0}" = 1 ]; then
    /usr/libexec/PlistBuddy -c 'Set :CUBuildVersion v3.0.0' "$MOCK_TARGET/Contents/Info.plist"
fi
exec "$REAL_CP" "$@"
''')
        self._mock("mv", r'''
echo "mv $*" >> "$MOCK_LOG"
if [ "${MOCK_MV_SWAP_FAIL:-0}" = 1 ]; then
    case "$1" in *"/new/"*) exit 44 ;; esac
fi
if [ "${MOCK_MV_BACKUP_FAIL:-0}" = 1 ] && [ "$1" = "$MOCK_TARGET" ]; then
    echo "mv: Operation not permitted" >&2
    exit 45
fi
exec "$REAL_MV" "$@"
''')
        self._mock("git", r'''
echo "git $*" >> "$MOCK_LOG"
if [ "$1" = "-C" ]; then shift 2; fi
case "$1" in
    status|ls-files)
        if [ "${MOCK_REAL_INPUTS:-0}" = 1 ]; then exec /usr/bin/git "$@"; fi
        if [ "$1" = status ]; then printf %s "${MOCK_DIRTY:-}"; fi
        exit 0 ;;
    diff|fetch|tag) exit 0 ;;
    push) exit "${MOCK_GIT_PUSH_FAIL:-0}" ;;
    remote) echo "https://github.com/${MOCK_ORIGIN_REPO}.git"; exit 0 ;;
    describe) echo "v9.9.9"; exit 0 ;;
    rev-parse)
        case " $* " in *" -q "*"refs/tags/"*) exit 1 ;; esac
        echo "deadbeef"
        exit 0
        ;;
esac
exit 0
''')
        self._mock("gh", r'''
echo "gh $*" >> "$MOCK_LOG"
if [ "$1 $2" = "release view" ]; then
    if [ -n "${MOCK_RELEASE_ERROR:-}" ]; then echo "$MOCK_RELEASE_ERROR" >&2; exit 1; fi
    if [ "${MOCK_RELEASE_EXISTS:-0}" != 1 ]; then echo 'release not found' >&2; exit 1; fi
    if [ -n "${MOCK_RELEASE_DATA:-}" ]; then
        printf '%s\n' "$MOCK_RELEASE_DATA"
    else
        printf '{"tagName":"v9.9.9","isDraft":false,"isPrerelease":false,"body":"%s","assets":[]}\n' "${MOCK_RELEASE_BODY:-版本说明}"
    fi
fi
exit 0
''')
        self._mock("hdiutil", r'''
echo "hdiutil $*" >> "$MOCK_LOG"
if [ "$1" = "create" ]; then : > "${!#}"; fi
exit 0
''')
        self._mock("ditto", 'echo "ditto $*" >> "$MOCK_LOG"\n: > "${!#}"\n')
        self._mock("swiftc", r'''
echo "swiftc $*" >> "$MOCK_LOG"
out=""
while [ "$#" -gt 0 ]; do
    if [ "$1" = "-o" ]; then out="$2"; shift 2; else shift; fi
done
printf '#!/bin/bash\nexit 0\n' > "$out"
chmod +x "$out"
''')

    def make_app(self, parent, version, marker):
        app = parent / APP_NAME
        binary = app / "Contents" / "MacOS" / EXECUTABLE
        resources = app / "Contents" / "Resources"
        binary.parent.mkdir(parents=True)
        resources.mkdir(parents=True)
        info = {
            "CFBundleExecutable": EXECUTABLE,
            "CFBundleIdentifier": LABEL,
            "CFBundleShortVersionString": version.lstrip("v"),
            "CFBundleVersion": version.lstrip("v"),
            "CUBuildVersion": version,
        }
        with (app / "Contents" / "Info.plist").open("wb") as handle:
            plistlib.dump(info, handle)
        binary.write_text(r'''#!/bin/bash
case "${1:-}" in
    --self-test)
        echo "self-test" >> "$MOCK_LOG"
        [ "${MOCK_SELF_TEST_FAIL:-0}" = 1 ] && exit 51
        if [ -n "${MOCK_STUCK_TEST:-}" ]; then
            trap '' TERM
            exec "$MOCK_STUCK_TEST" -c 'import time,sys; time.sleep(8); open(sys.argv[1], "a").write("late completion\n")' "$MOCK_LOG"
        fi
        ;;
esac
exit 0
''')
        binary.chmod(0o755)
        (resources / "marker").write_text(marker)
        return app

    def log_lines(self):
        return self.log.read_text().splitlines()

    def marker(self, app):
        return (app / "Contents" / "Resources" / "marker").read_text()

    def prepare_update(self):
        installed = self.make_app(self.apps, "v1.0.0", "old")
        payload = self.make_app(self.base / "payload", "v2.0.0", "new")
        plist = self.home / "Library" / "LaunchAgents" / f"{LABEL}.plist"
        plist.parent.mkdir(parents=True)
        with plist.open("wb") as handle:
            plistlib.dump({"ProgramArguments": [str(installed / "Contents" / "MacOS" / EXECUTABLE)]}, handle)
        self.state.write_text("old process")
        self.env.update({"MOCK_AGENT_ACTIVE": "1", "MOCK_PAYLOAD": str(payload), "MOCK_TARGET": str(installed), "MOCK_EXECUTABLE": EXECUTABLE})
        self.env["MOCK_PLIST"] = str(plist)
        return installed

    def run_update(self, installed=None, target="v2.0.0", **overrides):
        env = self.env.copy()
        env.update(overrides)
        return subprocess.run(
            ["bash", str(UPDATE), target, str(installed or self.apps / APP_NAME)], env=env, text=True,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False,
        )

    def test_update_uses_only_own_label_and_cleans_up(self):
        installed = self.prepare_update()
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        launch_lines = [line for line in self.log_lines() if line.startswith("launchctl")]
        self.assertTrue(any("bootout" in line for line in launch_lines))
        self.assertTrue(any("bootstrap" in line for line in launch_lines))
        for line in launch_lines:
            self.assertIn(LABEL, line)
            for other in OTHER_LABELS:
                self.assertNotIn(other, line)
        self.assertFalse(any(self.apps.glob(f".{APP_NAME}.update.*")))
        self.assertTrue(self.state.exists())

    def test_progress_mode_keeps_verified_update_flow(self):
        installed = self.prepare_update()
        progress = self.base / "download-progress"
        result = self.run_update(UPDATE_PROGRESS_FILE=str(progress))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        self.assertTrue(progress.exists())
        self.assertTrue(any("--progress-bar" in line for line in self.log_lines() if line.startswith("curl")))

    def test_update_skips_empty_latest_release(self):
        installed = self.prepare_update()
        zip_url = f"https://github.com/{REPO}/releases/download/v2.0.0/{EXECUTABLE}.zip"
        releases = [
            {"tag_name": "v3.0.0", "draft": False, "prerelease": False, "assets": []},
            {
                "tag_name": "v2.0.0", "draft": False, "prerelease": False,
                "assets": [
                    {"name": f"{EXECUTABLE}.zip", "browser_download_url": zip_url},
                    {"name": f"{EXECUTABLE}.zip.sha256", "browser_download_url": zip_url + ".sha256"},
                ],
            },
        ]
        result = self.run_update(MOCK_RELEASES_JSON=json.dumps(releases))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        self.assertIn("下载 v2.0.0", result.stdout)
        curls = [line for line in self.log_lines() if line.startswith("curl")]
        self.assertTrue(any(zip_url in line for line in curls))
        self.assertFalse(any("releases/latest/download" in line for line in curls))

    def test_no_complete_release_preserves_old_app_and_service(self):
        installed = self.prepare_update()
        releases = [{"tag_name": "v3.0.0", "draft": False, "prerelease": False, "assets": []}]
        result = self.run_update(MOCK_RELEASES_JSON=json.dumps(releases))
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("没有找到 ZIP 和 SHA256 齐全", result.stdout)
        self.assertFalse(any("bootout" in line for line in self.log_lines()))
        self.assertTrue(self.state.exists())

    def test_sha256_mismatch_aborts_before_any_replacement(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_SHA256_BAD="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("SHA256", result.stdout)
        self.assertFalse(any("bootout" in line for line in self.log_lines()))
        self.assertFalse(any(line.startswith("mv ") for line in self.log_lines()))
        self.assertTrue(self.state.exists())

    def test_checksum_must_describe_this_zip(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_OTHER_MANIFEST="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("SHA256", result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any(s.startswith(("unzip ", "launchctl bootout", "mv ")) for s in self.log_lines()))

    def test_incomplete_upload_stops_before_download(self):
        installed = self.prepare_update()
        for invalid in [{"state": "starter"}, {"size": 0}]:
            with self.subTest(invalid=invalid):
                releases = json.loads(self.env["MOCK_RELEASES_JSON"])
                releases[0]["assets"][0].update(invalid)
                result = self.run_update(MOCK_RELEASES_JSON=json.dumps(releases))
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertFalse(any("/releases/download/" in s for s in self.log_lines()))
                self.assertEqual(self.marker(installed), "old")

    def test_translocated_install_aborts_before_network(self):
        translocated = self.base / "trans" / "AppTranslocation" / "51B81EF9-6DC0-4347-A923-59C0F946670D" / "d"
        installed = self.make_app(translocated, "v1.0.0", "old")
        result = self.run_update(installed=installed)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("App Translocation", result.stdout)
        self.assertIn("应用程序", result.stdout)
        self.assertFalse(any(line.startswith("curl") for line in self.log_lines()))
        self.assertFalse(any(line.startswith("mktemp") for line in self.log_lines()))
        self.assertEqual(self.marker(installed), "old")

    def test_staging_failure_preserves_old_app_and_service(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_CP_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("暂存新版本失败", result.stdout)
        self.assertFalse(any("bootout" in line for line in self.log_lines()))
        self.assertFalse(any(line.startswith("pkill") for line in self.log_lines()))
        self.assertTrue(self.state.exists())

    def test_staging_mktemp_failure_preserves_old_app_and_reports(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_MKTEMP_STAGE_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("暂存目录", result.stdout)
        self.assertFalse(any("bootout" in line for line in self.log_lines()))
        self.assertTrue(self.state.exists())

    def test_unzip_failure_reports_and_preserves_old_app(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_UNZIP_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("解压失败", result.stdout)
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_signature_verify_failure_aborts_before_staging(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_CODESIGN_VERIFY_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("签名校验未通过", result.stdout)
        self.assertFalse(any(line.startswith("mv ") for line in self.log_lines()))
        self.assertTrue(self.state.exists())

    def test_new_app_self_test_failure_aborts_before_staging(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_SELF_TEST_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("离线自检未通过", result.stdout)
        self.assertFalse(any(line.startswith("mv ") for line in self.log_lines()))
        self.assertTrue(self.state.exists())

    def test_stuck_self_test_cannot_hold_update_open_after_timeout(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_STUCK_TEST=sys.executable)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("自检超时", result.stdout)
        self.assertNotIn("late completion", self.log_lines())
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any(line.startswith(("mv ", "launchctl bootout")) for line in self.log_lines()))

    def test_backup_cleanup_failure_keeps_verified_new_app(self):
        installed = self.prepare_update()
        # Simulate a backup which cannot be removed. Keep temporary directories
        # inside the test fixture and let TemporaryDirectory handle cleanup.
        self._mock("rm", r'''
case "$2" in
    */old/"$MOCK_APP_NAME") exit 59 ;;
    "$MOCK_STATE") exec "$REAL_MV" "$2" "$2.stopped" ;;
esac
exit 0
''')
        result = self.run_update(TMPDIR=str(self.base))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("备份保留", result.stdout)
        self.assertEqual(self.marker(installed), "new")
        self.assertTrue(self.state.exists())
        self.assertEqual(sum(s.startswith("launchctl bootout") for s in self.log_lines()), 1)

    def test_bootstrap_failure_rolls_back_and_reports(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_BOOTSTRAP_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("LaunchAgent 加载失败", result.stdout)
        self.assertTrue(self.state.exists(), "恢复了旧包，但菜单栏应用没有重新启动")
        self.assertEqual(self.log_lines().count(f"open -n {installed}"), 1)
        self.assertEqual(sum(s.startswith("launchctl bootout") for s in self.log_lines()), 1)
        self.assertTrue((self.home / "Library" / "LaunchAgents" / f"{LABEL}.plist").exists())

    def test_job_changed_while_staging_is_not_unloaded(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_JOB_CHANGED_DURING_STAGE="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertTrue(self.state.exists())
        self.assertFalse(any(s.startswith(("launchctl bootout", "mv ")) for s in self.log_lines()))

    def test_job_appearing_while_staging_is_not_replaced(self):
        installed = self.prepare_update()
        self.state.unlink()
        result = self.run_update(MOCK_AGENT_ACTIVE="0", MOCK_JOB_CHANGED_DURING_STAGE="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any(s.startswith(("launchctl bootout", "launchctl bootstrap", "mv ")) for s in self.log_lines()))

    def test_changed_login_target_aborts_before_stopping(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_PLIST_CHANGED_DURING_STAGE="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any(s.startswith(("launchctl bootout", "mv ")) for s in self.log_lines()))

    def test_installed_version_is_rechecked_after_staging(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_VERSION_CHANGED_DURING_STAGE="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any(s.startswith(("launchctl bootout", "mv ")) for s in self.log_lines()))

    def test_bootstrap_conflict_preserves_other_job_on_rollback(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_FOREIGN_JOB="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertEqual(sum(s.startswith("launchctl bootout") for s in self.log_lines()), 1)
        self.assertEqual(sum(s.startswith("launchctl bootstrap") for s in self.log_lines()), 1)
        self.assertFalse(any(s.startswith("open ") for s in self.log_lines()))
        self.assertEqual(Path(str(self.state) + ".job").read_text().strip(), "/other/CodexUsage")

    def test_swap_failure_restores_old_app_and_restarts(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_MV_SWAP_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("移入安装位置失败", result.stdout)
        self.assertTrue(self.state.exists())
        self.assertTrue(any("bootstrap" in line for line in self.log_lines()))

    def test_permission_failure_preserves_original_and_reports_cause(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_MV_BACKUP_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertTrue(self.state.exists())
        self.assertIn("无法移动当前应用", result.stdout)
        self.assertIn("Operation not permitted", result.stdout)
        self.assertFalse(any("/new/" in line for line in self.log_lines() if line.startswith("mv ")))

    def test_app_update_wrapper_survives_parent_exit_and_keeps_failure_log(self):
        source = (ROOT / "Sources/AppUpdates.swift").read_text()
        wrapper = re.search(r'let wrapperText = """\n(.*?)\n\s*"""', source, re.S).group(1)
        runner = self.base / "run.sh"
        runner.write_text(textwrap.dedent(wrapper))
        update = self.base / "update.sh"
        update.write_text('#!/bin/bash\n/bin/sleep 0.2\nprintf "%s|%s\\n" "$1" "$2"\nexit 7\n')
        parent = self.base / "parent.py"
        parent.write_text('import subprocess, sys\nsubprocess.Popen(["/usr/bin/nohup", "/bin/bash", *sys.argv[1:]], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)\n')
        subprocess.run([os.sys.executable, str(parent), str(runner), str(self.base), "v2.0.0", "/Applications/An App.app"], check=True)
        deadline = time.monotonic() + 5
        while not (self.base / "result").exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertEqual((self.base / "result").read_text(), "7")
        self.assertEqual((self.base / "log").read_text(), "v2.0.0|/Applications/An App.app\n")
        self.assertNotIn("launchctl", wrapper)

    def test_update_failure_dialog_only_after_install_phase_marker(self):
        source = (ROOT / "Sources/AppUpdates.swift").read_text()
        wrapper = re.search(r'let wrapperText = """\n(.*?)\n\s*"""', source, re.S).group(1)
        # Replace the absolute path before running. The mock only records a delivery.
        self.assertEqual(wrapper.count("/usr/bin/osascript"), 1)
        runner = self.base / "run.sh"
        runner.write_text(textwrap.dedent(wrapper).replace("/usr/bin/osascript", '"$1/notify"'))
        (self.base / "notify").write_text('#!/bin/bash\necho dialog >> "$MOCK_LOG"\n')
        (self.base / "notify").chmod(0o755)
        (self.base / "update.sh").write_text('echo "$1"\necho "!! 模拟失败"\nexit 7\n')
        for line, count in [("下载重试 4/5", 0), ("日志中包含 ==> 4/5 字样", 0),
                            ("==> 4/5 停止旧版", 1), ("==> 5/5 启动新版", 1)]:
            with self.subTest(line=line):
                self.log.write_text("")
                result = subprocess.run(["/bin/bash", str(runner), str(self.base), line, "fixture"],
                                        env=self.env, capture_output=True, timeout=5)
                self.assertEqual(result.returncode, 7)
                self.assertEqual(self.log_lines().count("dialog"), count)

    def test_unhealthy_new_app_rolls_back_and_restarts_old_app(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_UNHEALTHY_ONCE="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertTrue(self.state.exists())
        bootstraps = [line for line in self.log_lines() if "bootstrap" in line]
        self.assertEqual(len(bootstraps), 2)

    def test_bootout_failure_does_not_replace_old_app(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_BOOTOUT_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any(line.startswith("mv ") for line in self.log_lines()))

    def test_wrong_payload_version_is_rejected(self):
        installed = self.prepare_update()
        with (self.base / "payload" / APP_NAME / "Contents" / "Info.plist").open("rb") as f:
            info = plistlib.load(f)
        info["CUBuildVersion"] = "v3.0.0"
        with (self.base / "payload" / APP_NAME / "Contents" / "Info.plist").open("wb") as f:
            plistlib.dump(info, f)
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_wrong_bundle_identifier_is_rejected(self):
        installed = self.prepare_update()
        info_path = self.base / "payload" / APP_NAME / "Contents" / "Info.plist"
        with info_path.open("rb") as f: info = plistlib.load(f)
        info["CFBundleIdentifier"] = "other.app"
        with info_path.open("wb") as f: plistlib.dump(info, f)
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_wrong_bundle_executable_is_rejected(self):
        installed = self.prepare_update()
        info_path = self.base / "payload" / APP_NAME / "Contents" / "Info.plist"
        info = plistlib.loads(info_path.read_bytes())
        info["CFBundleExecutable"] = "DifferentApp"
        info_path.write_bytes(plistlib.dumps(info))
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any(s.startswith(("self-test", "launchctl bootout", "mv ")) for s in self.log_lines()))

    def test_downgrade_and_other_copy_are_rejected(self):
        installed = self.prepare_update()
        info_path = installed / "Contents" / "Info.plist"
        with info_path.open("rb") as f: info = plistlib.load(f)
        info["CUBuildVersion"] = "v3.0.0"
        with info_path.open("wb") as f: plistlib.dump(info, f)
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        info["CUBuildVersion"] = "v1.0.0"
        with info_path.open("wb") as f: plistlib.dump(info, f)
        result = self.run_update(MOCK_OTHER_COPY="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_agent_pointing_elsewhere_is_rejected(self):
        installed = self.prepare_update()
        plist = self.home / "Library" / "LaunchAgents" / f"{LABEL}.plist"
        with plist.open("wb") as f: plistlib.dump({"ProgramArguments": ["/other/CodexUsage"]}, f)
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_target_release_cannot_point_to_other_tag_assets(self):
        installed = self.prepare_update()
        zip_url = f"https://github.com/{REPO}/releases/download/v3.0.0/{EXECUTABLE}.zip"
        releases = [{"tag_name": "v2.0.0", "draft": False, "prerelease": False, "assets": [
            {"name": f"{EXECUTABLE}.zip", "browser_download_url": zip_url},
            {"name": f"{EXECUTABLE}.zip.sha256", "browser_download_url": zip_url + ".sha256"}]}]
        result = self.run_update(MOCK_RELEASES_JSON=json.dumps(releases))
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_loaded_agent_mismatch_rejected_even_when_plist_matches(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_LOADED_BINARY="/other/CodexUsage")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("已加载的 LaunchAgent", result.stdout)
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_loaded_agent_with_missing_plist_preserves_disabled_preference(self):
        installed = self.prepare_update()
        plist = self.home / "Library" / "LaunchAgents" / f"{LABEL}.plist"
        plist.unlink()
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        self.assertFalse(plist.exists())
        self.assertTrue(any("bootout" in line for line in self.log_lines()))
        self.assertFalse(any("bootstrap" in line for line in self.log_lines()))
        self.assertTrue(any(line.startswith("open ") for line in self.log_lines()))

    def test_unloaded_enabled_agent_starts_after_update(self):
        installed = self.prepare_update()
        self.state.unlink()  # no process is running before this unloaded-agent case
        result = self.run_update(MOCK_AGENT_ACTIVE="0")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertTrue(any("bootstrap" in line for line in self.log_lines()))
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_disabled_agent_remains_disabled_on_rollback(self):
        installed = self.prepare_update()
        plist = self.home / "Library" / "LaunchAgents" / f"{LABEL}.plist"
        plist.unlink()
        result = self.run_update(MOCK_UNHEALTHY_ONCE="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(plist.exists())
        self.assertFalse(any("bootstrap" in line for line in self.log_lines()))

    def test_zip_download_failure_aborts_before_staging(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_CURL_ZIP_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("发布包下载失败", result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any("/new/" in line for line in self.log_lines()))
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_same_version_is_rejected(self):
        installed = self.prepare_update()
        payload = self.make_app(self.base / "payload-same", "v1.0.0", "new")
        zip_url = f"https://github.com/{REPO}/releases/download/v1.0.0/{EXECUTABLE}.zip"
        releases = [{"tag_name": "v1.0.0", "draft": False, "prerelease": False, "assets": [
            {"name": f"{EXECUTABLE}.zip", "browser_download_url": zip_url},
            {"name": f"{EXECUTABLE}.zip.sha256", "browser_download_url": zip_url + ".sha256"}]}]
        self.env.update({"MOCK_PAYLOAD": str(payload)})
        result = self.run_update(installed=installed, target="v1.0.0",
                                 MOCK_RELEASES_JSON=json.dumps(releases))
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("目标版本必须高于当前应用", result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_git_push_failure_cleans_local_tag(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_GIT_PUSH_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        lines = self.log_lines()
        self.assertFalse(any(line.startswith(("gh release create", "gh release upload")) for line in lines))
        self.assertTrue(any("tag -d v9.9.9" in line for line in lines), lines)

    def prepare_release(self):
        project = self.base / "release-project"
        (project / "scripts").mkdir(parents=True)
        (project / "release-notes").mkdir()
        (project / "release-notes" / "v9.9.9.md").write_text("版本说明\n")
        shutil.copy2(RELEASE, project / "scripts" / "release.sh")
        shutil.copy2(UPDATE, project / "scripts" / "update.sh")
        # release.sh 会对应用源码中的身份常量做交叉校验，沙箱项目须包含同一份源码
        shutil.copy2(ROOT / "CodexUsage.swift", project / "CodexUsage.swift")
        (project / "Sources").mkdir()
        for name in ("AppUpdates.swift", "AppDelegate.swift"):
            shutil.copy2(ROOT / "Sources" / name, project / "Sources" / name)
        template = self.make_app(self.base / "release-template", "v9.9.9", "release")
        build = project / "build.sh"
        build.write_text(f'''#!/bin/bash
echo "build" >> "$MOCK_LOG"
"$REAL_CP" -R "{template}" "{project / APP_NAME}"
''')
        build.chmod(0o755)
        return project

    def run_release(self, project, **overrides):
        env = self.env.copy()
        env.update(overrides)
        return subprocess.run(
            ["bash", str(project / "scripts" / "release.sh"), "v9.9.9"],
            cwd=project, env=env, text=True,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False,
        )

    def test_release_tests_and_assets_precede_remote_push(self):
        project = self.prepare_release()
        result = self.run_release(project)
        self.assertEqual(result.returncode, 0, result.stdout)
        lines = self.log_lines()
        push = next(i for i, line in enumerate(lines) if line.startswith("git push"))
        self.assertLess(lines.index("build"), push)
        self.assertLess(lines.index("self-test"), push)
        self.assertLess(next(i for i, line in enumerate(lines) if line.startswith("codesign --verify")), push)
        self.assertLess(next(i for i, line in enumerate(lines) if line.startswith("unzip -t")), push)
        gh_line = next(line for line in lines if line.startswith("gh release create"))
        self.assertIn(f"{EXECUTABLE}.zip.sha256", gh_line)
        self.assertIn("--notes-file", gh_line)

    def test_missing_notes_block_release_before_tag(self):
        project = self.prepare_release()
        (project / "release-notes" / "v9.9.9.md").unlink()
        result = self.run_release(project)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any("git tag" in line or "git push" in line for line in self.log_lines()))

    def test_mismatched_existing_notes_block_release(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_RELEASE_EXISTS="1", MOCK_RELEASE_BODY="不一致")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any("git tag" in line or "git push" in line for line in self.log_lines()))

    @staticmethod
    def release_metadata(names, draft=False, digest=None):
        return json.dumps({
            "body": "版本说明", "isDraft": draft, "isPrerelease": False, "tagName": "v9.9.9",
            "assets": [{"name": EXECUTABLE + suffix, "size": 1, "state": "uploaded",
                        "digest": digest} for suffix in names],
        })

    def test_complete_published_release_is_noop(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_RELEASE_EXISTS="1", MOCK_RELEASE_DATA=self.release_metadata(
            [".dmg", ".zip", ".zip.sha256"]))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertFalse(any(s.startswith(("build", "git push", "gh release create", "gh release upload"))
                             for s in self.log_lines()))

    def test_partial_published_release_is_not_modified(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_RELEASE_EXISTS="1", MOCK_RELEASE_DATA=self.release_metadata([".zip"]))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("公开 Release 缺少附件", result.stdout)
        self.assertFalse(any(s.startswith(("build", "git push", "gh release upload")) for s in self.log_lines()))

    def test_missing_assets_only_for_matching_draft(self):
        project = self.prepare_release()
        # The fixture's ditto makes an empty zip; use the actual shasum sidecar bytes.
        checksum = hashlib.sha256(b"").hexdigest() + "  " + EXECUTABLE + ".zip\n"
        digest = "sha256:" + hashlib.sha256(checksum.encode()).hexdigest()
        result = self.run_release(project, MOCK_RELEASE_EXISTS="1",
                                  MOCK_RELEASE_DATA=self.release_metadata([".zip.sha256"], True, digest))
        self.assertEqual(result.returncode, 0, result.stdout)
        upload = next(s for s in self.log_lines() if s.startswith("gh release upload"))
        self.assertIn(EXECUTABLE + ".dmg", upload)
        self.assertIn(EXECUTABLE + ".zip", upload)
        self.assertNotIn(".sha256", upload)
        self.assertNotIn("--clobber", upload)
        self.assertIn("未发布", result.stdout)

    def test_unverifiable_draft_assets_block_upload(self):
        project = self.prepare_release()
        for digest in (None, "sha256:" + "0" * 64):
            with self.subTest(digest=digest):
                result = self.run_release(project, MOCK_RELEASE_EXISTS="1",
                                          MOCK_RELEASE_DATA=self.release_metadata([".zip.sha256"], True, digest))
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertFalse(any(s.startswith(("gh release upload", "git push")) for s in self.log_lines()))

    def test_release_lookup_error_is_not_absence(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_RELEASE_ERROR="HTTP 503")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any(s.startswith(("build", "git push", "gh release create")) for s in self.log_lines()))

    def test_untracked_input_blocks_build(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_DIRTY="?? Sources/LocalScratch.swift")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("干净检出", result.stdout)
        self.assertNotIn("build", self.log_lines())

    def test_ignored_swift_input_blocks_build(self):
        project = self.prepare_release()
        # A local ignore rule may hide a compiler input from git status.
        env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
        for args in (["init", "-q"], ["add", "."], ["-c", "user.name=fixture", "-c", "user.email=q@example.invalid",
                                                       "-c", "core.hooksPath=/dev/null", "commit", "-qm", "fixture"]):
            subprocess.run(["/usr/bin/git", *args], cwd=project, env=env, check=True)
        (project / ".git/info/exclude").write_text("LocalScratch.swift\n")
        src = project / "Sources" / "LocalScratch.swift"
        src.parent.mkdir(exist_ok=True)
        src.write_text("enum LocalScratch {}\n")
        result = self.run_release(project, MOCK_REAL_INPUTS="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("干净检出", result.stdout)
        self.assertNotIn("build", self.log_lines())

    def test_self_test_failure_blocks_push_release_and_cleans_local_tag(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_SELF_TEST_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        lines = self.log_lines()
        self.assertFalse(any(line.startswith("git push") for line in lines))
        self.assertFalse(any(line.startswith("gh release create") for line in lines))
        self.assertTrue(any("tag -d v9.9.9" in line for line in lines), lines)

    def test_wrong_origin_is_rejected_before_tagging(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_ORIGIN_REPO="someone/other-repository")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertFalse(any(line.startswith("git tag") for line in self.log_lines()))
        self.assertFalse(any(line.startswith("git push") for line in self.log_lines()))

    def test_wrong_updater_label_is_rejected_before_tagging(self):
        project = self.prepare_release()
        updater = project / "scripts" / "update.sh"
        updater.write_text(updater.read_text().replace(f'LABEL="{LABEL}"', 'LABEL="com.local.wrong"'))
        result = self.run_release(project)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertFalse(any(line.startswith("git tag") for line in self.log_lines()))
        self.assertFalse(any(line.startswith("git push") for line in self.log_lines()))

    def test_release_checks_actual_swift_definitions_before_tagging(self):
        project = self.prepare_release()
        # 入口仍保留旧值时也必须拒绝真实定义的漂移。
        (project / "CodexUsage.swift").write_text(
            f'// https://api.github.com/repos/{REPO}/releases\n// launchAgentLabel = "{LABEL}"\n')
        for name, value in (("AppUpdates.swift", REPO), ("AppDelegate.swift", LABEL)):
            source = project / "Sources" / name
            original = source.read_text()
            with self.subTest(name=name):
                source.write_text(original.replace(value, value + ".other"))
                result = self.run_release(project)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn(name, result.stdout)
                self.assertFalse(any(line.startswith(("git tag", "git push", "build")) for line in self.log_lines()))
            source.write_text(original)

    def test_menu_bar_appearance_never_hides_status_item(self):
        source = "\n".join((ROOT / "Sources" / name).read_text() for name in ("MenuBar.swift", "AppDelegate.swift"))
        self.assertNotIn("statusItem.isVisible = false", source)
        self.assertNotIn("lastBarNudge", source)
        self.assertIn("img.cacheMode = .never", source)
        render_bar = source.split("private func renderBar() {", 1)[1].split("\n    }", 1)[0]
        render_bar_image = source.split("private func renderBarImage(lines:", 1)[1].split("\n    }", 1)[0]
        self.assertNotIn("appearance:", render_bar)
        self.assertNotIn("appearance:", render_bar_image)

    def _build_fixture(self):
        self._mock("lipo", r'''
echo "lipo $*" >> "$MOCK_LOG"
while [ "$#" -gt 0 ]; do
    if [ "$1" = "-output" ]; then shift; : > "$1"; exit 0; fi
    shift
done
exit 2
''')
        project = self.base / "build-project"
        (project / "scripts").mkdir(parents=True)
        (project / "vendor").mkdir(parents=True)
        shutil.copy2(BUILD, project / "build.sh")
        shutil.copy2(ROOT / "Info.plist", project / "Info.plist")
        shutil.copy2(ROOT / "AppIcon.icns", project / "AppIcon.icns")
        (project / "Resources").mkdir()
        shutil.copy2(ROOT / "Resources/QuotaMark.png", project / "Resources/QuotaMark.png")
        shutil.copy2(UPDATE, project / "scripts" / "update.sh")
        shutil.copy2(ROOT / "vendor" / "zstd_bridge.h", project / "vendor" / "zstd_bridge.h")
        (project / "vendor" / "zstd_bridge.c").write_text("int codex_zstd_stub(void) { return 0; }\n")
        (project / f"{EXECUTABLE}.swift").write_text("// swiftc is mocked\n")
        (project / "Sources").mkdir()
        for name in ("AppUpdates.swift", "AppDelegate.swift"):
            (project / "Sources" / name).write_text("// swiftc is mocked\n")
        return project

    def test_ember_build_keeps_bundles_separate(self):
        project = self._build_fixture()
        for flags in [[], ["--ember-preview"]]:
            result = subprocess.run(["bash", str(project / "build.sh"), *flags], cwd=project, env=self.env,
                                    text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False)
            self.assertEqual(result.returncode, 0, result.stdout)
        ordinary = project / APP_NAME / "Contents"
        preview = project / "CodexUsage-Ember.app" / "Contents"
        for bundle, suffix in [(ordinary, ""), (preview, ".ember-preview")]:
            info = plistlib.loads((bundle / "Info.plist").read_bytes())
            self.assertEqual(info["CFBundleIdentifier"], "com.local.codex-usage" + suffix)
            self.assertEqual((bundle / "Resources/QuotaMark.png").read_bytes(),
                             (ROOT / "Resources/QuotaMark.png").read_bytes())
            self.assertEqual((bundle / "Resources/update.sh").exists(), bundle == ordinary)
        compiles = [line for line in self.log_lines() if line.startswith("swiftc ")]
        self.assertEqual(["-D EMBER_PREVIEW" in line for line in compiles], [False, False, True, True])
        for line in compiles:
            for flag in ("-strict-concurrency=complete", "-warn-concurrency", "/main.swift",
                         "/Sources/AppDelegate.swift", "/Sources/AppUpdates.swift"):
                self.assertIn(flag, line)

    def test_ci_rejects_compiler_warnings_on_both_architectures(self):
        project = self._build_fixture()
        result = subprocess.run(["bash", str(project / "build.sh")], cwd=project,
                                env={**self.env, "CODEX_USAGE_WARNINGS_AS_ERRORS": "1"}, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False)
        self.assertEqual(result.returncode, 0, result.stdout)
        compiles = [line for line in self.log_lines() if line.startswith("swiftc ")]
        self.assertEqual(len(compiles), 2)
        for arch, line in zip(("arm64", "x86_64"), compiles):
            self.assertIn(f"-target {arch}-apple-macos13.0", line)
            self.assertIn("-warnings-as-errors", line)

    def test_codesign_failure_blocks_build(self):
        project = self._build_fixture()
        result = subprocess.run(
            ["bash", str(project / "build.sh")], cwd=project,
            env={**self.env, "MOCK_CODESIGN_FAIL": "1"}, text=True,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False,
        )
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertNotIn("== 完成:", result.stdout)
        self.assertTrue(any(line.startswith("lipo ") for line in self.log_lines()))
        self.assertTrue(any("--sign" in line for line in self.log_lines()))


if __name__ == "__main__":
    unittest.main()
