#!/usr/bin/env python3
"""Regression tests for smoothiso/firstboot.sh and installer firstboot wiring."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
FIRSTBOOT = REPO / "firstboot.sh"
INSTALLER = REPO / "installer.sh"


class FirstbootRunOnceTest(unittest.TestCase):
    def _make_root(self, root: Path):
        for rel in (
            "usr/local/lib/smoothiso",
            "etc/ssh",
            "etc/systemd/system/multi-user.target.wants",
            "run",
            "bin",
        ):
            (root / rel).mkdir(parents=True, exist_ok=True)
        (root / "etc/ssh/sshd_config").write_text("# test sshd_config\n")

        for cmd in ("dpkg", "update-ca-certificates", "ssh-keygen"):
            p = root / "bin" / cmd
            p.write_text("#!/bin/sh\nexit 0\n")
            p.chmod(0o700)

        systemctl = root / "bin/systemctl"
        systemctl.write_text(
            '#!/bin/sh\nprintf "%s\\n" "$*" >> "$TEST_ROOT/systemctl.log"\nexit 0\n'
        )
        systemctl.chmod(0o700)

        sync_bin = root / "bin/sync"
        sync_bin.write_text(
            '#!/bin/sh\nprintf "%s\\n" "$*" >> "$TEST_ROOT/sync.log"\nexit 0\n'
        )
        sync_bin.chmod(0o700)

    def _run_firstboot(self, root: Path, extra_env=None, check=True):
        env = dict(
            os.environ,
            TEST_ROOT=str(root),
            SMOOTHISO_ROOT=str(root),
            PATH=str(root / "bin") + ":" + os.environ["PATH"],
        )
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            ["bash", str(FIRSTBOOT)],
            env=env,
            check=check,
            capture_output=True,
            text=True,
        )

    def test_runs_once_syncs_marker_and_disables_unit(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_root(root)
            data_dir = root / "var/lib/routerd"
            (root / "usr/local/lib/smoothiso/config.sh").write_text(
                f"PRODUCT_ID='smoothrouter'\nDATA_DIR='{data_dir}'\n"
            )
            ext_log = root / "ext.log"
            (root / "usr/local/lib/smoothiso/firstboot-ext.sh").write_text(
                f'echo ran >> "{ext_log}"\n'
            )

            self._run_firstboot(root)
            self._run_firstboot(root)

            self.assertEqual(ext_log.read_text().splitlines(), ["ran"])
            marker = data_dir / ".firstboot-done"
            self.assertTrue(marker.exists())
            self.assertIn("disable smoothrouter-firstboot.service", (root / "systemctl.log").read_text())
            self.assertIn(str(marker), (root / "sync.log").read_text())

    def test_partial_config_does_not_fall_back_to_linux_data_dir(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_root(root)
            # config.sh sets PRODUCT_ID but omits DATA_DIR.
            (root / "usr/local/lib/smoothiso/config.sh").write_text(
                "PRODUCT_ID='smoothrouter'\n"
            )

            self._run_firstboot(root)

            self.assertTrue((root / "var/lib/smoothrouter/.firstboot-done").exists())
            self.assertFalse((root / "var/lib/linux/.firstboot-done").exists())

    def test_unit_marker_env_wins_when_config_missing(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_root(root)
            data_dir = root / "var/lib/tierd"
            marker = data_dir / ".firstboot-done"

            self._run_firstboot(
                root,
                extra_env={
                    "PRODUCT_ID": "smoothnas",
                    "DATA_DIR": str(data_dir),
                    "SMOOTHISO_FIRSTBOOT_MARKER": str(marker),
                },
            )

            self.assertTrue(marker.exists())
            self.assertIn("disable smoothnas-firstboot.service", (root / "systemctl.log").read_text())

    def test_migrates_legacy_linux_marker_without_rerunning_extension(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_root(root)
            data_dir = root / "var/lib/routerd"
            (root / "usr/local/lib/smoothiso/config.sh").write_text(
                f"PRODUCT_ID='smoothrouter'\nDATA_DIR='{data_dir}'\n"
            )
            legacy = root / "var/lib/linux/.firstboot-done"
            legacy.parent.mkdir(parents=True, exist_ok=True)
            legacy.touch()
            ext_log = root / "ext.log"
            (root / "usr/local/lib/smoothiso/firstboot-ext.sh").write_text(
                f'echo ran >> "{ext_log}"\n'
            )

            self._run_firstboot(root)

            self.assertFalse(ext_log.exists())
            self.assertTrue((data_dir / ".firstboot-done").exists())
            self.assertIn("disable smoothrouter-firstboot.service", (root / "systemctl.log").read_text())

    def test_smoothiso_once_prevents_replaying_completed_step_after_crash(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_root(root)
            data_dir = root / "var/lib/routerd"
            (root / "usr/local/lib/smoothiso/config.sh").write_text(
                f"PRODUCT_ID='smoothrouter'\nDATA_DIR='{data_dir}'\n"
            )
            cred_log = root / "cred.log"
            fail_flag = root / "fail-late"
            fail_flag.touch()
            (root / "usr/local/lib/smoothiso/firstboot-ext.sh").write_text(
                f'''provision_creds() {{
    echo provisioned >> "{cred_log}"
}}
smoothiso_once credentials provision_creds
if [ -f "{fail_flag}" ]; then
    exit 1
fi
'''
            )

            first = self._run_firstboot(root, check=False)
            self.assertNotEqual(first.returncode, 0)
            self.assertFalse((data_dir / ".firstboot-done").exists())
            self.assertEqual(cred_log.read_text().splitlines(), ["provisioned"])

            # Simulate next boot after the transient late failure is resolved.
            fail_flag.unlink()
            self._run_firstboot(root, check=True)
            self.assertTrue((data_dir / ".firstboot-done").exists())
            self.assertEqual(cred_log.read_text().splitlines(), ["provisioned"])

    def test_installer_pins_firstboot_unit_marker_environment(self):
        text = INSTALLER.read_text()
        self.assertIn('ConditionPathExists=!${DATA_DIR}/.firstboot-done', text)
        self.assertIn('Environment="PRODUCT_ID=${PRODUCT_ID}"', text)
        self.assertIn('Environment="DATA_DIR=${DATA_DIR}"', text)
        self.assertIn('Environment="SMOOTHISO_FIRSTBOOT_MARKER=${DATA_DIR}/.firstboot-done"', text)


if __name__ == "__main__":
    unittest.main()
