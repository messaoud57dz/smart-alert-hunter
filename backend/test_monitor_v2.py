import json
import unittest
from unittest.mock import patch
from pathlib import Path

from monitor_v2 import find_bullish_ob, scan_symbol, should_scan_symbol


FIXTURE_PATH = (
    Path(__file__).resolve().parents[1] / "test" / "fixtures" / "ict_ob_parity.json"
)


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



class ProximityFilterTests(unittest.TestCase):
    @patch("monitor_v2.find_bullish_ob")
    @patch("monitor_v2.api_get")
    def test_null_proximity_threshold_keeps_valid_ob_alert_eligible(
        self, mock_api_get, mock_find_bullish_ob
    ):
        mock_api_get.return_value = [["0", "1", "2", "0.5", "1.5"]]
        mock_find_bullish_ob.return_value = {
            "low": 1.0,
            "high": 1.2,
            "distance": 8.0,
            "breaker": False,
        }

        result = scan_symbol(
            "TESTUSDT",
            {"TESTUSDT": {"price": 1.3, "volume": 600000.0}},
            {
                "analysisMode": "1d",
                "proximityTarget": "1d",
                "proximityPercent": None,
            },
        )

        self.assertIsNotNone(result)
        self.assertEqual(result["timeframe"], "1d")
        self.assertEqual(result["distancePercent"], 8.0)
        self.assertTrue(result["isNear"])

    @patch("monitor_v2.find_bullish_ob")
    @patch("monitor_v2.api_get")
    def test_numeric_proximity_threshold_still_filters_by_distance(
        self, mock_api_get, mock_find_bullish_ob
    ):
        mock_api_get.return_value = [["0", "1", "2", "0.5", "1.5"]]
        mock_find_bullish_ob.return_value = {
            "low": 1.0,
            "high": 1.2,
            "distance": 8.0,
            "breaker": False,
        }

        result = scan_symbol(
            "TESTUSDT",
            {"TESTUSDT": {"price": 1.3, "volume": 600000.0}},
            {
                "analysisMode": "1d",
                "proximityTarget": "1d",
                "proximityPercent": 5.0,
            },
        )

        self.assertIsNotNone(result)
        self.assertFalse(result["isNear"])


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
