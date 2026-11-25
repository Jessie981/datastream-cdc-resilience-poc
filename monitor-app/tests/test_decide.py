"""decide() 的單元測試。只用標準函式庫：python -m unittest discover -s tests"""

import unittest

from app.decide import (
    ACTION_BACKFILL_ALL,
    ACTION_RESUME,
    REASON_MISSING_DATABASE,
    Observation,
    TableGap,
    decide,
)

THRESHOLD, RETENTION, COOLDOWN = 15.0, 4320.0, 10.0


def run(obs: Observation):
    return decide(obs, THRESHOLD, RETENTION, COOLDOWN)


class DecideTest(unittest.TestCase):
    def test_healthy(self):
        d = run(Observation(stream_state="RUNNING", heartbeat_lag_min=1.0))
        self.assertEqual(d.scenario, "HEALTHY")
        self.assertEqual(d.actions, [])

    # ---------- 情境 C：來源停機 ----------
    def test_source_down_never_resumes(self):
        d = run(Observation(stream_state="FAILED", instance_reachable=False, minutes_since_stream_update=60))
        self.assertEqual(d.scenario, "SOURCE_DOWN")
        self.assertEqual(d.actions, [])

    # ---------- 情境 G（實測：stream FAILED + SQLSERVER_MISSING_DATABASE，DB 層 CDC 消失） ----------
    def test_g_right_after_rebuild(self):
        d = run(Observation(
            stream_state="FAILED",
            stream_error_reasons=[REASON_MISSING_DATABASE],
            db_cdc_enabled=False,
            db_accessible=False,
            minutes_since_stream_update=60,
        ))
        self.assertEqual(d.scenario, "G")
        self.assertEqual(d.actions, [], "G 不可自動 resume / backfill")
        self.assertTrue(d.manual_steps)

    def test_g_db_missing(self):
        d = run(Observation(stream_state="RUNNING", db_exists=False, db_cdc_enabled=None, db_accessible=False))
        self.assertEqual(d.scenario, "G")

    def test_g_detected_even_while_stream_still_running(self):
        # DB 重建後到 stream 變 FAILED 之間約 30 秒（實測），這段時間 stream 仍是 RUNNING
        d = run(Observation(stream_state="RUNNING", db_cdc_enabled=False))
        self.assertEqual(d.scenario, "G")

    def test_g_source_recovered_resumes_and_requires_backfill(self):
        # 人工跑完 02 後：CDC 已開、可存取，但 stream 上仍留著 MISSING_DATABASE 錯誤
        d = run(Observation(
            stream_state="FAILED",
            stream_error_reasons=[REASON_MISSING_DATABASE],
            minutes_since_stream_update=60,
        ))
        self.assertEqual(d.scenario, "G_SOURCE_RECOVERED")
        self.assertEqual(d.actions, [ACTION_RESUME])
        self.assertTrue(any("backfill" in s for s in d.manual_steps))

    def test_data_gap_after_resume_with_same_max_id(self):
        # 實測：resume 後 BQ 51 筆、來源 56 筆，max id 都是 56
        d = run(Observation(
            stream_state="RUNNING",
            heartbeat_lag_min=1.0,
            table_gaps=[TableGap(table="orders", pk_column="order_id", source_count=56, bq_count=51, bq_max_pk=56)],
        ))
        self.assertEqual(d.scenario, "DATA_GAP")
        self.assertIn("缺 5 筆", d.manual_steps[0])

    def test_no_gap_when_counts_match(self):
        d = run(Observation(
            stream_state="RUNNING",
            table_gaps=[TableGap(table="orders", pk_column="order_id", source_count=56, bq_count=56, bq_max_pk=56)],
        ))
        self.assertEqual(d.scenario, "HEALTHY")

    # ---------- 情境 F ----------
    def test_f_table_without_cdc(self):
        d = run(Observation(stream_state="RUNNING", tables_without_cdc=["orders"]))
        self.assertEqual(d.scenario, "F")
        self.assertEqual(d.actions, [])

    def test_f_capture_missing_column(self):
        d = run(Observation(stream_state="RUNNING", capture_missing_columns={"orders": ["channel"]}))
        self.assertEqual(d.scenario, "F")
        self.assertTrue(any("channel" in s for s in d.manual_steps))

    # ---------- 情境 A / B / D：stream 停了，來源正常 ----------
    def test_paused_resumes(self):
        d = run(Observation(stream_state="PAUSED", minutes_since_stream_update=30, heartbeat_lag_min=30))
        self.assertEqual(d.scenario, "STREAM_DOWN")
        self.assertEqual(d.actions, [ACTION_RESUME])

    def test_failed_resumes(self):
        d = run(Observation(stream_state="FAILED", minutes_since_stream_update=30))
        self.assertEqual(d.actions, [ACTION_RESUME])

    def test_cooldown_prevents_resume_storm(self):
        # 情境 A：monitor 經 connector 連得上 DB，但 Datastream 連不上 → resume 後很快又 FAILED
        d = run(Observation(stream_state="FAILED", minutes_since_stream_update=3))
        self.assertEqual(d.scenario, "STREAM_DOWN_COOLDOWN")
        self.assertEqual(d.actions, [])

    # ---------- 情境 E ----------
    def test_retention_exceeded_resume_and_backfill(self):
        d = run(Observation(stream_state="PAUSED", minutes_since_stream_update=5000, heartbeat_lag_min=5000))
        self.assertEqual(d.scenario, "RETENTION_EXCEEDED")
        self.assertEqual(d.actions, [ACTION_RESUME, ACTION_BACKFILL_ALL])

    # ---------- 其他狀態 ----------
    def test_failed_permanently(self):
        d = run(Observation(stream_state="FAILED_PERMANENTLY"))
        self.assertEqual(d.actions, [])

    def test_not_started_is_not_auto_started(self):
        d = run(Observation(stream_state="NOT_STARTED"))
        self.assertEqual(d.actions, [])

    def test_transitional(self):
        for st in ("STARTING", "DRAINING", "MAINTENANCE"):
            self.assertEqual(run(Observation(stream_state=st)).actions, [])

    def test_heartbeat_lag_while_running(self):
        d = run(Observation(stream_state="RUNNING", heartbeat_lag_min=20))
        self.assertEqual(d.scenario, "HEARTBEAT_LAG")


if __name__ == "__main__":
    unittest.main()
