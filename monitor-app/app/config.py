"""所有設定都從環境變數讀取，不寫死（CLAUDE.md 監控程式規格）。"""

from __future__ import annotations

import os
from dataclasses import dataclass


def _env(name: str, default: str | None = None) -> str:
    value = os.environ.get(name, default)
    if value is None or value == "":
        raise RuntimeError(f"missing required environment variable: {name}")
    return value


def _env_bool(name: str, default: bool) -> bool:
    return os.environ.get(name, str(default)).strip().lower() in ("1", "true", "yes")


@dataclass(frozen=True)
class Config:
    project_id: str
    region: str
    stream_id: str
    instance_connection_name: str
    db_name: str
    db_user: str
    db_password_secret: str
    bq_dataset: str
    source_schema: str
    excluded_tables: tuple[str, ...]
    heartbeat_threshold_min: float
    cdc_retention_min: float
    resume_cooldown_min: float
    dry_run: bool
    # Phase 7：CDC 接回來時自動整個重來
    auto_resync: bool
    resync_job_name: str          # 例如 projects/p/locations/r/jobs/cdc-poc-resync；空字串 = 未設定
    resync_cooldown_min: float    # 上次整個重來後幾分鐘內不再觸發，避免反覆清空
    freshness_wait_sec: int       # 整個重來：backfill 完成後等 BigQuery freshness 再比對
    backfill_timeout_sec: int     # 整個重來：等 backfill 完成的上限
    wait_for_cdc_min: float       # 整個重來：來源 CDC 未恢復時最多等幾分鐘（偵測到 DB 重建就先啟動 Job 等待）

    @property
    def stream_name(self) -> str:
        return f"projects/{self.project_id}/locations/{self.region}/streams/{self.stream_id}"

    def bq_table(self, table: str) -> str:
        # Datastream single_target_dataset 的表名為 <schema>_<table>（Phase 2 實測）
        return f"{self.project_id}.{self.bq_dataset}.{self.source_schema}_{table}"


def load_config() -> Config:
    return Config(
        project_id=_env("PROJECT_ID"),
        region=_env("REGION", "asia-east1"),
        stream_id=_env("STREAM_ID"),
        instance_connection_name=_env("INSTANCE_CONNECTION_NAME"),
        db_name=_env("DB_NAME", "pocdb"),
        db_user=_env("DB_USER", "monitor"),
        db_password_secret=_env("DB_PASSWORD_SECRET"),
        bq_dataset=_env("BQ_DATASET"),
        source_schema=_env("SOURCE_SCHEMA", "dbo"),
        # 開 CDC 時 SQL Server 自動建立的系統表，stream 已排除
        excluded_tables=tuple(
            t.strip() for t in _env("EXCLUDED_TABLES", "systranschemas").split(",") if t.strip()
        ),
        heartbeat_threshold_min=float(_env("HEARTBEAT_THRESHOLD_MIN", "15")),
        # SQL Server CDC cleanup job 預設 retention 4320 分鐘（3 天）
        cdc_retention_min=float(_env("CDC_RETENTION_MIN", "4320")),
        resume_cooldown_min=float(_env("RESUME_COOLDOWN_MIN", "10")),
        dry_run=_env_bool("DRY_RUN", False),
        auto_resync=_env_bool("AUTO_RESYNC", False),
        resync_job_name=os.environ.get("RESYNC_JOB_NAME", ""),
        resync_cooldown_min=float(_env("RESYNC_COOLDOWN_MIN", "30")),
        freshness_wait_sec=int(_env("FRESHNESS_WAIT_SEC", "90")),
        backfill_timeout_sec=int(_env("BACKFILL_TIMEOUT_SEC", "1800")),
        wait_for_cdc_min=float(_env("WAIT_FOR_CDC_MIN", "120")),
    )
