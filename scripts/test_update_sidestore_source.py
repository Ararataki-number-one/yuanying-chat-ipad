"""Exercise the release workflow's CLI without changing the published source."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).with_name("update-sidestore-source.py")


class SourceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.source = Path(temp.name) / "apps.json"
        self.notes = Path(temp.name) / "notes.md"
        self.notes.write_text("应用更新\n第二行\n", encoding="utf-8")

    def publish(self, version="1.0.1", build="2", *extra, valid=True):
        result = subprocess.run([
            sys.executable, str(SCRIPT), "--output", str(self.source),
            "--version", version, "--build-version", build,
            "--download-url", f"https://github.com/Ararataki-number-one/yuanying-chat-ipad/releases/download/v{version}-ipad/PocketChat-iPad-{version}-arm64.ipa",
            "--size", "1234", "--sha256", "ab" * 32, "--notes-file", str(self.notes), *extra,
        ], capture_output=True)
        self.assertEqual(result.returncode == 0, valid, result.stderr)
        return json.loads(self.source.read_bytes()) if valid else None

    def test_new_source_and_idempotent_rerun(self):
        source = self.publish("1.0.1", "2", "--date", "2026-12-24T00:00:00Z")
        app = source["apps"][0]
        self.assertEqual(app["bundleIdentifier"], "app.pocketchat.PocketChatIPad")
        self.assertIn("NSCameraUsageDescription", app["appPermissions"]["privacy"])
        self.assertEqual(app["versions"], [{
            "version": app["version"], "buildVersion": app["buildVersion"],
            "date": app["versionDate"], "localizedDescription": app["versionDescription"],
            "downloadURL": app["downloadURL"], "size": app["size"], "sha256": app["sha256"],
            "minOSVersion": app["minOSVersion"],
        }])
        self.assertEqual(app["versionDescription"], "应用更新\n第二行")
        data = self.source.read_bytes()
        self.publish()
        self.assertEqual(self.source.read_bytes(), data)

    def test_history_numeric_order_and_rebuild(self):
        source = self.publish("1.0.0", "1")
        legacy = source["apps"][0].pop("versions")[0]
        source["apps"][0]["buildVersion"] = 1
        source["apps"][0]["versionDate"] = legacy["date"] = "2026-12-24"
        source["subtitle"] = "PocketChat"
        self.source.write_text(json.dumps(source), encoding="utf-8")
        self.publish("1.0.10", "10")
        self.publish("1.0.10", "9")
        self.publish("1.0.10", "10", "--size", "2345")
        result = self.publish("1.0.9", "20")
        self.assertEqual(result["subtitle"], "PocketChat")
        app = result["apps"][0]
        self.assertEqual([(v["version"], v["buildVersion"]) for v in app["versions"]],
                         [("1.0.10", "10"), ("1.0.10", "9"), ("1.0.9", "20"), ("1.0.0", "1")])
        self.assertEqual(app["versions"][-1], legacy)
        self.assertEqual((app["version"], app["buildVersion"], app["size"]), ("1.0.10", "10", 2345))

    def test_update_checked_in_source(self):
        original = SCRIPT.parents[1] / "apps.json"
        self.source.write_bytes(original.read_bytes())
        history = json.loads(original.read_bytes())["apps"][0]["versions"]
        latest = str(int(history[0]["version"].split(".")[0]) + 1) + ".0.0"
        app = self.publish(latest)["apps"][0]
        self.assertEqual(app["version"], latest)
        self.assertEqual(app["versions"][1:], history)

    def test_invalid_input_does_not_replace_source(self):
        source = self.publish()
        data = self.source.read_bytes()
        for option, value in [("--size", "0"), ("--sha256", "invalid"),
                              ("--download-url", "https://example.org/PocketChat.ipa")]:
            self.publish("1.0.2", "3", option, value, valid=False)
            self.assertEqual(self.source.read_bytes(), data)
        for invalid in [{"apps": []}, {**source, "name": None}, {"apps": [{"bundleIdentifier": "app.other"}]}]:
            data = json.dumps(invalid).encode()
            self.source.write_bytes(data)
            self.publish(valid=False)
            self.assertEqual(self.source.read_bytes(), data)


if __name__ == "__main__":
    unittest.main()
