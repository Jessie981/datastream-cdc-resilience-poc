# 斷線情境測試紀錄

環境：Cloud SQL for SQL Server 2022 Standard（`db-custom-1-3840`）→ Datastream（change tables，merge，freshness 60 秒）→ BigQuery `cdc_poc`。
監控程式：Cloud Run `cdc-poc-monitor`（`monitor:v1`），Cloud Scheduler 每 5 分鐘，resume 冷卻 10 分鐘。

驗收標準：斷線期間持續寫入（`sql/03_load_loop.sql`：每 5 秒 INSERT，每 10 輪 UPDATE，每 50 輪 DELETE），恢復後 SQL Server 與 BigQuery **逐筆**（`order_id` + `status`）一致。

## 結果總覽

**「自動恢復」欄的符號**：✅ 全自動（監控程式自己處理）／⚠️ 部分自動（人工做一部分，其餘監控程式處理）／❌ 全部人工。
**恢復層級**：層級 1 = resume；層級 2 = 逐表修復（只修出問題的表）；層級 3 = 整個重建（所有表重開 CDC、全部 backfill）。

| 情境 | 偵測 | 自動恢復 | 斷線 → 恢復 | 資料 | 狀態 |
|---|---|---|---|---|---|
| D 人為暫停 | ✅ 下一輪檢查（≤ 5 分鐘） | ✅ 全自動（層級 1：resume） | 12.5 分鐘（含冷卻 10 分鐘） | ✅ 逐筆一致，無遺失 / 重複 | 完成 |
| G 整個 DB 重建 | ✅ stream 約 30 秒 FAILED；**監控程式判定 `G`，不 resume** | ⚠️ 部分自動（層級 3）：人工重開 CDC + backfill；**Datastream 自己恢復連線**（約 50 秒） | 偵測 → 人工 → 一致約 21 分鐘（含等人工 10 分鐘） | ⚠️ 自動恢復後仍缺 5 筆，監控 `DATA_GAP` 抓到；backfill 後 873 筆逐筆一致 | 完成（監控程式版） |
| A 網路斷線 | ✅ stream 約 1 分鐘 FAILED（`WRONG_HOSTNAME`） | ✅ 全自動（層級 1：網路恢復後 resume） | 斷網 32 分鐘；網路恢復後約 30 秒 RUNNING（時間點巧合，最壞約 15 分鐘） | ✅ 951 筆逐筆一致，無需 backfill | 完成 |
| B 帳密失效 | | | | | 待測 |
| C 來源 DB 停機 | | | | | 待測 |
| E 超過 CDC retention | | | | | 待測 |
| F1 表 DROP 重建 | ⚠️ **Datastream 完全沒報錯**；監控程式第一輪（≤ 5 分鐘）判定 `F` | ❌ 全部人工（層級 2：修 `orders` 一張表） | 人工約 10 分鐘（05 修復 → 清 BQ 表 → backfill） | ⚠️ 不清 BQ 直接 backfill 會殘留 95 筆舊資料；清表後 backfill 逐筆一致 | 完成 |
| F2 新增資料表 | ⚠️ **Datastream 不知道新表存在**；監控程式第一輪判定 `F` | ❌ 全部人工（層級 2：開 CDC + backfill `customers`） | 開 CDC 後 40 秒 Datastream 自動發現；backfill 約 1.5 分鐘 | ⚠️ 開 CDC 後**舊資料不會自動 backfill**（`backfill_all` 不適用新表），監控 `DATA_GAP` 抓到；backfill 後 102 筆一致 | 完成 |
| F3 加欄位 | ⚠️ **Datastream 沒報錯**；監控程式第一輪判定 `F`（缺欄位 `channel`） | ❌ 全部人工（層級 2） | 約 17 分鐘（含踩到 `FAILED_PERMANENTLY` 與 RunStream 恢復） | ⚠️ 筆數正確但 `channel` 沒進 BQ；重建 capture instance → **`FAILED_PERMANENTLY`**；RunStream + backfill 後 BQ 自動加欄位，865 筆（含 channel）逐筆一致 | 完成 |
| F4 無 PK 的表 | ✅ Datastream 正常同步、無錯誤；⚠️ 監控程式**跳過**此表（判定 `HEALTHY`） | — （不是斷線，是資料呈現方式不同） | — | ⚠️ **自動變成 append-only**：來源 10 筆 → BQ 20 筆（UPDATE = 刪除標記 + 新列、DELETE = 刪除標記），直接查會看到已刪除與舊版本資料 | 完成 |

---

## 待討論議題（最後一起盤點，寫進 Phase 6 報告）

### 0. ⚠️ 重大：重建 capture instance 會讓 stream 永久失敗（F3 實測）

`05_reenable_cdc.sql MODE=fix` 處理 F3（加欄位）的方式是「停用舊 capture instance → 用新欄位重建」。實測結果：**36 秒後 stream 變成 `FAILED_PERMANENTLY`**，`reason: SQLSERVER_CDC_LOST_RECORDS`，一般 resume 無法恢復。

原因：停用 capture instance 會刪除其中的變更紀錄，Datastream 讀到一半的紀錄消失，判定資料遺失。

待處理：

- **修改 `05_reenable_cdc.sql`**：F3 不可以停用再重建 capture instance（或至少要有明確警告與後續 RunStream 恢復步驟）
- 評估替代做法：SQL Server 每張表可以同時有 **2 個 capture instance**，先建第二個（含新欄位）、不停用舊的；Datastream 是否會切換到新的 instance 需實測
- 恢復方法：Datastream `RunStream` API（console 的 Recover），`CdcStrategy` 可選從最新位置 / 下一個可用位置 / 指定 LSN 開始；gcloud 沒有對應指令
- **給客戶的警告**：開著 Datastream 時，不要隨意停用 / 重建 CDC capture instance

### 0-1. ⚠️ 重大：Datastream 在 `FAILED` 狀態下會每 5 秒自動重試（G 重測發現）

情境 G 重測時，人工執行 `02_enable_cdc.sql`（07:25:12）後，**沒有任何人呼叫 resume**（API 稽核紀錄為空），stream 在 07:26:03 自己恢復、07:26:06 狀態變 `RUNNING`。Datastream 自己的 log（`resource.type="datastream.googleapis.com/Stream"`）顯示 `FAILED` 期間**每 5 秒重試一次**。

影響：

- **監控程式的 resume 主要價值在 `PAUSED`**（情境 D：人為暫停，Datastream 不會自己恢復）。對可恢復的 `FAILED`，Datastream 會自己重試，監控程式的 resume 是備援。
- **情境 A 需要重新解讀**：網路恢復後 33 秒就 `RUNNING`，很可能是 Datastream 自己重試成功，而不是監控程式第 3 次 resume 剛好碰上。
- `G_SOURCE_RECOVERED`（來源修好後由監控程式 resume）在實務上**幾乎不會觸發**：Datastream 會比監控程式（每 5 分鐘）更早自己恢復。
- **冷卻時間的重要性下降**：resume 風暴本來就不會發生在 Datastream 自己重試的情況下；對 `FAILED` 甚至可以不 resume，只記錄。
- **不變的是：自動恢復後資料仍然會缺**（G 重建後到 CDC 重開前的 5 筆），backfill 不能省。監控程式的 `DATA_GAP` 才是關鍵。
- **Datastream 自己的 log 寫得很準**（例如 `CDC fetch failed with error: Cannot open database "pocdb" requested by the login. The login failed.`），比 stream 上的錯誤代碼準確。監控程式可以改讀這些 log 來判斷原因（見議題 1）。

待討論：監控程式是否改成「`FAILED` 只記錄並分析原因、不 resume；`PAUSED` 才 resume」；情境 A 是否要在監控程式停用 resume 的情況下重測，確認 Datastream 自己恢復的時間。

### 1. Datastream 錯誤代碼會誤導人

Datastream 回報的錯誤代碼 / 訊息，常常**不是真正的原因**。維運人員照字面排查會走錯方向。

| 情境 | Datastream 錯誤代碼 | 錯誤訊息（字面意思） | 真正原因 |
|---|---|---|---|
| G 整個 DB 重建 | `SQLSERVER_MISSING_DATABASE` | 找不到資料庫 | DB 存在；是 datastream 帳號的使用者對應、CDC 隨 DB 一起消失 |
| A 網路斷線 | `WRONG_HOSTNAME` | 主機名稱錯誤 | 主機名稱正確；是 Datastream IP 被 authorized networks（防火牆）擋掉 |
| （後續情境持續補充） | | | |

**重要：錯誤詳情裡的原始訊息（`errors[].details.originalMessage`）比錯誤代碼準確。**情境 A 的錯誤代碼是 `WRONG_HOSTNAME`，但原始訊息寫的是：

> The TCP/IP connection to the host ... has failed. Error: "Connect timed out ... Make sure that TCP connections to the port are **not blocked by a firewall**."

情境 G 的原始訊息 `Cannot open database "pocdb" requested by the login. The login failed.` 也比「找不到資料庫」更接近真相（是登入 / 權限問題）。

待討論：

- **Datastream 自己的 stream log 最準**（`resource.type="datastream.googleapis.com/Stream"`，每 5 秒一筆重試錯誤），監控程式可以讀它來判斷真正原因（G 重測發現）
- **監控程式的 log 要記錄 `originalMessage`**：目前只記 `reason` 和 `message`，排查時看不到真正的線索（改進項目）
- 給客戶的**錯誤代碼對照表**：Datastream 錯誤代碼 → 可能的真正原因 → 排查步驟
- 監控程式是否要做**交叉檢查**後再下結論（例如：監控程式連得上 DB、Datastream 卻報 `WRONG_HOSTNAME` → 判定為網路 / 防火牆問題，而不是照字面）
- 告警訊息要寫「可能原因」而不是只轉述 Datastream 的錯誤

### 2. 監控盲點：抓不到 BigQuery「多出來」的殘留資料

監控程式的筆數缺口檢查只判定「來源 > BigQuery」（資料遺失），不判定「BigQuery > 來源」（殘留舊資料）。這是刻意的：情境 D 實測，來源 DELETE 尚未同步時 BigQuery 會暫時多於來源，算進來會誤報。

但情境 F1 實測：表被 DROP 重建後，**backfill 不會刪除 BigQuery 中來源已不存在的資料**（95 筆殘留），此時監控程式會判定 `HEALTHY`，看不到這 95 筆。

待討論：

- 加「持續多出」的判斷：BigQuery 多於來源且**連續 N 輪**（例如 3 輪 = 15 分鐘，遠大於 freshness）都沒消失才告警。Cloud Run 無狀態，需要把上一輪結果存起來（例如寫進 BigQuery 或 Firestore），或改成比較「多出的那些 ID 是否在 15 分鐘前就已多出」
- 或只在「剛做完 backfill」之後跑一次逐筆比對（人工 SOP 或監控程式的額外檢查）
- SOP：**表被 DROP 重建（F1）或 DB 重建（G）時，一定要先清 BigQuery 對應的表再 backfill**

---

## 情境 D：人為暫停（2026-11-24）

**製造**：`gcloud datastream streams update cdc-poc-stream --state=PAUSED`，之後不做任何人工操作。

| 時間（UTC） | 事件 |
|---|---|
| 10:02:37 | 開始持續寫入（360 輪 × 5 秒） |
| 10:02:40 | 手動暫停 stream |
| 10:03:48 | stream `PAUSED`（DRAINING 約 1 分鐘） |
| 10:05:03 | 監控：`STREAM_DOWN_COOLDOWN`（距上次變更 2.1 分鐘），不 resume |
| 10:10:04 | 監控：`STREAM_DOWN_COOLDOWN`（7.1 分鐘），不 resume |
| **10:15:03** | **監控：`STREAM_DOWN` → 自動 resume** |
| 10:16:16 | stream `RUNNING` |
| 10:20:03 | 監控：`HEALTHY`（heartbeat 延遲 5 分鐘） |
| 10:25:03 | 監控：`HEALTHY` |
| 10:32:38 | 持續寫入結束 |
| 10:34:19 | **SQL Server 與 BigQuery 逐筆一致**（寫入結束後 101 秒） |

**最終比對**

| 指標 | SQL Server | BigQuery |
|---|---|---|
| 筆數 | 421 | 421 |
| 最大 ID | 20413 | 20413 |
| PAID 筆數（UPDATE） | 34 | 34 |
| 最新 updated_at | 10:32:33.962 | 10:32:33.962 |
| 逐筆 `order_id` + `status` | — | 完全相同（含 DELETE） |

**觀察**

1. 暫停期間（約 13 分鐘）的 INSERT / UPDATE / DELETE，在 resume 後全部補上，**不需要 backfill**：CDC change table 保留了變更，Datastream 從暫停的位置接續讀取。
2. 恢復時間主要由冷卻時間決定（10 分鐘），不是偵測速度。
3. 暫停期間 heartbeat 延遲升到 13.7 分鐘，接近 15 分鐘門檻；但 stream 狀態本身就是 `PAUSED`，偵測不依賴 heartbeat。
4. 筆數缺口檢查沒有誤報：暫停期間來源有 DELETE 尚未同步，BigQuery 筆數暫時**多於**來源（例如 10:15 來源 65 / BQ 68），只有「來源多於 BigQuery」才判定缺漏。
5. 寫入結束後 23 秒比對時兩邊差 10 筆，101 秒後一致：比對前要等 freshness（60 秒）+ 寫入延遲，**比對太早會誤判為遺失**。

**分析與建議**

- **冷卻時間是取捨**：冷卻是為了避免情境 A（網路斷線）時「resume → 馬上又 FAILED → 再 resume」的風暴；代價是單純暫停也要等 10 分鐘以上才恢復。客戶若要求恢復更快，可把 `monitor_resume_cooldown_min` 調到 5 分鐘、排程維持 5 分鐘，預期恢復時間約 5–10 分鐘；調短後要在情境 A 確認不會頻繁 resume。
- **人為暫停在正式環境要有「維護模式」**：若維運人員是刻意暫停（例如來源維護），監控程式會在 10 分鐘後自動 resume。正式導入時建議加一個開關（例如 stream label 或環境變數），維護期間讓監控程式只記錄不 resume。PoC 的 `/poc-power off` 會先暫停 Scheduler，所以不受影響。
- **比對 SOP**：停止寫入後至少等 2 分鐘再比對，並比筆數與逐筆內容，不只看最大 ID。

### 3. Plan A / Plan B（2026-11-25 暫定結論）

**暫定結論**：先提 A1；客戶不肯 → 退到 A3；連 A3 都不肯 → B1（權限談不攏用 B2）。

> **2026-11-30 調整（使用者提出）**：A3 不是根本解法（每次更新仍會斷、BigQuery 仍有不完整期間），且與 B1「重建腳本最後加一步重開 CDC」是同一件事 → 報告中移除 A3，併入 B1 作為推薦做法；Plan B 共同代價明寫「每次更新後 BigQuery 有一段不完整期間」。**不論哪個方案，監控程式都要上**（F 系列只有它抓得到，資料缺口也只有它抓得到）。

**待客戶回覆後定案**：為什麼要整個重建、多久一次、資料量、能給多大權限。

#### Plan A：根本解法（說服客戶改流程）

| 方案 | 做法 | 優點 | 注意 |
|---|---|---|---|
| **A1（推薦）** | 不刪 DB / 表；新資料先進暫存表，再 `MERGE` 到正式表 | CDC 不斷，F1 / G 不會發生；只同步有變動的資料，費用最低 | 客戶要改 ETL；大表 `MERGE` 吃資源。❌ **不能用 rename 換表**（新物件，CDC 一樣斷，等於 F1）；⚠️ 不建議全刪全插（CDC 不斷但每次同步整張表，費用高） |
| A2 | 資料本來就整批換掉 → 不用 CDC，改整批匯入 BigQuery | F / G 問題全部消失 | 失去即時性 |
| A3（談判退讓） | 客戶流程照舊，只在重建腳本最後加「重開 CDC → 觸發 backfill」 | 改動最小 | 介於 A / B 之間；backfill 期間 BQ 不完整 |

說服用的實測證據：G 只 resume 會靜默遺失（最大 ID 相同）、F1–F4 Datastream 完全不報錯、F1 不清表會殘留舊資料。

#### Plan B：客戶完全不改的備案

| 方案 | 做法 | 優點 | 疑慮 |
|---|---|---|---|
| **B1（主力）** | 監控程式偵測到 G / F 後自動：重開 CDC → 處理 BQ 舊資料 → backfill → 逐筆比對 | 不靠人；偵測訊號是「CDC 被關掉」這個**確定事實**，誤判率低 | ⚠️ **權限**：客戶地端開 DB 層 CDC（`sys.sp_cdc_enable_db`）需要 **sysadmin**，是最大障礙；BQ 要 dataEditor |
| B2（權限退路） | 監控程式只偵測 + 通知，維運人員一鍵執行修復（例如 Cloud Run Job） | 高權限只給修復工具，有人最後確認 | 恢復時間看人 |
| B3 / B4（輔助） | 縮短偵測週期；配合客戶固定的重建時段待命 | 簡單 | 只能輔助 |

**待實測：不清表的 backfill（解決 BQ 空窗）**：backfill 會把來源現有的每一筆重寫一次（`datastream_metadata.source_timestamp` 更新）；backfill 完成後，`source_timestamp` 仍早於 backfill 開始時間的列，就是來源已不存在的舊資料，刪除即可。若可行，B1 / A3 都不需要先清空 BQ 表，下游不會查不到資料。

### 5. 監控盲點：遺失的是「最新的資料」時，筆數比對抓不到（Phase 7 端到端實測發現，2026-11-27）

**現象**：情境 G 之後，DB 重建到 CDC 重開之間寫入的 5 筆遺失。人工重開 CDC 後的第一輪監控（16:10）判定 `HEALTHY`，沒有發現缺口。

**原因**：筆數比對只比「來源中 pk ≤ BigQuery 最大 pk」的範圍（刻意設計，避免把還在同步途中的新資料誤判為遺失）。這次遺失的 5 筆剛好是**最新的資料**（pk 最大），而 CDC 重開後寫入的新資料當時還沒進 BigQuery，BigQuery 的最大 pk 還停在 DB 重建之前 → 這 5 筆落在比對範圍之外，被當成「還在路上」。

**影響**：

- 有持續寫入時：等更新的資料同步進 BigQuery、最大 pk 往前推，缺口就會被夾在中間而被發現 → **偵測延遲一到兩輪（5–10 分鐘）**
- **CDC 接回來後若沒有任何新資料寫入，缺口永遠不會被發現**

**實測結果（端到端，16:00 → 16:46）**：監控程式 40 分鐘內 8 輪都判定 `HEALTHY`，**從未觸發整個重來**。實際上 BigQuery 少了 **8 筆**（30724–30731）：

- DB 重建後、CDC 重開前寫入的 5 筆
- **CDC 重開後立刻寫入的 3 筆也遺失**：Datastream 從 `FAILED` 自動恢復時從「恢復當下」的位置開始讀，CDC 重開到 Datastream 恢復之間的變更被跳過（先前 G 重測時這 3 筆有進來，這次沒有 → 與時間點有關，**不是每次都會發生**）
- 之後沒有新的 orders 寫入 → BigQuery 最大 pk 停在 30723，缺口一直落在比對範圍外；heartbeat 持續同步（延遲 5 分鐘，正常），但 heartbeat 不在筆數比對範圍
- stream `RUNNING`、無錯誤、Datastream log 每 5 分鐘都有正常的 CDC fetch

**之後手動觸發雲端 Job 驗證（17:34–17:37）**：`gcloud run jobs execute cdc-poc-resync` → 來源 CDC 檢查通過 → 清空 4 張表 → backfill 38 秒 → **orders 886 / 886、heartbeat 19 / 19 一致，逐筆比對相同，遺失的 8 筆補回**。全程約 2.5 分鐘。**Cloud Run Job 在雲端可正常運作**（Phase 7 步驟 2 雲端驗證完成）。

**結論**：這個盲點會讓 DB 重建造成的遺失**長期不被發現**，證明「CDC 接回來就整個重來」比「等發現缺口才修」可靠。下表第一個方向**升級為必做**。

**改進方向**：

| 方向 | 做法 | 優點 | 疑慮 |
|---|---|---|---|
| **（已實作並驗證，2026-11-30）** 記住「剛發生過 DB 重建」 | 監控程式判定 `G` 時把時間點存起來（例如寫進 BigQuery 或 Firestore）；之後一偵測到來源 CDC 恢復，直接觸發整個重來，不等缺口出現 | 最直接，對應主管「接回來就整個重來」的想法；不依賴有沒有新資料 | Cloud Run 無狀態，需要額外存放狀態 |
| 比對總筆數 | 除了 pk ≤ BQ 最大 pk 的範圍，也比總筆數；總筆數持續不一致超過一段時間（例如 2–3 輪）就判定缺漏 | 不需要存狀態太多（只需記住上一輪） | 持續寫入時總筆數本來就會有短暫落差，門檻要抓好 |
| 寫一筆標記資料 | 監控程式偵測到 CDC 恢復時，主動在來源寫一筆 heartbeat，推動 BigQuery 最大 pk 往前 | 實作簡單 | 只對有寫入權限的表有效（monitor 帳號只能寫 heartbeat，而 heartbeat 不在筆數比對範圍） |

### 6. 「重開來源 CDC」這一步也自動化的做法（使用者提問，2026-11-30）

目前整個重來只剩「在來源 SQL Server 重開 CDC」需要人做（DB 層 CDC 需要 sysadmin）。卡的是權限，不是技術。三種做法：

| 做法 | 怎麼做 | 誰需要高權限 | 客戶要配合 | 備註 |
|---|---|---|---|---|
| 1. 給我們的程式高權限（B1） | 整個重來 Job 偵測到 CDC 沒開就自己執行 `sql/02_enable_cdc.sql` | 我們的程式（sysadmin） | 交出 sysadmin 帳號 | 很多企業不會同意；PoC 可用 Cloud SQL 管理帳號示範 |
| 2. 客戶重建腳本最後加一步（A3） | 重建完 DB 順便開 CDC | 客戶自己的腳本 | 改自己的腳本 | 搭配 `DB_REBUILT` 偵測即可全自動 |
| **3. 客戶端自動開 CDC 的排程（新想法）** | 在客戶 SQL Server 設 SQL Server Agent 排程，每分鐘檢查，CDC 沒開就自動開 | 客戶自己的 SQL Server（Agent 以高權限執行） | 讓我們裝一次排程；**不用改流程、不用交出權限** | **未實測**；Cloud SQL 上 Agent 權限有限制，需確認能否在 PoC 示範 |

做法 3 + 整個重來 Job = 完全不需要人介入，且客戶不用改流程、不用交出 sysadmin，可能是最好推的組合。待決定是否加入報告方案選項、是否實測。

### 7. 從 GCP 主動整批拉資料（不靠 CDC）（2026-11-25 討論、2026-11-30 補記）

Datastream 的 backfill **需要來源開 CDC**（F2 實測：沒開 CDC 的表 Datastream 看不到），所以 CDC 沒恢復時整個重來 Job 只能等。另一條路是**從 GCP 用 SQL 直接讀客戶的表、整批寫進 BigQuery**，完全不需要 CDC：

- Google 現成的 Dataflow「JDBC to BigQuery」範本，或跟監控程式一樣寫一個 Cloud Run Job
- 由我們（廠商）負責跑，客戶不用改流程；與 A2（客戶改流程、不用 CDC）不同的是**可以和 Datastream 並存**

| 優點 | 缺點 |
|---|---|
| 不需要 CDC，DB 重建幾次都沒關係 | 沒有即時性：資料只更新到上次拉取的時間 |
| 只需要讀取權限，不需要 sysadmin | 每次讀整張表，大表會加重客戶 DB 負擔，要排在離峰 |
| 客戶不用改流程 | 刪除的資料要靠「整批取代」處理 |

**前提**：DB 重建後，讀取帳號在新 DB 的使用者對應也會消失（G 實測），需要客戶的重建腳本把帳號權限建回來，或給**伺服器層級**的讀取權限 → 已加入 `customer-questions.md`。

可能的組合：

| 組合 | 效果 |
|---|---|
| Datastream 即時同步 + 整個重來 Job（目前實作） | 平常即時；DB 重建後要等 CDC 恢復才能修 |
| **Datastream 即時同步 + 每天整批拉一次對帳** | 平常即時；CDC 出問題時最多晚一天被整批拉取補正 |
| 只用整批拉（A2 的廠商版） | 最簡單最穩，但沒有即時性 |

關鍵在客戶能接受多少延遲（`customer-questions.md` 第 9 題）。✅ 已加入報告方案選項（B3，2026-11-30 定稿）。

### 8. 改名（DB / 表 / 欄位）偵測得到嗎？（主管提問，2026-11-30 實測 ✅）

實測紀錄見「情境 H：改名」。結論：

| 改名對象 | 實際結果 | Datastream | 監控程式 | 恢復 |
|---|---|---|---|---|
| **欄位改名** | **SQL Server 直接拒絕**（Msg 4928：`Cannot alter column 'amount' because it is 'REPLICATED'`），開了 CDC 的欄位不能改名 | — | — | 不會發生。客戶若要改名，必須先關該表 CDC → 改名 → 重開 CDC，等同 F3（重建 capture instance） |
| **資料表改名** | 成功；CDC 仍綁著該表（capture instance `dbo_orders` 指向 `orders_v2`），變更持續被記錄 | **完全沒有錯誤**，stream RUNNING、object 無錯誤；只有 stream log 每 35 秒一筆 WARNING `SQL_SERVER_CDC_IGNORED_OBJECTS`（找不到 capture instance `dbo_orders_v2`）→ 新表名被**忽略**，資料不進 BigQuery | **`HEALTHY`（盲點確認）**：新表有 CDC → 逐表檢查通過；BQ 沒有 `dbo_orders_v2` → 筆數比對跳過 | 改回原名 → Datastream 自動補齊改名期間的變更，逐筆一致。若要保留新名稱：需以新名稱重建 capture instance（預期同 F3 會 `FAILED_PERMANENTLY`）+ backfill，BQ 舊表名的表要手動處理（未實測） |
| **資料庫改名** | 成功；CDC 擷取排程改名後一直「Unable to connect」，**停止擷取**（改名後寫入的資料不在 change table） | 約 1 分鐘內 `FAILED`，`SQLSERVER_MISSING_DATABASE` | 判定 **G**（`db_missing`）；但 log 列的手動步驟（跑 `sql/02`）**不適用**（DB 只是換名字，不是重建） | 改回原名 → CDC 擷取自動恢復並補擷取、stream 自動回到 RUNNING，逐筆一致，不需 backfill。Terraform plan 無 drift |

改進方向：
- 監控程式加檢查：**來源有 CDC 的表** vs **Datastream stream object 清單**不一致就告警（可抓表改名、也可抓 F2 新表未被收進來）；或讀 Datastream stream log 的 `SQL_SERVER_CDC_IGNORED_OBJECTS`
- G 判定時區分「DB 不存在但有其他名稱的 DB 帶有同樣的 CDC 設定」→ 提示「疑似改名」而非「重建」（低優先：客戶不常改 DB 名）
- `AUTO_RESYNC` 開啟時，DB 改名會被當成 G 觸發 Job；Job 等不到 `pocdb` 恢復（「database does not exist」），最多 120 分鐘後放棄，不動 BigQuery → 安全

### 4. 從 PoC 規模放大到客戶規模

判斷邏輯與恢復流程和規模無關（Datastream 對 F1 / G 的反應、逐表 CDC 檢查、層級 2 / 3 步驟都一樣），但以下項目在客戶規模會變成需要設計的問題：

| 項目 | PoC | 客戶規模的風險 | 對策 |
|---|---|---|---|
| 筆數比對 | 每 5 分鐘 `COUNT(*)` | 大表 `COUNT(*)` 拖慢正式 DB；BigQuery 查詢計費 | 平時用概略筆數（SQL Server `sys.partitions`、BigQuery 表 metadata，幾乎免費）；精確 / 逐筆比對降頻（例如每天、或 backfill 後） |
| Backfill 時間 | 864 筆約 1.5 分鐘 | 大表數小時，期間 BQ 表不完整 | 調 `max_concurrent_backfill_tasks`、離峰執行、能用 `--sql-where-clause` 補缺口就不整表重灌 |
| 情境 G | 2 張表 | 幾百張表全部 backfill：耗時、Datastream 費用、來源負擔 | 用實際估算說服客戶改流程；Plan B 先估時間 |
| 無 primary key 的表 | 都有 | SQL Server CDC 本身**不需要** PK（只有 `@supports_net_changes=1` 需要）；但 BigQuery merge 模式靠 PK 對應更新 / 刪除，**Datastream 對無 PK 表會**自動改用 append-only**（F4 實測）**；監控程式筆數比對、`05_reenable_cdc.sql` 目前都會**略過**無 PK 或複合 PK 的表（盲點） | 盤點；實測 F4；改 append-only 或請客戶補 PK |
| CDC 對來源的負擔 | 無感 | transaction log、change table 空間、capture job CPU | 評估來源磁碟與效能，調整 retention |
| 監控程式執行時間 | 幾秒 | 表多時一輪變長 | Cloud Run timeout 目前 300 秒，需要時分批 |
| Datastream 限制 | 不會碰到 | 單一 stream 的表數、吞吐量、單筆大小上限 | 查官方文件，必要時拆多條 stream |

進入客戶環境前要做**規模盤點**：表數量與最大表大小、每日變更量、無 PK 的表、DB 重建頻率與 BigQuery 可接受的空窗。

---

## 情境 F1：表被 DROP 後重建（2026-11-25）

**製造**：`sql -v SCENARIO=F1 -i sql/04_scenario_f.sql`。`orders` DROP 後以相同結構重建，灌回時**刻意略過 `order_id` 尾數為 0 的 95 筆**（模擬重建後內容不同）。

| 時間（UTC） | 事件 |
|---|---|
| 04:20 | 監控：`HEALTHY`（BQ 951 筆） |
| 04:20:26 | F1 執行：951 → 856 筆，`orders` 的 CDC 與 capture instance 消失 |
| 04:20:52 | 重建後寫入 5 筆（30702–30706） |
| 04:20 → 04:31 | **Datastream：stream `RUNNING`、`dbo.orders` object 無任何錯誤**（觀察 11 分鐘） |
| 04:25:03 | **監控：`F`**，「沒開 CDC 的表：orders」，不自動處理，log 列出層級 2 步驟 |
| 04:30:03 | 監控：`F` |
| 04:31 | BQ 仍為 951 筆（95 筆殘留、5 筆新資料沒進來） |
| 04:33:28 | `05_reenable_cdc.sql MODE=check` 正確列出 `orders` 未開 CDC；`MODE=fix` 重開 |
| 04:33:3x | CDC 重開後寫入 3 筆（30707–30709），來源 864 筆 |
| 04:33:43 | **實驗 1：不清 BQ，直接 backfill `orders`** |
| 04:41 | BQ **959 筆** = 864 + **95 筆殘留**；遺失的 8 筆新資料已補回 |
| 04:41:23 | **實驗 2：`TRUNCATE TABLE cdc_poc.dbo_orders`**（959 筆清空） |
| 04:41:31 | 再次 backfill `orders` |
| 04:43:00 | **SQL Server 與 BigQuery 逐筆一致**：864 筆，尾數 0 的 ID 為 0 筆 |

**觀察**

1. **Datastream 完全察覺不到 F1**：stream 與 object 都沒有錯誤，持續 11 分鐘以上。和情境 G（約 30 秒 FAILED）完全不同。只看 Datastream 狀態，F1 會被**完全漏掉**。
2. **監控程式的逐表 CDC 檢查是唯一抓到問題的機制**：第一輪（5 分鐘內）就判定 `F`，沒有誤動作，log 給出的步驟正確。
3. 刪表時 capture instance 不是瞬間消失：刪表後 1 秒內查還看得到 `dbo_orders`，幾秒後才被清掉（非孤兒，不需處理）。
4. **backfill 不會刪除殘留資料**（merge 只做 upsert）：不清 BQ 直接 backfill，遺失的資料會補回，但來源已不存在的 95 筆仍留在 BigQuery。**這證實了「表重建時一定要先清 BQ 再 backfill」**。
5. Datastream 管理的 BigQuery 表可以直接 `TRUNCATE TABLE`；清空後 backfill 約 1.5 分鐘逐筆一致（864 筆）。
6. 清表到 backfill 完成之間（約 1.5 分鐘），BigQuery 的 `dbo_orders` 是**空的或不完整**；正式環境大表時間會更長，下游查詢要有心理準備或排在離峰。

**分析與建議**

- **F1 是最危險的情境**：沒有任何 Datastream 錯誤，資料卻同時「少了」（新資料沒進來）也「多了」（舊資料沒刪掉）。客戶若有 ETL 會 DROP + CREATE 表，**一定要有逐表 CDC 檢查**。
- 恢復 SOP（層級 2）：`05_reenable_cdc.sql MODE=check` → `MODE=fix` → **`TRUNCATE` BigQuery 對應的表** → backfill 該 object → 逐筆比對。
- 監控盲點：backfill 後殘留的資料，監控程式目前判定 `HEALTHY`（見「待討論議題 2」）。
- **根本解法**（給客戶）：ETL 不要 DROP + CREATE，改用 `DELETE` + `INSERT` 或 `MERGE`（開了 CDC 的表不能 `TRUNCATE`）；或在 ETL 最後自動執行 `05_reenable_cdc.sql` + backfill。

---

## 自動整個重來：端到端實測（v3，補盲點後，2026-11-30）✅

設定：`AUTO_RESYNC = true`、Scheduler 每 5 分鐘。實測前先手動跑一次 Job 當基準（12:18，成功）。人只做「跑 `sql/02_enable_cdc.sql`」，其餘不介入。

### 3a 慢慢修（DB 重建後過一陣子才重開 CDC）

| 時間（台灣） | 事件 |
|---|---|
| 12:30 | 監控基準 `HEALTHY` |
| 12:30:33 | 情境 G：DB 刪除重建（CDC 消失），寫入 5 筆 |
| **12:35:03** | **監控：`G` → 自動觸發整個重來 Job**（`cdc-poc-resync-xchhg`） |
| 12:35:18 | Job：等待來源 CDC（`DB-level CDC is not enabled`），**不動 BigQuery** |
| 12:40:03 | 監控：`G_WAITING_FOR_CDC`（Job 執行中，不重複觸發；ERROR 提醒跑 sql/02） |
| 12:40:17 | 人工：`sql/02_enable_cdc.sql`，再寫入 3 筆 |
| 12:40:48 | Job：偵測到 CDC 恢復（等待約 5.5 分鐘），stream 為 `FAILED` → 等自動恢復 |
| 12:41:24 | Job：清空 BigQuery |
| 12:41:56 | Job：backfill 完成 |
| **12:43:28** | **Job：比對一致** |
| 12:45:03 | 監控：`HEALTHY`（不重複觸發） |
| 12:45:27 | **逐筆比對：894 / 894 完全相同**（含 DB 重建後的 5 筆、CDC 重開後的 3 筆） |

### 3b 馬上修（重建腳本一完成就重開 CDC，監控看不到 G）——上次的盲點

| 時間（台灣） | 事件 |
|---|---|
| 12:45:35 | 情境 G：DB 刪除重建 |
| 12:45:43 | **8 秒後**立刻 `sql/02_enable_cdc.sql`，寫入 5 筆（監控來不及看到 G） |
| **12:50:04** | **監控：`DB_REBUILT` → 自動觸發整個重來 Job**（從 DB 建立時間判斷，`cdc-poc-resync-79lbm`） |
| 12:50:20 | Job：來源 CDC 正常、stream `RUNNING` |
| 12:50:25 | Job：清空 BigQuery |
| 12:50:57 | Job：backfill 完成 |
| **12:52:29** | **Job：比對一致** |
| 12:55:03 | 監控：`HEALTHY`（不重複觸發） |
| 12:55:11 | **逐筆比對：899 / 899 完全相同** |

### 結論

1. **盲點已補上**：上次（v2）監控 40 分鐘都沒發現遺失；這次兩種修法都在**下一輪監控（≤ 5 分鐘）就自動觸發整個重來**，資料逐筆一致。
2. **「CDC 接回來就整個重來」完整實現**：DB 重建後，人只需跑一支 SQL（3a）；若重建腳本本身會重開 CDC（3b），完全不需要人。
3. 從 DB 重建到資料一致：3a 約 13 分鐘（含等人工 10 分鐘）、3b **約 7 分鐘**（PoC 資料量；客戶大表的 backfill 會更久）。
4. 防呆都有發揮：CDC 沒恢復時 Job 等待不動 BigQuery；Job 執行中不重複觸發；整個重來成功後不會再被 DB 建立時間觸發。
5. Job 等待期間的原因會隨進度更新（DB 層 CDC 未開 → 使用者對應消失 → OK），方便維運人員判斷卡在哪一步。

---

## 情境 H：改名（2026-11-30）

基準：orders 899 / 899 一致。`AUTO_RESYNC = false`（只觀察偵測），手動觸發監控。

### H1 欄位改名

| 時間（台灣） | 事件 |
|---|---|
| 14:50:30 | `sp_rename 'dbo.orders.amount', 'total_amount', 'COLUMN'` → **Msg 4928 `Cannot alter column 'amount' because it is 'REPLICATED'`**，未變更 |

### H2 資料表改名

| 時間（台灣） | 事件 |
|---|---|
| 14:50:41 | `sp_rename 'dbo.orders', 'orders_v2'` 成功；寫入 3 筆、UPDATE 1 筆。`orders_v2.is_tracked_by_cdc = 1`，capture instance `dbo_orders` 指向 `orders_v2` |
| 14:52:46 | 監控 `HEALTHY` |
| 14:54:56 起 | Datastream stream log 每 35 秒 WARNING `SQL_SERVER_CDC_IGNORED_OBJECTS`：「CDC capture instance dbo_orders_v2 for table dbo.orders_v2 was not found」 |
| 14:57:29 | stream RUNNING、object 清單沒有 `orders_v2`、無錯誤；BQ 仍 899（3 筆沒進來）；監控 `HEALTHY`（14:55:03） |
| 14:58:13 | 改回 `orders`，寫入 2 筆 |
| 15:00:43 | BQ 904 / 904，筆數、PAID 筆數、ID 總和、金額總和全部一致（改名期間的 3 筆自動補上） |

### H3 資料庫改名

| 時間（台灣） | 事件 |
|---|---|
| 15:01:23 | `SINGLE_USER` → `MODIFY NAME = pocdb_renamed` → `MULTI_USER`；寫入 3 筆 |
| 15:02:51 | stream `FAILED`（`SQLSERVER_MISSING_DATABASE`）；監控判定 `G`（`db_missing`），手動步驟寫的是 G 的層級 3（不適用） |
| 15:03 | CDC capture job 歷史：「Unable to connect to SQL Server '(local),1433'」（job step 的 database_name 已自動改成 `pocdb_renamed`）；change table 沒有改名後的 3 筆 |
| 15:04:04 | 改回 `pocdb`，寫入 2 筆 |
| 15:05:15 | stream 自動回到 RUNNING；change table 補上 40745–40749 |
| 15:06:54 | BQ 909 / 909，筆數、PAID 筆數、ID 總和、金額總和全部一致；之後 `terraform plan` 無變更 |

---

## 整個重來工具 `ops/cdc_resync.sh` 實測（搭配情境 G，2026-11-25）

**目的**：驗證主管提出的「CDC 接回來時整個重來」可以用一支工具完成（Phase 7 步驟 1）。

| 時間（台灣） | 事件 |
|---|---|
| 18:11 | 開機、stream `RUNNING` |
| 18:12:05 | 情境 G（DB 刪除重建）完成，寫入 5 筆 |
| 18:12:05 | **`cdc_resync.sh --dry-run`（來源尚未修復）→ 正確停止**：「DB 層 CDC 沒有開，請先執行 sql/02」，BigQuery 未被動到 |
| 18:12:3x | 人工 `sql/02_enable_cdc.sql`（扮演客戶端重開 CDC） |
| 18:12:43 | 第一次執行 `--yes`：清空 4 張 `dbo_*` 表、backfill 2 張表 |
| 18:13:06 | **stream `FAILED_PERMANENTLY`**（`SQLSERVER_CDC_LOST_RECORDS`，`dbo_heartbeat`） |
| 18:13:24 | backfill 其實已完成，但腳本一直顯示「進行中」→ **發現 bug**：`gcloud datastream objects list` 不回傳 `backfillJob`，必須逐一 `describe`；修正 |
| 18:23:11 | 修正後重跑：腳本偵測到 `FAILED_PERMANENTLY` 並停止 → 加入 RunStream（REST API，從最新位置）處理 |
| 18:23:40 | 第三次執行 `--yes` |
| 18:24:05 | RunStream 後 stream `RUNNING`（18 秒） |
| 18:24:30 | 清空 4 張表完成 |
| 18:24:56 | backfill 完成（21 秒） |
| **18:26:43** | **比對一致**：orders 878 / 878、heartbeat 0 / 0。全程約 3 分鐘 |

**發現**

1. **工具可行**：來源 CDC 重開後，「RunStream（如需要）→ 清空 → 全部 backfill → 比對」一支指令完成，約 3 分鐘（PoC 資料量）。
2. **前置檢查有效**：來源未修復時不會動 BigQuery。
3. **情境 G 也可能導致 `FAILED_PERMANENTLY`**：DB 重建時 CDC 被關閉、變更紀錄被刪除，Datastream 恢復後判定 `SQLSERVER_CDC_LOST_RECORDS`（上次 G 重測沒有發生，這次發生，**非每次都會**）。整個重來本來就全部重新同步，RunStream 從最新位置開始即可，不影響資料正確性。
4. **`gcloud datastream objects list` 不含 backfill 狀態**，要用 `objects describe`（先前測試的等待迴圈也受影響，只是當時沒發現）。
5. 來源已不存在的表（`customers`、`events_nopk`）在 BigQuery 被清空為空表。

---

## 情境 F4：沒有 primary key 的表（2026-11-25）

**背景**：使用者提出客戶可能有忘記設 PK 的表。SQL Server CDC 本身不需要 PK，但 BigQuery merge 模式靠 PK 對應更新 / 刪除。

**製造**：`sql -v STEP=setup -i sql/07_scenario_f4.sql`（建 `events_nopk`，無 PK、無唯一索引，開 CDC，寫入 10 筆）→ `sql -v STEP=dml -i sql/07_scenario_f4.sql`（UPDATE 1–3、DELETE 9–10、INSERT 11、再 INSERT 一筆與 event_id 5 完全相同的重複列）。

| 時間（UTC） | 事件 |
|---|---|
| 07:03:09 | setup：建表、**開 CDC 成功**（無 PK 也可以）、寫入 10 筆 |
| 07:04:00 | Datastream 自動發現 `dbo.events_nopk`，無錯誤 |
| 07:05 | BQ `dbo_events_nopk` 10 筆，和來源相同 |
| 07:05:04 | 監控：`HEALTHY`（無 PK 表不做筆數比對） |
| 07:05:15 | DML：來源變成 10 筆（1–3 updated、9–10 刪除、11 新增、5 重複兩筆） |
| 07:07:41 | BQ **20 筆**：見下表 |

**BigQuery 實際內容（DML 後）**

| event_id | event_type | amount | is_deleted | 說明 |
|---|---|---|---|---|
| 1 | created | 10 | false | 原始資料（**仍在**） |
| 1 | created | 10 | **true** | UPDATE 產生的「刪除舊值」標記 |
| 1 | updated | 11 | false | UPDATE 產生的新值 |
| 2、3 | （同 1） | | | 各 3 筆 |
| 4、6、7、8 | created | | false | 各 1 筆，正常 |
| 5 | created | 50 | false | 原始 |
| 5 | created | 50 | false | 重複列（來源真的有 2 筆，正確） |
| 9、10 | created | | false + **true** | DELETE 後仍留著原始資料，外加一筆刪除標記 |
| 11 | created | 110 | false | 新增 |

合計 20 列、其中 5 列是刪除標記；來源只有 10 列。

**觀察**

1. **Datastream 對無 PK 的表自動改用 append-only**：BQ 表沒有 primary key 約束、沒有 clustering（有 PK 的 `dbo_orders` 有 `primaryKey: order_id`）。沒有錯誤、沒有警告。
2. 每個變更都變成新的一列：UPDATE = 一筆刪除標記（`is_deleted = true`）+ 一筆新值；DELETE = 一筆刪除標記，**原始資料不會消失**。
3. **直接 `SELECT *` 會得到錯的結果**：已刪除的 9、10 還在、更新過的 1–3 新舊值都在。
4. 要還原「目前狀態」需要自己寫去重邏輯，但**沒有 PK 就沒有可靠的鍵可以去重**：例如 event_id 5 的兩筆完全相同，無法分辨是「真的有兩筆」還是「同一筆的歷史」。
5. 監控程式的筆數比對**跳過**無 PK 的表（判定 `HEALTHY`），屬於盲點；就算比，BQ 列數本來就會比來源多。

**分析與建議**

- **客戶有無 PK 的表時**：
  1. **最佳**：請客戶補 PK（或唯一的業務鍵 + 唯一索引）。這通常不影響應用程式，但要客戶同意
  2. **次佳**：接受 append-only，在 BigQuery 建 view 還原目前狀態，需要一組能唯一識別一列的欄位（例如 `event_id` + `updated_at`）；完全重複的列無法正確處理
  3. 若該表只需要「事件紀錄」（本來就只新增不修改），append-only 反而合適
- **導入前要盤點無 PK 的表**（見「待討論議題 4」），並在報告中說明下游查詢的影響。
- 監控程式：對無 PK 的表至少要列出「此表為 append-only、不做筆數比對」，避免使用者誤以為有檢查。

---

## 情境 F3：加欄位（2026-11-25）

**製造**：`sql -v SCENARIO=F3 -i sql/04_scenario_f.sql`。`orders` 加 `channel NVARCHAR(20) NULL`，並把 50 筆設為 `web`（同時更新 `updated_at`）。

| 時間（UTC） | 事件 |
|---|---|
| 06:06:06 | F3 執行：加欄位、50 筆 `channel = web` |
| 06:06 → 06:17 | **Datastream：stream `RUNNING`、無任何錯誤** |
| 06:10 / 06:15 | **監控：`F`**，「capture instance 缺欄位：orders → channel」 |
| 06:17 | BQ：筆數 864 正確、`updated_at` 已同步到 06:06:07，**但沒有 `channel` 欄位** |
| 06:18:49 | `05_reenable_cdc.sql`（舊版 fix）停用並重建 `dbo_orders` capture instance |
| 06:18:50 | 修復後 5 筆 `channel = app` |
| **06:19:26** | **stream `FAILED_PERMANENTLY`**，`reason: SQLSERVER_CDC_LOST_RECORDS`（36 秒後） |
| 06:20:04 | 監控：`HEALTHY`（當下讀到的 stream 仍是 `RUNNING`，狀態更新的時間差） |
| 06:33:24 | **Datastream `RunStream` API**，`CdcStrategy = most_recent_start_position` |
| **06:34:05** | **stream `RUNNING`**（41 秒恢復） |
| 06:34:1x | 恢復後新增 1 筆 `channel = store`，來源 865 筆 |
| 06:34:25 | backfill `orders` |
| 06:36:02 | **BQ 自動新增 `channel` 欄位；865 筆 `order_id` + `status` + `channel` 逐筆一致**（web 50 / app 5 / store 1） |

**觀察**

1. **F3 最隱蔽**：筆數正確、`updated_at` 也有同步，只少了一個欄位的值。筆數比對抓不到，**只有監控程式的欄位比對抓得到**。
2. **停用再重建 capture instance 會讓 stream `FAILED_PERMANENTLY`**：停用會刪除舊 instance 的變更紀錄，Datastream 判定資料遺失。這次錯誤訊息是準確的（直接點出 CDC 被停用）。
3. `FAILED_PERMANENTLY` **不是真的救不回來**：一般 resume 無效，但 `RunStream`（console 的 Recover）從最新位置開始，41 秒恢復。gcloud 沒有對應指令，要用 API 或 console。
4. RunStream 從最新位置開始會**跳過中間的變更**，所以一定要接著 backfill。
5. backfill 後 **BigQuery 自動新增 `channel` 欄位**（schema 演進由 Datastream 處理），不需要手動改 BQ schema。
6. 監控程式在 stream 剛轉為 `FAILED_PERMANENTLY` 的那一輪讀到 `RUNNING`，判定 `HEALTHY`；狀態有延遲，下一輪才會正確。

**分析與建議**

- **F3 的正確 SOP**：`05_reenable_cdc.sql MODE=rebuild` → 預期 stream `FAILED_PERMANENTLY` → **RunStream（從最新位置）** → backfill 該表 → 比對。`05` 已改成 `fix` 不會重建、要明確指定 `rebuild` 才執行。
- 待評估：SQL Server 每張表可有 2 個 capture instance，先建新的、不停用舊的，Datastream 是否會切換而不 `FAILED_PERMANENTLY`（可避免 RunStream）。
- 監控程式：判定 `STREAM_FAILED_PERMANENTLY` 時，manual steps 要寫出 RunStream 恢復方法；F3 的 manual steps 要改成新 SOP（需重新 build image）。
- **給客戶**：表加欄位時，若要讓新欄位進 BigQuery，就需要走上述流程；正式環境排在離峰，並預期該表在 backfill 完成前不完整。

---

## 情境 F2：新增資料表（2026-11-25）

**製造**：`sql -v SCENARIO=F2 -i sql/04_scenario_f.sql`。建立 `customers`（有 PK）並寫入 100 筆，不開 CDC。stream 同步整個 `dbo` schema。

| 時間（UTC） | 事件 |
|---|---|
| 05:35:48 | 建立 `customers`、寫入 100 筆（無 CDC） |
| 05:35 → 05:47 | **Datastream：stream `RUNNING`、objects 只有 `heartbeat` / `orders`，完全沒發現新表**；BQ 無 `dbo_customers` |
| 05:40:04 | **監控：`F`**，「沒開 CDC 的表：customers」 |
| 05:45:03 | 監控：`F` |
| 05:48:38 | `05_reenable_cdc.sql MODE=fix` → `customers` 開 CDC |
| 05:48:39 | CDC 開啟後寫入 2 筆（101、102），來源 102 筆 |
| **05:49:22** | **Datastream 自動發現 `dbo.customers`**（開 CDC 後約 40 秒），BQ 建立 `dbo_customers` |
| 05:50:04 | 監控：`HEALTHY`（BQ 表剛建立、尚無資料，筆數比對跳過） |
| 05:55 / 06:00 | **監控：`DATA_GAP`**：BQ 只有 2 筆（開 CDC 後的），**原有 100 筆沒有自動 backfill** |
| 06:03:19 | 手動 backfill `customers`（該 object 原本**沒有任何 backfill job**） |
| 06:04:42 | BQ `dbo_customers` 102 筆，與來源一致 |
| 06:05:03 | 監控：`HEALTHY` |

**觀察**

1. **沒開 CDC 的新表，Datastream 完全不知道它存在**：沒有 object、沒有錯誤。只看 Datastream 會漏掉。
2. 開 CDC 後 Datastream **約 40 秒自動發現**新表並建立 BigQuery 表（schema 層級的 include 有效）。
3. **stream 的 `backfill_all` 不會套用到後來才發現的新表**：新 object 沒有 backfill job，只同步開 CDC 之後的變更 → 原有資料**靜默遺失**（BQ 有表有資料，看起來正常）。
4. 監控程式兩道檢查都有作用：開 CDC 前由逐表 CDC 檢查判定 `F`，開 CDC 後由筆數比對判定 `DATA_GAP`。
5. 小盲點：BQ 表剛建立、還沒資料時，筆數比對會跳過（05:50 判定 `HEALTHY`），下一輪才抓到。

**分析與建議**

- 新增表的 SOP（兩步，缺一不可）：**開 CDC → backfill 該 object**。只開 CDC 會漏掉表裡原有的資料。
- 適合納入 Plan B 自動化：偵測到新表 → 開 CDC → 等 Datastream 發現 object → backfill。
- 監控程式改進：BQ 表不存在或為空、來源卻有資料時，也應判定為缺口（目前會跳過）。

---

## 情境 A：網路斷線（2026-11-25）

**製造**：`terraform.tfvars` 設 `allow_datastream = false` → `terraform apply`（從 authorized networks 移除 5 個 Datastream IP）。監控程式走 Cloud SQL Connector，不受 authorized networks 影響。

| 時間（UTC） | 事件 |
|---|---|
| 02:55:05 | 開始持續寫入（540 輪 × 5 秒） |
| 03:00–03:15 | 監控：`HEALTHY` × 4 |
| 03:17:53 → 03:18:39 | apply 斷網（Cloud SQL 網路設定更新 42 秒，不重啟） |
| 03:19:04 | **stream `FAILED`**，`reason: WRONG_HOSTNAME`（斷網後約 25 秒） |
| 03:20:04 | 監控：`STREAM_DOWN` → resume（第 1 次，失敗） |
| 03:25 / 03:30 | 監控：`STREAM_DOWN_COOLDOWN`（4.9 / 10.0 分鐘），不 resume |
| 03:35:05 | 監控：`STREAM_DOWN` → resume（第 2 次，失敗） |
| 03:40 / 03:45 | 監控：`STREAM_DOWN_COOLDOWN` |
| 03:40:08 | 持續寫入結束（斷網期間寫入約 22 分鐘） |
| 03:49:58 → 03:50:44 | apply 恢復網路（41 秒） |
| 03:50:05 | 監控：`STREAM_DOWN` → resume（第 3 次；送出時網路尚未恢復完成） |
| 03:51:17 | **stream `RUNNING`**（網路恢復後約 33 秒） |
| 03:51:26 | **SQL Server 與 BigQuery 逐筆一致**：951 筆，max id 30701，PAID 78 |

**觀察**

1. 斷網後約 25 秒 stream 就 `FAILED`，比預期快（原本以為既有連線會撐一陣子）。
2. 冷卻機制有效：斷網 32 分鐘內監控程式只 resume 3 次，約每 15 分鐘一次，沒有 resume 風暴。
3. 實際 resume 間隔是 15 分鐘而不是 10 分鐘：冷卻 10 分鐘 + 排程 5 分鐘的顆粒度，03:30 那輪剛好卡在 10.0 分鐘邊界沒過門檻。
4. 網路恢復後 33 秒就 RUNNING，是**時間點巧合**：第 3 次 resume 在網路恢復前 39 秒送出，Datastream 啟動過程中網路恢復就接上了。**一般情況下，網路恢復後最久要等約 15 分鐘**（下一次冷卻結束的 resume）。
5. 斷網期間寫入的資料全部補上（含 UPDATE / DELETE），**不需要 backfill**：CDC change table 保留了變更（遠小於 3 天 retention）。
6. 錯誤代碼 `WRONG_HOSTNAME` 誤導，但 `originalMessage` 明確提到 firewall（見「待討論議題」）。

**分析與建議**

- **網路問題監控程式無法自己修**（網路層歸 Terraform / 網管），它能做的是「網路一恢復就盡快接回」。恢復速度取決於冷卻時間與排程間隔：
  - 目前設定：網路恢復後 0–15 分鐘接回
  - 冷卻 9 分鐘 + 排程 5 分鐘：0–10 分鐘接回，resume 頻率約每 10 分鐘一次
- **改進：依錯誤類型調整行為**。`WRONG_HOSTNAME` / 連線逾時這類「網路層」錯誤，resume 必定失敗直到網路恢復；監控程式可以在 log 明確寫「疑似網路 / 防火牆問題，請檢查 authorized networks / VPN」，而不是只寫 resume。
- **交叉檢查可以分辨網路問題**：監控程式（Connector）連得上 DB、Datastream 卻連不上 → 幾乎可以確定是 Datastream 到 DB 之間的網路 / 防火牆，而不是 DB 本身。這可以寫進監控程式的判斷，也適用於客戶的 VPN / 防火牆情境。

---

## 情境 G：整個 DB 刪除後重建（監控程式版，2026-11-25）

**製造**：`sql -i sql/06_scenario_g.sql`（關 CDC → DROP DATABASE → CREATE → 建表 → 灌回 `orders`），之後寫入 5 筆。人工步驟（重開 CDC、backfill）由 Claude 扮演維運人員執行，其餘交給監控程式。

| 時間（UTC） | 事件 |
|---|---|
| 07:15:24 | 基準：stream `RUNNING` |
| 07:15:30 | G 完成：DB 重建、CDC 消失、datastream / monitor 使用者對應消失；寫入 5 筆（缺口） |
| 約 07:16 | stream `FAILED`（`SQLSERVER_MISSING_DATABASE`）；Datastream 每 5 秒重試，log：`Cannot open database "pocdb" ... The login failed` |
| **07:20:03** | **監控：`G`**（`db_cdc_disabled, SQLSERVER_MISSING_DATABASE`），不自動 resume / backfill，log 列出層級 3 步驟 |
| 07:25:03 | 監控：`G` |
| 07:25:12 | **人工**：`02_enable_cdc.sql`（DB / 表 CDC、使用者對應） |
| 07:25:21 | CDC 重開後寫入 3 筆 |
| **07:26:03** | **Datastream 自己恢復**（沒有任何 resume 呼叫），寫入 3 筆到 BQ；07:26:06 `RUNNING` |
| **07:30:04** | **監控：`DATA_GAP`**（BQ 缺那 5 筆） |
| 07:35:17 | **人工**：backfill `orders`、`heartbeat` |
| 07:36:44 | **SQL Server 與 BigQuery 逐筆一致**：873 筆 |
| 07:40:03 | 監控：`HEALTHY` |

**觀察**

1. 監控程式兩輪都正確判定 `G`、**沒有亂 resume**，訊息同時列出來源狀態（`db_cdc_disabled`）與 Datastream 錯誤代碼。
2. 人工重開 CDC 後，**Datastream 約 50 秒自己恢復**，監控程式預期的 `G_SOURCE_RECOVERED` 沒有機會出現（見「待討論議題 0-1」）。
3. **自動恢復後，DB 重建到 CDC 重開之間的 5 筆仍然不在 BigQuery**，監控程式下一輪用 `DATA_GAP` 抓到 → backfill 後一致。和手動版結論相同：**backfill 不能省**。
4. 重建後資料內容和原本相同（灌回同樣的資料），所以這次 backfill 不清 BQ 也一致；若客戶重建後資料內容不同，要先清 BQ 表（見 F1）。
5. 本次測試建的 `customers`、`events_nopk` 在 DB 重建後消失（`06` 只重建 `orders` / `heartbeat`），BigQuery 仍留著它們的舊表：**DB 重建時，來源已不存在的表在 BQ 也會殘留**。

**和手動版（2026-11-24）的對照**

| | 手動版 | 監控程式版 |
|---|---|---|
| 偵測 | 人看 stream 狀態 | 監控程式下一輪判定 `G`（≤ 5 分鐘） |
| 告訴維運人員要做什麼 | 無 | log 列出層級 3 步驟 |
| 重開 CDC 後 | 人工 resume | Datastream 自己恢復 |
| 發現資料缺口 | 人工比對筆數 | 監控程式 `DATA_GAP` |
| backfill | 人工 | 人工（Plan B 可自動化） |

### 手動版重點（2026-11-24）

詳細時間線見 [CLAUDE.md](../CLAUDE.md)「情境 G 實測結果」。DB 重建後約 31 秒 stream `FAILED`；人工 `02` → resume → BQ 缺 5 筆（最大 ID 相同）→ backfill 後一致。
