# ---------- 基本 ----------
variable "project_id" {
  description = "GCP project id"
  type        = string
  default     = "techcenter-dev"
}

variable "region" {
  description = "Cloud SQL、Datastream、BigQuery 共用的 region"
  type        = string
  default     = "asia-east1"
}

variable "name_prefix" {
  description = "資源名稱前綴"
  type        = string
  default     = "cdc-poc"
}

variable "labels" {
  description = "套用到支援 labels 的資源"
  type        = map(string)
  default = {
    purpose = "poc"
    project = "datastream-cdc-resilience"
  }
}

# ---------- Cloud SQL ----------
variable "sql_database_version" {
  description = "必須是 Standard 或 Enterprise（Express 沒有 SQL Server Agent，CDC 無法運作）"
  type        = string
  default     = "SQLSERVER_2022_STANDARD"

  validation {
    condition     = can(regex("^SQLSERVER_[0-9]+_(STANDARD|ENTERPRISE)$", var.sql_database_version))
    error_message = "只允許 SQL Server STANDARD 或 ENTERPRISE。"
  }
}

variable "sql_tier" {
  description = "Cloud SQL machine type。PoC 用最小可行規格；若 API 拒絕可改 db-custom-2-7680"
  type        = string
  default     = "db-custom-1-3840"
}

variable "sql_disk_size_gb" {
  description = "資料磁碟大小（GB），最小 10"
  type        = number
  default     = 10
}

variable "sql_database_name" {
  description = "來源資料庫名稱"
  type        = string
  default     = "pocdb"
}

variable "activation_policy" {
  description = "ALWAYS = 開機；NEVER = 關機（情境 C，或不測試時省錢）"
  type        = string
  default     = "ALWAYS"

  validation {
    condition     = contains(["ALWAYS", "NEVER"], var.activation_policy)
    error_message = "activation_policy 只能是 ALWAYS 或 NEVER。"
  }
}

variable "allow_datastream" {
  description = "authorized_networks 是否包含 Datastream static IPs。false = 製造網路斷線（情境 A）"
  type        = bool
  default     = true
}

variable "admin_cidrs" {
  description = "額外允許直連的 CIDR（選用）。建議改用 Cloud SQL Auth Proxy，不需要開這裡"
  type        = list(string)
  default     = []
}

variable "deletion_protection" {
  description = "PoC 預設關閉，方便 destroy"
  type        = bool
  default     = false
}

# ---------- BigQuery ----------
variable "bq_dataset_id" {
  description = "Datastream 目的地 dataset"
  type        = string
  default     = "cdc_poc"
}

# ---------- Datastream ----------
variable "source_schema" {
  description = "Datastream 要同步的來源 schema（整個 schema，新表會自動納入）"
  type        = string
  default     = "dbo"
}

variable "bq_data_freshness_seconds" {
  description = "BigQuery data freshness（秒）。預設 900 會讓 heartbeat 誤判；只對新建的 BQ 表生效"
  type        = number
  default     = 60
}

# ---------- 監控程式 ----------
variable "monitor_image" {
  description = "monitor-app image。尚未 build 前用 placeholder；build 後改成 Artifact Registry 的路徑（見 README）"
  type        = string
  default     = "us-docker.pkg.dev/cloudrun/container/hello"
}

variable "monitor_schedule" {
  description = "Scheduler 排程（cron）。間隔必須明顯小於 heartbeat 門檻，否則會誤報"
  type        = string
  default     = "*/5 * * * *"
}

variable "monitor_heartbeat_threshold_min" {
  description = "heartbeat 落後超過幾分鐘視為異常"
  type        = number
  default     = 15
}

variable "monitor_cdc_retention_min" {
  description = "CDC retention（分鐘），停機超過此時間會 resume + backfill（情境 E 調短時要一起改）"
  type        = number
  default     = 4320
}

variable "monitor_resume_cooldown_min" {
  description = "stream 上次變更後幾分鐘內不再 resume（避免 resume 風暴）"
  type        = number
  default     = 10
}

variable "monitor_dry_run" {
  description = "true 時監控程式只判斷、不執行 resume / backfill"
  type        = bool
  default     = false
}

# ---------- Phase 7：整個重來 ----------
variable "monitor_auto_resync" {
  description = "true 時，監控程式在「來源 CDC 已正常、但資料不對」時自動觸發整個重來 Job（清空 BigQuery 並全部 backfill）"
  type        = bool
  default     = false
}

variable "monitor_resync_cooldown_min" {
  description = "上次整個重來後幾分鐘內不再自動觸發（避免反覆清空 BigQuery）"
  type        = number
  default     = 30
}

variable "resync_wait_for_cdc_min" {
  description = "整個重來 Job 在來源 CDC 未恢復時最多等幾分鐘（偵測到 DB 重建就先啟動 Job 等待；Job timeout 為 3 小時）"
  type        = number
  default     = 120
}
