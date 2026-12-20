#!/usr/bin/env python3
"""Regression tests for TrueNAS exporter HTTP probes and bounded scrapes.

Usage: python3 -B -m unittest discover -s scripts/monitoring -p 'test_truenas*.py'
"""
import pathlib
import threading
from concurrent.futures import ThreadPoolExecutor
import unittest
import urllib.error
import urllib.request


ROOT = pathlib.Path(__file__).resolve().parents[2]
CONFIGMAP = ROOT / "apps/base/truenas-exporter/configmap.yaml"


def load_exporter_namespace():
    """Load embedded exporter source without starting server or contacting NAS."""
    lines = CONFIGMAP.read_text().split("  exporter.py: |\n", 1)[1].splitlines()
    source = "\n".join(line[4:] if line.startswith("    ") else line for line in lines) + "\n"
    namespace = {"__name__": "truenas_exporter_test"}
    exec(compile(source, str(CONFIGMAP), "exec"), namespace)
    return namespace


class ExporterHTTPTests(unittest.TestCase):
    def setUp(self):
        self.ns = load_exporter_namespace()
        self.api_calls = []
        self.api_lock = threading.Lock()
        self.release = threading.Event()
        self.release.set()
        self.scrape_entered = threading.Event()

        def api(path):
            with self.api_lock:
                self.api_calls.append(path)
                if len(self.api_calls) == 2:
                    self.scrape_entered.set()
            if not self.release.wait(5):
                raise TimeoutError("test scrape blocked")
            if path == "pool":
                return [{"name": "mock", "healthy": True, "size": 100, "allocated": 25,
                         "free": 75, "status": "ONLINE", "topology": {}}]
            return []

        self.ns["_api"] = api
        self.server = self.ns["ThreadingHTTPServer"](("127.0.0.1", 0), self.ns["Handler"])
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.base = "http://127.0.0.1:%d" % self.server.server_port

    def tearDown(self):
        self.release.set()
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)

    def get(self, path, timeout=1):
        with urllib.request.urlopen(self.base + path, timeout=timeout) as response:
            return response.status, response.read().decode()

    def test_probes_are_local_and_make_no_api_calls(self):
        self.assertEqual(self.get("/healthz"), (200, "ok\n"))
        self.assertEqual(self.get("/readyz"), (200, "ok\n"))
        self.assertEqual(self.api_calls, [])

    def test_metrics_success_and_upstream_failure_keep_prometheus_response(self):
        status, body = self.get("/metrics")
        self.assertEqual(status, 200)
        self.assertIn("truenas_up 1\n", body)
        self.assertIn("truenas_pool_size_bytes{pool=\"mock\"} 100.0", body)
        self.assertEqual(self.api_calls, ["pool", "alert/list"])

        self.api_calls.clear()
        self.ns["_api"] = lambda path: (_ for _ in ()).throw(TimeoutError("mock timeout"))
        status, body = self.get("/metrics")
        self.assertEqual(status, 200)
        self.assertIn("truenas_up 0\n", body)
        self.assertIn("truenas_scrape_error", body)

    def test_probes_respond_while_scrape_is_blocked_and_excess_scrape_is_bounded(self):
        self.release.clear()
        with ThreadPoolExecutor(max_workers=2) as pool:
            scrapes = [pool.submit(self.get, "/metrics", 6) for _ in range(2)]
            try:
                self.assertTrue(self.scrape_entered.wait(2))
                with self.assertRaises(urllib.error.HTTPError) as rejected:
                    self.get("/metrics")
                self.assertEqual(rejected.exception.code, 503)
                rejected.exception.close()
                for probe in ("/healthz", "/readyz"):
                    self.assertEqual(self.get(probe), (200, "ok\n"))
                self.assertEqual(self.api_calls, ["pool", "pool"])
            finally:
                self.release.set()
            for future in scrapes:
                status, body = future.result()
                self.assertEqual(status, 200)
                self.assertIn("truenas_up 1", body)
            self.assertEqual(self.api_calls.count("alert/list"), 2)


if __name__ == "__main__":
    unittest.main()
