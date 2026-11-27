# =============================================================
# 監控程式：Artifact Registry、Service Accounts、IAM、Cloud Run、Cloud Scheduler
# =============================================================

locals {
  monitor_name = "${var.name_prefix}-monitor"
}

# ---------- Artifact Registry（放 monitor-app image） ----------
resource "google_artifact_registry_repository" "monitor" {
  repository_id = local.monitor_name
  location      = var.region
  format        = "DOCKER"
  description   = "monitor-app images（PoC）"
  labels        = var.labels

  # 只保留最近 5 個版本，避免 image 累積產生儲存費
  cleanup_policy_dry_run = false
  cleanup_policies {
    id     = "keep-recent-5"
    action = "KEEP"
    most_recent_versions {
      keep_count = 5
    }
  }
  cleanup_policies {
    id     = "delete-old"
    action = "DELETE"
    condition {
      tag_state = "ANY"
    }
  }

  depends_on = [google_project_service.this]
}

# ---------- Service Accounts ----------
resource "google_service_account" "monitor" {
  account_id   = local.monitor_name
  display_name = "CDC monitor (Cloud Run)"
}

resource "google_service_account" "scheduler" {
  account_id   = "${var.name_prefix}-scheduler"
  display_name = "CDC monitor invoker (Cloud Scheduler)"
}

# ---------- 監控程式 SA 權限（最小權限，設計決策 8） ----------
# Datastream：讀 stream / object、resume、backfill
resource "google_project_iam_member" "monitor_datastream" {
  project = var.project_id
  role    = "roles/datastream.admin"
  member  = "serviceAccount:${google_service_account.monitor.email}"
}

# BigQuery：只能讀 CDC dataset（dataset 層級），可以跑查詢（project 層級）
resource "google_bigquery_dataset_iam_member" "monitor_bq_viewer" {
  dataset_id = google_bigquery_dataset.cdc.dataset_id
  role       = "roles/bigquery.dataViewer"
  member     = "serviceAccount:${google_service_account.monitor.email}"
}

resource "google_project_iam_member" "monitor_bq_job_user" {
  project = var.project_id
  role    = "roles/bigquery.jobUser"
  member  = "serviceAccount:${google_service_account.monitor.email}"
}

# Cloud SQL：透過 Cloud SQL Python Connector 連線
resource "google_project_iam_member" "monitor_cloudsql_client" {
  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "serviceAccount:${google_service_account.monitor.email}"
}

# Secret Manager：只能讀 monitor 帳號的密碼
resource "google_secret_manager_secret_iam_member" "monitor_secret" {
  secret_id = google_secret_manager_secret.db["monitor"].id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.monitor.email}"
}

# ---------- Cloud Run ----------
resource "google_cloud_run_v2_service" "monitor" {
  name     = local.monitor_name
  location = var.region
  labels   = var.labels

  # 只接受帶 IAM 驗證的請求（Scheduler 用 OIDC），不開放 allUsers
  ingress             = "INGRESS_TRAFFIC_ALL"
  deletion_protection = false

  template {
    service_account = google_service_account.monitor.email
    timeout         = "300s"

    # 一次只跑一個實例、一次一個請求，避免兩輪檢查同時 resume
    max_instance_request_concurrency = 1
    scaling {
      min_instance_count = 0
      max_instance_count = 1
    }

    containers {
      image = var.monitor_image

      resources {
        limits = {
          cpu    = "1"
          memory = "512Mi"
        }
        cpu_idle = true # 沒有請求時不收 CPU 費用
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
        name  = "HEARTBEAT_THRESHOLD_MIN"
        value = tostring(var.monitor_heartbeat_threshold_min)
      }
      env {
        name  = "CDC_RETENTION_MIN"
        value = tostring(var.monitor_cdc_retention_min)
      }
      env {
        name  = "RESUME_COOLDOWN_MIN"
        value = tostring(var.monitor_resume_cooldown_min)
      }
      env {
        name  = "DRY_RUN"
        value = tostring(var.monitor_dry_run)
      }
      env {
        name  = "AUTO_RESYNC"
        value = tostring(var.monitor_auto_resync)
      }
      env {
        name  = "RESYNC_JOB_NAME"
        value = google_cloud_run_v2_job.resync.id
      }
      env {
        name  = "RESYNC_COOLDOWN_MIN"
        value = tostring(var.monitor_resync_cooldown_min)
      }
    }
  }

  depends_on = [
    google_project_service.this,
    google_secret_manager_secret_iam_member.monitor_secret,
  ]
}

# Scheduler SA 只能呼叫這個 Cloud Run 服務（設計決策 8）
resource "google_cloud_run_v2_service_iam_member" "scheduler_invoker" {
  name     = google_cloud_run_v2_service.monitor.name
  location = google_cloud_run_v2_service.monitor.location
  role     = "roles/run.invoker"
  member   = "serviceAccount:${google_service_account.scheduler.email}"
}

# ---------- Cloud Scheduler ----------
resource "google_cloud_scheduler_job" "monitor" {
  name             = "${local.monitor_name}-check"
  region           = var.region
  description      = "定時觸發 CDC 監控檢查"
  schedule         = var.monitor_schedule
  time_zone        = "Asia/Taipei"
  attempt_deadline = "320s"

  # 建立時先暫停：image 還是 placeholder，部署真正的 image 後再 resume。
  # 之後由 poc-power skill / gcloud 控制暫停與恢復，Terraform 不管（避免 drift）。
  paused = true

  # 失敗不重試（retry_count 預設就是 0），等下一輪即可。
  # 不寫 retry_config { retry_count = 0 }：API 不儲存 0，會造成每次 plan 都有 diff。

  http_target {
    http_method = "POST"
    uri         = "${google_cloud_run_v2_service.monitor.uri}/check"

    oidc_token {
      service_account_email = google_service_account.scheduler.email
      audience              = google_cloud_run_v2_service.monitor.uri
    }
  }

  lifecycle {
    ignore_changes = [paused]
  }

  depends_on = [google_cloud_run_v2_service_iam_member.scheduler_invoker]
}
