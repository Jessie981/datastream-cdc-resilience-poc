# Datastream CDC 斷線偵測與自動恢復 PoC：分析報告（技術版）

> 版本：2026-11-25 草稿、2026-11-30 定稿（Phase 7：自動整個重來端到端實測成功）。客戶回覆 [customer-questions.md](customer-questions.md) 後，更新「建議方案」的定案部分。
> 詳細測試紀錄與時間線：[scenarios.md](scenarios.md)。給 PM / 客戶的精簡版另以分享文件提供。

## 1. 摘要

客戶環境：地端 SQL Server 透過 Datastream（CDC）同步到 BigQuery。客戶回報「更新資料後 CDC 會斷線」，實際作法是**每次更新都把整個資料庫刪除再重建**。

本 PoC 以 Cloud SQL for SQL Server 模擬來源，重現 8 種情境（A、D、F1–F4、G 兩次），並部署 Cloud Run 監控程式驗證自動偵測與恢復。

**主要結論**

1. **客戶的作法（整個 DB 重建，情境 G）會造成「靜默的資料遺失」**：stream 約 30 秒失敗、恢復後看起來一切正常（無錯誤、最大 ID 相同），但重建後到 CDC 重開前寫入的資料不會進 BigQuery。只有比對筆數才發現，**一定要 backfill**。
2. **表層級的變動（F1 刪表重建、F2 新增表、F3 加欄位、F4 無主鍵）Datastream 完全不會報錯**。資料默默地少了、多了、缺欄位或變成歷史紀錄格式。**只有監控程式的逐表檢查抓得到**。
3. **網路斷線、人為暫停（A、D）可以全自動恢復，資料完整**，不需要 backfill（CDC 保留了斷線期間的變更）。
4. **Datastream 在 `FAILED` 狀態下會每 5 秒自動重試**，原因排除後約 1 分鐘內自己恢復；但「自己恢復」不代表資料完整（見結論 1）。
5. **Datastream 的錯誤代碼常常誤導**（例如網路被擋卻回報 `WRONG_HOSTNAME`），Datastream 自己的 log 與錯誤詳情才準確。
6. **重建 CDC capture instance 會讓 stream 永久失敗**（`FAILED_PERMANENTLY`），要用 RunStream（Recover）才能恢復。
7. **DB 重建後遺失的範圍無法預測，筆數比對也可能漏掉**（Phase 7 端到端實測）：遺失 8 筆，含 CDC 重開後立刻寫入的 3 筆（Datastream 自動恢復時從恢復當下位置讀）；遺失的是最新資料，`pk ≤ BQ 最大 pk` 的比對 40 分鐘都沒發現。**DB 一被重建就應整個重來，不能等缺口出現**。DB 重建也可能造成 `FAILED_PERMANENTLY`（`SQLSERVER_CDC_LOST_RECORDS`）。
8. **整個重來已自動化**（Phase 7）：Cloud Run Job `cdc-poc-resync`（清空 → 全部 backfill → 比對，雲端實測約 2.5 分鐘逐筆一致）；監控程式偵測到 DB 重建（G，或 DB 建立時間晚於上次成功整個重來）即觸發，Job 等來源 CDC 恢復後才動 BigQuery。**端到端實測成功**（2026-11-30）：「重建後 10 分鐘才重開 CDC」約 13 分鐘、「重建腳本 8 秒後就重開 CDC」約 7 分鐘，兩者都在下一輪監控（≤ 5 分鐘）自動觸發，894 / 894、899 / 899 逐筆一致，成功後不重複觸發。

**建議**：根本解法優先（A1：不刪 DB / 表，改用 `MERGE` 更新）；客戶不願調整時，採監控程式自動修復（B1）或偵測 + 一鍵修復（B2），從 GCP 整批拉（B3）作為備援。B1 唯一卡關是 DB 層 CDC 需 sysadmin 才能重開，可改由客戶腳本或客戶端排程代做（5.2）。**不論哪個方案，監控程式都必須導入。**

## 2. 測試環境

| 元件 | 設定 |
|---|---|
| 來源 | Cloud SQL for SQL Server 2022 Standard，1 vCPU / 3.75 GB，Public IP + authorized networks |
| CDC | change tables 模式（`sys.sp_cdc_enable_table`；Cloud SQL DB 層用 `msdb.dbo.gcloudsql_cdc_enable_db`） |
| Datastream | 同步整個 `dbo` schema，BigQuery merge 模式，data freshness 60 秒，`backfill_all` |
| BigQuery | 單一 dataset，表名 `dbo_<table>` |
| 監控程式 | Cloud Run（Python 3.12），Cloud Scheduler 每 5 分鐘，resume 冷卻 10 分鐘，最小權限 SA |
| 驗收標準 | 斷線期間持續寫入（INSERT / UPDATE / DELETE），恢復後 SQL Server 與 BigQuery **逐筆**一致 |

IaC 全部以 Terraform 管理，可一鍵開關機 / 刪除 / 重建（`/poc-power`）。

## 3. 情境結果總覽

| 情境 | Datastream 是否察覺 | 監控程式 | 恢復方式 | 資料結果 |
|---|---|---|---|---|
| **A** 網路斷線（32 分鐘） | ✅ 約 25 秒 `FAILED`（錯誤代碼誤導：`WRONG_HOSTNAME`） | `STREAM_DOWN`，冷卻機制有效（32 分鐘 resume 3 次） | ✅ 全自動：網路恢復後約 30 秒 `RUNNING` | ✅ 951 筆逐筆一致，不需 backfill |
| **D** 人為暫停（13 分鐘） | —（刻意暫停） | 冷卻 10 分鐘後自動 resume | ✅ 全自動：12.5 分鐘 | ✅ 421 筆逐筆一致，不需 backfill |
| **G** 整個 DB 重建（客戶實況） | ✅ 約 30 秒 `FAILED`（`SQLSERVER_MISSING_DATABASE`，訊息誤導） | 判定 `G` / `DB_REBUILT` → **自動觸發整個重來 Job**（v3） | ✅ 人工只跑 `sql/02`（重建腳本會重開 CDC 時完全自動），其餘自動：約 7–13 分鐘 | ⚠️ 不 backfill 會**靜默缺資料**；自動整個重來後 894 / 899 筆逐筆一致 |
| **F1** 表刪除重建 | ❌ **完全沒察覺** | 第一輪判定 `F` | ❌ 人工：重開 CDC → **清 BQ 表** → backfill | ⚠️ 不清 BQ 會**殘留 95 筆舊資料**；清表後 864 筆一致 |
| **F2** 新增資料表 | ❌ **不知道新表存在** | 判定 `F`，開 CDC 後判定 `DATA_GAP` | ❌ 人工：開 CDC → backfill | ⚠️ 開 CDC 後**原有資料不會自動 backfill**；backfill 後 102 筆一致 |
| **F3** 加欄位 | ❌ **完全沒察覺** | 判定 `F`（缺欄位） | ❌ 人工：重建 capture instance → **stream `FAILED_PERMANENTLY`** → RunStream → backfill | ⚠️ 筆數正確但新欄位不進 BQ；恢復後 BQ 自動加欄位，865 筆一致 |
| **H** 改名（2026-11-30） | 欄位：SQL Server 拒絕（Msg 4928）；表：❌ **完全沒察覺**（只有 stream log WARNING `SQL_SERVER_CDC_IGNORED_OBJECTS`）；DB：✅ 約 1 分鐘 `FAILED`（`SQLSERVER_MISSING_DATABASE`） | 表：`HEALTHY`（**盲點**）；DB：誤判為 `G` | 改回原名即自動恢復（表：Datastream 自動補齊；DB：CDC 擷取與 stream 自動恢復） | ✅ 改回後 904 / 909 筆逐筆一致，不需 backfill |
| **F4** 無主鍵的表 | ❌ 無錯誤 | 跳過（盲點） | —（非斷線） | ⚠️ **自動變 append-only**：來源 10 筆 → BQ 20 筆，直接查詢結果錯誤 |
| B 帳密失效、C 來源停機、E 超過 retention | 未測 | | | B / C 預期與 A 相同（Datastream 自動重試）；E 只在 stream 停超過 CDC retention（預設 3 天）時發生 |

## 4. 關鍵發現

### 4.1 「恢復」不等於「資料完整」

| 情境 | stream 狀態 | 實際資料 |
|---|---|---|
| G 恢復後 | `RUNNING`，無錯誤 | 缺 5 筆（最大 ID 卻相同） |
| F1 | `RUNNING`，無錯誤 | 少了新資料、多了舊資料 |
| F2 開 CDC 後 | `RUNNING`，無錯誤 | 缺原有的 100 筆 |
| F3 | `RUNNING`，無錯誤 | 缺一整個欄位的值 |

**只看 Datastream 狀態不夠**，必須比對資料（至少筆數，必要時逐筆）。只看最大 ID 會漏掉中間的缺口。

### 4.2 Datastream 對表層級變動沒有任何告警

F1–F4 觀察 11 分鐘以上，stream 與 object 都沒有錯誤。客戶 ETL 只要有刪表、加表、改欄位，就會默默出錯。監控程式的逐表 CDC 檢查（`is_tracked_by_cdc`、capture instance 欄位比對）是唯一的偵測手段。

### 4.3 Datastream 會自動重試 `FAILED`

G 重測時，人工重開 CDC 後**沒有任何 resume 呼叫**，stream 約 50 秒自己恢復；Datastream 的 log 顯示 `FAILED` 期間每 5 秒重試。

- 監控程式的 resume 主要價值在 `PAUSED`（人為暫停不會自己恢復）
- 情境 A 網路恢復後 30 秒就接上，很可能也是 Datastream 自己重試成功

### 4.4 錯誤代碼會誤導

| 情境 | 錯誤代碼 | 字面意思 | 真正原因 | 準確的資訊來源 |
|---|---|---|---|---|
| G | `SQLSERVER_MISSING_DATABASE` | 找不到資料庫 | DB 存在；使用者對應與 CDC 隨 DB 消失 | log：`Cannot open database ... The login failed` |
| A | `WRONG_HOSTNAME` | 主機名稱錯誤 | 主機正確；IP 被防火牆擋 | 錯誤詳情：`Connect timed out ... not blocked by a firewall` |
| F3 | `SQLSERVER_CDC_LOST_RECORDS` | 變更紀錄遺失 | 準確（capture instance 被停用） | — |

### 4.5 BigQuery 資料殘留

- **backfill 只做新增 / 更新（upsert），不會刪除來源已不存在的資料**（F1 實測 95 筆殘留）
- DB 重建時，來源已不存在的**整張表**在 BigQuery 也會殘留（G 重測）
- 表或 DB 被重建時，要先清 BQ 表（`TRUNCATE TABLE` 可直接用在 Datastream 管理的表）再 backfill；清表到 backfill 完成之間 BQ 表不完整

### 4.6 `FAILED_PERMANENTLY` 與 RunStream

停用並重建 capture instance（處理加欄位的方式）會在約 36 秒內讓 stream `FAILED_PERMANENTLY`（`SQLSERVER_CDC_LOST_RECORDS`）。一般 resume 無效，但 **RunStream**（console 的 Recover）從最新位置重新開始，41 秒恢復，之後需 backfill。gcloud 沒有對應指令，要用 API 或 console。

### 4.7 其他

- SQL Server CDC 本身不需要主鍵；但 BigQuery merge 需要，無主鍵的表自動變 append-only（F4）
- 新表的 object 不套用 stream 的 `backfill_all`（F2）
- 加欄位後 backfill，BigQuery 會自動新增欄位（F3）
- 比對要等 freshness（60 秒）之後；寫入結束 23 秒就比會誤判為遺失（D）
- Cloud SQL 與客戶地端差異：Cloud SQL 非 sysadmin，CDC 開著不能直接 DROP DATABASE（需先關 CDC）；地端 sysadmin 可直接 DROP，對 Datastream 結果相同

## 5. 建議方案

### 5.1 Plan A：根本解法（說服客戶調整流程）

> 2026-11-30 調整：原 A3（流程照舊、腳本最後加「重開 CDC → backfill」）每次更新仍會斷、仍要整個重來，不是根本解法，已併入 B1 的做法之一。

| 方案 | 做法 | 適用 | 注意 |
|---|---|---|---|
| **A1（推薦）** | 不刪 DB / 表；新資料進暫存表後 `MERGE` 到正式表 | 資料部分變動 | ❌ 不可用 rename 換表（等同 F1）；⚠️ 不建議全刪全插（CDC 不斷但每次同步整張表，費用高） |
| A2 | 不用 CDC，重建完整批匯入 BigQuery | 資料每次幾乎全換 | 失去即時性 |

### 5.2 Plan B：客戶完全不調整

共同代價：每次 DB 重建後都要整個重來，`TRUNCATE` 到 backfill 完成之間 BigQuery 為空或不完整（PoC 約數分鐘，客戶大表可能數小時）。需客戶知情同意；可排離峰，或待 5.3「不清表的 backfill」驗證後消除空窗。

| 方案 | 做法 | 疑慮 |
|---|---|---|
| **B1（主力）** | 完全不需人：「重開 CDC」也自動化（三種做法見下表），其餘由自動整個重來完成（5.5，**已實測**）。觸發條件是「DB 被重建 / CDC 被關掉」這個確定事實，誤判率低 | 「重開 DB 層 CDC 與使用者對應」需 **sysadmin** 等級（G，`sys.sp_cdc_enable_db`）；表層級 CDC（F1 / F2）需 **db_owner** |
| B2（權限退路） | 監控程式偵測 + 通知，維運人員跑一支 SQL（`02` 或 `05 MODE=fix`），清空 / backfill / 比對由整個重來 Job 自動完成（**已實測**，3a） | 恢復時間取決於人；監控程式不需 DB 高權限 |
| B3（備援） | 從 GCP 定期直接讀取來源 DB，整批寫入 BigQuery，不依賴 CDC；可與 Datastream 並存（例如每天整批對帳一次） | 資料延遲；DB 重建時讀取帳號的使用者對應也會消失，需客戶重建腳本建回或提供伺服器層級讀取權限；大表全量讀取要排離峰（未實測，見 scenarios.md 議題 7） |

讓「重開 CDC」也自動化（B1）的三種做法（scenarios.md 議題 6）：

| 做法 | 高權限在誰手上 | 客戶配合 | 狀態 |
|---|---|---|---|
| **客戶重建腳本最後加 `sp_cdc_enable_db` / `enable_table`**（推薦，原 A3） | 客戶自己的腳本 | 修改腳本 | 3b 實測：重建後 8 秒重開 CDC，監控以 `DB_REBUILT` 觸發，完全自動 |
| 客戶 DB 伺服器上的 SQL Server Agent 排程（每 1–5 分鐘檢查 `is_cdc_enabled`，沒開就開） | 客戶自己的伺服器 | 允許安裝一次排程；不改流程、不交權限 | 未實測（需在客戶地端驗證；job 需以 sysadmin 等級身分執行 `sp_cdc_enable_db`，由客戶 DBA 建立即可） |
| 給監控程式 sysadmin 帳號 | GCP 端程式 | 交出伺服器層級高權限帳號（多數企業不同意） | 技術上可行（Cloud SQL 上用 `sqlserver` 驗證過指令） |

### 5.3 待實測：不清 BigQuery 表的 backfill

backfill 會重寫來源每一筆（`datastream_metadata.source_timestamp` 更新）。完成後刪除 `source_timestamp` 早於 backfill 開始時間的列，即為來源已不存在的資料。可行的話，Plan B 的整個重來都不會造成 BigQuery 空窗。

### 5.4 修復策略：整個重來 vs 逐表修復

原則：**知道是哪幾張表出問題就逐表修復（層級 2）；全部受影響或無法確定時整個重來（層級 3）**。客戶目前的作法（G）所有表都受影響，**建議整個重來**；這與主管提出的「CDC 中斷接回後整個 dataset 重來」方向一致，差別在下列做法細節。

| 情況 | 建議 | 理由 |
|---|---|---|
| G（整個 DB 重建） | 整個重來 | 所有表都需 backfill，逐表與整批工作量相同，整批較簡單、不會遺漏 |
| F1 / F2 / F3（少數表） | 逐表修復 | 其他表正常；全部 backfill 浪費時間、費用與來源負載 |
| 範圍不明、逐表修復後比對仍不一致 | 整個重來 | 最後保險 |
| A / B / C / D（連線類） | 不需要 | Datastream 自動重試 / resume，CDC 保留變更，實測逐筆一致 |

整個重來的步驟：

1. **先重開來源 CDC**（`sql/02_enable_cdc.sql`、`sql/05_reenable_cdc.sql MODE=fix`）。只砍 BigQuery 無法修好 CDC，之後的變更仍進不來。
2. **`TRUNCATE` 每張 BigQuery 表，不要 `DROP` 整個 dataset**。
3. 對所有 object backfill（迴圈呼叫 `start_backfill_job`；大量表時注意 `max_concurrent_backfill_tasks`）。
4. 逐筆或筆數比對。

`TRUNCATE` 表與 `DROP` dataset 的資料結果相同，但 `DROP` dataset 會遺失 dataset 層級 IAM、建在上面的 view / 排程查詢 / 授權 view，以及表的分區與 clustering 設定（Datastream 重建時用預設值）；`TRUNCATE` 全部保留（F1 實測 Datastream 管理的表可以直接 `TRUNCATE`）。

`TRUNCATE` 到 backfill 完成之間 BigQuery 為空或不完整。若 5.3「不清表的 backfill」可行，步驟 2 改為 backfill 完成後刪除 `source_timestamp` 早於 backfill 開始時間的列，下游在修復期間不中斷。

### 5.5 Plan B 核心流程：自動整個重來（Phase 7）

對應主管「CDC 接回來就整個重來」。

```
監控程式（Cloud Run，每 5 分鐘）
  ├─ 偵測到 DB 重建：
  │    G（DB 層 CDC 關閉 / DB 不存在 / 使用者對應消失）
  │    或 DB 建立時間（sys.databases.create_date）晚於上次「成功」整個重來
  └─▶ 觸發 Cloud Run Job cdc-poc-resync
         1. 等來源 CDC 恢復（每 30 秒檢查，最多 WAIT_FOR_CDC_MIN=120 分鐘；等待期間不動 BigQuery）
         2. Stream 狀態處理：PAUSED → resume；FAILED → 等自動恢復；FAILED_PERMANENTLY → RunStream（最新位置）
         3. TRUNCATE dataset 內所有 dbo_* 表（不刪 dataset）
         4. 所有 object backfill，逐一 get 等待完成
         5. 等 freshness 後逐表比對筆數 → 結構化 log
```

| 設計 | 說明 |
|---|---|
| 為什麼看 DB 建立時間 | 若客戶重建腳本馬上重開 CDC，「G 狀態」可能只有幾秒，每 5 分鐘一輪的監控看不到；DB 建立時間會留下紀錄。以「DB 建立到現在幾分鐘」vs「上次成功整個重來到現在幾分鐘」比較，在 SQL Server 端計算，與時區無關 |
| 為什麼由 Job 等待 | Cloud Run 無狀態；「Job 執行中」本身就是「剛發生過 DB 重建」的記憶，不需另存狀態 |
| 防重複 | Job 執行中 → 監控判定 `G_WAITING_FOR_CDC`（CDC 未恢復）或 `RESYNC_IN_PROGRESS`，不重複觸發；整個重來成功後「上次成功」晚於 DB 建立時間 → 不再觸發 |
| 冷卻 | 只套用在推測型觸發（`DATA_GAP`、`STREAM_LOST_RECORDS`、`G_SOURCE_RECOVERED`）；DB 重建是確定事件，不受冷卻 |
| 權限 | Job 獨立 SA，只有它有 `cdc_poc` dataEditor；監控 SA 只能觸發 / 查詢 Job，本身不能寫 BigQuery；DB 只用 monitor 唯讀帳號 |
| 開關 | `AUTO_RESYNC`（tfvars `monitor_auto_resync`）預設 false；部署後須先手動跑一次 Job 當基準 |

人工只剩「重開來源 CDC」（`sql/02_enable_cdc.sql`）；客戶重建腳本若本身會重開 CDC（B1 推薦做法），則完全不需人工，也不需給監控程式 DB 高權限。

### 5.6 決策流程（依客戶回覆）

```
客戶願意改流程？
├─ 是 → 資料每次幾乎全換？
│        ├─ 是 → A2（整批匯入，不用 CDC）
│        └─ 否 → A1（MERGE）
└─ 否 → 能自動重開 CDC？（腳本最後加一步／裝 Agent 排程／給 sysadmin）
         ├─ 是 → B1（全自動修復）
         └─ 否 → B2（偵測 + 一鍵修復）
所有路徑：導入監控程式；B3（GCP 整批拉）可作為任何路徑的備援 / 對帳
```

## 6. 監控程式

### 6.1 已驗證的判定

| 判定 | 條件 | 自動動作 | 實測 |
|---|---|---|---|
| `HEALTHY` | 正常 | 無 | ✅ |
| `STREAM_DOWN` / `_COOLDOWN` | stream `FAILED` / `PAUSED`，來源正常 | resume（冷卻 10 分鐘） | ✅ A、D |
| `G` | DB 不存在或 DB 層 CDC 關閉 | 無；log 列出層級 3 步驟 | ✅ G |
| `F` | 表沒開 CDC 或 capture instance 缺欄位 | 無；log 列出層級 2 步驟 | ✅ F1、F2、F3 |
| `DATA_GAP` | BQ 筆數少於來源（比對 pk ≤ BQ 最大 pk 的範圍） | 無；提示 backfill | ✅ G、F2 |
| `SOURCE_DOWN` | 來源整台連不上 | 無 | 單元測試（C 未實測） |
| `G`（`AUTO_RESYNC` 開啟） | 同 G | **觸發整個重來 Job**（Job 等 CDC 恢復） | ✅ 端到端 3a（2026-11-30） |
| `G_WAITING_FOR_CDC` | Job 執行中、來源 CDC 未恢復 | 無（ERROR，提醒跑 sql/02） | ✅ 端到端 3a |
| `DB_REBUILT` | DB 建立時間晚於上次成功整個重來 | 觸發整個重來 Job | ✅ 端到端 3b（2026-11-30） |
| `DATA_GAP` / `STREAM_LOST_RECORDS`（`AUTO_RESYNC` 開啟） | 來源 CDC 正常但資料不對 | 觸發整個重來 Job（30 分鐘冷卻） | 單元測試；端到端實測中**因盲點未觸發** |
| `RESYNC_IN_PROGRESS` | Job 執行中 | 無 | 單元測試 |

整個重來 Job 本身：雲端手動觸發實測成功（2026-11-27，約 2.5 分鐘，orders 886 / 886 逐筆一致）。

端到端實測（v3，2026-11-30，`AUTO_RESYNC = true`，人只跑 `sql/02`）：

| 情況 | 觸發 | DB 重建 → 比對一致 | 結果 |
|---|---|---|---|
| 3a 重建後 10 分鐘才重開 CDC | 下一輪監控 `G` → Job 等待（不動 BQ）→ CDC 恢復後自動整個重來 | 約 13 分鐘（含等人工 10 分鐘） | 894 / 894 逐筆一致，之後 `HEALTHY` 不重複觸發 |
| 3b 重建後 8 秒就重開 CDC（v2 盲點） | 下一輪監控 `DB_REBUILT`（DB 建立時間判斷）→ 自動整個重來 | 約 7 分鐘，完全不需人 | 899 / 899 逐筆一致，之後 `HEALTHY` 不重複觸發 |

### 6.2 已知限制與改進項目

| 項目 | 類型 | 優先 |
|---|---|---|
| F3 與 `FAILED_PERMANENTLY` 的 log 手動步驟需更新（RunStream） | 程式 | 高（避免維運人員照錯誤步驟操作） |
| ~~遺失最新資料時筆數比對抓不到（Phase 7 端到端實測發現）~~ → 以 `DB_REBUILT` / G 觸發整個重來補上 | 盲點 | ✅ 已修正並端到端驗證（2026-11-30） |
| 讀 Datastream stream log 判斷真正原因；交叉檢查網路問題 | 程式 | 中 |
| `FAILED` 改為只記錄不 resume（Datastream 會自己重試），`PAUSED` 才 resume | 程式 | 中 |
| 表改名時新表名被 Datastream 忽略，監控 `HEALTHY`（情境 H）→ 比對「有 CDC 的表」vs「stream object 清單」，或讀 stream log `SQL_SERVER_CDC_IGNORED_OBJECTS` | 盲點 | 中（依客戶是否會改表名） |
| 抓不到 BQ 多出來的殘留資料（需「連續多輪多出」判斷，要保存狀態） | 盲點 | 中 |
| 無主鍵 / 複合主鍵的表不做筆數比對 | 盲點 | 依客戶盤點結果 |
| BQ 表剛建立且為空時，筆數比對會跳過 | 盲點 | 低 |
| 狀態轉換延遲：stream 剛 `FAILED_PERMANENTLY` 的那一輪可能讀到 `RUNNING` | 盲點 | 低（下一輪正確） |
| 「維護模式」：刻意暫停時不要自動 resume | 功能 | 正式導入時 |

## 7. 從 PoC 放大到客戶規模

判斷邏輯與恢復流程和規模無關，但以下項目要在客戶環境重新設計：

| 項目 | 風險 | 對策 |
|---|---|---|
| 筆數比對 | 大表 `COUNT(*)` 拖慢正式 DB、BQ 查詢計費 | 平時用 metadata 概略筆數；逐筆比對降頻 |
| Backfill 時間 | 大表數小時 | 調並行、離峰、`--sql-where-clause` 只補缺口 |
| 情境 G | 全部表 backfill，耗時與費用 | 用估算數字說服客戶改流程 |
| 無主鍵的表 | append-only | 盤點；補主鍵或建還原 view |
| CDC 對來源的負擔 | log、change table、capture job | 評估磁碟與效能，調整 retention |
| Datastream 限制 | 單 stream 表數、吞吐量 | 查官方文件，必要時拆 stream |

## 8. 待客戶確認

見 [customer-questions.md](customer-questions.md)：重建原因與頻率、資料規模、無主鍵的表、BigQuery 可接受的延遲與空窗、權限與維運人力、重建時是否重建帳號權限（決定 B3）、能否安裝自動開 CDC 的排程（決定 B1 做法）。

## 附錄 A：恢復 SOP

| 情境 | 步驟 |
|---|---|
| A / B / C / D（連線類） | 排除原因（網路 / 密碼 / 開機）→ Datastream 自動重試或監控程式 resume → 確認 `RUNNING` → 比對 |
| G（DB 重建） | `sql/02_enable_cdc.sql` → `sql/05_reenable_cdc.sql MODE=fix` → 若資料內容可能改變則清 BQ 表 → 確認 `RUNNING` → backfill 所有 object → 逐筆比對 |
| F1（表重建） | `05 MODE=check` → `MODE=fix` → **`TRUNCATE` BQ 該表** → backfill 該 object → 比對 |
| F2（新增表） | `05 MODE=fix`（開 CDC）→ 等 Datastream 發現 object（約 40 秒）→ **backfill 該 object** → 比對 |
| F3（加欄位） | `05 MODE=rebuild` → stream `FAILED_PERMANENTLY` → **RunStream（從最新位置）** → backfill 該 object → 比對 |
| `FAILED_PERMANENTLY` | RunStream（console Recover / API `run_stream`，`CdcStrategy`）→ backfill 受影響 object |

比對：停止寫入後至少等 2 分鐘；比筆數與逐筆內容，不只看最大 ID。

### 各步驟需要的權限與自動化可能

| 步驟 | 工具 | 需要的權限 | 監控程式能否接手 |
|---|---|---|---|
| backfill | Datastream API `start_backfill_job` | `roles/datastream.admin` | ✅ 已完成（整個重來 Job） |
| 清 BQ 殘留資料 | BigQuery `DELETE` / `TRUNCATE` | `cdc_poc` dataset 的 `bigquery.dataEditor`（只給 Job 的 SA） | ✅ 已完成（整個重來 Job） |
| 比對 | SQL Server `COUNT` + BigQuery 查詢 | 監控帳號 `SELECT ON SCHEMA::dbo`、BQ dataViewer（已有） | ✅ 已在做（`DATA_GAP`） |
| 開表層級 CDC（F1、F2） | `sys.sp_cdc_enable_table` | 該 DB 的 **db_owner** | ⚠️ 給 db_owner 即可 |
| 開 DB 層 CDC、重建使用者對應（G） | `sys.sp_cdc_enable_db`（Cloud SQL：`msdb.dbo.gcloudsql_cdc_enable_db`）、`CREATE USER` | **sysadmin**（Cloud SQL：`sqlserver`）；DB 重建後監控帳號自己的使用者對應也消失，必須用伺服器層級帳號 | ⚠️ 技術上可以，客戶多半不給 |
| 重建 capture instance + RunStream（F3） | `sys.sp_cdc_disable_table` / `enable_table`、Datastream `run_stream` | db_owner + Datastream admin | ❌ 不建議：操作本身會造成 `FAILED_PERMANENTLY` |

權限與自動化範圍：

| 客戶提供的 DB 權限 | G | F1、F2 | F3 |
|---|---|---|---|
| 不提供高權限 | 人跑 `02`，其餘自動 | 人跑 `05 MODE=fix`，其餘自動 | 人工 |
| db_owner | 人跑 `02`，其餘自動 | 全自動 | 人工 |
| sysadmin | 全自動 | 全自動 | 人工 |

（「其餘自動」= 清空、backfill、比對，由整個重來 Job 完成，2026-11-30 端到端實測成功。G 的「人跑 `02`」也可改由客戶重建腳本或客戶端 Agent 排程代做，見 5.2。）

## 附錄 B：產出物

| 路徑 | 內容 |
|---|---|
| `terraform/` | 全部 GCP 資源（Cloud SQL、BigQuery、Datastream、監控程式） |
| `sql/` | 建表、開 CDC、持續寫入、情境 F / F4 / G 製造、CDC 修復 |
| `monitor-app/` | 監控程式、整個重來 Job（`app/resync.py`）與單元測試（44 項） |
| `ops/cdc_resync.sh` | 本機版整個重來工具（與 Job 同邏輯） |
| `docs/scenarios.md` | 各情境詳細時間線與待討論議題 |
| `.claude/skills/poc-power` | 一鍵開關機 / 刪除 / 重建 |
