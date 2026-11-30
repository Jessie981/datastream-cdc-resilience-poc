# datastream-cdc-resilience-poc

Datastream CDC 斷線偵測與自動恢復 PoC。

用 Cloud SQL for SQL Server 模擬客戶地端 SQL Server，透過 Datastream（CDC）同步到 BigQuery，並：

1. 製造來源 DB 與 Datastream 之間的各種斷線情境
2. 用 Cloud Run（Python）偵測斷線
3. 自動恢復 stream，必要時 backfill，確認資料完整進到 BigQuery

## 日常操作速查

不熟指令也沒關係：在本 repo 開 Claude Code，**直接用中文說你要做什麼**就好。

| 我想要… | 對 Claude Code 說 | 或自己執行 |
|---|---|---|
| 開始今天的測試 | 「我要開始測了」 | `/poc-power on` |
| 下班 / 暫時不測 | 「下班了幫我關機」 | `/poc-power off` |
| 看現在有沒有在花錢 | 「PoC 現在開著嗎」 | `/poc-power status` |
| 很久不用，完全不花錢 | 「把 PoC 整個刪掉」 | `/poc-power destroy` |
| 刪掉後要再測 | 「幫我重建 PoC」 | `/poc-power rebuild` |
| 跑 SQL 腳本 | 「幫我跑 sql/0X」 | 見下方「執行 SQL 腳本」 |
| 比對兩邊資料有沒有漏 | 「幫我比對筆數」 | 見下方「比對 SQL Server 與 BigQuery」 |
| CDC 接回來後，BigQuery 整個重來 | 「幫我整個重新同步」 | `ops/cdc_resync.sh`（見下方「整個重來」） |
| gcloud / Terraform 出現 `Reauthentication failed` | — | `gcloud auth login` 和 `gcloud auth application-default login` |
| Terraform 出現 403 / VPC Service Controls | — | `export GOOGLE_CLOUD_QUOTA_PROJECT=techcenter-dev` |

**一天的流程**：開機 → 開 proxy（Terminal A）→ 設定 `sql` 指令（Terminal B）→ 測試 → 比對 → 關機。

## 架構

```
Cloud SQL (SQL Server Standard, CDC enabled)
    │ Datastream (CDC, change tables)
    ▼
BigQuery dataset

Cloud Scheduler ──(OIDC)──▶ Cloud Run 監控服務 (monitor-app)
    ├─ Datastream API：stream state、stream objects 錯誤
    ├─ 來源 DB 連線檢查
    ├─ canary：寫 heartbeat 表 → 查 BigQuery 最新時間
    └─ 異常 → resume stream →（必要時）backfill → 結構化 log
```

## 目錄結構

```
.
├── README.md
├── CLAUDE.md              # 給 Claude Code 的專案規則與設計決策
├── .claude/skills/        # Claude Code skills（poc-power：開關機、刪除、重建）
├── terraform/             # 所有 GCP 資源的 IaC（state 存在 GCS bucket）
│   ├── backend.tf         # GCS backend
│   ├── providers.tf
│   ├── variables.tf
│   ├── terraform.tfvars.example
│   ├── outputs.tf
│   ├── apis.tf            # 啟用 GCP API
│   ├── secrets.tf         # random_password + Secret Manager
│   ├── cloudsql.tf        # SQL Server instance、DB、使用者、authorized networks
│   ├── bigquery.tf        # 目的地 dataset
│   ├── datastream.tf      # connection profiles + stream
│   └── monitor.tf         # SA、IAM、Artifact Registry、Cloud Run、Scheduler
├── sql/                   # 必須手動執行的 T-SQL（CDC 無法用 Terraform 開）
│   ├── 01_schema.sql      # orders、heartbeat 表
│   ├── 02_enable_cdc.sql  # 開啟 DB / table 層 CDC
│   ├── 03_load_loop.sql   # 測試用：斷線期間持續寫入 orders
│   ├── 04_scenario_f.sql  # 製造情境 F（DROP+CREATE、新表、加欄位）
│   ├── 05_reenable_cdc.sql # 恢復用：重開 DB / table CDC、重建 capture instance
│   └── 06_scenario_g.sql  # 製造情境 G（整個 DB 刪除後重建）
├── monitor-app/           # Cloud Run 監控程式（Python 3.12）+ Dockerfile
├── ops/                   # 維運工具（cdc_resync.sh：CDC 接回來時整個重來）
└── docs/
    └── scenarios.md       # 斷線情境測試步驟、比對查詢與紀錄表
```

### Terraform state

state 存在 GCS bucket `techcenter-dev-tfstate-cdc-poc`（prefix `datastream-cdc-poc`）。這個 bucket 要在第一次 `terraform init` 前用 gcloud 手動建立一次（見下方部署流程），因為 Terraform 無法建立存放自己 state 的 bucket。

### 職責分工

- **網路層、基礎設施**（authorized networks、activation policy、connection profile）：由 `terraform/` 透過變數控制，例如 `allow_datastream = false` 製造網路斷線。
- **Stream 層**（resume、backfill）：由 `monitor-app/` 在 Cloud Run 上自動處理，結果輸出為結構化 log（PoC 階段不另外串通知管道）。
- **CDC 開啟與資料表**：由 `sql/` 手動執行。

## 前置需求

- Terraform >= 1.6
- gcloud CLI，並登入：
  ```bash
  gcloud auth login
  gcloud auth application-default login
  gcloud config set project techcenter-dev
  ```
- **Terraform 執行前需設定 quota project**：`techcenter-dev` 有 VPC Service Controls，若 ADC 的 quota project 是其他 project，Terraform 會被 403 擋下。每次開新 terminal 執行：
  ```bash
  export GOOGLE_CLOUD_QUOTA_PROJECT=techcenter-dev
  ```
  （或永久改 ADC：`gcloud auth application-default set-quota-project techcenter-dev`，但會影響其他專案）
- 帳號在 `techcenter-dev` 需有建立 Cloud SQL、Datastream、BigQuery、IAM、Secret Manager、Cloud Run 等資源的權限
- [Cloud SQL Auth Proxy](https://cloud.google.com/sql/docs/sqlserver/sql-proxy)（執行 `sql/` 腳本用）
- Docker 或 Cloud Build（建 monitor-app image 用）

## 部署流程

```bash
# 1. 建 state bucket（只需一次）
gcloud storage buckets create gs://techcenter-dev-tfstate-cdc-poc \
  --project=techcenter-dev \
  --location=asia-east1 \
  --default-storage-class=STANDARD \
  --uniform-bucket-level-access \
  --public-access-prevention
gcloud storage buckets update gs://techcenter-dev-tfstate-cdc-poc --versioning

# 2. 建基礎設施（Cloud SQL、BigQuery、Datastream；stream 先是 NOT_STARTED）
cd terraform
cp terraform.tfvars.example terraform.tfvars   # 視需要修改
terraform init
terraform plan
terraform apply

# 3. 執行 sql/01、sql/02（見下方「執行 SQL 腳本」）

# 4. 啟動 stream（跑完 sql/02 之後）
gcloud datastream streams update cdc-poc-stream \
  --location=asia-east1 --project=techcenter-dev \
  --state=RUNNING --update-mask=state

# 5. 部署監控程式（見下方「部署監控程式」）：build / push image → 更新 monitor_image → apply → resume Scheduler

# 6. 依 docs/scenarios.md 執行斷線測試（sql/03_load_loop.sql 持續寫入，用文件中的查詢比對兩邊）
```

### 執行 SQL 腳本

透過 Cloud SQL Auth Proxy 連線（走 IAM 驗證，不需要把自己的 IP 加進 authorized networks），用 `sqlcmd` 執行。Cloud SQL 要先開機（`/poc-power on`）。

**一次性安裝**（只要做一次）：

```bash
brew install cloud-sql-proxy sqlcmd
```

**每次要跑 SQL 時**，開兩個 terminal：

**Terminal A：啟動 proxy**（跑起來後保持開著，不要關；看到 `ready for new connections` 就是成功）

```bash
cd /Users/jessie.kuo/Documents/git/lab/datastream-cdc-resilience-poc
# --quota-project 是因為 VPC Service Controls，少了會 403
cloud-sql-proxy --port 1433 --quota-project techcenter-dev \
  "$(cd terraform && terraform output -raw sql_connection_name)"
```

**Terminal B：設定密碼和 `sql` 指令**

> ⚠️ 這兩行**只在當下這個 terminal 有效**。關掉 terminal 或開新的 terminal，都要**重跑一次**，否則會出現 `command not found: sql` 或登入失敗。

```bash
cd /Users/jessie.kuo/Documents/git/lab/datastream-cdc-resilience-poc

# 1. 從 Secret Manager 取 sqlserver 密碼
export SQLCMDPASSWORD="$(gcloud secrets versions access latest \
  --secret=cdc-poc-db-sqlserver-password --project=techcenter-dev)"

# 2. 定義 sql 指令（用 function 寫，bash / zsh 都能用）
sql() { sqlcmd -S 127.0.0.1,1433 -U sqlserver -d master -C "$@"; }
```

設定好之後就可以用 `sql` 執行腳本，例如：

```bash
sql -i sql/01_schema.sql
sql -i sql/02_enable_cdc.sql
```

### 比對 SQL Server 與 BigQuery

BigQuery 的表名是 `dbo_<表名>`（例如 `dbo_orders`）。**一定要比筆數**，只看最大 ID 會漏掉中間缺的資料（情境 G 實測：最大 ID 相同但少 5 筆）。

```bash
# SQL Server（Terminal B，需先設定好 sql 指令）
sql -d pocdb -Q "SELECT COUNT(*) cnt, MAX(order_id) max_id, MAX(updated_at) max_updated FROM dbo.orders"

# BigQuery
bq --project_id=techcenter-dev query --use_legacy_sql=false \
  'SELECT COUNT(*) cnt, MAX(order_id) max_id, MAX(updated_at) max_updated FROM `techcenter-dev.cdc_poc.dbo_orders`'
```

BigQuery 資料新鮮度是 60 秒，剛寫入的資料要等約 1 分鐘才看得到。

**常見錯誤**

| 錯誤訊息 | 原因 | 解法 |
|---|---|---|
| `command not found: sql` | 這個 terminal 還沒定義 `sql` | 重跑 Terminal B 的兩行 |
| `Login failed for user 'sqlserver'` | 沒設 `SQLCMDPASSWORD` | 重跑 Terminal B 的第 1 行 |
| 連線逾時 / `connection refused` | Terminal A 的 proxy 沒開，或 Cloud SQL 關機中 | 確認 proxy 在跑；`/poc-power status` 看 Cloud SQL 狀態 |
| proxy 出現 403 | 少了 `--quota-project` | 照上面的指令重開 proxy |
| `Reauthentication failed` | gcloud 登入過期 | `gcloud auth login` 和 `gcloud auth application-default login` |

| 腳本 | 用途 | 執行方式 |
|---|---|---|
| `01_schema.sql` | 建 `orders`、`heartbeat` 表 | `sql -i sql/01_schema.sql` |
| `02_enable_cdc.sql` | 開 DB / 表 CDC、設定 datastream / monitor 帳號權限（情境 G 恢復也用這支） | `sql -i sql/02_enable_cdc.sql` |
| `03_load_loop.sql` | 持續寫入 orders（INSERT，每 10 輪 UPDATE、每 50 輪 DELETE） | `sql -v ITERATIONS=720 DELAY="00:00:05" -i sql/03_load_loop.sql`（約 1 小時，Ctrl+C 中止） |
| `04_scenario_f.sql` | 製造情境 F1 / F2 / F3 | `sql -v SCENARIO=F1 -i sql/04_scenario_f.sql` |
| `05_reenable_cdc.sql` | 檢查 / 修復 CDC | `sql -v MODE=check -i sql/05_reenable_cdc.sql`，確認後改 `MODE=fix`（F1 / F2 / G）。F3 缺欄位要用 `MODE=rebuild`，**⚠️ 會讓 stream `FAILED_PERMANENTLY`**，之後要 RunStream 恢復 + backfill（見檔頭說明） |
| `06_scenario_g.sql` | 製造情境 G（整個 DB 刪除後重建） | `sql -i sql/06_scenario_g.sql` |

`01`、`02`、`05` 可重複執行。

## 整個重來（ops/cdc_resync.sh）

CDC 接回來時（例如來源整個 DB 重建、重開 CDC 之後），**清空 BigQuery 並讓 Datastream 全部重新同步**，最後比對筆數。

```bash
# 在 repo 根目錄；Cloud SQL 要開機（/poc-power on）
ops/cdc_resync.sh --dry-run   # 先看計畫，不做任何變更
ops/cdc_resync.sh             # 執行（清空前會詢問確認）
```

腳本會依序：

1. **檢查來源 CDC**：DB 層或任何表沒開 CDC 就停下來，並提示要跑哪支 SQL（`sql/02_enable_cdc.sql` 或 `sql/05_reenable_cdc.sql MODE=fix`），**不會清 BigQuery**
2. 確認 stream 是 `RUNNING`（`PAUSED` 會先 resume；`FAILED` 會等 Datastream 自動恢復）
3. 列出要清空的表、要重新同步的表，**詢問確認**
4. 清空 BigQuery `cdc_poc` 中所有 `dbo_*` 表（**不刪除 dataset**）
5. 對所有表 backfill，等全部完成
6. 比對每張表的筆數（無主鍵的表會標示 append-only，不比對）

| 常見狀況 | 意思 | 解法 |
|---|---|---|
| `Cloud SQL 狀態是 STOPPED` | 沒開機 | `/poc-power on` |
| `DB 層 CDC 沒有開` / `monitor 帳號進不了 pocdb` | 來源 DB 重建後還沒修 | 照提示跑 `sql/02_enable_cdc.sql` |
| `以下表沒有開 CDC` | 有表被重建或新增 | 照提示跑 `sql/05_reenable_cdc.sql MODE=fix` |
| `Datastream 還沒發現的表` | 剛開 CDC 的新表 | 等約 1 分鐘再跑一次 |
| 最後有表 `❌ 不一致` | 來源還在持續寫入，或同步有問題 | 等 1–2 分鐘再比對；仍不一致看 Datastream object 錯誤 |

同樣的邏輯也做成 **Cloud Run Job `cdc-poc-resync`**（`monitor-app/app/resync.py`，與監控程式共用 image），可以：

- 手動觸發：`gcloud run jobs execute cdc-poc-resync --region=asia-east1 --project=techcenter-dev`
- 由監控程式自動觸發：tfvars 設 `monitor_auto_resync = true`（見「監控程式」的 `AUTO_RESYNC`）
  - 偵測到 DB 重建（看到 G，或 DB 建立時間比上次成功整個重來還新）就啟動 Job；Job 會**等來源 CDC 恢復**（最多 120 分鐘）才清空 BigQuery
  - ⚠️ **第一次部署後，先手動跑一次 Job 當基準**：監控程式用「上次成功整個重來的時間」判斷 DB 有沒有被重建，沒有紀錄時無法判斷

> 狀態：2026-11-25 搭配情境 G 實測成功（約 3 分鐘比對一致）。stream 若為 `FAILED_PERMANENTLY`（DB 重建可能造成），腳本會自動用 RunStream 從最新位置恢復後再全部重新同步。

## 監控程式（monitor-app）

Cloud Run 上的 Python 3.12 服務，由 Cloud Scheduler 定時呼叫 `POST /check`。每次檢查：

1. 讀 Datastream stream 與各 object 的狀態 / 錯誤
2. 連來源 SQL Server（先連 `master` 判斷 DB 在不在、DB 層 CDC 是否開著，再連 `pocdb` 查各表 CDC、寫一筆 heartbeat）
3. 查 BigQuery：heartbeat 延遲、各表筆數缺口（不只看最大 ID）
4. 判斷情境，自動 resume / backfill，或在 log 寫出人工處理步驟

| 判定 | 條件 | 自動動作 |
|---|---|---|
| `HEALTHY` | 一切正常 | 無 |
| `SOURCE_DOWN` | 來源整台連不上（情境 C） | 無（等來源恢復） |
| `G` | DB 不存在或 DB 層 CDC 消失 | 無；log 寫層級 3 步驟 |
| `G_SOURCE_RECOVERED` | 人工重開 CDC 後，stream 仍留著 `SQLSERVER_MISSING_DATABASE` | resume；log 提醒**必須 backfill** |
| `F` | 部分表沒開 CDC 或 capture instance 缺欄位 | 無；log 寫層級 2 步驟 |
| `STREAM_DOWN` | stream FAILED / PAUSED，來源正常（情境 A、B、D） | resume |
| `STREAM_DOWN_COOLDOWN` | 同上，但上次變更未滿冷卻時間 | 無（避免 resume 風暴） |
| `RETENTION_EXCEEDED` | 停機時間超過 CDC retention（情境 E） | resume + 全部 backfill |
| `DATA_GAP` | stream RUNNING 但 BigQuery 筆數少於來源 | `AUTO_RESYNC` 開啟：**觸發整個重來 Job**；關閉：log 提示人工處理 |
| `STREAM_LOST_RECORDS` | stream `FAILED_PERMANENTLY`（CDC 變更紀錄遺失，常見於 DB 重建後） | 同上 |
| `G`（`AUTO_RESYNC` 開啟時） | DB 不存在或 DB 層 CDC 消失 | **啟動整個重來 Job**，由 Job 等待 CDC 恢復；log 列出「請跑 sql/02」 |
| `G_WAITING_FOR_CDC` | Job 已啟動，來源 CDC 還沒恢復 | 無（ERROR，提醒維運人員跑 sql/02） |
| `DB_REBUILT` | DB 建立時間比上次**成功**整個重來還新（重建腳本馬上重開 CDC，監控沒看到 G 也抓得到） | `AUTO_RESYNC` 開啟：觸發整個重來 Job |
| `RESYNC_IN_PROGRESS` | 整個重來 Job 執行中 | 無（BigQuery 正在重灌，不判斷缺口） |
| `*_AFTER_RESYNC` | 30 分鐘內才整個重來過，資料仍不對 | 無；需人工檢查 |

在 Cloud Logging 查詢：`jsonPayload.component="cdc-monitor"`，只看判定結果加上 `jsonPayload.scenario:*`。

### 環境變數

| 變數 | 預設 | 說明 |
|---|---|---|
| `PROJECT_ID` | （必填） | |
| `REGION` | `asia-east1` | |
| `STREAM_ID` | （必填） | 例如 `cdc-poc-stream` |
| `INSTANCE_CONNECTION_NAME` | （必填） | `terraform output sql_connection_name` |
| `DB_NAME` | `pocdb` | |
| `DB_USER` | `monitor` | |
| `DB_PASSWORD_SECRET` | （必填） | `cdc-poc-db-monitor-password` |
| `BQ_DATASET` | （必填） | `cdc_poc` |
| `SOURCE_SCHEMA` | `dbo` | |
| `EXCLUDED_TABLES` | `systranschemas` | 逗號分隔 |
| `HEARTBEAT_THRESHOLD_MIN` | `15` | heartbeat 落後超過幾分鐘視為異常 |
| `CDC_RETENTION_MIN` | `4320` | SQL Server CDC cleanup 預設 3 天 |
| `RESUME_COOLDOWN_MIN` | `10` | stream 上次變更後幾分鐘內不再 resume |
| `DRY_RUN` | `false` | `true` 時只判斷不執行 resume / backfill |
| `AUTO_RESYNC` | `false` | `true` 時，來源 CDC 已正常但資料不對（`DATA_GAP`、CDC 變更紀錄遺失、DB 重建後剛恢復）就自動觸發「整個重來」Job（tfvars：`monitor_auto_resync`） |
| `RESYNC_JOB_NAME` | （Terraform 帶入） | 整個重來 Job 的完整名稱 |
| `RESYNC_COOLDOWN_MIN` | `30` | 上次整個重來後幾分鐘內不再自動觸發（只限「看到缺口」這類推測型觸發；DB 重建不受限） |
| `WAIT_FOR_CDC_MIN` | `120` | （Job 用）來源 CDC 還沒恢復時最多等幾分鐘；等待期間不動 BigQuery（tfvars：`resync_wait_for_cdc_min`） |

### 部署監控程式

第一次 `terraform apply` 會建好 Artifact Registry、Cloud Run（先用 placeholder image）、Scheduler（**建立時是暫停狀態**）。接著把真正的 image build 上去：

本機用 **colima**（沿用既有的 `sonar` profile，不另建 VM）build，build 完把本機 image 全部刪掉，不留痕跡。也可以直接跟 Claude Code 說「幫我 build 並部署監控程式」。

```bash
# 在 repo 根目錄
S=$(mktemp -d)                          # 臨時資料夾：放登入憑證與 image 快照
TAG=v1                                  # 每次部署換一個，例如 v1、v2…
REPO="$(cd terraform && terraform output -raw monitor_image_repo)"
IMG="$REPO/monitor:$TAG"

# 1. 啟動 colima VM，並記錄目前有哪些 image（清理時只刪多出來的）
colima start sonar
export DOCKER_HOST=unix://$HOME/.colima/sonar/docker.sock
export DOCKER_CONFIG=$S/dockercfg && mkdir -p $DOCKER_CONFIG   # 登入憑證不寫進 ~/.docker
docker images -aq --no-trunc | sort > $S/before.txt

# 2. build（舊版 builder，不留 build 快取）+ push
DOCKER_BUILDKIT=0 docker build --rm --force-rm --platform linux/amd64 -t "$IMG" monitor-app
gcloud auth print-access-token | docker login -u oauth2accesstoken --password-stdin https://asia-east1-docker.pkg.dev
docker push "$IMG"

# 3. 清理：只刪這次多出來的 image，關 VM，還原 docker 設定
docker rmi "$IMG"
comm -13 $S/before.txt <(docker images -aq --no-trunc | sort) | xargs -r docker rmi
colima ssh -p sonar -- sudo fstrim -a
colima stop sonar
unset DOCKER_HOST DOCKER_CONFIG && rm -rf $S
docker context use default
docker context inspect colima-sonar >/dev/null 2>&1 || docker context create colima-sonar \
  --description "colima [profile=sonar]" --docker "host=unix://$HOME/.colima/sonar/docker.sock"

# 4. 把 image 寫進 terraform/terraform.tfvars，然後 apply
#    monitor_image = "asia-east1-docker.pkg.dev/techcenter-dev/cdc-poc-monitor/monitor:v1"
cd terraform && terraform plan && terraform apply && cd ..

# 5. 先手動觸發一次確認正常（Cloud SQL 要開機）
gcloud scheduler jobs run cdc-poc-monitor-check --location=asia-east1 --project=techcenter-dev

# 6. 確認 log 正常後，恢復定時排程（或用 /poc-power on）
gcloud scheduler jobs resume cdc-poc-monitor-check --location=asia-east1 --project=techcenter-dev
```

改了 `monitor-app/` 的程式後，換一個新的 TAG 重複步驟 1–4 即可。

查看監控程式的 log：

```bash
gcloud logging read 'jsonPayload.component="cdc-monitor" AND jsonPayload.scenario:*' \
  --project=techcenter-dev --freshness=1h --limit=10 \
  --format="table(timestamp,severity,jsonPayload.scenario,jsonPayload.summary)"
```

| 常見錯誤 | 原因 | 解法 |
|---|---|---|
| `Cannot connect to the Docker daemon` | colima VM 沒啟動，或沒設 `DOCKER_HOST` | 重跑步驟 1 |
| `docker push` 出現 `denied` / `unauthorized` | 沒登入，或 access token 過期 | 重跑步驟 2 的 `docker login` 那行 |
| `docker push` 出現 403 / VPC Service Controls | 本機推送被 perimeter 擋 | 跟 Claude Code 說，改用 Cloud Build |
| Cloud Run 啟動失敗 `exec format error` | image 架構不對 | build 時要加 `--platform linux/amd64` |

### 本機測試

```bash
cd monitor-app

# 單元測試（只需標準函式庫）
python3 -m unittest discover -s tests -t . -v

# 本機跑完整檢查（Cloud SQL 要開機；DRY_RUN 不會真的 resume / backfill）
python3.12 -m venv .venv && .venv/bin/pip install -r requirements.txt
export PROJECT_ID=techcenter-dev STREAM_ID=cdc-poc-stream BQ_DATASET=cdc_poc \
  INSTANCE_CONNECTION_NAME=techcenter-dev:asia-east1:cdc-poc-sqlserver-59b5 \
  DB_PASSWORD_SECRET=cdc-poc-db-monitor-password \
  GOOGLE_CLOUD_QUOTA_PROJECT=techcenter-dev DRY_RUN=true
.venv/bin/python main.py          # Terminal 1
curl -X POST localhost:8080/check # Terminal 2
```

## 斷線情境

| 代號 | 情境 | 製造方式 | 恢復方式 |
|---|---|---|---|
| A | 網路斷線 | `allow_datastream = false` | 改回 true → resume |
| B | 帳密失效 | 修改 datastream DB 帳號密碼 | 更新 connection profile → resume |
| C | 來源 DB 停機 | activation policy 設 NEVER | 開機 → resume |
| D | 人為暫停 | 手動 pause stream | resume |
| E | 斷線超過 CDC retention | retention 調短 + 長時間斷線 | resume + backfill |
| F1 | 表被 DROP 後重建 | 對 `orders` DROP + CREATE | 重開 table CDC → 清 BQ 該表 → backfill |
| F2 | 新增資料表 | CREATE 新表並寫入 | 開 table CDC →（必要時）backfill |
| F3 | 加欄位 | `ALTER TABLE ... ADD` | 重建 capture instance →（必要時）backfill |
| G | 整個 DB 刪除後重建（客戶實際做法） | `DROP DATABASE` → 重建 | 重開 DB / 表 CDC → 清 BQ → 全部 backfill |

恢復分三個層級：**1. Resume**（監控程式自動）→ **2. 逐表修復**（重開 CDC、backfill 單表）→ **3. 整個重建**（砍 dataset 全部 backfill，最後手段）。細節見 [CLAUDE.md](CLAUDE.md)。

詳細步驟與紀錄見 [docs/scenarios.md](docs/scenarios.md)。

## 費用控制

本 PoC 一律採用最小可行規格，只驗證斷線、偵測、恢復的邏輯，不測效能。

- **Cloud SQL SQL Server Standard 是主要成本**（SQL Server 授權按 vCPU 計費）：使用最小 tier、單一 zone、不開 HA。
- **不測試時**：用下方的 `poc-power` skill 一鍵關機（Cloud SQL 關機、pause stream、pause Scheduler）
- **看實際花費**：GCP Console → Billing → Reports，用 label `purpose = poc` 篩選
- **測試全部結束後**：在 `terraform/` 執行 `terraform destroy`。state bucket 可保留或另外刪除。

## Claude Code Skills

專案內建的 [Claude Code](https://claude.com/claude-code) skill 放在 `.claude/skills/`，在本 repo 開啟 Claude Code 即可使用（新增 skill 後需重開 Claude Code 才會載入）。

### `poc-power`：一鍵開關機、刪除、重建

不測試時把會持續計費的資源關掉或整個刪除，要測試時再打開或建回來。

| 指令 | 也可以直接說 | 動作 |
|---|---|---|
| `/poc-power off` | 「下班了幫我關機」 | 關機 |
| `/poc-power on` | 「我要開始測了」 | 開機 |
| `/poc-power status` | 「PoC 現在開著嗎」 | 只查狀態，不變更 |
| `/poc-power destroy` | 「把 PoC 整個刪掉」 | 整個刪除（資料無法復原） |
| `/poc-power rebuild` | 「幫我重建 PoC」 | destroy 後整套建回來 |

**關機 vs 刪除怎麼選**：

| | `off` 關機 | `destroy` 刪除 |
|---|---|---|
| 不用時費用 | 每天幾塊台幣（磁碟、IP、Secrets） | 幾乎 0（只剩 state bucket） |
| 恢復時間 | `on`：1–3 分鐘 | `rebuild`：30–40 分鐘 |
| 資料與設定 | 保留 | 全部重來（DB 資料、BQ 資料、密碼、image） |
| 部門 `cloud-resource-monitor` 告警 | 持續 | 停止 |
| 適合 | 每天下班、隔幾天才測、開發期間 | 超過一週不碰、PoC 結束 |

`rebuild` 依序：`terraform apply` → 執行 `sql/01`、`02` → 啟動 stream → build / push monitor-app image。尚未實作的 Phase 會自動跳過。

**on / off 管理的資源**（尚未建立的會自動跳過）：

| 資源 | 關機方式 | 開機方式 |
|---|---|---|
| Cloud Scheduler job | pause | resume |
| Datastream stream | pause（只處理 `RUNNING`） | resume（只處理 `PAUSED`；`NOT_STARTED` 不會自動啟動） |
| Cloud SQL | `terraform.tfvars` 的 `activation_policy` 改 `NEVER` + `terraform apply` | 改回 `ALWAYS` + `terraform apply` |

**行為說明**：

- 關機順序 Scheduler → stream → Cloud SQL，開機反過來，避免監控程式在過程中誤判斷線、自動 resume。
- Cloud SQL 一律透過 Terraform 修改，不用 gcloud 直接改，避免 state drift。
- apply 前會先跑 `terraform plan`，確認只有 `activation_policy` 一個變更並詢問確認；plan 若有其他變更會停止，不會 apply。
- `destroy` / `rebuild` 同樣先跑 plan，確認只有刪除 / 只有新增，列出摘要並詢問確認後才執行。state bucket 不會被刪。
- 每個會改動資源的指令仍會跳出 Claude Code 權限確認。
- **測試情境 C（來源 DB 停機）時不要用 `off`**：情境 C 需要 stream 與 Scheduler 繼續運作，請直接修改 `terraform.tfvars` 的 `activation_policy`。

## 安全注意事項

- 密碼由 Terraform `random_password` 產生並存進 Secret Manager，不寫在 tfvars、程式碼或 commit 中。
- 密碼仍會出現在 Terraform state，state bucket 需限制存取權限。
- `*.tfstate`、`terraform.tfvars` 已列入 `.gitignore`。
