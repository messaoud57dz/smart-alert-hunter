import json
import unittest
from pathlib import Path

from monitor_v2 import find_bullish_ob, log_multicast_result, should_scan_symbol
from contextlib import redirect_stdout
from io import StringIO
from types import SimpleNamespace


FIXTURE_PATH = (
    Path(__file__).resolve().parents[1] / "test" / "fixtures" / "ict_ob_parity.json"
)



class FcmDiagnosticsTests(unittest.TestCase):
    def test_logs_counts_and_rejected_token_without_exposing_token(self):
        response = SimpleNamespace(
            success_count=1,
            failure_count=1,
            responses=[
                SimpleNamespace(success=True, exception=None),
                SimpleNamespace(
                    success=False,
                    exception=ValueError("Requested entity was not found"),
                ),
            ],
        )
        output = StringIO()
        with redirect_stdout(output):
            log_multicast_result(
                "TESTUSDT", "1d", response, ["secret-token-1", "secret-token-2"]
            )

        text = output.getvalue()
        self.assertIn("1 succeeded, 1 failed", text)
        self.assertIn("token #2 rejected", text)
        self.assertIn("ValueError", text)
        self.assertNotIn("secret-token-1", text)
        self.assertNotIn("secret-token-2", text)


class VolumeAndPriceFilterTests(unittest.TestCase):
    def setUp(self):
        self.market = {
            "BELOWUSDT": {"price": 0.25, "volume": 499999.99},
            "ATLIMITUSDT": {"price": 0.25, "volume": 500000.0},
            "ABOVELIMITUSDT": {"price": 0.25, "volume": 750000.0},
            "ATPRICEUSDT": {"price": 2.0, "volume": 750000.0},
            "ABOVEPRICEUSDT": {"price": 2.000001, "volume": 750000.0},
        }

    def test_default_minimum_is_500k(self):
        self.assertFalse(should_scan_symbol("BELOWUSDT", self.market, {}))
        self.assertTrue(should_scan_symbol("ATLIMITUSDT", self.market, {}))
        self.assertTrue(should_scan_symbol("ABOVELIMITUSDT", self.market, {}))

    def test_default_maximum_price_is_2_usdt_inclusive(self):
        self.assertTrue(should_scan_symbol("ATPRICEUSDT", self.market, {}))
        self.assertFalse(should_scan_symbol("ABOVEPRICEUSDT", self.market, {}))

    def test_custom_price_ceiling_is_applied(self):
        self.assertFalse(
            should_scan_symbol("ATPRICEUSDT", self.market, {"maxPrice": 1.5})
        )

    def test_custom_minimum_is_applied_as_floor(self):
        filters = {"minVolume": 700000.0}
        self.assertFalse(should_scan_symbol("ATLIMITUSDT", self.market, filters))
        self.assertTrue(should_scan_symbol("ABOVELIMITUSDT", self.market, filters))

    def test_null_minimum_disables_volume_floor(self):
        filters = {"minVolume": None}
        self.assertTrue(should_scan_symbol("BELOWUSDT", self.market, filters))



class IctObParityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.fixture = json.loads(FIXTURE_PATH.read_text(encoding="utf-8"))
        cls.candles = cls.fixture["candles"]

    def test_python_ob_matches_shared_dart_fixture(self):
        result = find_bullish_ob(
            self.candles,
            self.fixture["currentPrice"],
        )
        self.assertIsNotNone(result)
        expected = self.fixture["expected"]
        self.assertAlmostEqual(result["low"], expected["low"], places=12)
        self.assertAlmostEqual(result["high"], expected["high"], places=12)
        self.assertEqual(result["breaker"], expected["breaker"])

    def test_price_at_or_below_ob_top_returns_no_active_zone(self):
        self.assertIsNone(find_bullish_ob(self.candles, 1.0))


if __name__ == "__main__":
    unittest.main()
