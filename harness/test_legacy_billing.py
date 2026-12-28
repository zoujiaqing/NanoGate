"""Independent cases for the historical repricing checker."""
import json
from pathlib import Path
import runpy
import unittest

module = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'scripts' / 'reprice-legacy.py'))
replay = module['replay']
audit = module['audit']


class LegacyBillingTests(unittest.TestCase):
    def setUp(self):
        base = dict(input='1', output='2', cacheRead='0', cacheWrite='0', perRequest=None)
        self.row = dict(
            snapshot=dict(sale=dict(base, input='2', cacheRead='0.2'), cost=base,
                          ratio='1', costDiscount='0.5'),
            usage=dict(prompt=1000, completion=0, cacheRead=1000, cacheWrite=0, promptIncludesCache=True),
            charged=200, cost=500)

    def test_zero_cache_fallback_and_separate_counts(self):
        self.assertEqual((200, 500), replay(self.row))
        self.row['usage']['promptIncludesCache'] = False
        self.assertEqual((2200, 1000), replay(self.row))

    def test_discounts_use_legacy_rounding(self):
        self.row['usage'].update(prompt=1, cacheRead=0)
        self.assertEqual((2, 0), replay(self.row))

    def test_tiers_omit_default_cache_fields(self):
        self.row['snapshot']['sale']['tiers'] = [
            dict(maxPromptTokens=1000,input='1',output='3'),
            dict(maxPromptTokens=None,input='3',output='4')]
        self.assertEqual((1000, 500), replay(self.row))
        self.row['usage'].update(prompt=1001)
        self.assertEqual((3003, 500), replay(self.row))

    def test_unknown_usage_does_not_balance_missing_rows(self):
        good = json.dumps(self.row)
        self.row['usage'].update(prompt=0,cacheRead=0)
        report = audit([good, json.dumps(self.row), '{}', json.dumps(dict(json.loads(good), charged=199))])
        self.assertEqual((4,2,2,1,1),tuple(report[k] for k in (
            'rows','replayed','unverified','charge_diff_rows','abs_charge_diff_micro')))


if __name__ == '__main__':
    unittest.main()
