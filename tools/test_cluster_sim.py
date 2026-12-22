"""Run the storage simulator through successful and failing erasure scenarios."""
from contextlib import redirect_stdout
from io import StringIO
from itertools import combinations
from pathlib import Path
import random
import subprocess
import sys
import unittest


TOOLS = Path(__file__).resolve().parent


class RecoveryVerifierTest(unittest.TestCase):
    def run_optimized(self, source):
        return subprocess.run(
            [sys.executable, "-O", "-c", source],
            cwd=TOOLS, capture_output=True, text=True, check=False,
        )

    def test_failed_reconstruction_cannot_report_success_under_optimization(self):
        result = self.run_optimized(
            "import cluster_sim as sim; sim.random.seed(42); "
            "sim.invert_matrix_gf = lambda matrix, size: [[0] * size for _ in range(size)]; "
            "sim.run_simulation()"
        )
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("Reconstruction integrity failed", result.stderr)
        self.assertNotIn("CLUSTER SIMULATION VERIFICATION: SUCCESS", result.stdout)

    def test_real_reconstruction_still_succeeds(self):
        result = self.run_optimized(
            "import cluster_sim as sim; sim.random.seed(42); sim.run_simulation()"
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("100% bit-identical to original", result.stdout)


class ErasureSelectionTest(unittest.TestCase):
    def test_command_recovers_selected_two_data_shards(self):
        result = subprocess.run(
            [sys.executable, "cluster_sim.py", "--lost-shards", "1", "2"],
            cwd=TOOLS, capture_output=True, text=True, check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Missing shard indices: 1, 2", result.stdout)
        self.assertIn("100% bit-identical to original", result.stdout)

    def test_every_two_shard_erasure_recovers(self):
        from cluster_sim import run_simulation
        state = random.getstate()
        self.addCleanup(random.setstate, state)
        random.seed(773)
        for pair in combinations(range(6), 2):
            with self.subTest(shards=pair), redirect_stdout(StringIO()) as output:
                run_simulation(pair)
                self.assertIn("100% bit-identical to original", output.getvalue())

    def test_library_rejects_noninteger_shard_indices_before_simulation(self):
        from cluster_sim import run_simulation
        for values in ((True,), (1.5,), ("1",), (float("nan"),)):
            with self.subTest(shards=values), redirect_stdout(StringIO()) as output:
                with self.assertRaisesRegex(ValueError, "lost shard indices"):
                    run_simulation(values)
                self.assertEqual(output.getvalue(), "")

    def test_command_rejects_an_invalid_erasure_pattern(self):
        for values in (("0", "1", "2"), ("6",), ("3", "3")):
            with self.subTest(shards=values):
                result = subprocess.run(
                    [sys.executable, "cluster_sim.py", "--lost-shards", *values],
                    cwd=TOOLS, capture_output=True, text=True, check=False,
                )
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn("lost shard indices", result.stderr)
                self.assertNotIn("VERIFICATION: SUCCESS", result.stdout)


if __name__ == "__main__":
    unittest.main()
