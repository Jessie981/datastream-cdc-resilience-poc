"""Cloud Run Job：CDC 接回來時「整個重來」。

邏輯與 ops/cdc_resync.sh 相同（2026-11-25 搭配情境 G 實測成功），差別是不互動確認：
  1. 檢查來源 DB / 表 CDC；沒開就等待（最多 WAIT_FOR_CDC_MIN 分鐘），逾時結束，不動 BigQuery
  2. Stream 狀態：PAUSED → resume；FAILED / STARTING → 等 Datastream 自動恢復；
     FAILED_PERMANENTLY → RunStream 從最新位置開始（整個重來會全部 backfill，遺失的變更不影響）
  3. TRUNCATE dataset 內所有 <schema>_* 表（不刪 dataset：Datastream 寫入目標是它，刪了同步會失敗）
  4. 對所有來源表的 stream object backfill，逐一 get 等到完成
  5. 等 freshness 後逐表比對筆數

執行：python -m app.resync（Cloud Run Job 的 command）
結束代碼：0 = 一致；1 = 前提不符 / 失敗（未清空或中途失敗）；2 = 完成但有表不一致
"""

from __future__ import annotations

import sys
import time

from google.cloud import datastream_v1, secretmanager
from google.protobuf import field_mask_pb2

from .bq_checks import BigQueryChecks
from .config import Config, load_config
from .datastream_ops import DatastreamOps
from .logging_utils import log
from .source_db import SourceDB

STEP = "resync"


def _read_secret(cfg: Config) -> str:
    client = secretmanager.SecretManagerServiceClient()
    name = f"projects/{cfg.project_id}/secrets/{cfg.db_password_secret}/versions/latest"
    return client.access_secret_version(name=name).payload.data.decode("utf-8")


def _wait_running(ds: DatastreamOps, timeout_sec: int = 300) -> str:
    deadline = time.time() + timeout_sec
    state = ds.state()
    while state != "RUNNING" and time.time() < deadline:
        time.sleep(15)
        state = ds.state()
    return state


def _source_not_ready(source: dict) -> str | None:
    """來源還不能整個重來的原因；可以就回傳 None。"""
    if not source["instance_reachable"]:
        return "source unreachable"
    if source["db_exists"] is False:
        return "database does not exist"
    if source["db_cdc_enabled"] is False:
        return "DB-level CDC is not enabled"
    if not source["db_accessible"]:
        return "monitor account cannot open the DB (user mapping gone after rebuild)"
    no_cdc = [t["name"] for t in source["tables"] if not t["is_tracked_by_cdc"]]
    if no_cdc:
        return f"tables without CDC: {', '.join(sorted(no_cdc))}"
    return None


def run(cfg: Config) -> int:
    ds = DatastreamOps(cfg)
    bq = BigQueryChecks(cfg)
    src = SourceDB(cfg, _read_secret(cfg))
    started = time.time()
    try:
        # ---------- 1. 來源 CDC（等待模式） ----------
        # 監控程式偵測到 DB 重建就會先啟動 Job，此時來源 CDC 可能還沒重開 →
        # 每 30 秒檢查一次，最多等 WAIT_FOR_CDC_MIN 分鐘。等待期間絕不動 BigQuery。
        wait_deadline = time.time() + cfg.wait_for_cdc_min * 60
        waited_logged = 0.0
        while True:
            source = src.observe()
            reason = _source_not_ready(source)
            if reason is None:
                break
            if time.time() >= wait_deadline:
                log(f"resync aborted: source CDC not ready after {cfg.wait_for_cdc_min:g} min ({reason}); "
                    "BigQuery untouched", severity="ERROR", step=STEP, errors=source["errors"])
                return 1
            if time.time() - waited_logged >= 300:  # 每 5 分鐘記一次，避免 log 太多
                log(f"resync waiting for source CDC: {reason}", severity="WARNING", step=STEP,
                    hint="run sql/02_enable_cdc.sql (and sql/05_reenable_cdc.sql MODE=fix)")
                waited_logged = time.time()
            time.sleep(30)
        src_tables = sorted(t["name"] for t in source["tables"])
        log("resync: source CDC ok", step=STEP, tables=src_tables,
            waited_minutes=round((time.time() - started) / 60, 1))

        # ---------- 2. Stream 狀態 ----------
        state = ds.state()
        log(f"resync: stream state {state}", step=STEP)
        if state == "PAUSED":
            ds.client.update_stream(
                stream=datastream_v1.Stream(name=cfg.stream_name, state=datastream_v1.Stream.State.RUNNING),
                update_mask=field_mask_pb2.FieldMask(paths=["state"]),
            )
            state = _wait_running(ds)
        elif state == "FAILED_PERMANENTLY":
            log("resync: stream FAILED_PERMANENTLY -> RunStream from most recent position", step=STEP)
            ds.run_stream_most_recent()
            state = _wait_running(ds)
        elif state in ("FAILED", "STARTING"):
            # Datastream 在 FAILED 時每 5 秒自動重試（G 重測實測）
            state = _wait_running(ds)
        if state != "RUNNING":
            log(f"resync aborted: stream is {state}, cannot backfill", severity="ERROR", step=STEP)
            return 1

        # ---------- 3. 清空 BigQuery ----------
        prefix = f"{cfg.source_schema}_"
        bq_tables = bq.list_tables(prefix)
        for t in bq_tables:
            bq.truncate(t)
        log("resync: truncated BigQuery tables", step=STEP, tables=bq_tables)

        # ---------- 4. Backfill ----------
        objects = ds.observe()["objects"]
        targets = []  # (object name, table)
        for o in objects:
            table = o["display_name"].split(".", 1)[-1]
            if table in src_tables:
                targets.append((o["name"], table))
        skipped = sorted({o["display_name"].split(".", 1)[-1] for o in objects} - set(src_tables))
        not_discovered = sorted(set(src_tables) - {t for _, t in targets})
        for name, _ in targets:
            ds.backfill(name)
        log("resync: backfill started", step=STEP, tables=[t for _, t in targets],
            skipped_missing_in_source=skipped, not_yet_discovered=not_discovered)

        deadline = time.time() + cfg.backfill_timeout_sec
        pending = dict(targets)
        while pending and time.time() < deadline:
            time.sleep(15)
            for name in list(pending):
                st = ds.backfill_state(name)
                if st == "COMPLETED":
                    pending.pop(name)
                elif st == "FAILED":
                    log("resync failed: backfill FAILED", severity="ERROR", step=STEP, table=pending[name])
                    return 1
        if pending:
            log("resync failed: backfill timeout", severity="ERROR", step=STEP, pending=list(pending.values()))
            return 1
        log("resync: backfill completed", step=STEP, seconds=round(time.time() - started))

        # ---------- 5. 比對 ----------
        time.sleep(cfg.freshness_wait_sec)
        results = []
        mismatch = False
        for _, table in targets:
            bq_table = f"{prefix}{table}"
            src_count = src.count_all(table)
            bq_count = bq.count(bq_table)
            if not bq.has_primary_key(bq_table):
                verdict = "SKIPPED_APPEND_ONLY"
            elif src_count == bq_count:
                verdict = "MATCH"
            else:
                verdict = "MISMATCH"
                mismatch = True
            results.append({"table": table, "source": src_count, "bigquery": bq_count, "result": verdict})

        severity = "WARNING" if mismatch else "INFO"
        summary = "resync done with mismatches" if mismatch else "resync done: BigQuery rebuilt and counts match"
        log(summary, severity=severity, step=STEP, results=results,
            total_seconds=round(time.time() - started), not_yet_discovered=not_discovered)
        return 2 if mismatch else 0
    except Exception as e:  # noqa: BLE001
        log("resync crashed", severity="ERROR", step=STEP, error=f"{type(e).__name__}: {e}")
        return 1
    finally:
        src.close()


if __name__ == "__main__":
    sys.exit(run(load_config()))
