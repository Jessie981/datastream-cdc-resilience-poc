# =============================================================
# Phase 7：CDC 接回來時「整個重來」的 Cloud Run Job
#   - 與監控程式共用同一個 image，進入點不同（python -m app.resync）
#   - 獨立 SA：只有它能清空 BigQuery 表（dataset 層級 dataEditor）
#   - 監控程式只能「觸發這個 Job」與「查它的執行狀態」，本身仍不能寫 BigQuery
# =============================================================

resource "google_service_account" "resync" {
  account_id   = "${var.name_prefix}-resync"
  display_name = "CDC full resync (Cloud Run Job)"
}

# Datastream：讀 stream / object、resume、RunStream、backfill
resource "google_project_iam_member" "resync_datastream" {
  project = var.project_id
  role    = "roles/datastream.admin"
  member  = "serviceAccount:${google_service_account.resync.email}"
}

# BigQuery：只能寫 CDC dataset（TRUNCATE），可以跑查詢
resource "google_bigquery_dataset_iam_member" "resync_bq_editor" {
  dataset_id = google_bigquery_dataset.cdc.dataset_id
  role       = "roles/bigquery.dataEditor"
  member     = "serviceAccount:${google_service_account.resync.email}"
}

resource "google_project_iam_member" "resync_bq_job_user" {
  project = var.project_id
  role    = "roles/bigquery.jobUser"
  member  = "serviceAccount:${google_service_account.resync.email}"
}

# Cloud SQL：用 monitor 唯讀帳號檢查 CDC、比對筆數
resource "google_project_iam_member" "resync_cloudsql_client" {
  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "serviceAccount:${google_service_account.resync.email}"
}

resource "google_secret_manager_secret_iam_member" "resync_secret" {
  secret_id = google_secret_manager_secret.db["monitor"].id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.resync.email}"
}

resource "google_cloud_run_v2_job" "resync" {
  name                = "${var.name_prefix}-resync"
  location            = var.region
  labels              = var.labels
  deletion_protection = false

  template {
    task_count  = 1
    parallelism = 1

    template {
      service_account = google_service_account.resync.email
      timeout         = "10800s" # 最多等 CDC 恢復 120 分鐘 + 清空 / backfill / 比對
      max_retries     = 0        # 失敗不自動重跑：清空表是破壞性動作，交給下一輪監控判斷

      containers {
        image   = var.monitor_image
        command = ["python", "-m", "app.resync"]

        resources {
          limits = {
            cpu    = "1"
            memory = "512Mi"
          }
        }

        env {
          name  = "PROJECT_ID"
          value = var.project_id
        }
        env {
          name  = "REGION"
          value = var.region
        }
        env {
          name  = "STREAM_ID"
          value = google_datastream_stream.this.stream_id
        }
        env {
          name  = "INSTANCE_CONNECTION_NAME"
          value = google_sql_database_instance.source.connection_name
        }
        env {
          name  = "DB_NAME"
          value = google_sql_database.source.name
        }
        env {
          name  = "DB_USER"
          value = google_sql_user.monitor.name
        }
        env {
          name  = "DB_PASSWORD_SECRET"
          value = google_secret_manager_secret.db["monitor"].secret_id
        }
        env {
          name  = "BQ_DATASET"
          value = google_bigquery_dataset.cdc.dataset_id
        }
        env {
          name  = "SOURCE_SCHEMA"
          value = var.source_schema
        }
        env {
          name  = "FRESHNESS_WAIT_SEC"
          value = tostring(var.bq_data_freshness_seconds + 30)
        }
        env {
          name  = "BACKFILL_TIMEOUT_SEC"
          value = "1800"
        }
        env {
          name  = "WAIT_FOR_CDC_MIN"
          value = tostring(var.resync_wait_for_cdc_min)
        }
      }
    }
  }

  depends_on = [
    google_project_service.this,
    google_secret_manager_secret_iam_member.resync_secret,
  ]
}

# 監控程式：可以觸發這個 Job（run.jobs.run）、查它的執行紀錄（run.executions.list）
resource "google_cloud_run_v2_job_iam_member" "monitor_resync_invoker" {
  name     = google_cloud_run_v2_job.resync.name
  location = google_cloud_run_v2_job.resync.location
  role     = "roles/run.invoker"
  member   = "serviceAccount:${google_service_account.monitor.email}"
}

resource "google_cloud_run_v2_job_iam_member" "monitor_resync_viewer" {
  name     = google_cloud_run_v2_job.resync.name
  location = google_cloud_run_v2_job.resync.location
  role     = "roles/run.viewer"
  member   = "serviceAccount:${google_service_account.monitor.email}"
}
