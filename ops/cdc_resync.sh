#!/usr/bin/env bash
# =============================================================
# cdc_resync.sh：CDC 接回來時「整個重來」
#   清空 BigQuery 的 dbo_* 表 → Datastream 全部重新同步（backfill）→ 比對筆數
#
# 用法（在 repo 根目錄）：
#   ops/cdc_resync.sh              # 檢查 → 列出計畫 → 詢問確認 → 執行
#   ops/cdc_resync.sh --dry-run    # 只檢查並列出計畫，不做任何變更
#   ops/cdc_resync.sh --yes        # 不詢問，直接執行（自動化用）
#
# 前提：
#   - Cloud SQL 已開機（/poc-power on）
#   - 來源 DB 的 CDC 已經重新開啟（sql/02_enable_cdc.sql、sql/05_reenable_cdc.sql MODE=fix）
#     → 本腳本會檢查，沒開就停下來，不會清 BigQuery
#
# 為什麼清空表而不是刪 dataset：
#   Datastream 的寫入目標就是這個 dataset，刪掉後同步會失敗（要用 Terraform 重建），
#   也會遺失 dataset 的權限、建在上面的 view。清空表的資料結果與刪 dataset 相同。
#
# 結束代碼：0 = 全部一致；1 = 執行失敗 / 前提不符；2 = 執行完但有表筆數不一致
# =============================================================
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export GOOGLE_CLOUD_QUOTA_PROJECT="${GOOGLE_CLOUD_QUOTA_PROJECT:-techcenter-dev}"
SCHEMA="${SCHEMA:-dbo}"
PROXY_PORT="${PROXY_PORT:-14331}"
BACKFILL_TIMEOUT_SEC="${BACKFILL_TIMEOUT_SEC:-1800}"
FRESHNESS_WAIT_SEC="${FRESHNESS_WAIT_SEC:-90}"
EXCLUDED_TABLES="systranschemas"

YES=0
DRY=0
for arg in "$@"; do
  case "$arg" in
    --yes) YES=1 ;;
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "未知參數：$arg（用 --help 看說明）"; exit 1 ;;
  esac
done

log()  { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
die()  { log "❌ $*"; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "找不到指令 $1（安裝方式見 README）"; }
json() { python3 -c "import json,sys; d=json.load(sys.stdin); $1"; }

for c in gcloud bq sqlcmd cloud-sql-proxy terraform python3; do need "$c"; done

# ---------- 0. 讀 Terraform output ----------
log "讀取環境設定（terraform output）"
TF_OUT="$(cd "$ROOT/terraform" && terraform output -json)" || die "terraform output 失敗（登入過期？跑 gcloud auth application-default login）"
CONN="$(printf '%s' "$TF_OUT" | json "print(d['sql_connection_name']['value'])")"
STREAM="$(printf '%s' "$TF_OUT" | json "print(d['datastream_stream_id']['value'])")"
DATASET="$(printf '%s' "$TF_OUT" | json "print(d['bq_dataset_id']['value'])")"
DB="$(printf '%s' "$TF_OUT" | json "print(d['sql_database_name']['value'])")"
MON_SECRET="$(printf '%s' "$TF_OUT" | json "print(d['db_password_secret_ids']['value']['monitor'])")"
PROJECT="${CONN%%:*}"
REST="${CONN#*:}"
REGION="${REST%%:*}"
INSTANCE="${CONN##*:}"
log "  project=$PROJECT region=$REGION stream=$STREAM dataset=$DATASET db=$DB"

SQL_STATE="$(gcloud sql instances describe "$INSTANCE" --project="$PROJECT" --format='value(state)')"
[ "$SQL_STATE" = "RUNNABLE" ] || die "Cloud SQL 狀態是 $SQL_STATE，請先開機（/poc-power on）"

# ---------- 1. 連線來源 DB（用 monitor 唯讀帳號） ----------
PROXY_LOG="$(mktemp -t cdc_resync_proxy)"
cloud-sql-proxy --port "$PROXY_PORT" --quota-project "$PROJECT" "$CONN" >"$PROXY_LOG" 2>&1 &
PROXY_PID=$!
cleanup() { kill "$PROXY_PID" 2>/dev/null || true; rm -f "$PROXY_LOG"; }
trap cleanup EXIT

MON_PW="$(gcloud secrets versions access latest --secret="$MON_SECRET" --project="$PROJECT")"
sqlq() {  # sqlq <database> <query>：輸出無標題、以 | 分隔
  SQLCMDPASSWORD="$MON_PW" sqlcmd -S "127.0.0.1,$PROXY_PORT" -U monitor -d "$1" -C -b -h -1 -W -s '|' \
    -Q "SET NOCOUNT ON; $2"
}

for i in $(seq 1 30); do
  sqlq master "SELECT 1" >/dev/null 2>&1 && break
  [ "$i" = 30 ] && die "連不上來源 DB（proxy log：$(tail -2 "$PROXY_LOG")）"
  sleep 1
done

# ---------- 2. 檢查來源 CDC（沒開就停，不清 BigQuery） ----------
log "檢查來源 CDC"
DB_CDC="$(sqlq master "SELECT is_cdc_enabled FROM sys.databases WHERE name = N'$DB'" | tr -d '[:space:]')"
[ -n "$DB_CDC" ] || die "來源資料庫 $DB 不存在"
[ "$DB_CDC" = "1" ] || die "DB 層 CDC 沒有開。請先執行：sql -i sql/02_enable_cdc.sql（見 README「執行 SQL 腳本」）"

SRC_TABLES="$(sqlq "$DB" "SELECT t.name FROM sys.tables t WHERE SCHEMA_NAME(t.schema_id) = N'$SCHEMA' AND t.is_ms_shipped = 0 AND t.name NOT IN (N'$EXCLUDED_TABLES') ORDER BY t.name" 2>/dev/null)" \
  || die "monitor 帳號進不了 $DB（DB 重建後使用者對應消失）。請先執行：sql -i sql/02_enable_cdc.sql"
NO_CDC="$(sqlq "$DB" "SELECT t.name FROM sys.tables t WHERE SCHEMA_NAME(t.schema_id) = N'$SCHEMA' AND t.is_ms_shipped = 0 AND t.name NOT IN (N'$EXCLUDED_TABLES') AND t.is_tracked_by_cdc = 0")"
if [ -n "$(printf '%s' "$NO_CDC" | tr -d '[:space:]')" ]; then
  log "以下表沒有開 CDC："
  printf '%s\n' "$NO_CDC" | sed 's/^/    - /'
  die "請先執行：sql -v MODE=fix -i sql/05_reenable_cdc.sql"
fi
log "  ✅ DB 與 $(printf '%s\n' "$SRC_TABLES" | grep -c .) 張表的 CDC 都已開啟"

# ---------- 3. Stream 狀態 ----------
stream_state() { gcloud datastream streams describe "$STREAM" --location="$REGION" --project="$PROJECT" --format='value(state)'; }
S_STATE="$(stream_state)"
log "Stream 狀態：$S_STATE"
case "$S_STATE" in
  RUNNING) ;;
  FAILED|STARTING)
    # Datastream 在 FAILED 時每 5 秒自動重試，來源修好後通常 1 分鐘內恢復（G 重測實測）
    log "  等待 Datastream 自動恢復（最多 5 分鐘）"
    for i in $(seq 1 20); do sleep 15; S_STATE="$(stream_state)"; [ "$S_STATE" = "RUNNING" ] && break; done
    [ "$S_STATE" = "RUNNING" ] || die "Stream 仍是 $S_STATE。看錯誤：gcloud datastream streams describe $STREAM --location=$REGION --format='yaml(state,errors)'"
    ;;
  PAUSED)
    if [ "$DRY" = 1 ]; then log "  （dry-run：實際執行時會先 resume stream）"
    else
      log "  Stream 暫停中，先 resume"
      gcloud datastream streams update "$STREAM" --location="$REGION" --project="$PROJECT" \
        --state=RUNNING --update-mask=state >/dev/null
      for i in $(seq 1 20); do sleep 15; S_STATE="$(stream_state)"; [ "$S_STATE" = "RUNNING" ] && break; done
      [ "$S_STATE" = "RUNNING" ] || die "resume 後 stream 仍是 $S_STATE"
    fi
    ;;
  FAILED_PERMANENTLY)
    # G 實測：DB 重建時 CDC 變更紀錄被刪除，Datastream 恢復後可能判定 SQLSERVER_CDC_LOST_RECORDS。
    # 整個重來本來就會全部重新同步，遺失的變更不影響結果 → RunStream 從最新位置開始即可。
    # gcloud 沒有 RunStream 指令，改用 REST API。
    if [ "$DRY" = 1 ]; then log "  （dry-run：實際執行時會先用 RunStream 從最新位置恢復 stream）"
    else
      log "  Stream 是 FAILED_PERMANENTLY → RunStream（從最新位置開始；接著會全部重新同步）"
      curl -sS -f -X POST \
        -H "Authorization: Bearer $(gcloud auth print-access-token)" \
        -H "x-goog-user-project: $PROJECT" \
        -H "Content-Type: application/json" \
        -d '{"cdcStrategy":{"mostRecentStartPosition":{}}}' \
        "https://datastream.googleapis.com/v1/projects/${PROJECT}/locations/${REGION}/streams/${STREAM}:run" >/dev/null \
        || die "RunStream 呼叫失敗"
      for i in $(seq 1 20); do sleep 15; S_STATE="$(stream_state)"; [ "$S_STATE" = "RUNNING" ] && break; done
      [ "$S_STATE" = "RUNNING" ] || die "RunStream 後 stream 仍是 $S_STATE"
      log "  ✅ Stream 已恢復 RUNNING"
    fi
    ;;
  *) die "Stream 狀態 $S_STATE 無法處理" ;;
esac

# ---------- 4. 計畫 ----------
BQ_TABLES="$(bq ls --format=json --max_results=10000 "$PROJECT:$DATASET" \
  | json "print('\n'.join(t['tableReference']['tableId'] for t in d if t['tableReference']['tableId'].startswith('${SCHEMA}_')))")"
OBJECTS="$(gcloud datastream objects list --stream="$STREAM" --location="$REGION" --project="$PROJECT" \
  --format='value(name.basename(),displayName)')"

BACKFILL_LIST=""   # 每行：<object id> <table>
SKIP_OBJECTS=""
while IFS=$'\t' read -r oid dname; do
  [ -n "$oid" ] || continue
  tbl="${dname#${SCHEMA}.}"
  if printf '%s\n' "$SRC_TABLES" | grep -qx "$tbl"; then
    BACKFILL_LIST="${BACKFILL_LIST}${oid} ${tbl}"$'\n'
  else
    SKIP_OBJECTS="${SKIP_OBJECTS}${tbl}"$'\n'
  fi
done <<< "$OBJECTS"

NOT_DISCOVERED=""
while read -r tbl; do
  [ -n "$tbl" ] || continue
  printf '%s' "$BACKFILL_LIST" | awk '{print $2}' | grep -qx "$tbl" || NOT_DISCOVERED="${NOT_DISCOVERED}${tbl}"$'\n'
done <<< "$SRC_TABLES"

echo
log "===== 執行計畫 ====="
log "1) 清空 BigQuery $DATASET 中的 ${SCHEMA}_* 表（$(printf '%s' "$BQ_TABLES" | grep -c . || true) 張）："
printf '%s\n' "$BQ_TABLES" | grep . | sed 's/^/      - /' || true
log "2) 對以下表重新同步（backfill）："
printf '%s' "$BACKFILL_LIST" | awk 'NF{print "      - " $2}'
[ -n "$SKIP_OBJECTS" ] && { log "   略過（來源已沒有這張表，BigQuery 會保留為空表）："; printf '%s' "$SKIP_OBJECTS" | sed 's/^/      - /'; }
[ -n "$NOT_DISCOVERED" ] && { log "   ⚠️ 來源有、但 Datastream 還沒發現的表（約 40 秒內會發現，之後再跑一次本腳本）："; printf '%s' "$NOT_DISCOVERED" | sed 's/^/      - /'; }
log "3) 等 backfill 完成後比對筆數"
echo

[ "$DRY" = 1 ] && { log "dry-run：不做任何變更"; exit 0; }
if [ "$YES" != 1 ]; then
  printf '確定要清空上述 BigQuery 表並全部重新同步嗎？清空後到同步完成前，BigQuery 會查不到完整資料。[y/N] '
  read -r ans
  case "$ans" in y|Y|yes|YES) ;; *) log "已取消，沒有做任何變更"; exit 1 ;; esac
fi

# ---------- 5. 清空 BigQuery 表 ----------
log "清空 BigQuery 表"
while read -r t; do
  [ -n "$t" ] || continue
  bq query --project_id="$PROJECT" --use_legacy_sql=false --quiet \
    "TRUNCATE TABLE \`${PROJECT}.${DATASET}.${t}\`" >/dev/null
  log "  ✔ $t"
done <<< "$BQ_TABLES"

# ---------- 6. Backfill ----------
log "啟動 backfill"
while read -r oid tbl; do
  [ -n "$oid" ] || continue
  gcloud datastream objects start-backfill "$oid" --stream="$STREAM" --location="$REGION" --project="$PROJECT" >/dev/null
  log "  ▶ $tbl"
done <<< "$BACKFILL_LIST"

log "等待 backfill 完成（最多 $((BACKFILL_TIMEOUT_SEC / 60)) 分鐘）"
START_TS=$(date +%s)
while :; do
  # 注意：objects list 的結果不含 backfillJob（實測永遠是空的），必須逐一 describe
  pending=0; failed=""
  while read -r oid tbl; do
    [ -n "$oid" ] || continue
    st="$(gcloud datastream objects describe "$oid" --stream="$STREAM" --location="$REGION" \
      --project="$PROJECT" --format='value(backfillJob.state)')"
    case "$st" in
      COMPLETED) ;;
      FAILED) failed="${failed} ${tbl}" ;;
      *) pending=$((pending + 1)) ;;
    esac
  done <<< "$BACKFILL_LIST"
  [ -n "$failed" ] && die "backfill 失敗：$failed（看 Datastream console 的 object 錯誤）"
  [ "$pending" = 0 ] && break
  [ $(( $(date +%s) - START_TS )) -gt "$BACKFILL_TIMEOUT_SEC" ] && die "backfill 超過時間仍未完成（還有 $pending 張表）"
  log "  還有 $pending 張表進行中…"
  sleep 15
done
log "  ✅ backfill 全部完成（$(( $(date +%s) - START_TS )) 秒）"

# ---------- 7. 比對筆數 ----------
log "等 BigQuery freshness（${FRESHNESS_WAIT_SEC} 秒）後比對筆數"
sleep "$FRESHNESS_WAIT_SEC"
echo
printf '  %-24s %10s %10s  %s\n' "table" "SQL Server" "BigQuery" "result"
mismatch=0
while read -r oid tbl; do
  [ -n "$oid" ] || continue
  bqt="${SCHEMA}_${tbl}"
  has_pk="$(bq show --format=json "$PROJECT:$DATASET.$bqt" | json "print(1 if (d.get('tableConstraints') or {}).get('primaryKey') else 0)")"
  src="$(sqlq "$DB" "SELECT COUNT_BIG(*) FROM [$SCHEMA].[$tbl]" | tr -d '[:space:]')"
  bqc="$(bq query --project_id="$PROJECT" --use_legacy_sql=false --format=csv --quiet \
    "SELECT COUNT(*) FROM \`${PROJECT}.${DATASET}.${bqt}\`" | tail -1 | tr -d '[:space:]')"
  if [ "$has_pk" != 1 ]; then
    result="— 無主鍵（append-only），不比對"
  elif [ "$src" = "$bqc" ]; then
    result="✅ 一致"
  else
    result="❌ 不一致"; mismatch=1
  fi
  printf '  %-24s %10s %10s  %s\n' "$tbl" "$src" "$bqc" "$result"
done <<< "$BACKFILL_LIST"
echo

if [ "$mismatch" = 1 ]; then
  log "⚠️ 有表筆數不一致。若來源仍在持續寫入，等 1–2 分鐘再比對一次；仍不一致請檢查 Datastream object 錯誤"
  exit 2
fi
log "🎉 完成：BigQuery 已清空並全部重新同步，筆數一致"
