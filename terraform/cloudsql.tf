# Datastream 在此 region 的 static IPs（不寫死）
data "google_datastream_static_ips" "this" {
  location = var.region

  depends_on = [google_project_service.this]
}

# instance 名稱刪除後約一週內不能重用，加隨機後綴方便重建
resource "random_id" "sql_suffix" {
  byte_length = 2
}

locals {
  datastream_networks = var.allow_datastream ? [
    for idx, ip in data.google_datastream_static_ips.this.static_ips : {
      name  = "datastream-${idx}"
      value = "${ip}/32"
    }
  ] : []

  admin_networks = [
    for idx, cidr in var.admin_cidrs : {
      name  = "admin-${idx}"
      value = cidr
    }
  ]
}

resource "google_sql_database_instance" "source" {
  name             = "${var.name_prefix}-sqlserver-${random_id.sql_suffix.hex}"
  region           = var.region
  database_version = var.sql_database_version
  root_password    = random_password.db["sqlserver"].result

  deletion_protection = var.deletion_protection

  settings {
    edition           = "ENTERPRISE" # Cloud SQL edition（非 SQL Server edition）
    tier              = var.sql_tier
    availability_type = "ZONAL" # 不開 HA，省錢
    activation_policy = var.activation_policy

    disk_type       = "PD_SSD"
    disk_size       = var.sql_disk_size_gb
    disk_autoresize = false

    deletion_protection_enabled = var.deletion_protection
    user_labels                 = var.labels

    # PoC 不需要備份
    backup_configuration {
      enabled = false
    }

    ip_configuration {
      ipv4_enabled = true # Public IP + authorized networks

      dynamic "authorized_networks" {
        for_each = concat(local.datastream_networks, local.admin_networks)
        content {
          name  = authorized_networks.value.name
          value = authorized_networks.value.value
        }
      }
    }
  }

  depends_on = [google_project_service.this]
}

resource "google_sql_database" "source" {
  name     = var.sql_database_name
  instance = google_sql_database_instance.source.name
}

# DB 層權限（db_owner / 讀 cdc schema 等）在 Phase 2 由 sql/ 腳本設定
resource "google_sql_user" "datastream" {
  name     = local.db_users["datastream"]
  instance = google_sql_database_instance.source.name
  password = random_password.db["datastream"].result
}

resource "google_sql_user" "monitor" {
  name     = local.db_users["monitor"]
  instance = google_sql_database_instance.source.name
  password = random_password.db["monitor"].result
}
