import pathlib
import platform
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]

class QuotaCycleHistoryTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.runner = pathlib.Path(cls.temp.name) / 'runner'
        subprocess.run(['swiftc', '-swift-version', '6', '-strict-concurrency=complete', '-warn-concurrency', '-warnings-as-errors',
                        '-target', f'{platform.machine()}-apple-macos13.0',
                        str(ROOT / 'Sources/QuotaCycleHistory.swift'), str(ROOT / 'Sources/QuotaCycleStore.swift'),
                        str(ROOT / 'Sources/QuotaCycleCoordinator.swift'),
                        str(ROOT / 'tests/fixtures/quota-cycle-history/main.swift'), '-o', str(cls.runner)],
                       check=True, cwd=ROOT)

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def run_case(self, name):
        subprocess.run([str(self.runner), name], check=True, cwd=ROOT)

    def test_first_observation(self):
        self.run_case('firstObservation')

    def test_same_window(self):
        self.run_case('sameWindow')

    def test_early_reset(self):
        self.run_case('earlyReset')

    def test_transitions(self):
        self.run_case('transitions')

    def test_candidates(self):
        self.run_case('candidates')

    def test_redemption(self):
        self.run_case('redemption')

    def test_redemption_safety(self):
        self.run_case('redemptionSafety')

    def test_anomalies(self):
        self.run_case('anomalies')

    def test_review_boundaries(self):
        self.run_case('reviewBoundaries')

    def test_store(self):
        self.run_case('store')

    def test_coordinator(self):
        self.run_case('coordinator')

    def test_sliding_writes(self):
        self.run_case('slidingWrites')

    def test_browser(self):
        self.run_case('browser')

    def test_coordinator_failure(self):
        self.run_case('coordinatorFailure')

    def test_plan_recovery(self):
        self.run_case('planRecovery')

    def test_sliding_reset_at(self):
        self.run_case('slidingResetAt')

    def test_expired_redemption(self):
        self.run_case('expiredRedemption')

    def test_sliding_natural_regression(self):
        self.run_case('slidingNaturalRegression')

    def test_gap_with_usage(self):
        self.run_case('gapWithUsage')

    def test_migration(self):
        self.run_case('migration')

    def test_migration_invalid_v1(self):
        self.run_case('migrationInvalidV1')

    def test_sliding_gap_recovery(self):
        self.run_case('slidingGapRecovery')

    def test_slow_confirmation(self):
        self.run_case('slowConfirmation')

    def test_store_recovery(self):
        self.run_case('storeRecovery')

    def test_background_partitions(self):
        self.run_case('backgroundPartitions')

    def test_unchanged_positive_sliding(self):
        self.run_case('unchangedPositiveSliding')

    def test_legacy_sliding(self):
        self.run_case('legacySliding')
