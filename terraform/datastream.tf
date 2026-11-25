# ---------- Connection profiles ----------

# 來源：Cloud SQL for SQL Server（Public IP + authorized networks）
# create_without_validation：Terraform 建立時 DB 可能是關機狀態、datastream 帳號的 DB 權限也還沒設
# （要跑 sql/02），所以先不驗證；跑完 sql/ 後啟動 stream 時才會實際連線。
resource "google_datastream_connection_profile" "source" {
  connection_profile_id = "${var.name_prefix}-sqlserver"
  display_name          = "${var.name_prefix} SQL Server source"
  location              = var.region
  labels                = var.labels

  create_without_validation = true

  sql_server_profile {
    hostname = google_sql_database_instance.source.public_ip_address
    port     = 1433
    database = google_sql_database.source.name
    username = google_sql_user.datastream.name
    # 情境 B 恢復：terraform apply -replace='random_password.db["datastream"]'
    # 會同時更新 DB 帳號密碼、Secret Manager 與這裡
    password = random_password.db["datastream"].result
  }

  depends_on = [google_project_service.this]
}

# 目的地：BigQuery
resource "google_datastream_connection_profile" "bigquery" {
  connection_profile_id = "${var.name_prefix}-bigquery"
  display_name          = "${var.name_prefix} BigQuery destination"
  location              = var.region
  labels                = var.labels

  bigquery_profile {}

  depends_on = [google_project_service.this]
}

# ---------- Stream ----------

resource "google_datastream_stream" "this" {
  stream_id    = "${var.name_prefix}-stream"
  display_name = "${var.name_prefix} SQL Server to BigQuery"
  location     = var.region
  labels       = var.labels

  # 建立時不啟動；跑完 sql/ 後用 gcloud 手動啟動（設計決策 4）
  desired_state = "NOT_STARTED"

  # 建立時來源表 / CDC 可能還不存在，先不驗證
  create_without_validation = true

  source_config {
    source_connection_profile = google_datastream_connection_profile.source.id

    sql_server_source_config {
      # 整個 dbo schema：新增的表（情境 F2）也會被納入
      include_objects {
        schemas {
          schema = var.source_schema
        }
      }

      # 排除 SQL Server 開 CDC 時自動建立的系統表（沒有 CDC、不是業務資料）
      exclude_objects {
        schemas {
          schema = var.source_schema
          tables {
            table = "systranschemas"
          }
        }
      }

      # CDC 方式：change tables（設計決策）
      change_tables {}
    }
  }

  destination_config {
    destination_connection_profile = google_datastream_connection_profile.bigquery.id

    bigquery_destination_config {
      # 只對之後新建的 BQ 表生效，必須在第一次啟動前設定好（設計決策 11）
      data_freshness = "${var.bq_data_freshness_seconds}s"

      single_target_dataset {
        dataset_id = google_bigquery_dataset.cdc.id
      }

      # merge 模式：依 primary key upsert（設計決策 10）
      merge {}
    }
  }

  # 啟動時先 backfill 既有資料，再接 CDC
  backfill_all {}

  lifecycle {
    # stream 狀態由 gcloud / Cloud Run 管，避免 drift（設計決策 5）
    ignore_changes = [desired_state]
  }
}
