"""判斷邏輯（純函式，不呼叫任何外部服務，方便單元測試）。

輸入：一次檢查收集到的觀察結果（Observation）
輸出：判定的情境、要自動執行的動作、需要人工處理的步驟（Decision）

規則依 CLAUDE.md「監控程式規格」與「情境 G 實測結果」：
  - 來源連不上 → 不 resume
  - DB 被重建（G）→ 不 resume、不自動 backfill，給層級 3 手動步驟
  - 表 CDC 失效（F）→ 不自動處理，給層級 2 手動步驟
  - stream FAILED / PAUSED 且來源正常 → resume（有冷卻時間避免 resume 風暴）
  - 斷線超過 CDC retention（E）→ resume + backfill
  - stream RUNNING 但筆數有缺口 → 提示 backfill（只看 max id 會漏，G 實測）
"""

from __future__ import annotations

from dataclasses import dataclass, field

# Datastream 情境 G 實測的錯誤代碼
REASON_MISSING_DATABASE = "SQLSERVER_MISSING_DATABASE"
# DB 重建後 CDC 變更紀錄遺失（Phase 7 實測：G 之後可能 FAILED_PERMANENTLY）
REASON_LOST_RECORDS = "SQLSERVER_CDC_LOST_RECORDS"

ACTION_RESUME = "RESUME_STREAM"
ACTION_BACKFILL_ALL = "BACKFILL_ALL_OBJECTS"
ACTION_RESYNC = "TRIGGER_RESYNC_JOB"   # 觸發 Cloud Run Job「整個重來」

# 不需要動作、等它自己轉換的狀態
TRANSITIONAL_STATES = {"STARTING", "DRAINING", "MAINTENANCE"}


@dataclass
class TableGap:
    table: str
    pk_column: str
    source_count: int  # 來源中 pk <= bq_max_pk 的筆數
    bq_count: int
    bq_max_pk: int

    @property
    def missing(self) -> int:
        return self.source_count - self.bq_count


@dataclass
class Observation:
    # Datastream
    stream_state: str
    stream_error_reasons: list[str] = field(default_factory=list)
    minutes_since_stream_update: float | None = None
    object_errors: dict[str, list[str]] = field(default_factory=dict)
    # 來源 DB
    instance_reachable: bool = True
    db_exists: bool | None = True
    db_accessible: bool = True
    db_cdc_enabled: bool | None = True
    tables_without_cdc: list[str] = field(default_factory=list)
    capture_missing_columns: dict[str, list[str]] = field(default_factory=dict)
    # BigQuery
    heartbeat_lag_min: float | None = None
    table_gaps: list[TableGap] = field(default_factory=list)
    # 「整個重來」Job
    resync_running: bool = False
    minutes_since_last_resync: float | None = None             # 最近一次開始（任何結果），用於冷卻
    minutes_since_last_successful_resync: float | None = None  # 最近一次成功的開始
    # 來源 DB 建立到現在幾分鐘（sys.databases.create_date，在 SQL Server 端算，與時區無關）
    db_age_minutes: float | None = None


@dataclass
class Decision:
    scenario: str  # HEALTHY / SOURCE_DOWN / G / F / STREAM_DOWN / RETENTION_EXCEEDED / DATA_GAP / ...
    severity: str  # INFO / WARNING / ERROR
    summary: str
    actions: list[str] = field(default_factory=list)
    manual_steps: list[str] = field(default_factory=list)


MANUAL_TIER3 = [
    "情境 G（整個 DB 被重建）：層級 3 恢復",
    "1. sql/02_enable_cdc.sql（重開 DB / 表 CDC，重建 datastream / monitor 使用者對應）",
    "2. sql/05_reenable_cdc.sql MODE=fix（處理其他表）",
    "3. 若重建後資料內容可能與之前不同：清掉 BigQuery 對應的表",
    "4. resume stream（監控程式下一輪會自動 resume）",
    "5. 對所有 object 執行 backfill：gcloud datastream objects start-backfill <object> --stream=<stream> --location=<region>",
    "6. 比對 SQL Server 與 BigQuery 筆數（不能只看 max id）",
]


def _manual_tier2(tables: list[str], columns: dict[str, list[str]]) -> list[str]:
    steps = ["情境 F（表 CDC 失效）：層級 2 恢復"]
    if tables:
        steps.append(f"沒開 CDC 的表：{', '.join(sorted(tables))}")
    if columns:
        for t, cols in sorted(columns.items()):
            steps.append(f"capture instance 缺欄位：{t} → {', '.join(cols)}")
    steps += [
        "1. sql/05_reenable_cdc.sql MODE=check 確認，再 MODE=fix 修復",
        "2. 若表是 DROP 後重建（F1）：先清掉 BigQuery 對應的表",
        "3. 對受影響的 object 執行 backfill",
        "4. 比對筆數",
    ]
    return steps


# 偵測到 DB 重建時，人只需要重開 CDC；其餘交給整個重來 Job
MANUAL_REENABLE_CDC = [
    "DB 被重建：整個重來 Job 已啟動，正在等待來源 CDC 恢復（等待期間不會動 BigQuery）",
    "請執行：sql/02_enable_cdc.sql（重開 DB / 表 CDC，重建 datastream / monitor 使用者對應）",
    "如有其他表：sql/05_reenable_cdc.sql MODE=fix",
    "CDC 恢復後，Job 會自動清空 BigQuery 的 dbo_* 表 → 全部 backfill → 比對",
]


def db_rebuilt_since_last_resync(obs: "Observation") -> bool:
    """DB 建立時間比上次「成功」整個重來的開始時間還新 → DB 在上次修好後又被重建。
    兩邊都用「距今幾分鐘」比較，避開 SQL Server 當地時間與 UTC 的時區差。
    沒有成功的整個重來紀錄時無法判斷 → False（部署後要先手動跑一次 Job 當基準）。"""
    return (obs.db_age_minutes is not None
            and obs.minutes_since_last_successful_resync is not None
            and obs.db_age_minutes < obs.minutes_since_last_successful_resync)


RESYNC_MANUAL = [
    "整個重來（清空 BigQuery 的 dbo_* 表 → 全部 backfill → 比對）：",
    "  - 本機：ops/cdc_resync.sh",
    "  - 或手動觸發 Cloud Run Job（cdc-poc-resync）",
]


def _resync_or_manual(obs: Observation, scenario: str, summary: str, manual: list[str],
                      auto_resync: bool, resync_cooldown_min: float,
                      fallback_actions: list[str] | None = None) -> Decision:
    """來源 CDC 已正常、但資料不對 → 自動整個重來（開關開啟時），否則給人工步驟。"""
    if not auto_resync:
        return Decision(scenario=scenario, severity="ERROR", summary=summary,
                        actions=list(fallback_actions or []), manual_steps=[*manual, *RESYNC_MANUAL])
    m = obs.minutes_since_last_resync
    if m is not None and m < resync_cooldown_min:
        return Decision(
            scenario=f"{scenario}_AFTER_RESYNC",
            severity="ERROR",
            summary=(f"{summary}；但 {m:.0f} 分鐘前才整個重來過（冷卻 {resync_cooldown_min:g} 分鐘），"
                     "不再自動觸發，需人工檢查"),
            manual_steps=manual,
        )
    return Decision(scenario=scenario, severity="WARNING", summary=f"{summary} → 自動整個重來",
                    actions=[ACTION_RESYNC], manual_steps=manual)


def decide(obs: Observation, cfg_heartbeat_threshold_min: float, cfg_cdc_retention_min: float,
           cfg_resume_cooldown_min: float, *, auto_resync: bool = False,
           resync_cooldown_min: float = 30.0) -> Decision:
    # 1. 來源整台連不上（例如情境 C 停機）→ 不 resume
    if not obs.instance_reachable:
        return Decision(
            scenario="SOURCE_DOWN",
            severity="ERROR",
            summary="來源 SQL Server 連不上，不 resume stream（等來源恢復）",
        )

    # 情境 G 的訊號：依「來源 DB 實際狀態」判定（DB 不存在 / DB 層 CDC 消失）
    #    注意：stream 上的 SQLSERVER_MISSING_DATABASE 會一直留著直到 resume，
    #    所以不能單看它判定 G，否則人工重開 CDC 後也永遠不會 resume。
    g_signals = []
    if obs.db_exists is False:
        g_signals.append("db_missing")
    if obs.db_cdc_enabled is False:
        g_signals.append("db_cdc_disabled")
    source_not_ready = bool(g_signals) or not obs.db_accessible

    # 1b. 整個重來 Job 執行中
    if obs.resync_running:
        if source_not_ready:
            # Job 在等來源 CDC 恢復：仍是 ERROR，維運人員要看得到「請跑 sql/02」
            return Decision(scenario="G_WAITING_FOR_CDC", severity="ERROR",
                            summary="來源 DB 被重建，整個重來 Job 正在等待 CDC 恢復",
                            manual_steps=MANUAL_REENABLE_CDC)
        # BigQuery 正在清空 / 重灌，任何筆數判斷都不準 → 等它完成
        return Decision(scenario="RESYNC_IN_PROGRESS", severity="INFO",
                        summary="整個重來 Job 執行中，本輪不判斷資料缺口")

    # 2. 情境 G
    if g_signals:
        if REASON_MISSING_DATABASE in obs.stream_error_reasons:
            g_signals.append(REASON_MISSING_DATABASE)
        if auto_resync:
            # 補盲點（2026-11-27 端到端實測）：不等缺口出現，偵測到 DB 重建就先啟動 Job，
            # 由 Job 等 CDC 恢復後整個重來。DB 重建是確定事件 → 不受冷卻限制
            return Decision(
                scenario="G",
                severity="ERROR",
                summary=f"來源 DB 疑似整個被重建（{', '.join(g_signals)}）→ 啟動整個重來 Job，等待 CDC 恢復",
                actions=[ACTION_RESYNC],
                manual_steps=MANUAL_REENABLE_CDC,
            )
        return Decision(
            scenario="G",
            severity="ERROR",
            summary=f"來源 DB 疑似整個被重建（{', '.join(g_signals)}），不自動 resume / backfill",
            manual_steps=MANUAL_TIER3,
        )

    # 3. DB 存在但 monitor 帳號進不去（使用者對應消失等）
    if not obs.db_accessible:
        if auto_resync:
            return Decision(
                scenario="DB_ACCESS_DENIED",
                severity="ERROR",
                summary="來源 DB 存在但 monitor 帳號無法存取（DB 重建後使用者對應消失）→ 啟動整個重來 Job 等待",
                actions=[ACTION_RESYNC],
                manual_steps=MANUAL_REENABLE_CDC,
            )
        return Decision(
            scenario="DB_ACCESS_DENIED",
            severity="ERROR",
            summary="來源 DB 存在但 monitor 帳號無法存取（可能 DB 被重建後使用者對應消失），不自動 resume",
            manual_steps=["確認 DB 使用者對應：sql/02_enable_cdc.sql 可重建", *MANUAL_TIER3[1:]],
        )

    # 4. 情境 F：部分表 CDC 失效
    if obs.tables_without_cdc or obs.capture_missing_columns:
        return Decision(
            scenario="F",
            severity="ERROR",
            summary="部分表 CDC 失效，不自動處理",
            manual_steps=_manual_tier2(obs.tables_without_cdc, obs.capture_missing_columns),
        )

    # 4b. DB 在上次成功整個重來之後又被重建（補盲點：重建腳本馬上重開 CDC 時，監控看不到 G）
    #     來源 CDC 已正常（G、F 檢查都通過）→ 直接整個重來。確定事件 → 不受冷卻限制；
    #     整個重來成功後「上次成功時間」會比 DB 建立時間新，不會重複觸發
    if db_rebuilt_since_last_resync(obs):
        summary = (f"來源 DB 在 {obs.db_age_minutes:.0f} 分鐘前被重建，晚於上次成功整個重來"
                   f"（{obs.minutes_since_last_successful_resync:.0f} 分鐘前），重建期間的變更可能遺失")
        if auto_resync:
            return Decision(scenario="DB_REBUILT", severity="WARNING", summary=f"{summary} → 自動整個重來",
                            actions=[ACTION_RESYNC])
        return Decision(scenario="DB_REBUILT", severity="ERROR", summary=summary, manual_steps=RESYNC_MANUAL)

    state = obs.stream_state

    # 5. 無法自動恢復的狀態
    if state == "FAILED_PERMANENTLY":
        if REASON_LOST_RECORDS in obs.stream_error_reasons:
            # 來源 CDC 已正常（前面的 G / F 檢查都通過），只是變更紀錄遺失 → 整個重來可以修好
            return _resync_or_manual(
                obs, "STREAM_LOST_RECORDS",
                "stream FAILED_PERMANENTLY（CDC 變更紀錄遺失，常見於 DB 重建後）",
                ["RunStream（console Recover，從最新位置）後必須全部 backfill"],
                auto_resync, resync_cooldown_min,
            )
        return Decision(
            scenario="STREAM_FAILED_PERMANENTLY",
            severity="ERROR",
            summary="stream 為 FAILED_PERMANENTLY，無法 resume，需人工排查（可能要重建 stream）",
            manual_steps=[f"stream errors: {', '.join(obs.stream_error_reasons) or '(none)'}"],
        )

    if state in TRANSITIONAL_STATES:
        return Decision(scenario="TRANSITIONAL", severity="INFO", summary=f"stream 為 {state}，等待狀態轉換")

    if state == "NOT_STARTED":
        return Decision(
            scenario="NOT_STARTED",
            severity="WARNING",
            summary="stream 尚未啟動；第一次啟動需在跑完 sql/ 腳本後由人執行，不自動啟動",
        )

    # 6. stream 停了，來源正常 → resume
    if state in ("FAILED", "PAUSED"):
        minutes = obs.minutes_since_stream_update
        if minutes is not None and minutes < cfg_resume_cooldown_min:
            return Decision(
                scenario="STREAM_DOWN_COOLDOWN",
                severity="WARNING",
                summary=(
                    f"stream 為 {state}，但上次變更才 {minutes:.1f} 分鐘前"
                    f"（冷卻 {cfg_resume_cooldown_min:g} 分鐘），本輪不 resume，避免 resume 風暴"
                ),
                manual_steps=[f"stream errors: {', '.join(obs.stream_error_reasons) or '(none)'}"],
            )

        lag = obs.heartbeat_lag_min
        if lag is not None and lag > cfg_cdc_retention_min:
            return Decision(
                scenario="RETENTION_EXCEEDED",
                severity="ERROR",
                summary=(
                    f"stream 為 {state}，斷線約 {lag:.0f} 分鐘，超過 CDC retention "
                    f"{cfg_cdc_retention_min:g} 分鐘 → resume + backfill"
                ),
                actions=[ACTION_RESUME, ACTION_BACKFILL_ALL],
            )

        if REASON_MISSING_DATABASE in obs.stream_error_reasons:
            # 來源已恢復（CDC 已重開、可存取），stream 還留著 G 的錯誤。
            # DB 重建後到 CDC 重開前的資料不會進 BQ，一定要 backfill（G 實測）
            # → 自動整個重來（Job 會自己處理 stream 狀態）；開關關閉時 resume + 人工步驟
            return _resync_or_manual(
                obs, "G_SOURCE_RECOVERED",
                "來源 DB 已恢復（CDC 已重開），stream 仍為 G 的錯誤，重建期間的資料需要重新同步",
                MANUAL_TIER3[3:],
                auto_resync, resync_cooldown_min, fallback_actions=[ACTION_RESUME],
            )

        return Decision(
            scenario="STREAM_DOWN",
            severity="WARNING",
            summary=f"stream 為 {state}，來源正常 → resume",
            actions=[ACTION_RESUME],
        )

    # 7. stream RUNNING：檢查資料是否真的有進來
    if state == "RUNNING":
        gaps = [g for g in obs.table_gaps if g.missing > 0]
        if gaps:
            return _resync_or_manual(
                obs, "DATA_GAP",
                "stream RUNNING 但 BigQuery 筆數少於來源（靜默遺失，G 實測過）",
                [
                    *(
                        f"{g.table}: 來源 {g.source_count} 筆 / BQ {g.bq_count} 筆（{g.pk_column} <= {g.bq_max_pk}），缺 {g.missing} 筆"
                        for g in gaps
                    ),
                    "對缺資料的 object 執行 backfill；可用 --sql-where-clause 只補缺口範圍",
                ],
                auto_resync, resync_cooldown_min,
            )

        if obs.object_errors:
            return Decision(
                scenario="OBJECT_ERRORS",
                severity="ERROR",
                summary="stream RUNNING 但部分 object 有錯誤",
                manual_steps=[f"{k}: {'; '.join(v)}" for k, v in sorted(obs.object_errors.items())],
            )

        lag = obs.heartbeat_lag_min
        if lag is not None and lag > cfg_heartbeat_threshold_min:
            return Decision(
                scenario="HEARTBEAT_LAG",
                severity="WARNING",
                summary=f"stream RUNNING 但 heartbeat 落後 {lag:.1f} 分鐘（門檻 {cfg_heartbeat_threshold_min:g}）",
            )

        return Decision(scenario="HEALTHY", severity="INFO", summary="一切正常")

    return Decision(scenario="UNKNOWN_STATE", severity="WARNING", summary=f"未知的 stream 狀態：{state}")
