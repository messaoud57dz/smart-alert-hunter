import unittest

from monitor_v2 import should_scan_symbol


class VolumeFilterTests(unittest.TestCase):
    def setUp(self):
        self.market = {
            "BELOWUSDT": {"price": 0.25, "volume": 499999.99},
            "ATLIMITUSDT": {"price": 0.25, "volume": 500000.0},
            "ABOVELIMITUSDT": {"price": 0.25, "volume": 750000.0},
        }

    def test_default_minimum_is_500k(self):
        self.assertFalse(should_scan_symbol("BELOWUSDT", self.market, {}))
        self.assertTrue(should_scan_symbol("ATLIMITUSDT", self.market, {}))
        self.assertTrue(should_scan_symbol("ABOVELIMITUSDT", self.market, {}))

    def test_custom_minimum_is_applied_as_floor(self):
        filters = {"minVolume": 700000.0}
        self.assertFalse(should_scan_symbol("ATLIMITUSDT", self.market, filters))
        self.assertTrue(should_scan_symbol("ABOVELIMITUSDT", self.market, filters))

    def test_null_minimum_disables_volume_floor(self):
        filters = {"minVolume": None}
        self.assertTrue(should_scan_symbol("BELOWUSDT", self.market, filters))


if __name__ == "__main__":
    unittest.main()
