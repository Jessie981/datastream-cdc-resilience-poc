"""一次完整檢查：收集觀察 → decide() → 執行自動動作 → 結構化 log。"""

from __future__ import annotations

from dataclasses import asdict
from typing import Any

from google.cloud import secretmanager

from .bq_checks import BigQueryChecks
from .config import Config
from .datastream_ops import DatastreamOps
from .decide import ACTION_BACKFILL_ALL, ACTION_RESUME, ACTION_RESYNC, Observation, TableGap, decide
from .job_ops import ResyncJobOps
from .logging_utils import log
from .source_db import SourceDB


def _read_secret(cfg: Config) -> str:
    client = secretmanager.SecretManagerServiceClient()
    name = f"projects/{cfg.project_id}/secrets/{cfg.db_password_secret}/versions/latest"
    return client.access_secret_version(name=name).payload.data.decode("utf-8")


def run_check(cfg: Config) -> dict[str, Any]:
    ds = DatastreamOps(cfg)
    bq = BigQueryChecks(cfg)

    # ---------- 1. Datastream ----------
    stream = ds.observe()
    log("stream observed", stream_state=stream["state"], stream_errors=stream["errors"],
        objects=stream["objects"])

    # ---------- 2. 來源 DB ----------
    src = SourceDB(cfg, _read_secret(cfg))
    try:
        source = src.observe()
        log("source observed", **{k: v for k, v in source.items() if k != "tables"},
            tables=source["tables"])

        # ---------- 3. BigQuery：heartbeat 延遲、筆數缺口 ----------
        heartbeat_lag = bq.heartbeat_lag_min()
        gaps: list[TableGap] = []
        if source["db_accessible"]:
            for t in source["tables"]:
                if not t["pk_column"] or t["name"] == "heartbeat":
                    continue
                bq_stat = bq.count_and_max(t["name"], t["pk_column"])
                if bq_stat is None or bq_stat[1] is None:
                    continue
                bq_count, bq_max = bq_stat
                try:
                    src_count = src.count_upto(t["name"], t["pk_column"], bq_max)
                except Exception as e:  # noqa: BLE001
                    log("count failed", severity="WARNING", table=t["name"], error=str(e))
                    continue
                gaps.append(TableGap(t["name"], t["pk_column"], src_count, bq_count, bq_max))
    finally:
        src.close()

    # ---------- 3b. 整個重來 Job 的狀態（有設定 Job 才查） ----------
    resync_running, minutes_since_resync, minutes_since_ok_resync = False, None, None
    job_ops = ResyncJobOps(cfg) if cfg.resync_job_name else None
    if job_ops:
        try:
            resync_running, minutes_since_resync, minutes_since_ok_resync = job_ops.status()
        except Exception as e:  # noqa: BLE001 - 查不到就當沒在跑，但記下來
            log("resync job status failed", severity="WARNING", error=f"{type(e).__name__}: {e}")

    obs = Observation(
        stream_state=stream["state"],
        stream_error_reasons=[e["reason"] for e in stream["errors"]],
        minutes_since_stream_update=stream["minutes_since_update"],
        object_errors={o["display_name"]: o["errors"] for o in stream["objects"] if o["errors"]},
        instance_reachable=source["instance_reachable"],
        db_exists=source["db_exists"],
        db_accessible=source["db_accessible"],
        db_cdc_enabled=source["db_cdc_enabled"],
        tables_without_cdc=[t["name"] for t in source["tables"] if not t["is_tracked_by_cdc"]],
        capture_missing_columns=source["capture_missing_columns"],
        heartbeat_lag_min=heartbeat_lag,
        table_gaps=gaps,
        resync_running=resync_running,
        minutes_since_last_resync=minutes_since_resync,
        minutes_since_last_successful_resync=minutes_since_ok_resync,
        db_age_minutes=source.get("db_age_minutes"),
    )

    # ---------- 4. 判斷 ----------
    decision = decide(obs, cfg.heartbeat_threshold_min, cfg.cdc_retention_min, cfg.resume_cooldown_min,
                      auto_resync=cfg.auto_resync and job_ops is not None,
                      resync_cooldown_min=cfg.resync_cooldown_min)

    # ---------- 5. 執行自動動作 ----------
    executed: list[dict[str, Any]] = []
    for action in decision.actions:
        if cfg.dry_run:
            executed.append({"action": action, "dry_run": True})
            continue
        try:
            if action == ACTION_RESUME:
                executed.append({"action": action, "operation": ds.resume()})
            elif action == ACTION_RESYNC:
                executed.append({"action": action, "execution": job_ops.trigger()})
            elif action == ACTION_BACKFILL_ALL:
                for o in stream["objects"]:
                    executed.append({"action": action, "object": o["display_name"],
                                     "backfill_state": ds.backfill(o["name"])})
        except Exception as e:  # noqa: BLE001
            executed.append({"action": action, "error": f"{type(e).__name__}: {e}"})

    result = {
        "scenario": decision.scenario,
        "summary": decision.summary,
        "actions": executed,
        "manual_steps": decision.manual_steps,
        "observation": asdict(obs),
    }
    log(f"check result: {decision.scenario} - {decision.summary}", severity=decision.severity, **result)
    return result
