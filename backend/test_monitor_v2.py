import json
import unittest
from pathlib import Path
from types import SimpleNamespace

from monitor_v2 import (configured_timeframes, configured_strategies, evaluate_zone_touch, find_bullish_ob, find_bullish_fvg, is_invalid_registration_token_error, device_ids_from_tokens, should_scan_symbol, is_spot_usdt_trading_symbol)


FIXTURE_PATH = (
    Path(__file__).resolve().parents[1] / "test" / "fixtures" / "ict_ob_parity.json"
)


class TimeframeSelectionTests(unittest.TestCase):
    def test_both_analysis_mode_monitors_both_timeframes_even_if_old_target_is_1d(self):
        self.assertEqual(
            configured_timeframes({"analysisMode": "both", "proximityTarget": "1d"}),
            ("1d", "4h"),
        )

    def test_single_timeframe_selection_is_preserved(self):
        self.assertEqual(configured_timeframes({"analysisMode": "4h"}), ("4h",))
        self.assertEqual(configured_timeframes({"analysisMode": "1d"}), ("1d",))


class IndependentStrategyTests(unittest.TestCase):
    def test_fvg_can_run_without_ict_ob(self):
        filters = {
            "strategyEnabled": {
                "ob1d": False, "ob4h": False, "fvg": True,
                "ema": False, "rsi": False, "volume": False,
                "liquiditySweep": False, "mss": False,
            },
            "strategyTimeframes": {"fvg": ["15m", "4h"]},
        }
        self.assertEqual(
            configured_strategies(filters),
            [("fvg", "15m"), ("fvg", "4h")],
        )
        self.assertEqual(configured_timeframes(filters), ())

    def test_fvg_finds_unfilled_bullish_imbalance(self):
        candles = [
            {"open": 9.0, "high": 10.0, "low": 8.0, "close": 9.5, "volume": 10},
            {"open": 9.5, "high": 11.0, "low": 9.0, "close": 10.5, "volume": 10},
            {"open": 12.5, "high": 13.5, "low": 12.0, "close": 13.0, "volume": 10},
        ]
        result = find_bullish_fvg(candles, 13.0)
        self.assertIsNotNone(result)
        self.assertAlmostEqual(result["low"], 10.0)
        self.assertAlmostEqual(result["high"], 12.0)
        self.assertFalse(result["breaker"])

    def test_fvg_ignores_fully_filled_imbalance(self):
        candles = [
            {"open": 9.0, "high": 10.0, "low": 8.0, "close": 9.5, "volume": 10},
            {"open": 9.5, "high": 11.0, "low": 9.0, "close": 10.5, "volume": 10},
            {"open": 12.5, "high": 13.5, "low": 12.0, "close": 13.0, "volume": 10},
            {"open": 12.0, "high": 13.0, "low": 9.8, "close": 12.2, "volume": 10},
        ]
        self.assertIsNone(find_bullish_fvg(candles, 13.0))


class BinanceSpotSymbolValidationTests(unittest.TestCase):
    def symbol(self, **overrides):
        item = {
            "symbol": "EXAMPLEUSDT",
            "status": "TRADING",
            "quoteAsset": "USDT",
            "isSpotTradingAllowed": True,
            "permissions": ["SPOT"],
        }
        item.update(overrides)
        return item

    def test_current_spot_usdt_pair_is_allowed(self):
        self.assertTrue(is_spot_usdt_trading_symbol(self.symbol()))

    def test_delisted_pair_is_rejected_even_if_spot_flag_remains_true(self):
        self.assertFalse(is_spot_usdt_trading_symbol(
            self.symbol(status="BREAK")
        ))

    def test_non_usdt_quote_pair_is_rejected(self):
        self.assertFalse(is_spot_usdt_trading_symbol(
            self.symbol(quoteAsset="BTC")
        ))

    def test_non_spot_pair_is_rejected(self):
        self.assertFalse(is_spot_usdt_trading_symbol(
            self.symbol(isSpotTradingAllowed=False)
        ))

    def test_permission_sets_must_include_spot(self):
        self.assertFalse(is_spot_usdt_trading_symbol(
            self.symbol(permissions=[], permissionSets=[["MARGIN"]])
        ))

    def test_permission_sets_spot_grants_spot_access(self):
        self.assertTrue(is_spot_usdt_trading_symbol(
            self.symbol(permissions=[], permissionSets=[["MARGIN"], ["SPOT"]])
        ))

    def test_legacy_metadata_without_permission_arrays_uses_spot_flag(self):
        self.assertTrue(is_spot_usdt_trading_symbol(
            self.symbol(permissions=None)
        ))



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


class FirstWickTouchTests(unittest.TestCase):
    def candle(self, minute, low, high, close):
        return {
            "openTime": minute * 60000,
            "low": low,
            "high": high,
            "close": close,
        }

    def test_first_wick_touch_triggers_even_without_body_close_in_zone(self):
        touched, state = evaluate_zone_touch(
            [self.candle(1, 9.9, 10.5, 10.4)], 9.5, 10.0
        )
        self.assertTrue(touched)
        self.assertFalse(state["armed"])

    def test_staying_inside_zone_does_not_repeat(self):
        previous = {
            "zoneKey": "9.5:10", "armed": False,
            "invalidated": False, "lastProcessedMinute": 60000,
        }
        touched, state = evaluate_zone_touch(
            [self.candle(2, 9.8, 10.2, 9.9)], 9.5, 10.0, previous
        )
        self.assertFalse(touched)
        self.assertFalse(state["armed"])

    def test_full_exit_above_zone_rearms_then_next_touch_triggers(self):
        previous = {
            "zoneKey": "9.5:10", "armed": False,
            "invalidated": False, "lastProcessedMinute": 60000,
        }
        candles = [
            self.candle(2, 10.1, 10.4, 10.3),
            self.candle(3, 9.9, 10.2, 10.0),
        ]
        touched, state = evaluate_zone_touch(candles, 9.5, 10.0, previous)
        self.assertTrue(touched)
        self.assertFalse(state["armed"])

    def test_close_below_zone_low_invalidates_zone(self):
        candles = [self.candle(1, 9.2, 10.0, 9.4)]
        touched, state = evaluate_zone_touch(candles, 9.5, 10.0)
        self.assertTrue(touched)
        self.assertTrue(state["invalidated"])
        self.assertFalse(state["armed"])

    def test_same_zone_does_not_reprocess_old_minute_candles(self):
        previous = {
            "zoneKey": "9.5:10", "armed": True,
            "invalidated": False, "lastProcessedMinute": 60000,
        }
        touched, _ = evaluate_zone_touch(
            [self.candle(1, 9.8, 10.1, 9.9)], 9.5, 10.0, previous
        )
        self.assertFalse(touched)

    def test_new_zone_checks_entire_available_minute_window(self):
        candles = [self.candle(i, 10.2, 10.5, 10.3) for i in range(1, 26)]
        candles.append(self.candle(26, 9.9, 10.2, 10.1))
        touched, state = evaluate_zone_touch(candles, 9.5, 10.0)
        self.assertTrue(touched)
        self.assertEqual(state["lastProcessedMinute"], 26 * 60000)



class InvalidFcmTokenTests(unittest.TestCase):
    def test_unregistered_token_is_retired(self):
        error = SimpleNamespace(code="UNREGISTERED", http_response=None)
        self.assertTrue(is_invalid_registration_token_error(error))

    def test_not_found_404_token_is_retired(self):
        error = SimpleNamespace(
            code="NOT_FOUND", http_response=SimpleNamespace(status_code=404)
        )
        self.assertTrue(is_invalid_registration_token_error(error))

    def test_not_found_without_404_status_is_not_retired(self):
        error = SimpleNamespace(
            code="NOT_FOUND", http_response=SimpleNamespace(status_code=503)
        )
        self.assertFalse(is_invalid_registration_token_error(error))

    def test_sender_id_mismatch_is_not_retired(self):
        error = SimpleNamespace(code="SENDER_ID_MISMATCH", http_response=None)
        self.assertFalse(is_invalid_registration_token_error(error))


class FcmDeviceTupleTests(unittest.TestCase):
    def test_device_ids_accept_three_field_device_token_records(self):
        records = [
            ("device-a", "token-a", object()),
            ("device-b", "token-b", object()),
        ]
        self.assertEqual(device_ids_from_tokens(records), {"device-a", "device-b"})

    def test_empty_device_list_returns_empty_set(self):
        self.assertEqual(device_ids_from_tokens([]), set())


if __name__ == "__main__":
    unittest.main()
