"""整個重來 Job 的安全規則：來源 CDC 沒恢復時一定要等待（不動 BigQuery）。

只測純函式 _source_not_ready，不需要 GCP 套件以外的東西；
在沒有安裝 google-cloud-* 的環境會略過。
"""

import unittest

try:
    from app.resync import _source_not_ready
except ImportError:  # 本機沒裝 GCP 套件時略過
    _source_not_ready = None

OK = {"instance_reachable": True, "db_exists": True, "db_cdc_enabled": True, "db_accessible": True,
      "tables": [{"name": "orders", "is_tracked_by_cdc": True}]}


@unittest.skipIf(_source_not_ready is None, "google-cloud packages not installed")
class SourceNotReadyTest(unittest.TestCase):
    def test_ready(self):
        self.assertIsNone(_source_not_ready(OK))

    def test_not_ready_cases(self):
        for patch in ({"instance_reachable": False}, {"db_exists": False}, {"db_cdc_enabled": False},
                      {"db_accessible": False},
                      {"tables": [{"name": "orders", "is_tracked_by_cdc": False}]}):
            with self.subTest(patch=patch):
                self.assertIsNotNone(_source_not_ready({**OK, **patch}))


if __name__ == "__main__":
    unittest.main()
