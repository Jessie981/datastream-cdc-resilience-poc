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

    def status(self) -> tuple[bool, float | None]:
        """回傳 (是否有執行中的 execution, 距離最近一次開始幾分鐘)。沒有執行過 → (False, None)。"""
        running = False
        latest = None
        for ex in self.executions.list_executions(parent=self.cfg.resync_job_name):
            if not ex.completion_time:
                running = True
            ts = ex.start_time or ex.create_time
            if ts and (latest is None or ts > latest):
                latest = ts
        minutes = None if latest is None else (datetime.now(timezone.utc) - latest).total_seconds() / 60
        return running, minutes

    def trigger(self) -> str:
        """送出執行，不等完成（Job 自己會跑到結束並寫 log）。"""
        op = self.jobs.run_job(name=self.cfg.resync_job_name)
        return op.metadata.name if op.metadata else op.operation.name
