"""Tests for `aerial`. They run against a fake home folder in a temp directory and the real log lines in
tests/fixtures (unlocks on macOS 27.2, 10 to 13 Dec 2026). Nothing outside the temp folder is touched: with
AERIAL_TEST_HOME set, `aerial` never restarts a process and never calls launchctl.

Run: /usr/bin/python3 -m unittest discover -s tests
"""
import importlib.machinery
import importlib.util
import json
import os
import plistlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOOL = os.path.join(ROOT, "aerial")
FIXTURES = os.path.join(ROOT, "tests", "fixtures")
ASSET = "11111111-2222-3333-4444-555555555555"
APPLE_URL = "https://example.invalid/apple-original.mov"
APPLE_ETAG = '"0000-1"'


def load_tool():
    loader = importlib.machinery.SourceFileLoader("aerial_tool", TOOL)
    spec = importlib.util.spec_from_loader("aerial_tool", loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


def xattr(path, name):
    r = subprocess.run(["/usr/bin/xattr", "-p", name, path], capture_output=True, text=True)
    return r.stdout.rstrip("\n") if r.returncode == 0 else None


def fake_video(path, content, layers=True):
    """A stand-in for a video: only the sample-group boxes matter to `aerial`."""
    body = content.encode() * 2000
    if layers:
        for g in (b"tscl", b"tsas", b"sync"):
            body += b"\x00\x00\x00\x1asgpd\x00\x00\x00\x00" + g + b"\x00" * 10
    with open(path, "wb") as f:
        f.write(body)


class ClassifyRealLog(unittest.TestCase):
    """The unlock checker against what macOS 27.2 logged on a real Mac."""

    def setUp(self):
        os.environ["AERIAL_TEST_LOGS"] = FIXTURES
        self.m = load_tool()

    def tearDown(self):
        del os.environ["AERIAL_TEST_LOGS"]

    def test_unlocks(self):
        ev = self.m.classify(self.m.log_lines("extension", "2026-12-10 00:00:00", "2026-12-13 23:59:59"))
        results = {t: r for t, r, _ in ev}
        # A file without temporal layers: the slow-down fails at unlock.
        self.assertEqual(results["2026-12-10 20:37:25"], "failed")
        self.assertEqual(results["2026-12-11 16:17:03"], "failed")
        # The file from aerial-encode: the video slowed down into the desktop.
        self.assertEqual(results["2026-12-13 08:35:06"], "clean")
        # Unlocks with the displays asleep prove nothing.
        self.assertEqual(results["2026-12-11 06:35:28"], "not playing")
        self.assertEqual(len(ev), 17)  # two displays log each unlock once: counted once
        self.assertEqual(sum(r == "failed" for r in results.values()), 2)

    def test_agent_4099(self):
        hits = self.m.agent_errors("2026-12-13 08:00:00", "2026-12-13 09:00:00")
        self.assertIn("2026-12-13 08:28:49", hits)
        self.assertEqual(self.m.agent_errors("2026-12-12 00:00:00", "2026-12-12 23:59:59"), [])


class SwapGuardRestore(unittest.TestCase):
    """The whole cycle on a copy of the folder layout macOS 27 uses."""

    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="aerial-test-")
        wp = os.path.join(self.home, "Library/Application Support/com.apple.wallpaper")
        os.makedirs(os.path.join(wp, "aerials/videos"))
        os.makedirs(os.path.join(wp, "aerials/thumbnails"))
        os.makedirs(os.path.join(wp, "Store"))
        self.live = os.path.join(wp, "aerials/videos", ASSET + ".mov")
        self.thumb = os.path.join(wp, "aerials/thumbnails", ASSET + ".png")
        self.state = os.path.join(self.home, "Library/Application Support/aerial-wallpaper")
        fake_video(self.live, "apple")
        subprocess.run(["/usr/bin/xattr", "-w", "SourceURL", APPLE_URL, self.live], check=True)
        subprocess.run(["/usr/bin/xattr", "-w", "LastETag", APPLE_ETAG, self.live], check=True)
        with open(self.thumb, "wb") as f:
            f.write(b"apple-thumb")
        self.choose(ASSET)
        self.new = os.path.join(self.home, "mine.mov")
        fake_video(self.new, "mine")
        self.pic = os.path.join(self.home, "mine.png")
        with open(self.pic, "wb") as f:
            f.write(b"my-thumb")
        self.no_logs = self.empty_logs()

    def tearDown(self):
        shutil.rmtree(self.home)
        shutil.rmtree(self.no_logs)

    def choose(self, asset):
        config = plistlib.dumps({"assetID": asset}, fmt=plistlib.FMT_BINARY)
        choice = {"Provider": "com.apple.wallpaper.choice.aerials", "Configuration": config}
        store = {"AllSpacesAndDisplays": {"Type": "linked", "Linked": {"Content": {"Choices": [choice]}}}}
        with open(os.path.join(self.home, "Library/Application Support/com.apple.wallpaper/Store/Index.plist"), "wb") as f:
            plistlib.dump(store, f, fmt=plistlib.FMT_BINARY)

    def run_tool(self, *args, running="WallpaperAerialsExtension,WallpaperAgent", logs=None):
        env = dict(os.environ, AERIAL_TEST_HOME=self.home, AERIAL_TEST_RUNNING=running,
                   AERIAL_TEST_LOGS=logs or self.no_logs)
        r = subprocess.run(["/usr/bin/python3", "-I", TOOL] + list(args), capture_output=True, text=True, env=env)
        return r.returncode, r.stdout + r.stderr

    def empty_logs(self):
        d = tempfile.mkdtemp(prefix="aerial-nologs-", dir=os.path.dirname(self.home))
        os.makedirs(d, exist_ok=True)
        for k in ("extension", "agent"):
            open(os.path.join(d, k + ".log"), "a").close()
        return d

    def tree(self):
        out = {}
        for root, _, files in os.walk(self.home):
            for f in files:
                p = os.path.join(root, f)
                with open(p, "rb") as fh:
                    out[p] = (fh.read(), xattr(p, "SourceURL"), xattr(p, "LastETag"))
        return out

    def content(self, path):
        with open(path, "rb") as f:
            return f.read()

    def test_dry_run_changes_nothing(self):
        before = self.tree()
        code, out = self.run_tool("swap", self.new, "--thumbnail", self.pic, "--dry-run")
        self.assertEqual(code, 0, out)
        self.assertIn("would back up Apple's video", out)
        self.assertIn("would restart", out)
        self.assertEqual(before, self.tree())

    def test_refuses_video_without_temporal_layers(self):
        plain = os.path.join(self.home, "plain.mov")
        fake_video(plain, "plain", layers=False)
        code, out = self.run_tool("swap", plain)
        self.assertEqual(code, 1)
        self.assertIn("no HEVC temporal layers", out)
        self.assertEqual(xattr(self.live, "SourceURL"), APPLE_URL)

    def test_refuses_without_a_chosen_aerial(self):
        self.choose("")
        os.remove(os.path.join(self.home, "Library/Application Support/com.apple.wallpaper/Store/Index.plist"))
        code, out = self.run_tool("swap", self.new)
        self.assertEqual(code, 1)
        self.assertIn("pick exactly one aerial", out)

    def test_full_cycle(self):
        apple_bytes = self.content(self.live)
        code, out = self.run_tool("swap", self.new, "--thumbnail", self.pic)
        self.assertEqual(code, 0, out)
        # Your video is in place and carries Apple's attributes, so macOS takes it as current.
        self.assertEqual(self.content(self.live), self.content(self.new))
        self.assertEqual(xattr(self.live, "SourceURL"), APPLE_URL)
        self.assertEqual(xattr(self.live, "LastETag"), APPLE_ETAG)
        self.assertEqual(self.content(self.thumb), b"my-thumb")
        backup = os.path.join(self.state, ASSET + ".apple.mov")
        self.assertEqual(self.content(backup), apple_bytes)
        self.assertEqual(xattr(backup, "LastETag"), APPLE_ETAG)

        # Swapping again keeps Apple's backup (the live file is ours now).
        code, out = self.run_tool("swap", self.new)
        self.assertEqual(code, 0, out)
        self.assertEqual(self.content(backup), apple_bytes)

        code, out = self.run_tool("guard", "run")
        self.assertIn("all in place", out)

        # macOS purges the video.
        os.remove(self.live)
        code, out = self.run_tool("guard", "run")
        self.assertIn("purged", out)
        self.assertIn("would restart", out)
        self.assertEqual(self.content(self.live), self.content(self.new))
        self.assertEqual(xattr(self.live, "LastETag"), APPLE_ETAG)

        # Apple's catalogue changes and macOS downloads a new original over ours.
        fake_video(self.live, "apple-v2")
        subprocess.run(["/usr/bin/xattr", "-w", "LastETag", '"0000-2"', self.live], check=True)
        with open(self.thumb, "wb") as f:
            f.write(b"apple-thumb")
        code, out = self.run_tool("guard", "run")
        self.assertIn("Apple's video was back", out)
        self.assertIn("tile picture back", out)
        self.assertEqual(self.content(self.live), self.content(self.new))
        self.assertEqual(xattr(self.live, "LastETag"), '"0000-2"')  # the newest attributes
        self.assertEqual(self.content(backup)[:8], b"apple-v2")

        # The extension is not running: restart, then wait 15 minutes before the next one.
        code, out = self.run_tool("guard", "run", running="WallpaperAgent")
        self.assertIn("WallpaperAerialsExtension is not running; restarted", out)
        code, out = self.run_tool("guard", "run", running="WallpaperAgent")
        self.assertIn("waiting", out)

        # Paused, and another tile chosen: the guard leaves everything alone.
        code, out = self.run_tool("guard", "off")
        os.remove(self.live)
        code, out = self.run_tool("guard", "run")
        self.assertIn("paused", out)
        self.assertFalse(os.path.exists(self.live))
        self.run_tool("guard", "on")
        self.choose("00000000-0000-0000-0000-000000000000")
        code, out = self.run_tool("guard", "run")
        self.assertIn("not chosen", out)
        self.assertFalse(os.path.exists(self.live))
        self.choose(ASSET)
        self.run_tool("guard", "run")
        self.assertTrue(os.path.exists(self.live))

        # Restore puts Apple's newest original and picture back and forgets the swap.
        code, out = self.run_tool("restore")
        self.assertEqual(code, 0, out)
        self.assertEqual(self.content(self.live)[:8], b"apple-v2")
        self.assertEqual(xattr(self.live, "LastETag"), '"0000-2"')
        self.assertEqual(self.content(self.thumb), b"apple-thumb")
        self.assertFalse(os.path.exists(os.path.join(self.state, "config.json")))
        code, out = self.run_tool("guard", "run")
        self.assertIn("nothing swapped", out)

    def test_guard_reads_real_unlocks_and_the_black_desktop(self):
        code, out = self.run_tool("swap", self.new)
        self.assertEqual(code, 0, out)
        # Pretend the swap happened on 12 Dec 2026 at 20:56, as on the Mac the fixtures come from.
        cfg_path = os.path.join(self.state, "config.json")
        with open(cfg_path) as f:
            cfg = json.load(f)
        cfg["swapped_at"] = "2026-12-12 20:56:55"
        with open(cfg_path, "w") as f:
            json.dump(cfg, f)
        code, out = self.run_tool("guard", "run", logs=FIXTURES)
        # This morning WallpaperAgent could not reach the extension (4099): the guard restarts the agent.
        self.assertIn("4099", out)
        self.assertIn("restarted the wallpaper agent", out)
        self.assertIn("unlock 2026-12-13 08:35:06: clean", out)
        self.assertNotIn("2026-12-11", out)  # unlocks before the swap are not counted
        with open(os.path.join(self.state, "unlocks.md")) as f:
            table = f.read()
        self.assertIn("| 2026-12-13 08:35:06 | clean |", table)
        code, out = self.run_tool("status")
        self.assertIn("your video", out)
        self.assertIn("2026-12-13 08:35:06 clean", out)

    def test_guard_install_writes_a_valid_launch_agent(self):
        code, out = self.run_tool("guard", "install")
        self.assertEqual(code, 0, out)
        self.assertIn("would run: launchctl bootstrap", out)
        plist = os.path.join(self.home, "Library/LaunchAgents/io.github.markussmueller.aerial-wallpaper.guard.plist")
        self.assertEqual(subprocess.run(["/usr/bin/plutil", "-lint", plist], capture_output=True).returncode, 0)
        with open(plist, "rb") as f:
            p = plistlib.load(f)
        self.assertEqual(p["StartInterval"], 300)
        self.assertEqual(p["ProgramArguments"][-2:], ["guard", "run"])
        code, out = self.run_tool("guard", "uninstall")
        self.assertFalse(os.path.exists(plist))


if __name__ == "__main__":
    unittest.main()
