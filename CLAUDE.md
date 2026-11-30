# Datastream CDC 斷線偵測與自動恢復 PoC

## 專案目的

模擬客戶環境：地端 SQL Server 透過 Datastream (CDC) 將資料同步到 BigQuery。
本 PoC 用 Cloud SQL for SQL Server 取代地端 DB，並：

1. 製造來源 DB 與 Datastream 之間的各種斷線情境（含 DDL / 整個 DB 重建造成的 CDC 失效）
2. 用 Cloud Run (Python) 偵測斷線
3. 自動恢復 stream，必要時 backfill，確認資料完整進到 BigQuery

**驗收標準**：每個情境斷線期間持續寫入資料，恢復後 SQL Server 與 BigQuery 的筆數、最大 ID、最大時間一致。

### 範圍外

- 效能 / 大量資料壓力測試
- Private IP、VPN 等正式環境連線方式（PoC 只用 Public IP）
- 串 email / Chat 等通知管道（PoC 通知 = 結構化 log）
- 移植到客戶實際環境

## 基本資訊

- GCP project id：`techcenter-dev`
- Region：以變數 `region` 管理，預設 `asia-east1`
- IaC：Terraform（google / google-beta provider ~> 8.12），state 放 GCS backend：bucket `techcenter-dev-tfstate-cdc-poc`、prefix `datastream-cdc-poc`（bucket 用 gcloud 手動建，不用 Terraform 管）
- 監控程式：Python 3.12，部署在 Cloud Run，由 Cloud Scheduler 定時觸發

### 已部署資源（Phase 1）

- Cloud SQL：`cdc-poc-sqlserver-59b5`，SQLSERVER_2022_STANDARD、`db-custom-1-3840`、ZONAL、PD_SSD 10GB、無備份
- DB：`pocdb`；DB 帳號三個（密碼皆在 Secret Manager `cdc-poc-db-<user>-password`）：
  - `sqlserver`：管理帳號（root）
  - `datastream`：Datastream connection profile 專用
  - `monitor`：監控程式專用（寫 heartbeat、讀 CDC 狀態），與 datastream 分開，情境 B 才不會互相影響
- BigQuery dataset：`cdc_poc`（asia-east1）
- 所有資源有 label `purpose=poc`、`project=datastream-cdc-resilience`

## 架構

```
Cloud SQL (SQL Server Standard, CDC enabled)
    │ Datastream (CDC, change tables)
    ▼
BigQuery dataset

Cloud Scheduler ──(OIDC)──▶ Cloud Run 監控服務
    ├─ Datastream API：stream state、各 stream object 錯誤
    ├─ 來源 DB 連線檢查
    ├─ 來源各表 CDC 狀態檢查（is_tracked_by_cdc、capture instance 欄位）
    ├─ canary：寫 heartbeat 表 → 查 BigQuery 最新時間
    └─ 異常 → 依恢復層級處理 → 結構化 log
```

## 目錄結構

```
.
├── CLAUDE.md
├── README.md
├── .claude/skills/poc-power/  # 一鍵開關機 skill
├── terraform/
│   ├── backend.tf
│   ├── providers.tf
│   ├── variables.tf
│   ├── terraform.tfvars.example
│   ├── outputs.tf
│   ├── apis.tf
│   ├── secrets.tf        # random_password + Secret Manager（Phase 1）
│   ├── cloudsql.tf
│   ├── bigquery.tf
│   ├── datastream.tf
│   └── monitor.tf        # SA、IAM、Artifact Registry、Cloud Run、Scheduler
├── sql/
│   ├── 01_schema.sql         # 建 orders、heartbeat 表（皆需 primary key）
│   ├── 02_enable_cdc.sql     # 開 DB / table 層 CDC、設定 datastream / monitor 帳號 DB 權限
│   ├── 03_load_loop.sql      # 測試用持續寫入 orders
│   ├── 04_scenario_f.sql     # 製造情境 F1–F3（DROP+CREATE、新表、加欄位）
│   ├── 05_reenable_cdc.sql   # 恢復用：檢查並重開 DB / table CDC、重建 capture instance
│   └── 06_scenario_g.sql     # 製造情境 G（DROP DATABASE → 重建 DB、表、資料）
├── monitor-app/          # Cloud Run 程式 + Dockerfile
├── ops/                  # 維運工具（cdc_resync.sh：整個重來）
└── docs/
    └── scenarios.md      # 斷線情境測試步驟、手動恢復手冊、比對查詢、紀錄表
```

## 重要設計決策（不要擅自改）

1. **Cloud SQL 版本必須是 SQL Server Standard 或 Enterprise**，不可用 Express（沒有 SQL Server Agent，CDC 無法運作）。規格用最小可行的 tier（已驗證 `db-custom-1-3840` 可用）。
2. **連線方式：Public IP + authorized networks**。Datastream IP 用 data source `google_datastream_static_ips` 取得，不要寫死。
3. **CDC 不能用 Terraform 開啟**，必須跑 `sql/` 下的 T-SQL。
   - Cloud SQL 上開 **DB 層** CDC 要用 `EXEC msdb.dbo.gcloudsql_cdc_enable_db '<db>'`，不是 `sys.sp_cdc_enable_db`（客戶地端則是 `sys.sp_cdc_enable_db`）。
   - **Table 層** CDC 兩邊都用 `sys.sp_cdc_enable_table`。
4. **Stream 啟動分兩階段**：Terraform 建立 stream 時為 `NOT_STARTED`；跑完 CDC SQL 後由使用者用 `gcloud datastream streams update <stream> --location=<region> --state=RUNNING --update-mask=state` 手動啟動。Terraform 只負責建立 stream，不管 state。
5. **Stream 加 `lifecycle { ignore_changes = [desired_state] }`**，避免 Cloud Run 自動 resume 後與 Terraform 產生 drift。
6. **斷線模擬由變數控制**：`allow_datastream`（bool）決定 authorized_networks 是否包含 Datastream IP；`activation_policy`（ALWAYS / NEVER）控制開關機。網路層、設定層由 Terraform 負責；Cloud Run 只負責 stream 層的 resume / backfill 與 log，不改 Cloud SQL 設定。
7. **密碼**：用 `random_password` 產生，存進 Secret Manager。不要寫在 tfvars、程式碼或 commit 裡。注意密碼仍會出現在 state，所以 state bucket 要限制權限。
8. **最小權限**：Cloud Run SA 只給需要的 role（Datastream Admin、BigQuery Data Viewer + Job User、Cloud SQL Client、Secret Manager Secret Accessor）。Scheduler 用獨立 SA，只給 `roles/run.invoker`。監控程式的 DB 帳號 `monitor` 只給寫 heartbeat、讀 CDC metadata 的權限，**不給開 CDC 的權限**。
9. Cloud Run image 由 Artifact Registry 提供；image 尚未建好前，用變數帶入 placeholder image。
10. **Datastream → BigQuery 使用 merge 模式**，所有來源表必須有 primary key，backfill 才不會產生重複資料。
11. **BigQuery data freshness 設 60 秒**（預設 15 分鐘會讓 heartbeat 誤判），監控門檻維持 15 分鐘。
12. **情境 B 恢復由 Terraform 更新 connection profile 密碼**，Cloud Run 只負責 resume。做法：`terraform apply -replace='random_password.db["datastream"]'`，會同時更新 DB 帳號密碼、Secret Manager、connection profile。（Terraform 偵測不到 DB 端手動改的密碼，所以要用 -replace 強制換新。）
13. **Datastream 同步整個 `dbo` schema**（變數 `source_schema`），新表（情境 F2）會被納入。connection profile 與 stream 都設 `create_without_validation = true`（建立時 DB 可能關機、CDC 尚未開），實際連線問題在啟動 stream 時才會出現。

## 斷線情境（PoC 要能重現）

| 代號 | 情境 | 製造方式 | 恢復方式 | 恢復層級 |
|---|---|---|---|---|
| A | 網路斷線 | `allow_datastream = false` | 改回 true → 監控程式自動 resume | 1 |
| B | 帳密失效 | 修改 datastream DB 帳號密碼 | 更新 connection profile 密碼 → 監控程式自動 resume | 1 |
| C | 來源 DB 停機 | `activation_policy = NEVER` | 開機 → 監控程式自動 resume | 1 |
| D | 人為暫停 | 手動 pause stream | 監控程式自動 resume | 1 |
| E | 斷線超過 CDC retention | retention 調短 + 長時間斷線 | resume + 對受影響 object backfill | 1 + 2 |
| F1 | 表被 DROP 後重建（ETL / `SELECT INTO`） | 對 `orders` DROP + CREATE | 重開 table CDC → 清 BQ 該表 → backfill 該表 | 2 |
| F2 | 新增資料表 | CREATE 新表並寫入 | 開 table CDC → 確認 Datastream 收進來（必要時 backfill） | 2 |
| F3 | 加欄位 | `ALTER TABLE orders ADD ...` | 重建 capture instance → 確認新欄位同步（必要時 backfill） | 2 |
| **G** | **整個 DB 刪除後重建（客戶實際做法）** | `DROP DATABASE pocdb` → `CREATE DATABASE` + 建表 + 灌資料 | 重開 DB 層 CDC + 所有表 CDC → 清 BQ → 全部 backfill | **3** |

每個情境斷線期間都要持續寫入資料，恢復後比對 SQL Server 與 BigQuery 的筆數與最大 ID / 時間。

**情境 F 背景**：SQL Server CDC 是逐表開啟，capture instance 綁定開啟當下的欄位結構。DROP 表會連帶刪除 capture instance，重建的表沒有 CDC；新表不會自動開 CDC；新欄位不在舊 capture instance 內。開了 CDC 的表不能 TRUNCATE，所以 ETL 常改用 DROP + CREATE 而踩到 F1。Datastream 遇到這些情況的確切反應（整條 stream FAILED 或只有該 object 錯誤）需在 PoC 實測記錄。

**情境 G 背景（客戶實際情況）**：客戶地端更新資料時，會把整個 DB 刪除，再用 create 的方式重建。DROP DATABASE 會讓 DB 層 CDC、所有 capture instance、`cdc` schema、CDC Agent jobs 全部消失，Datastream 預期所有 object 都失敗（需實測）。每次更新都會發生，每次都只能用層級 3 恢復。PoC 結論除了恢復方式，也要提供客戶根本解法建議：
1. 最佳：改更新方式，不刪 DB（`MERGE`、`DELETE`+`INSERT`、staging table swap），CDC 不會斷
2. 次佳：流程不能改時，在客戶更新腳本最後自動執行「重開 DB / 表 CDC → 觸發 Datastream 全部 backfill」
3. 評估：資料本來就是整批重灌的話，定期全量匯入 BigQuery 可能比 CDC 更簡單、更省錢
- 若客戶是用 `RESTORE DATABASE` 還原，可測 `WITH KEEP_CDC` 是否能保留 CDC（Datastream 讀取位置仍可能錯亂，預期還是要 backfill）
- PoC 在 Cloud SQL 上 DROP DATABASE 會讓 Terraform 的 `google_sql_database` 產生 drift，測完需處理（重建同名 DB 後 plan 應無差異，需確認）

**情境 F 還要另外測一次「層級 3 整個重建」**，記錄層級 2 與層級 3 各自的耗時與 BigQuery 停擺時間，作為給客戶的建議依據。

### 情境 G 實測結果（2026-11-24，Phase 3 設計依據）

| 時間（UTC） | 事件 |
|---|---|
| 08:44:30 | `06_scenario_g.sql` 完成（關 CDC → DROP → CREATE → 灌回 48 筆） |
| 08:44:43 | 新 DB 寫入 ID 49–53（CDC 尚未重開） |
| 08:45:01 | **stream 變 FAILED（約 31 秒）**，不會自行恢復 |
| 08:48:42–49 | 層級 3 步驟 1：`02_enable_cdc.sql`（7 秒） |
| 08:48:56 | 寫入 ID 54–56（CDC 重開後） |
| 08:49:10 | resume → 立即 RUNNING，無任何錯誤 |
| 08:50:47 | BQ 51 筆：有 54–56，**缺 49–53**，max_id 與來源相同（56） |
| 08:51:15 | 對 orders、heartbeat 啟動 backfill |
| 08:52:37 | BQ 56 筆，與來源完全一致（筆數、max_id、PAID 筆數） |

發現：

1. **錯誤只在 stream 層**：`reason: SQLSERVER_MISSING_DATABASE`，訊息「找不到資料庫」，原始錯誤 `Cannot open database "pocdb" requested by the login`。object 層沒有錯誤。**訊息會誤導**：DB 其實存在，真正原因是 datastream 帳號在新 DB 的使用者對應消失（連 CDC 檢查都還沒到）。
2. **FAILED 可以直接 resume**，不需重建 stream。
3. **只 resume 會靜默遺失資料**：DB 重建後、CDC 重開前寫入的資料不會進 BQ，stream 無錯誤，max_id 也對得上。**比對一定要含筆數**，情境 G 恢復**一定要 backfill**。
4. backfill 不清 BQ 表也能補齊（本次重建後資料內容相同，merge upsert 即可）；資料內容不同時的殘留問題留待 F1 驗證。
5. `gcloud datastream objects start-backfill` 支援 `--sql-where-clause`，可只補缺口範圍，客戶大表可大幅節省時間與費用（寫進報告）。
7. **（2026-11-25 監控程式版重測）Datastream 在 `FAILED` 狀態下每 5 秒自動重試**，人工重開 CDC 後約 50 秒自己恢復，不需要 resume。監控程式的 resume 主要價值在 `PAUSED`；`G_SOURCE_RECOVERED` 實務上幾乎不會觸發。自動恢復後資料缺口仍在，`DATA_GAP` + backfill 才是關鍵。Datastream 自己的 stream log（`resource.type="datastream.googleapis.com/Stream"`）錯誤訊息最準確。詳見 `docs/scenarios.md`「待討論議題 0-1」。
6. Cloud SQL 限制：CDC 開著時 `sqlserver` 無法 DROP DATABASE（Msg 22902，需 sysadmin），須先 `gcloudsql_cdc_disable_db`；tempdb 自建表無法 SELECT（Msg 229）。客戶地端 sysadmin 無此限制，對 Datastream 結果相同。

## 恢復層級

| 層級 | 適用 | 動作 | 誰執行 |
|---|---|---|---|
| 1. Resume | stream PAUSED / FAILED（可恢復），來源 CDC 正常 | update stream state → RUNNING | 監控程式自動 |
| 2. 逐表修復 | 某些表 CDC 失效（F）或 CDC 資料已過期（E） | (a) 重開 table CDC / 重建 capture instance → (b) 若表被重建，清掉 BQ 該表 → (c) backfill 該 object → (d) 比對 | (a)(b) 人工；(c) 監控程式自動（E）或人工 gcloud / console（F）；(d) 人工 |
| 3. 整個重建 | 整個 DB 被重建（G）、多數表壞掉、無法判斷範圍、層級 2 後比對仍不一致 | 重開所有表 CDC → 砍 BQ dataset → 全部 backfill | 人工（最後手段） |

規則：

- **一定先開 CDC 再 backfill**，backfill 期間的變更才會被 CDC 接住。
- **砍 BigQuery 不能修好 CDC**：任何層級都要先確認來源端 CDC 正常。
- **backfill 不會刪除 BQ 中來源已不存在的舊資料**（merge 只做 upsert），表被重建時要先清 BQ 該表。此行為為推論，PoC 需實測確認；情境 E 斷線期間的 DELETE 是否會殘留也要一併確認。
- 情境 F / G 時監控程式**不自動 backfill**（避免在人工清 BQ 表之前就灌入，留下殘留資料），只偵測並在 log 寫明受影響的表與建議步驟。

## 監控程式規格（monitor-app）

- 套件：`google-cloud-datastream`、`google-cloud-bigquery`、`google-cloud-secret-manager`、`cloud-sql-python-connector[pytds]`、`flask` 或 `fastapi`
- 單一 HTTP endpoint，例如 `POST /check`，每次執行：
  1. 查 stream state，以及**每個 stream object** 的錯誤
  2. 試連來源 DB（用 `monitor` 帳號）
  3. 查來源 DB 層 CDC 狀態（`sys.databases.is_cdc_enabled`，偵測 G）與各表 CDC 狀態：`sys.tables.is_tracked_by_cdc`；capture instance 欄位與實際表欄位是否一致（偵測 F3）；Datastream 設定要同步但沒開 CDC 的表（偵測 F1 / F2）
  3b. 比對 SQL Server 與 BigQuery 的**筆數**（不能只看 max id，情境 G 實測 max id 相同但缺 5 筆）。BQ 表名為 `dbo_<table>`
  4. 寫一筆 heartbeat，查 BigQuery heartbeat 最新時間，超過門檻（變數，預設 15 分鐘）視為異常。**heartbeat 偵測不到單表問題**，所以第 1、3 步必須做
  5. 判斷邏輯：
     - 來源連不上 → 不 resume，只記 log
     - **stream FAILED 且 `reason = SQLSERVER_MISSING_DATABASE`，或 DB 層 CDC 失效（`sys.databases.is_cdc_enabled = 0`）→ 判定為 G**：不 resume（resume 前提是 CDC 已重開，否則會反覆失敗）、不自動 backfill；log 寫明層級 3 手動步驟。監控程式連 `pocdb` 失敗時要改連 `master` 查 `sys.databases`，區分「DB 不存在 / 使用者對應消失」與「整台連不上」
     - **人工重開 CDC 並 resume 後，必須 backfill**：即使 stream RUNNING 且無錯誤，重建後到 CDC 重開前的資料不會進 BQ（實測）
     - 某些表 CDC 失效（F）→ 不 resume 該表、不自動 backfill；log 寫明表名與層級 2 手動步驟
     - 來源 OK 且 stream 為 FAILED / PAUSED → resume（層級 1）
     - 斷線時間超過 CDC retention（E）→ 對受影響 object 啟動 backfill
     - **避免 resume 風暴**：情境 A 時監控程式經 connector 連得上 DB，但 Datastream 連不上；resume 失敗要有冷卻時間 / backoff，並參考 stream 錯誤類型
     - `FAILED_PERMANENTLY` 無法 resume，只記 log
  6. 「斷線時間」以 BigQuery 最新 heartbeat 距今時間估算（Cloud Run 無狀態）
  7. 輸出結構化 log（JSON），方便在 Cloud Logging 查詢。PoC 階段「通知」= 結構化 log
- 所有設定（project、region、stream id、門檻、retention、冷卻時間）用環境變數，不寫死

## 待確認事項

已確認（2026-11-24）：stream 用 gcloud 手動啟動、data freshness 60 秒、情境 B 由 Terraform 更新密碼（已寫入設計決策 4、11、12）。

客戶回覆：「Create 造成 CDC 斷線」= 更新資料時把**整個 DB 刪除，再用 create 的方式重建** → 情境 G。仍待客戶補充：

| 問題 | 為什麼需要 |
|---|---|
| 重建方式是 `CREATE DATABASE` + 建表腳本，還是 `RESTORE DATABASE` 還原備份？ | 決定 PoC 怎麼模擬；`RESTORE` 可測 `KEEP_CDC` |
| 多久做一次？ | 決定每次層級 3 恢復的可接受時間 |
| DB 多大？ | 決定全部 backfill 的耗時與費用 |
| 更新流程能不能改？（自有腳本或廠商系統） | 決定建議根本解法 1 或 2 |

## 工作規則

- **不要自行執行 `terraform apply` 或 `terraform destroy`**。可以跑 `terraform fmt`、`terraform validate`、`terraform plan`，apply 前先列出變更摘要讓使用者確認。
- 不要執行會改動 GCP 實際資源的 `gcloud` 指令，除非使用者明確要求。
- 一次只做一個 Phase，完成後停下來說明做了什麼、下一步是什麼。
- Datastream / Cloud SQL 的 Terraform 欄位若不確定，先查 provider 文件（可用 `terraform providers schema -json` 查本機 schema），不要猜。
- 回覆使用繁體中文，技術名詞保留英文。
- 執行 Terraform 前要 `export GOOGLE_CLOUD_QUOTA_PROJECT=techcenter-dev`（VPC Service Controls，否則 403）。
- 本機 Claude Code 的 Bash 環境 PATH 沒有 gcloud，需先 `export PATH=/Users/jessie.kuo/Documents/google-cloud-sdk/bin:$PATH`。
- SQL 腳本透過 `cloud-sql-proxy --quota-project techcenter-dev` + `sqlcmd` 執行，方式寫在 README「執行 SQL 腳本」。
- 開關機 skill `.claude/skills/poc-power` 依賴 Terraform outputs：`sql_instance_name`、`datastream_stream_id`（Phase 2 要加）、`scheduler_job_name`（Phase 4 要加）。名稱不要改。
- `terraform destroy` 只在使用者透過 `/poc-power destroy` 明確要求、且看過 plan 摘要並確認後才可執行。
- **每完成一個 Phase，要檢查 `/poc-power rebuild` 的步驟是否需要更新**（例如 Phase 2 的 `sql/` 執行方式、Phase 4 的 image build / push 方式要寫進 README「部署流程」，rebuild 會照 README 執行）。
- 部門的 `cloud-resource-monitor` 會因為 project 內有 Cloud SQL instance 每天告警（門檻 0，關機也算），屬預期內，PoC 結束 destroy 後停止。
- 不測試時用 `/poc-power off` 關機省錢；測情境 C 時不要用 `off`（stream 與 Scheduler 需持續運作）。

## 客戶定案後再做（2026-11-30 決定）

- **客戶版重開 CDC 腳本**：改寫 `sql/02_enable_cdc.sql` → `sys.sp_cdc_enable_db`（非 Cloud SQL 專用指令）、DB 名參數化、自動找所有有 PK 的表逐一開 CDC、帳號名稱改客戶實際值（含 DB 重建後重建使用者對應）。B2 人工跑、B1「腳本加一步」、B1「Agent 排程」共用同一支。Cloud SQL 無法執行 `sys.sp_cdc_enable_db`，需在客戶環境或自建 SQL Server 驗證。約 1 小時
- **通知管道**（B2 必要）：PoC 通知 = Cloud Logging 結構化 log；正式導入改串 email / Chat 或 Cloud Monitoring 告警
- 監控程式補「來源有 CDC 的表 vs Datastream stream object 清單」比對（情境 H 實測：表改名是盲點，2026-11-30；若客戶會改表名才做）

## 實作階段

1. ✅ Phase 1：provider、backend、APIs、secrets、Cloud SQL、BigQuery（已部署）
2. ✅ Phase 2：Datastream connection profiles + stream（NOT_STARTED，merge 模式，freshness 60 秒，output `datastream_stream_id`）、`sql/01`–`06` 腳本（2026-11-24 驗證完成：stream RUNNING、7 項 validation 全 PASSED、orders 兩邊筆數 / max id / max updated_at 一致）
   - BigQuery 表名為 `<schema>_<table>`，例如 `cdc_poc.dbo_orders`（自動以 primary key 做 clustering）；監控程式與比對查詢要用這個名稱
   - Cloud SQL 上 Datastream **不需要** msdb sysjobs 與 VIEW SERVER STATE（驗證 PASSED）
   - 已實測（2026-11-24）：`02` 在 Cloud SQL 上 DB / 表 CDC、db_owner + db_denydatawriter 成功；msdb sysjobs（Msg 15151）與 VIEW SERVER STATE（Msg 4613）`sqlserver` 無權授予，已改成 TRY/CATCH 印 WARNING 略過。Datastream 是否需要這兩項，以啟動 stream 的驗證結果為準
   - 開 CDC 後 SQL Server 會在 `dbo` 自動建立系統表 `systranschemas`（無 CDC），stream 已用 `exclude_objects` 排除；監控程式的逐表 CDC 檢查也要忽略它
   - 已實測：`06` 需先 `gcloudsql_cdc_disable_db` 才能 DROP；備份改放 `pocdb_g_backup`；加 `:on error exit` 與失敗時切回 MULTI_USER
3. ✅ Phase 3：monitor-app 程式 + Dockerfile（含逐表 CDC 檢查、恢復層級判斷、resume backoff）（2026-11-24 完成：18 個單元測試通過；本機 DRY_RUN 對真實環境驗證：stream PAUSED → `STREAM_DOWN`、stream RUNNING → `HEALTHY`，Cloud SQL Connector / Secret / Datastream / BQ 權限皆正常）
   - heartbeat 延遲量的是「上一輪」寫入的 heartbeat，正常值 ≈ 排程間隔 + freshness 60 秒 → **Scheduler 間隔必須明顯小於 HEARTBEAT_THRESHOLD_MIN（15）**，Phase 4 設每 5 分鐘
   - SQL Server 重開機後 IDENTITY 會跳號（實測 56 → 10057），屬正常；筆數比對不受影響
   - 結構：`app/decide.py`（純函式判斷，單元測試在 `tests/test_decide.py`）、`app/datastream_ops.py`、`app/source_db.py`、`app/bq_checks.py`、`app/check.py`（串接）、`main.py`（Flask，`POST /check`、`GET /healthz`）
   - 冷卻時間以 stream 的 `update_time` 判斷（Cloud Run 無狀態）；筆數缺口以「來源 pk <= BQ max pk 的筆數」對比 BQ 筆數，避開還在路上的新資料
   - 情境 G 只依來源 DB 實際狀態判定；stream 上的 `SQLSERVER_MISSING_DATABASE` 會留到 resume 為止，來源已修好時判定 `G_SOURCE_RECOVERED` → resume + 提醒 backfill
   - `02_enable_cdc.sql` 的 monitor 權限改為 `GRANT SELECT ON SCHEMA::dbo`（比對所有表的筆數，含新表）
   - Phase 4 部署時 Cloud Run SA 需要：Datastream Admin、BigQuery Data Viewer + Job User、Cloud SQL Client、Secret Manager Secret Accessor（monitor 密碼）
4. ✅ Phase 4：monitor.tf（SA、IAM、Artifact Registry、Cloud Run、Scheduler，output `scheduler_job_name`）（2026-11-24 已部署並在雲端驗證：情境 D 由 Scheduler 觸發的 Cloud Run 自動 resume 成功）
   - BigQuery dataViewer 給在 dataset 層級（比設計決策 8 的 project 層級更窄）；Secret Accessor 只給 monitor 密碼
   - Cloud Run：max 1 instance、concurrency 1、cpu_idle、不開放 allUsers；Scheduler 用獨立 SA + OIDC
   - Scheduler 建立時 `paused = true` 並 `ignore_changes = [paused]`，之後由 poc-power / gcloud 控制
   - image：本機 Docker build（`--platform linux/amd64`）push 到 Artifact Registry，寫進 tfvars `monitor_image`；若 VPC-SC 擋 docker push，改用 Cloud Build
   - Artifact Registry cleanup policy 只保留最近 5 個版本
   - Scheduler 不要寫 `retry_config { retry_count = 0 }`：API 不儲存 0，會造成永久 drift
   - image build 實際做法（使用者硬碟只剩約 46GB，要求不留痕跡）：沿用既有 colima profile `sonar`（`colima start sonar`，用 `DOCKER_HOST=unix:///Users/jessie.kuo/.colima/sonar/docker.sock`），`DOCKER_BUILDKIT=0` 舊版 builder（不留 BuildKit 快取），臨時 `DOCKER_CONFIG` 登入（不寫進 `~/.docker/config.json`）；push 後只刪 build 前快照沒有的 image、`fstrim`、`colima stop sonar`、`docker context use default`，並重建被 colima stop 移除的 `colima-sonar` context。docker push 到 Artifact Registry 沒有被 VPC-SC 擋
   - ✅ **Phase 2 驗證完、寫 Phase 3 之前，先手動測一次情境 G**（已完成，結果見「情境 G 實測結果」）（客戶實際問題）：記錄 Datastream 的實際反應（stream state、object 錯誤訊息、BigQuery 變化）與 `06` 在 Cloud SQL 上能否執行。Phase 3 的偵測邏輯依此結果設計。
5. Phase 5（進行中）：`docs/scenarios.md`：情境 A–G 測試步驟、層級 2 / 3 手動恢復手冊、SQL Server 與 BigQuery 比對查詢、紀錄表（含層級 2 vs 3 耗時比較）
6. ✅ Phase 6（2026-11-25 草稿、2026-11-30 定稿；客戶回覆後再更新方案定案部分）：**分析報告**：技術版 `docs/report.md`；給 PM / 客戶的精簡版為 Claude Docs 分享文件「Datastream CDC 斷線 PoC 結論與建議」（https://claude.ai/artifact/2DdKzW37RQy8eNp7GC5aQs ，預設私人，需使用者自行分享）（**正式版本是 `docs/report-summary.md`** + `docs/images/decision-flow.png`，線上版是分享用副本；任一邊有改，同一次就要同步另一邊）；待客戶確認的問題 `docs/customer-questions.md`
   - **先盤點 `docs/scenarios.md`「待討論議題」**（使用者要求最後一起討論），例如：Datastream 錯誤代碼會誤導人（G：`SQLSERVER_MISSING_DATABASE`、A：`WRONG_HOSTNAME`）→ 錯誤代碼對照表、監控程式交叉檢查
   - 各情境實測結果：能否自動恢復、恢復耗時、資料遺漏 / 重複、BigQuery 停擺時間
   - 情境 G 建議：比較「改更新流程」「更新流程最後自動重建 CDC + backfill」「改整批匯入」的成本、複雜度、風險，給出推薦方案
   - 落地建議：哪些可全自動、哪些必須人工、人工部分的操作手冊
7. Phase 7（方向已調整，2026-11-25）：**對齊主管想法：CDC 接回來時自動整個重來**
   - 背景：主管原意是「CDC 中斷、接回來時整個 dataset 重來」。原規劃的「逐表自動 backfill」（舊選項 A）較複雜且偏離，改為整個重來
   - 目標流程：監控程式偵測 G → 等來源 CDC 重開（客戶重建腳本或人工跑 `sql/02`；GCP 端無 sysadmin 無法代做）→ **監控程式自動觸發整個重來**（清空 `cdc_poc` 的 `dbo_*` 表 → 全部 backfill → 比對筆數）
   - 步驟：
     1. 實測 `ops/cdc_resync.sh`（搭配情境 G）
     2. ✅（2026-11-27 程式完成）改寫成 Cloud Run Job：`monitor-app/app/resync.py`（`python -m app.resync`），與監控程式共用 image；`terraform/resync.tf`（獨立 SA `cdc-poc-resync`，只有它有 `cdc_poc` dataEditor；Job timeout 3600s、max_retries 0）
     3. ✅（2026-11-27 程式完成）監控程式觸發 Job：觸發條件 = 來源 DB / 表 CDC 都正常（G、F 檢查通過）且出現 `DATA_GAP`、`FAILED_PERMANENTLY` + `SQLSERVER_CDC_LOST_RECORDS`、或 `G_SOURCE_RECOVERED`。防呆：`AUTO_RESYNC`（tfvars `monitor_auto_resync`，預設 false）、Job 執行中 → `RESYNC_IN_PROGRESS` 不判斷、上次觸發 30 分鐘內 → `*_AFTER_RESYNC` 不再觸發（`monitor_resync_cooldown_min`）。監控 SA 只有該 Job 的 `run.invoker` + `run.viewer`，本身仍不能寫 BigQuery。`app/job_ops.py`；單元測試 `tests/test_decide_resync.py`（共 31 個測試通過）
     - ✅（2026-11-27）build image v2、apply（9 add / 1 change）；端到端實測進行中
     - **盲點（端到端實測發現，已記入 `docs/scenarios.md` 待討論議題 5）**：遺失的是最新資料時，筆數比對（pk ≤ BQ 最大 pk）抓不到；有持續寫入時延遲 1–2 輪，**沒有新寫入時永遠抓不到**。改進方向：記住「剛發生過 G」→ CDC 恢復就直接觸發整個重來（對應主管想法）／比對總筆數持續不一致／寫標記資料
     - **端到端實測（2026-11-27 16:00–16:46）**：監控程式判定 `G` 正確且未亂動；人工 `02` 後 8 輪都 `HEALTHY`，**未觸發整個重來**，BQ 實際少 8 筆（DB 重建後 5 筆 + CDC 重開後 3 筆：Datastream 自動恢復時從恢復當下位置讀，跳過中間變更）。→ **「記住剛發生過 G，CDC 恢復就直接整個重來」升級為必做**（需在 Cloud Run 外存狀態）
     - ✅ 手動觸發雲端 Job 驗證（2026-11-27 17:34）：約 2.5 分鐘、orders 886 / 886 逐筆一致，Job 在雲端正常運作
     - ✅ **補盲點完成並端到端驗證（2026-11-30）**：v3 部署、基準 Job 12:18；**3a 慢慢修**（G → 自動觸發 Job 等待 → 人工 02 → Job 自動整個重來，894/894 逐筆一致）、**3b 馬上修**（重建 8 秒後就重開 CDC，監控以 `DB_REBUILT` 觸發，899/899 逐筆一致），兩者都在下一輪監控（≤ 5 分鐘）觸發、成功後不重複觸發。詳見 `docs/scenarios.md`。✅ 報告已定稿（2026-11-30，含議題 6、7：B1 三種重開 CDC 做法、B3 從 GCP 整批拉）
       - 實作細節：DB 年齡用 `DATEDIFF(SECOND, create_date, GETDATE())` 在 SQL Server 端算（與時區無關），與「上次成功整個重來距今分鐘數」比較；`job_ops.status()` 回傳 (running, 上次任何開始, 上次成功開始)；冷卻只用「上次任何開始」且只套用在推測型觸發（DATA_GAP / LOST_RECORDS / G_SOURCE_RECOVERED），G / DB_ACCESS_DENIED / DB_REBUILT 不受冷卻；新判定 `DB_REBUILT`、`G_WAITING_FOR_CDC`；Job 步驟 1 等待模式（`_source_not_ready`，有單元測試）
     - **下次（補盲點，2026-11-27 討論定案）**：不另存狀態，改成「**偵測到 G 就立刻啟動整個重來 Job，由 Job 等 CDC 恢復**」——Job 正在執行本身就是記憶
       - `app/resync.py`：步驟 1 改為等待模式：來源 DB / 表 CDC 未恢復時每 30 秒檢查一次，最多 `WAIT_FOR_CDC_MIN`（預設 120 分鐘），恢復後才繼續清空 → backfill → 比對；逾時則結束並寫 ERROR log（**等待期間絕不動 BigQuery**）
       - **觸發條件改良（使用者追問「穩嗎」後發現的問題）**：監控每 5 分鐘一輪，若客戶重建腳本馬上重開 CDC，「G 狀態」可能只維持幾秒，監控看不到 G → 不會觸發。改用**來源 DB 的建立時間** `sys.databases.create_date`：**DB 建立時間 > 最近一次整個重來 Job 的開始時間** → DB 在上次修好後又被重建 → 觸發。不受時間差影響、不用另存狀態（上次重來時間從 Job execution 紀錄查）
       - 部署後要**先手動觸發一次 Job 當基準**，否則沒有 execution 紀錄時會多跑一次整個重來
       - `app/source_db.py`：observe 時一併讀 `create_date`（monitor 帳號可從 master 的 `sys.databases` 讀到）
       - `app/decide.py`：觸發條件 =「DB 建立時間 > 上次整個重來開始時間」**或** `G`（DB 層 CDC 關閉 / DB 不存在），且 `AUTO_RESYNC` 開啟、Job 未執行、不在冷卻 → `ACTION_RESYNC`；Job 執行中且仍是 G → 新判定 `G_WAITING_FOR_CDC`（severity ERROR，manual steps 照列「請跑 sql/02」，維運人員仍看得到）；`F` 維持人工；原本的 `DATA_GAP` / `STREAM_LOST_RECORDS` 觸發保留作為補充
       - `terraform/resync.tf`：Job timeout 調大（例如 10800s）、加 env `WAIT_FOR_CDC_MIN`
       - 單元測試：G 觸發 / 等待中不重複觸發 / 冷卻 / 開關關閉維持原行為
       - 預估：寫程式 + 單元測試約 1 小時（不用開機）；build v3 + apply 約 30 分鐘；端到端實測約 1 小時（要開機）
       - 之後：更新報告（正式版本 + 線上版 + 技術版），把「偵測 → 自動整個重來」寫成 Plan B 核心流程
     4. ✅ 端到端實測：DB 重建 → 人跑一支 SQL → 其餘全自動（2026-11-30）
     5. ✅（2026-11-30）更新報告（正式版本 `docs/report-summary.md` + 線上版 + `docs/report.md`）：把「偵測 → 自動整個重來」寫成 Plan B 核心流程，補上工具說明
   - 權限：監控 / Job 的 SA 需 `cdc_poc` dataset 層級 `bigquery.dataEditor`（TRUNCATE）、既有 Datastream Admin；DB 只需 monitor 唯讀帳號
   - 不清表 backfill（避免 BQ 空窗）列為後續優化，不在本 Phase 必做
   - F3 維持人工（重建 capture instance 會 `FAILED_PERMANENTLY`）
   - **整個重來工具 `ops/cdc_resync.sh`**（2026-11-25 **步驟 1 完成：搭配情境 G 實測成功，約 3 分鐘比對一致**；詳見 `docs/scenarios.md`。已處理 `FAILED_PERMANENTLY`（RunStream REST API，從最新位置）；`objects list` 不含 backfill 狀態，改逐一 `describe`）：檢查來源 DB / 表 CDC（沒開就停）→ 列出計畫並確認 → `TRUNCATE` 所有 `dbo_*` 表（不刪 dataset：Datastream 寫入目標是這個 dataset，刪了同步會失敗，且會遺失權限 / view）→ backfill 並等待 → 比對筆數。支援 `--dry-run`、`--yes`
