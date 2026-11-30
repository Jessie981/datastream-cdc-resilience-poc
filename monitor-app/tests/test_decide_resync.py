"""Phase 7：CDC 接回來時自動整個重來（AUTO_RESYNC）的判斷測試。"""

import unittest

from app.decide import (
    ACTION_RESUME,
    ACTION_RESYNC,
    REASON_LOST_RECORDS,
    REASON_MISSING_DATABASE,
    Observation,
    TableGap,
    decide,
)

GAP = TableGap(table="orders", pk_column="order_id", source_count=878, bq_count=873, bq_max_pk=878)


def run(obs, auto=True, cooldown=30.0):
    return decide(obs, 15.0, 4320.0, 10.0, auto_resync=auto, resync_cooldown_min=cooldown)


class ResyncTest(unittest.TestCase):
    # ---------- 觸發 ----------
    def test_data_gap_triggers_resync(self):
        d = run(Observation(stream_state="RUNNING", table_gaps=[GAP]))
        self.assertEqual(d.scenario, "DATA_GAP")
        self.assertEqual(d.actions, [ACTION_RESYNC])

    def test_lost_records_triggers_resync(self):
        # Phase 7 實測：G 之後 stream FAILED_PERMANENTLY / SQLSERVER_CDC_LOST_RECORDS
        d = run(Observation(stream_state="FAILED_PERMANENTLY", stream_error_reasons=[REASON_LOST_RECORDS]))
        self.assertEqual(d.scenario, "STREAM_LOST_RECORDS")
        self.assertEqual(d.actions, [ACTION_RESYNC])

    def test_g_source_recovered_triggers_resync(self):
        d = run(Observation(stream_state="FAILED", stream_error_reasons=[REASON_MISSING_DATABASE],
                            minutes_since_stream_update=60))
        self.assertEqual(d.scenario, "G_SOURCE_RECOVERED")
        self.assertEqual(d.actions, [ACTION_RESYNC])

    # ---------- 不觸發 ----------
    def test_g_starts_waiting_job_and_tells_operator(self):
        # 補盲點：DB 重建後、CDC 還沒重開 → 先啟動 Job（Job 會等 CDC，不會動 BigQuery）
        d = run(Observation(stream_state="FAILED", stream_error_reasons=[REASON_MISSING_DATABASE],
                            db_cdc_enabled=False, db_accessible=False, table_gaps=[GAP]))
        self.assertEqual(d.scenario, "G")
        self.assertEqual(d.actions, [ACTION_RESYNC])
        self.assertEqual(d.severity, "ERROR", "維運人員仍要看得到")
        self.assertTrue(any("sql/02" in s for s in d.manual_steps))

    def test_g_ignores_cooldown(self):
        # DB 重建是確定事件，不受冷卻限制
        d = run(Observation(stream_state="RUNNING", db_cdc_enabled=False, minutes_since_last_resync=5))
        self.assertEqual(d.actions, [ACTION_RESYNC])

    def test_never_resync_when_table_without_cdc(self):
        d = run(Observation(stream_state="RUNNING", tables_without_cdc=["orders"], table_gaps=[GAP]))
        self.assertEqual(d.scenario, "F")
        self.assertEqual(d.actions, [])

    def test_resync_running_suppresses_everything(self):
        # Job 清空 / 重灌期間，BigQuery 筆數必然不對，不能再觸發
        d = run(Observation(stream_state="RUNNING", table_gaps=[GAP], resync_running=True))
        self.assertEqual(d.scenario, "RESYNC_IN_PROGRESS")
        self.assertEqual(d.actions, [])

    def test_cooldown_prevents_repeated_resync(self):
        d = run(Observation(stream_state="RUNNING", table_gaps=[GAP], minutes_since_last_resync=12))
        self.assertEqual(d.scenario, "DATA_GAP_AFTER_RESYNC")
        self.assertEqual(d.actions, [])

    def test_after_cooldown_can_resync_again(self):
        d = run(Observation(stream_state="RUNNING", table_gaps=[GAP], minutes_since_last_resync=45))
        self.assertEqual(d.actions, [ACTION_RESYNC])

    def test_other_permanent_failure_is_manual(self):
        d = run(Observation(stream_state="FAILED_PERMANENTLY", stream_error_reasons=["SOMETHING_ELSE"]))
        self.assertEqual(d.actions, [])

    def test_plain_pause_still_resumes_not_resync(self):
        # 人為暫停（D）不需要整個重來
        d = run(Observation(stream_state="PAUSED", minutes_since_stream_update=30))
        self.assertEqual(d.actions, [ACTION_RESUME])

    def test_healthy_no_resync(self):
        self.assertEqual(run(Observation(stream_state="RUNNING")).scenario, "HEALTHY")

    # ---------- 開關關閉：維持原行為，給人工步驟 ----------
    def test_auto_off_gives_manual_resync_step(self):
        d = run(Observation(stream_state="RUNNING", table_gaps=[GAP]), auto=False)
        self.assertEqual(d.actions, [])
        self.assertTrue(any("cdc_resync.sh" in s for s in d.manual_steps))

    def test_auto_off_g_recovered_keeps_resume(self):
        d = run(Observation(stream_state="FAILED", stream_error_reasons=[REASON_MISSING_DATABASE],
                            minutes_since_stream_update=60), auto=False)
        self.assertEqual(d.actions, [ACTION_RESUME])


    # ---------- 補盲點：Job 等待中 ----------
    def test_waiting_for_cdc_is_visible_and_not_retriggered(self):
        d = run(Observation(stream_state="FAILED", db_cdc_enabled=False, db_accessible=False,
                            resync_running=True))
        self.assertEqual(d.scenario, "G_WAITING_FOR_CDC")
        self.assertEqual(d.severity, "ERROR")
        self.assertEqual(d.actions, [])
        self.assertTrue(any("sql/02" in s for s in d.manual_steps))

    def test_db_access_denied_starts_waiting_job(self):
        d = run(Observation(stream_state="FAILED", db_accessible=False))
        self.assertEqual(d.actions, [ACTION_RESYNC])

    # ---------- 補盲點：DB 建立時間 ----------
    def test_db_rebuilt_after_last_resync_triggers(self):
        # 重建腳本馬上重開 CDC：監控看不到 G，但 DB 建立時間（20 分鐘前）比上次成功重來（2 天前）新
        d = run(Observation(stream_state="RUNNING", db_age_minutes=20,
                            minutes_since_last_successful_resync=2880, minutes_since_last_resync=2880))
        self.assertEqual(d.scenario, "DB_REBUILT")
        self.assertEqual(d.actions, [ACTION_RESYNC])

    def test_db_rebuilt_ignores_cooldown(self):
        # 上次重來 10 分鐘前失敗，DB 5 分鐘前又被重建 → 仍要觸發
        d = run(Observation(stream_state="RUNNING", db_age_minutes=5,
                            minutes_since_last_successful_resync=600, minutes_since_last_resync=10))
        self.assertEqual(d.actions, [ACTION_RESYNC])

    def test_no_retrigger_after_successful_resync(self):
        # 整個重來成功後：上次成功（8 分鐘前）比 DB 建立（40 分鐘前）新 → 不再觸發
        d = run(Observation(stream_state="RUNNING", db_age_minutes=40,
                            minutes_since_last_successful_resync=8))
        self.assertEqual(d.scenario, "HEALTHY")

    def test_no_baseline_no_db_rebuilt_trigger(self):
        # 沒有成功的整個重來紀錄 → 無法判斷，不觸發（部署後要先手動跑一次 Job）
        d = run(Observation(stream_state="RUNNING", db_age_minutes=20))
        self.assertEqual(d.scenario, "HEALTHY")

    def test_failed_resync_does_not_count_as_baseline(self):
        # 上次重來失敗（只有 any、沒有 successful 比 DB 新）→ 仍視為重建後未修好
        d = run(Observation(stream_state="RUNNING", db_age_minutes=30,
                            minutes_since_last_resync=10, minutes_since_last_successful_resync=900))
        self.assertEqual(d.actions, [ACTION_RESYNC])

    def test_db_rebuilt_but_table_without_cdc_is_f_not_resync(self):
        d = run(Observation(stream_state="RUNNING", db_age_minutes=20,
                            minutes_since_last_successful_resync=2880, tables_without_cdc=["orders"]))
        self.assertEqual(d.scenario, "F")
        self.assertEqual(d.actions, [])

    def test_auto_off_db_rebuilt_gives_manual(self):
        d = run(Observation(stream_state="RUNNING", db_age_minutes=20,
                            minutes_since_last_successful_resync=2880), auto=False)
        self.assertEqual(d.scenario, "DB_REBUILT")
        self.assertEqual(d.actions, [])

    def test_auto_off_g_unchanged(self):
        d = run(Observation(stream_state="FAILED", db_cdc_enabled=False), auto=False)
        self.assertEqual(d.scenario, "G")
        self.assertEqual(d.actions, [])


if __name__ == "__main__":
    unittest.main()
