"""Check how the Python benchmark accounts for successful transfer bytes."""

import io
from contextlib import redirect_stdout, redirect_stderr
import unittest
from unittest.mock import patch
from urllib.error import URLError

from benchmark import BenchmarkRunner, main


class BenchmarkThroughputTest(unittest.TestCase):
    def test_socket_timeout_applies_to_setup_and_workload(self):
        with patch("benchmark.urllib.request.urlopen",
                   side_effect=lambda request, **kwargs: io.BytesIO(b"")) as open_url:
            runner = BenchmarkRunner(timeout=0.25)
            runner.setup()
            self.assertEqual(runner.run_workload("reads", "GET", None, 2, 1)["count"], 2)
            self.assertEqual([call.kwargs.get("timeout") for call in open_url.call_args_list],
                             [0.25, 0.25, 0.25])

    def test_nearest_rank_percentiles_do_not_select_the_next_observation(self):
        # Four deterministic finished requests: 1, 2, 3, 4 ms.
        samples=[0.0, 0.0, .001, .001, .003, .003, .006, .006, .010, .010]
        with patch("benchmark.urllib.request.urlopen",side_effect=lambda *a, **k: io.BytesIO(b"ok")), \
             patch("benchmark.time.perf_counter",side_effect=samples):
            result=BenchmarkRunner().run_workload("reads","GET",None,4,1)
        self.assertAlmostEqual(result["p50"],2.0)
        self.assertAlmostEqual(result["p95"],4.0)
        self.assertAlmostEqual(result["p99"],4.0)

    def test_get_counts_response_bodies_and_ignores_failed_requests(self):
        def open_object(request, *, timeout):
            if request.full_url.endswith("/obj_1.bin"):
                raise URLError("test failure")
            return io.BytesIO(b"abc" if request.full_url.endswith("/obj_0.bin") else b"12345")

        with patch("benchmark.urllib.request.urlopen", side_effect=open_object):
            result = BenchmarkRunner().run_workload("reads", "GET", None, 3, 2)

        self.assertEqual(result["count"], 2)
        self.assertGreater(result["mb_sec"], 0)
        self.assertAlmostEqual(result["mb_sec"] * result["total_time"] * 1024**2, 8)

    def test_get_does_not_count_short_bodies_as_completed_transfers(self):
        with patch("benchmark.urllib.request.urlopen", return_value=io.BytesIO(b"short")):
            result = BenchmarkRunner().run_workload("reads", "GET", b"expected length", 1, 1)
        self.assertIsNone(result)

    def test_get_does_not_count_corrupted_same_length_payload(self):
        with patch("benchmark.urllib.request.urlopen", return_value=io.BytesIO(b"wrong")):
            result = BenchmarkRunner().run_workload("reads", "GET", b"right", 1, 1)
        self.assertIsNone(result)
        with patch("benchmark.urllib.request.urlopen", return_value=io.BytesIO(b"right")):
            result = BenchmarkRunner().run_workload("reads", "GET", b"right", 1, 1)
        self.assertEqual(result["count"], 1)

    @patch("benchmark.sys.argv", ["benchmark.py"])
    def test_cli_fails_if_any_configured_requests_were_not_measured(self):
        transferred = {}

        def open_object(request, *, timeout):
            if request.full_url.endswith("/obj_1.bin"):
                raise URLError("test failure")
            if request.get_method() == "PUT":
                transferred[request.full_url] = request.data
                return io.BytesIO(b"")
            return io.BytesIO(transferred[request.full_url])

        stderr = io.StringIO()
        with patch("benchmark.urllib.request.urlopen", side_effect=open_object), \
                redirect_stdout(io.StringIO()), redirect_stderr(stderr):
            status = main()

        self.assertEqual(status, 1)
        self.assertIn("499/500 succeeded", stderr.getvalue())
        self.assertIn("199/200 succeeded", stderr.getvalue())

    @patch("benchmark.sys.argv", ["benchmark.py"])
    def test_cli_reports_total_failure_instead_of_empty_success(self):
        stderr = io.StringIO()
        with patch("benchmark.urllib.request.urlopen", side_effect=URLError("offline")), \
                redirect_stdout(io.StringIO()), redirect_stderr(stderr):
            self.assertEqual(main(), 1)
        self.assertIn("0/500 succeeded", stderr.getvalue())
        self.assertIn("0/200 succeeded", stderr.getvalue())

    @patch("benchmark.sys.argv", ["benchmark.py"])
    def test_cli_returns_zero_for_four_fully_measured_workloads(self):
        transferred = {}

        def open_object(request, *, timeout):
            if request.get_method() == "PUT":
                transferred[request.full_url] = request.data
                return io.BytesIO(b"")
            return io.BytesIO(transferred[request.full_url])

        with patch("benchmark.urllib.request.urlopen", side_effect=open_object), \
                redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            self.assertEqual(main(), 0)

    def test_put_counts_payload_without_counting_response_bytes(self):
        with patch("benchmark.urllib.request.urlopen", return_value=io.BytesIO(b"confirmation")):
            result = BenchmarkRunner().run_workload("writes", "PUT", b"data", 1, 1)

        self.assertEqual(result["count"], 1)
        self.assertAlmostEqual(result["mb_sec"] * result["total_time"] * 1024**2, 4)


if __name__ == "__main__":
    unittest.main()
