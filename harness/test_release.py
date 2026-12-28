"""Offline checks for V032 rehearsal payloads and recovery alarms."""
import os
from pathlib import Path
import subprocess
import tempfile
import time
import unittest

from model_routes import save_routes, temporary_discount


class ReleaseTests(unittest.TestCase):
    def test_explicit_model_cost_preserves_alias_and_other_channels(self):
        routes = [
            dict(channelId=1, name="A", serving=True, upstreamModel="alias", costDiscount="0.75"),
            dict(channelId=2, name="B", serving=True, costDiscount="0.2"),
            dict(channelId=3, name="C", serving=False),
        ]
        writes = []

        def admin(method, path, body=None):
            if method == "GET":
                self.assertIn("model=a%2Fb", path)
                return routes
            self.assertEqual((method, path), ("PUT", "/gateway/channel/model-routes"))
            writes.append(body["routes"])

        saved = temporary_discount(admin, "a/b", ["A"], "0.5")
        save_routes(admin, "a/b", saved.values())
        self.assertEqual(writes[0][0], dict(channelId=1, upstreamModel="alias", costDiscount="0.5"))
        self.assertEqual(writes[0][1], writes[1][1])
        self.assertEqual(writes[1][0]["costDiscount"], "0.75")
        self.assertEqual(len(writes[1]), 2)
        routes[0]["costDiscount"] = None
        with self.assertRaises(ValueError):
            temporary_discount(admin, "a/b", ["A"], "0.5")
        self.assertEqual(len(writes), 2)

    def test_scan_alarm_and_recovery(self):
        watch = Path(__file__).resolve().parents[1] / "deploy/monitor/netonapi-watch.sh"
        with tempfile.TemporaryDirectory() as work:
            curl = Path(work) / "curl"
            curl.write_text('#!/bin/sh\ncase "$*" in */health*) echo 200;; *) echo "$METRICS";; esac\n')
            curl.chmod(0o755)

            def run(stamp, oldest):
                env = dict(PATH=work + ":" + os.environ["PATH"], WATCH_STATE_DIR=work,
                           METRICS=f"netonapi_settlements_last_scan_seconds {stamp}\n"
                                   f"netonapi_settlements_oldest_seconds {oldest}\n"
                                   "netonapi_settlements_held_micro 6000\n")
                return subprocess.check_output(["bash", str(watch)], text=True, env=env)

            bad = run(0, 301)
            self.assertIn("recovery", bad)
            self.assertIn("6000", bad)
            self.assertEqual("", run(0, 301))
            self.assertIn("已恢复", run(int(time.time()), 0))


if __name__ == "__main__":
    unittest.main()
