---
name: poc-power
description: 一句話開機、關機、整個刪除或重建本 PoC 的 GCP 資源，避免不測試時產生費用。當使用者說「關機」「關掉 PoC」「下班了幫我關」「省錢」「開機」「開始測試」「PoC 現在開著嗎」「把 PoC 整個刪掉」「砍掉資源」「重建 PoC」「把環境建回來」等，或輸入 /poc-power on|off|status|destroy|rebuild 時使用。
argument-hint: "on | off | status | destroy | rebuild"
---

# PoC 開關機 / 刪除 / 重建

參數：`$ARGUMENTS`

| 參數 | 用途 | 不用時的費用 | 恢復時間 |
|---|---|---|---|
| `off` | 關機（每天下班、隔幾天才測） | 每天幾塊台幣 | 1–3 分鐘 |
| `on` | 開機 | — | — |
| `status` 或沒給參數 | 只查狀態，不做任何變更 | — | — |
| `destroy` | 整個刪除（超過一週不碰、PoC 結束） | 幾乎 0 | 30–40 分鐘（用 `rebuild`） |
| `rebuild` | destroy 之後整套建回來 | — | — |

使用者呼叫這個 skill 即代表**明確要求**變更資源，符合 CLAUDE.md「使用者明確要求才可改 GCP 資源」的規則。但所有 `terraform apply`（含 destroy）**仍須先給使用者看 plan 摘要並取得確認**（CLAUDE.md 工作規則）。

## 共通前置

- 所有指令在 repo 根目錄執行，Terraform 指令在 `terraform/` 下執行。
- **每個 Bash 指令開頭都要加** `export GOOGLE_CLOUD_QUOTA_PROJECT=techcenter-dev &&`，否則會被 VPC Service Controls 擋（403）。
- 若出現 `Reauthentication failed` 等登入過期錯誤：停下來，請使用者執行 `gcloud auth login` 與 `gcloud auth application-default login`，不要嘗試其他方式。
- plan 檔一律存在 scratchpad 目錄，例如 `<scratchpad>/poc-power.tfplan`。

取得資源名稱：`terraform output -json`

- `sql_instance_name`（Phase 1）
- `datastream_stream_id`（Phase 2 後）
- `scheduler_job_name`（Phase 4 後）
- region 用 `variables.tf` 預設 `asia-east1`，除非 `terraform.tfvars` 有覆寫

output 不存在的資源 → **跳過**，在結果中標示「尚未建立」，不要報錯。

## 管理的資源（on / off）

| 資源 | 關機方式 | 為什麼這樣做 | 何時存在 |
|---|---|---|---|
| Cloud Scheduler job | `gcloud scheduler jobs pause` | 避免監控程式在關機期間誤判異常、去 resume stream | Phase 4 之後 |
| Datastream stream | `gcloud datastream streams update --state=PAUSED` | stream 有 `ignore_changes = [desired_state]`，由 gcloud 管 | Phase 2 之後 |
| Cloud SQL instance | `terraform.tfvars` 的 `activation_policy` = `NEVER` + `terraform apply` | instance 由 Terraform 管，用 gcloud 改會造成 drift | Phase 1 之後 |

不需要管的：Cloud Run（自動縮到 0）、BigQuery、Secret Manager（費用極低）。

## status

查詢以下狀態並用一張表回報：

- Cloud SQL：`gcloud sql instances describe <name> --project=techcenter-dev --format="value(state,settings.activationPolicy)"`
- Stream：`gcloud datastream streams describe <id> --location=<region> --project=techcenter-dev --format="value(state)"`
- Scheduler：`gcloud scheduler jobs describe <name> --location=<region> --project=techcenter-dev --format="value(state)"`

若 `terraform state list` 為空 → 回報「資源已整個刪除，可用 `rebuild` 建回來」。

最後一句總結：目前是否正在產生主要費用（Cloud SQL 開機 = 是）。

## off（順序：由外而內）

1. **先查 status**。全部已經是關機狀態 → 告知使用者後結束。
2. **Scheduler**：狀態為 `ENABLED` 才執行 `gcloud scheduler jobs pause <name> --location=<region> --project=techcenter-dev`。
3. **Stream**：狀態為 `RUNNING` 才執行
   `gcloud datastream streams update <id> --location=<region> --project=techcenter-dev --state=PAUSED --update-mask=state`。
   狀態為 `NOT_STARTED`、`PAUSED`、`FAILED` → 不動，照實回報。
4. **Cloud SQL**（下稱「切換 activation_policy 流程」）：
   1. 若 `terraform/terraform.tfvars` 不存在，先 `cp terraform/terraform.tfvars.example terraform/terraform.tfvars`。
   2. 用 Edit 把 `activation_policy = "..."` 那一行改成目標值（這裡是 `"NEVER"`，保留行尾註解）。若沒有這一行就新增。
   3. 在 `terraform/` 跑 `terraform plan -no-color -out=<scratchpad>/poc-power.tfplan`。
   4. **檢查 plan**：預期只有 `google_sql_database_instance.source` 的 `settings.activation_policy` 變更（1 to change）。
      - 若 plan 還有其他變更（新增、刪除、其他欄位修改）→ **停止**，把差異列給使用者，不要 apply。
   5. 給使用者一行摘要並詢問確認，例如：「Cloud SQL `cdc-poc-sqlserver-xxxx` 將關機（ALWAYS → NEVER），1 to change，確定執行？」
   6. 使用者同意後才跑 `terraform apply -no-color <scratchpad>/poc-power.tfplan`。
5. 再查一次 status 回報結果。

## on（順序：由內而外）

1. **先查 status**。全部已經是開機狀態 → 告知使用者後結束。若資源已整個刪除 → 提示改用 `rebuild`。
2. **Cloud SQL**：執行「切換 activation_policy 流程」，目標值 `"ALWAYS"`。apply 後等 `state` 變成 `RUNNABLE`（通常 1–3 分鐘）。
3. **Stream**：狀態為 `PAUSED` 才執行 `--state=RUNNING`（同 off 的指令）。
   - `NOT_STARTED` → **不要自動啟動**（第一次啟動要在跑完 `sql/` CDC 腳本之後由使用者決定），提醒使用者即可。
   - `FAILED` → 不動，提醒使用者這需要排查，不是開機能解決的。
4. **Scheduler**：狀態為 `PAUSED` 才執行 `gcloud scheduler jobs resume <name> --location=<region> --project=techcenter-dev`。
5. 再查一次 status 回報結果。

## destroy（整個刪除）

1. **先列出會失去的東西**，讓使用者知道後果：
   - Cloud SQL 內所有資料表、測試資料、CDC 設定
   - BigQuery dataset 內所有資料（`delete_contents_on_destroy = true`）
   - Secret Manager 的密碼（重建時會產生新密碼）
   - Phase 4 之後：Artifact Registry 的 monitor-app image（重建時要重新 build / push）
   - **不會刪**：state bucket `techcenter-dev-tfstate-cdc-poc`、已開啟的 API
2. 在 `terraform/` 跑 `terraform plan -destroy -no-color -out=<scratchpad>/poc-power-destroy.tfplan`。
3. **檢查 plan**：只能有 destroy，`0 to add, 0 to change`。列出要刪除的 resource 數量與主要項目（Cloud SQL instance 名稱、dataset、stream 等）。
   - 若 plan 失敗（例如 deletion protection）→ 停止，回報錯誤原文，不要自行修改設定繞過。
4. 給使用者摘要並**明確詢問確認**，例如：「將刪除 N 個資源（Cloud SQL `cdc-poc-sqlserver-xxxx`、BigQuery `cdc_poc`…），資料無法復原，確定執行？」
5. 使用者同意後才跑 `terraform apply -no-color <scratchpad>/poc-power-destroy.tfplan`（Cloud SQL 刪除約需數分鐘）。
6. 確認 `terraform state list` 為空，回報完成，並提醒：之後用 `/poc-power rebuild` 建回來。

## rebuild（整套建回來）

依序執行。每一步完成後簡短回報進度。**某步驟所需的檔案或 output 尚不存在（該 Phase 還沒做）→ 跳過並標示「尚未實作」**。

1. **基礎設施**（Phase 1 起）
   1. 確認 `terraform/terraform.tfvars` 的 `activation_policy` 是 `"ALWAYS"`（不是就用 Edit 改掉；檔案不存在就從 example 複製）。
   2. `terraform plan -no-color -out=<scratchpad>/poc-power-rebuild.tfplan`。
   3. **檢查 plan**：預期只有新增（`0 to change, 0 to destroy`）。列出主要資源與數量。若有 change / destroy → 停止並列出差異。
   4. 提醒使用者 Cloud SQL 建立約需 10–20 分鐘，詢問確認。
   5. 同意後 `terraform apply -no-color <scratchpad>/poc-power-rebuild.tfplan`（timeout 設長一點；建議用背景執行並等待完成通知）。
2. **來源 DB 初始化**（Phase 2 起：`sql/` 腳本存在時）
   - 依 README「部署流程」中執行 `sql/` 腳本的方式，依序執行 `01_schema.sql`、`02_enable_cdc.sql`。
   - 不要執行 `03`–`06`（那些是測試 / 情境用）。
3. **啟動 stream**（Phase 2 起：`datastream_stream_id` 存在時）
   - 確認 stream 為 `NOT_STARTED`，且步驟 2 已成功。
   - 詢問使用者確認後執行 `gcloud datastream streams update <id> --location=<region> --project=techcenter-dev --state=RUNNING --update-mask=state`。
4. **監控程式 image**（Phase 4 起：`scheduler_job_name` 存在時）
   - 依 README「部署流程」中 build / push monitor-app image 的方式執行，並依其說明更新 image 變數後再走一次 plan → 確認 → apply。
5. 最後執行 status，並回報：資源狀態、目前正在計費、做完了哪些步驟、跳過了哪些步驟。

## 注意事項

- **情境 C（來源 DB 停機）的測試也是用 `activation_policy = NEVER`**，但那時 Scheduler 和 stream 要保持運作。若使用者正在測試情境 C，提醒他不要用 `off`，而是直接改 tfvars。
- 不要動 `allow_datastream` 或其他與開關機無關的 tfvars 變數。
- 不要刪除 state bucket。
- 任何指令失敗：停下來，回報錯誤原文，不要嘗試其他繞過方式。
- 回覆使用繁體中文。
