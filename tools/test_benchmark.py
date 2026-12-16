"""Check how the Python benchmark accounts for successful transfer bytes."""

import io
import unittest
from unittest.mock import patch
from urllib.error import URLError

from benchmark import BenchmarkRunner


class BenchmarkThroughputTest(unittest.TestCase):
    def test_get_counts_response_bodies_and_ignores_failed_requests(self):
        def open_object(request):
            if request.full_url.endswith("/obj_1.bin"):
                raise URLError("test failure")
            return io.BytesIO(b"abc" if request.full_url.endswith("/obj_0.bin") else b"12345")

        with patch("benchmark.urllib.request.urlopen", side_effect=open_object):
            result = BenchmarkRunner().run_workload("reads", "GET", None, 3, 2)

        self.assertEqual(result["count"], 2)
        self.assertGreater(result["mb_sec"], 0)
        self.assertAlmostEqual(result["mb_sec"] * result["total_time"] * 1024**2, 8)

    def test_put_counts_payload_without_counting_response_bytes(self):
        with patch("benchmark.urllib.request.urlopen", return_value=io.BytesIO(b"confirmation")):
            result = BenchmarkRunner().run_workload("writes", "PUT", b"data", 1, 1)

        self.assertEqual(result["count"], 1)
        self.assertAlmostEqual(result["mb_sec"] * result["total_time"] * 1024**2, 4)


if __name__ == "__main__":
    unittest.main()
