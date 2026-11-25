# 密碼由 Terraform 產生並存進 Secret Manager，不寫在 tfvars / 程式碼。
# 注意：密碼仍會出現在 state，state bucket 需限制權限。

locals {
  db_users = {
    # sqlserver：Cloud SQL 內建管理帳號（root_password）
    sqlserver = "sqlserver"
    # datastream：Datastream connection profile 使用
    datastream = "datastream"
    # monitor：Cloud Run 監控程式寫 heartbeat 使用（與 datastream 分開，情境 B 才不會互相影響）
    monitor = "monitor"
  }
}

resource "random_password" "db" {
  for_each = local.db_users

  length      = 24
  min_upper   = 2
  min_lower   = 2
  min_numeric = 2
  min_special = 2
  # 只用連線字串不需跳脫的特殊字元
  override_special = "-_"
}

resource "google_secret_manager_secret" "db" {
  for_each = local.db_users

  secret_id = "${var.name_prefix}-db-${each.key}-password"
  labels    = var.labels

  replication {
    user_managed {
      replicas {
        location = var.region
      }
    }
  }

  depends_on = [google_project_service.this]
}

resource "google_secret_manager_secret_version" "db" {
  for_each = local.db_users

  secret      = google_secret_manager_secret.db[each.key].id
  secret_data = random_password.db[each.key].result
}
