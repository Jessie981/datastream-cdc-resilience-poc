"""BigQuery：heartbeat 延遲、各表筆數 / 最大 PK。"""

from __future__ import annotations

from google.api_core.exceptions import NotFound
from google.cloud import bigquery

from .config import Config


class BigQueryChecks:
    def __init__(self, cfg: Config):
        self.cfg = cfg
        self.client = bigquery.Client(project=cfg.project_id)

    def heartbeat_lag_min(self) -> float | None:
        """BigQuery 最新 heartbeat 距今幾分鐘。表不存在或沒資料 → None。

        beat_at 是 SYSUTCDATETIME() 寫入的 DATETIME（UTC），TIMESTAMP() 會當成 UTC 解讀。
        """
        sql = f"SELECT TIMESTAMP_DIFF(CURRENT_TIMESTAMP(), TIMESTAMP(MAX(beat_at)), SECOND) AS lag_sec " \
              f"FROM `{self.cfg.bq_table('heartbeat')}`"
        try:
            rows = list(self.client.query(sql).result())
        except NotFound:
            return None
        lag = rows[0]["lag_sec"] if rows else None
        return None if lag is None else lag / 60

    def count_and_max(self, table: str, pk_column: str) -> tuple[int, int | None] | None:
        """回傳 (筆數, 最大 PK)；表不存在 → None。"""
        sql = f"SELECT COUNT(*) AS cnt, MAX(`{pk_column}`) AS max_pk FROM `{self.cfg.bq_table(table)}`"
        try:
            row = list(self.client.query(sql).result())[0]
        except NotFound:
            return None
        return int(row["cnt"]), (None if row["max_pk"] is None else int(row["max_pk"]))
