"""The storage simulator must catch bad reconstruction under python -O."""
from pathlib import Path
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


if __name__ == "__main__":
    unittest.main()
