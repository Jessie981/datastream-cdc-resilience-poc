"""Cloud Run Job：查詢「整個重來」Job 的執行狀態、觸發執行（監控程式用）。"""

from __future__ import annotations

from datetime import datetime, timezone

from google.cloud import run_v2

from .config import Config


class ResyncJobOps:
    def __init__(self, cfg: Config):
        self.cfg = cfg
        self.jobs = run_v2.JobsClient()
        self.executions = run_v2.ExecutionsClient()

    def status(self) -> tuple[bool, float | None, float | None]:
        """回傳 (是否有執行中的 execution,
                 距離最近一次開始幾分鐘（任何結果，用於冷卻）,
                 距離最近一次「成功」的開始幾分鐘（用於判斷 DB 是否在上次修好後又被重建）)。
        沒有紀錄的項目回傳 None。"""
        running = False
        latest_any = None
        latest_ok = None
        for ex in self.executions.list_executions(parent=self.cfg.resync_job_name):
            if not ex.completion_time:
                running = True
            ts = ex.start_time or ex.create_time
            if not ts:
                continue
            if latest_any is None or ts > latest_any:
                latest_any = ts
            if ex.completion_time and ex.succeeded_count > 0 and (latest_ok is None or ts > latest_ok):
                latest_ok = ts
        now = datetime.now(timezone.utc)
        mins = lambda t: None if t is None else (now - t).total_seconds() / 60  # noqa: E731
        return running, mins(latest_any), mins(latest_ok)

    def trigger(self) -> str:
        """送出執行，不等完成（Job 自己會跑到結束並寫 log）。"""
        op = self.jobs.run_job(name=self.cfg.resync_job_name)
        return op.metadata.name if op.metadata else op.operation.name
