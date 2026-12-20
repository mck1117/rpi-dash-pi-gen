#!/usr/bin/python3
"""Tests for dash-update, against files standing in for the partitions. No root needed:

    python3 stage2-dash-hw/11-update/test/test_dash_update.py
"""

import contextlib
import gzip
import hashlib
import importlib.machinery
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest
from unittest import mock

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../files/dash-update")
sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader("dash_update", SCRIPT)
spec = importlib.util.spec_from_loader("dash_update", loader)
du = importlib.util.module_from_spec(spec)
loader.exec_module(du)

CMDLINE = "root=PARTLABEL=dash-root-a rootfstype=ext4 ro dash.data=PARTLABEL=dash-data quiet resize modules-load=x\n"
PARTITION_SIZE = 9 * 1024 * 1024


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def make_update(boot, root, *, manifest=None, order=("boot", "root"), **overrides):
    if manifest is None:
        manifest = {
            "format": 1,
            "compatible": "cm5-dash",
            "version": "new-build",
            "images": {
                "boot": {"size": len(boot), "sha256": sha256(boot)},
                "root": {"size": len(root), "sha256": sha256(root)},
            },
            **overrides,
        }
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        members = [("manifest.json", json.dumps(manifest).encode())]
        members += [(f"{n}.img.gz", gzip.compress({"boot": boot, "root": root}[n], 1)) for n in order]
        for name, data in members:
            info = tarfile.TarInfo(name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
    return out.getvalue()


class DashUpdateTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir)
        self.parts = os.path.join(self.dir, "parts")
        os.mkdir(self.parts)
        for name in ("boot-a", "boot-b", "root-a", "root-b"):
            with open(os.path.join(self.parts, f"dash-{name}"), "wb") as f:
                f.write(name.encode() * 10)
                f.truncate(PARTITION_SIZE)
        # What's on the FAT partitions when "mounted": a directory each
        for name in ("autoboot", "boot-b", "boot-a"):
            os.mkdir(self.fs(name))
        self.write(self.fs("autoboot") + "/autoboot.txt", du.autoboot_text("a"))
        self.write(self.fs("boot-b") + "/cmdline.txt", CMDLINE)
        self.write(self.fs("boot-a") + "/cmdline.txt", CMDLINE)
        self.write(self.dir + "/build-id", "old-build\n")

        patches = {
            "PARTITIONS": self.parts,
            "CMDLINE": self.dir + "/cmdline",
            "BUILD_ID": self.dir + "/build-id",
            "STATE": self.dir + "/data/update/state.json",
            "LOCK": self.dir + "/lock",
            "mounted": self.fake_mounted,
            "log": lambda message: None,
            "reboot": mock.Mock(),
        }
        for name, value in patches.items():
            patch = mock.patch.object(du, name, value)
            patch.start()
            self.addCleanup(patch.stop)
        self.boot_slot("a")

        self.boot = os.urandom(1024 * 1024) + bytes(3 * 1024 * 1024)
        self.root = os.urandom(5 * 1024 * 1024) + bytes(4 * 1024 * 1024)

    def fs(self, name):
        return os.path.join(self.dir, f"fs-dash-{name}")

    @contextlib.contextmanager
    def fake_mounted(self, dev, mode):
        yield os.path.join(self.dir, "fs-" + os.path.basename(dev))

    def write(self, path, text):
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)

    def read(self, path, size=-1):
        with open(path, "rb") as f:
            return f.read(size)

    def boot_slot(self, slot):
        self.write(self.dir + "/cmdline", f"console=x root=PARTLABEL=dash-root-{slot} ro\n")

    def part(self, name, size=-1):
        return self.read(os.path.join(self.parts, f"dash-{name}"), size)

    def state(self):
        return du.read_state().get("state")

    def install(self, data):
        du.install(io.BytesIO(data))

    def assertFails(self, data, pattern):
        with self.assertRaisesRegex(du.UpdateError, pattern):
            self.install(data)

    # --- Installing

    def test_installs_to_the_other_slot_only(self):
        running = self.part("boot-a"), self.part("root-a")
        self.install(make_update(self.boot, self.root))

        self.assertEqual(self.part("boot-b", len(self.boot)), self.boot)
        self.assertEqual(self.part("root-b", len(self.root)), self.root)
        self.assertEqual((self.part("boot-a"), self.part("root-a")), running)
        self.assertEqual(du.committed_slot(), "a")

        cmdline = self.read(self.fs("boot-b") + "/cmdline.txt").decode()
        self.assertEqual(cmdline, CMDLINE.replace("root-a", "root-b").replace(" resize", ""))
        state = du.read_state()
        self.assertEqual((state["state"], state["slot"], state["version"]), ("ready", "b", "new-build"))

    def test_installs_to_a_when_running_b(self):
        self.boot_slot("b")
        du.commit("b")
        self.install(make_update(self.boot, self.root))
        self.assertEqual(self.part("root-a", len(self.root)), self.root)
        self.assertIn("root=PARTLABEL=dash-root-a ", self.read(self.fs("boot-a") + "/cmdline.txt").decode())

    def test_not_an_update_leaves_an_earlier_one_ready(self):
        self.install(make_update(self.boot, self.root))
        for junk in (b"", b"PK\x03\x04" + os.urandom(5000), os.urandom(100000)):
            self.assertFails(junk, "isn't a dash update")
        self.assertFails(make_update(self.boot, self.root, manifest={"format": 1}), "isn't a dash update")
        self.assertFails(make_update(self.boot, self.root, compatible="toaster"), "is for toaster")
        self.assertFails(make_update(self.boot, self.root, format=2), "newer dash")
        self.assertEqual(self.state(), "ready")

    def test_cut_short_anywhere(self):
        data = make_update(self.boot, self.root)
        for keep in (3000, len(data) // 2, len(data) - 20000):
            self.assertFails(data[:keep], "cut short")
            self.assertEqual(self.state(), "failed")
            with self.assertRaises(du.UpdateError):
                du.prepare_restart()
        self.install(data)
        self.assertEqual(self.state(), "ready")

    def test_damaged(self):
        wrong = {"boot": {"size": len(self.boot), "sha256": sha256(self.boot)}, "root": {"size": len(self.root), "sha256": "0" * 64}}
        self.assertFails(make_update(self.boot, self.root, images=wrong), "checksum")
        wrong["root"] = {"size": len(self.root) - 1, "sha256": sha256(self.root)}
        self.assertFails(make_update(self.boot, self.root, images=wrong), "too long")
        wrong["root"] = {"size": PARTITION_SIZE + 1, "sha256": sha256(self.root)}
        self.assertFails(make_update(self.boot, self.root, images=wrong), "too big")
        self.assertFails(make_update(self.boot, self.root, order=("boot",)), "missing")
        self.assertFails(make_update(self.boot, self.root, order=("root", "boot")), "missing")
        self.assertEqual(self.state(), "failed")

    def test_bad_read_back(self):
        real_read = os.read
        with mock.patch.object(du.os, "read", lambda fd, n: b"\0" + real_read(fd, n)[1:]):
            self.assertFails(make_update(self.boot, self.root), "read back")

    def test_not_while_on_trial(self):
        self.boot_slot("b")  # committed is still a
        before = self.part("root-a")
        self.assertFails(make_update(self.boot, self.root), "still being confirmed")
        self.assertEqual(self.part("root-a"), before)

    def test_one_at_a_time(self):
        with du.locked():
            self.assertFails(make_update(self.boot, self.root), "already being installed")

    def test_old_layout(self):
        self.write(self.dir + "/cmdline", "root=PARTUUID=1234-02 ro\n")
        self.assertFails(make_update(self.boot, self.root), "two-slot layout")

    # --- Restarting and confirming

    def trial(self):
        self.install(make_update(self.boot, self.root))
        du.prepare_restart()
        self.assertEqual(self.state(), "trial")

    def test_nothing_to_restart_into(self):
        with self.assertRaisesRegex(du.UpdateError, "no installed update"):
            du.prepare_restart()

    def test_healthy_trial_is_committed(self):
        self.trial()
        self.boot_slot("b")
        with mock.patch.object(du, "watch_health", return_value=None):
            du.confirm()
        self.assertEqual((self.state(), du.committed_slot()), ("confirmed", "b"))
        du.reboot.assert_not_called()

    def test_unhealthy_trial_goes_back(self):
        self.trial()
        self.boot_slot("b")
        with mock.patch.object(du, "watch_health", return_value="dash.service didn't stay up"):
            du.confirm()
        self.assertEqual((self.state(), du.committed_slot()), ("reverted", "a"))
        self.assertIn("dash.service", du.read_state()["message"])
        du.reboot.assert_called_once_with()

        # Back on a: nothing more to do, and it can be tried again
        self.boot_slot("a")
        du.confirm()
        self.assertEqual(self.state(), "reverted")
        du.prepare_restart()
        self.assertEqual(self.state(), "trial")

    def test_trial_that_never_came_up(self):
        self.trial()
        du.confirm()  # still on a
        self.assertEqual((self.state(), du.committed_slot()), ("reverted", "a"))
        du.reboot.assert_not_called()

    def test_power_cut_between_commit_and_recording_it(self):
        self.trial()
        du.commit("b")
        self.boot_slot("b")
        with mock.patch.object(du, "watch_health", side_effect=AssertionError):
            du.confirm()
        self.assertEqual(self.state(), "confirmed")
        du.reboot.assert_not_called()

    def test_power_cut_while_installing(self):
        du.write_state("installing", "b", "new-build")
        du.confirm()
        self.assertEqual(self.state(), "failed")

    def test_installed_but_not_restarted_stays_ready(self):
        self.install(make_update(self.boot, self.root))
        du.confirm()  # an ordinary boot
        self.assertEqual(self.state(), "ready")

    def test_commit_keeps_the_length(self):
        self.assertEqual(len(du.autoboot_text("a")), len(du.autoboot_text("b")))
        self.assertLess(len(du.autoboot_text("a")), 512)

    def test_autoboot_matches_the_image_build(self):
        prerun = os.path.join(os.path.dirname(SCRIPT), "../../../export-image/prerun.sh")
        with open(prerun, encoding="utf-8") as f:
            self.assertIn("printf '" + du.autoboot_text("a").replace("\n", "\\n") + "'", f.read())

    # --- Health

    def health(self, unit_run, page=lambda: True):
        """watch_health() in fake time: unit_run(unit, now) is each unit's current run, or None."""
        now = [0.0]
        with (
            mock.patch.object(du.time, "monotonic", lambda: now[0]),
            mock.patch.object(du.time, "sleep", lambda s: now.__setitem__(0, now[0] + s)),
            mock.patch.object(du.os.path, "ismount", return_value=True),
            mock.patch.object(du, "unit_run", lambda unit: unit_run(unit, now[0])),
            mock.patch.object(du, "page_answers", page),
        ):
            return du.watch_health(), now[0]

    def test_health(self):
        problem, took = self.health(lambda unit, now: "1")
        self.assertIsNone(problem)
        self.assertTrue(60 <= took <= 64, took)

        # Slow to start, then fine
        problem, took = self.health(lambda unit, now: "1" if now > 20 else None)
        self.assertIsNone(problem)
        self.assertTrue(80 <= took <= 86, took)

        # One crash at 50 s starts the minute again
        problem, took = self.health(lambda unit, now: str(now > 50))
        self.assertIsNone(problem)
        self.assertTrue(110 <= took <= 116, took)

        dash_down = lambda unit, now: None if unit == "dash.service" else "1"
        self.assertRegex(self.health(dash_down)[0], "^dash.service didn't stay up")
        crash_loop = lambda unit, now: str(now // 10) if unit == "dash.service" else "1"
        self.assertRegex(self.health(crash_loop)[0], "^dash.service kept restarting")
        self.assertRegex(self.health(lambda unit, now: "1", page=lambda: False)[0], "web page")

    # --- Serving

    def serve(self, request):
        """Through a socket, the way systemd runs it and the web server talks to it."""
        import socket

        ours, theirs = socket.socketpair()
        with theirs, mock.patch.object(du.sys, "stdin", theirs.makefile("r")), mock.patch.object(
            du.sys, "stdout", theirs.makefile("w")
        ):

            def send():
                with contextlib.suppress(OSError):
                    ours.sendall(request)
                    ours.shutdown(socket.SHUT_WR)

            sender = threading.Thread(target=send)
            sender.start()
            du.serve()
            du.signal.alarm(0)
            sender.join()
        with ours, ours.makefile("r") as f:
            return json.loads(f.readline())

    def test_serve(self):
        self.assertEqual(self.serve(b"install\n" + make_update(self.boot, self.root)), {"ok": True, "error": None})
        self.assertEqual(self.part("root-b", len(self.root)), self.root)

        self.assertEqual(self.serve(b"restart\n"), {"ok": True, "error": None})
        du.reboot.assert_called_once_with(tryboot=True)

        answer = self.serve(b"install\n" + os.urandom(20 * 1024 * 1024))
        self.assertFalse(answer["ok"])
        self.assertIn("isn't a dash update", answer["error"])
        self.assertFalse(self.serve(b"format c:\n")["ok"])


if __name__ == "__main__":
    unittest.main()
