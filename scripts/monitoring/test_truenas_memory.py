"""Local threshold and delivery tests. No real notifications."""

import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import truenas_memory as monitor


class MonitorTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.cg = Path(folder.name) / "memory.current"
        self.state = Path(folder.name) / "state.json"
        self.send = Mock()

    def check(self, value, now=10, dry=False):
        if value is not None:
            self.cg.write_text(str(value))
        return monitor.run(dry, self.cg, self.state, self.send, now)

    def test_thresholds_reminders_and_recovery(self):
        self.check(6 * 1024**3 - 1)
        self.send.assert_not_called()
        self.check(6 * 1024**3)
        self.check(8 * 1024**3 - 1, 11)
        self.check(8 * 1024**3, 12)
        self.check(monitor.CRITICAL, 12 + 6 * 3600 - 1)
        self.check(monitor.CRITICAL, 12 + 6 * 3600)
        self.check(0, 13 + 6 * 3600)
        self.check(0, 14 + 6 * 3600)
        self.assertEqual([call.args[1] for call in self.send.call_args_list],
                         ["high", "urgent", "urgent", "default"])

    def test_failed_delivery_retries(self):
        self.send.side_effect = OSError("offline")
        self.assertEqual(self.check(monitor.WARNING), 1)
        self.assertFalse(self.state.exists())
        self.send.side_effect = None
        self.assertEqual(self.check(monitor.WARNING), 0)
        self.assertEqual(self.send.call_count, 2)

    def test_missing_and_dry_run(self):
        self.assertEqual(self.check(None, dry=True), 1)
        self.assertFalse(self.state.exists())
        self.send.assert_not_called()
        self.check(None)
        self.check("invalid")
        self.send.assert_called_once()
        self.assertIn("nicht lesbar", self.send.call_args.args[0])

    @patch.object(monitor.http.client, "HTTPSConnection")
    @patch.object(monitor, "TOKEN")
    def test_ntfy_post(self, token, connect):
        token.read_text.return_value = "dummy\n"
        client = connect.return_value
        client.getresponse.return_value.status = 200
        monitor.send("Prüfung", "high")
        connect.assert_called_once_with("ntfy.f4mily.net", timeout=10)
        method, path, body, headers = client.request.call_args.args
        self.assertEqual((method, path, body), ("POST", "/monitoring", "Prüfung".encode()))
        self.assertEqual(headers["Authorization"], "Bearer dummy")
        client.getresponse.return_value.status = 403
        with self.assertRaises(OSError):
            monitor.send("test", "high")


if __name__ == "__main__":
    unittest.main()
