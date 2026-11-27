output "sql_instance_name" {
  value = google_sql_database_instance.source.name
}

output "sql_connection_name" {
  description = "Cloud SQL Auth Proxy / Python connector 使用"
  value       = google_sql_database_instance.source.connection_name
}

output "sql_public_ip" {
  value = google_sql_database_instance.source.public_ip_address
}

output "sql_database_name" {
  value = google_sql_database.source.name
}

output "datastream_static_ips" {
  value = data.google_datastream_static_ips.this.static_ips
}

output "bq_dataset_id" {
  value = google_bigquery_dataset.cdc.dataset_id
}

output "db_password_secret_ids" {
  description = "各 DB 帳號密碼的 Secret Manager secret id"
  value       = { for k, s in google_secret_manager_secret.db : k => s.secret_id }
}

output "datastream_stream_id" {
  description = "poc-power skill、gcloud 啟動 / pause stream 使用（名稱不要改）"
  value       = google_datastream_stream.this.stream_id
}

output "datastream_source_profile_id" {
  value = google_datastream_connection_profile.source.connection_profile_id
}

output "datastream_bigquery_profile_id" {
  value = google_datastream_connection_profile.bigquery.connection_profile_id
}

output "scheduler_job_name" {
  description = "poc-power skill 使用（名稱不要改）"
  value       = google_cloud_scheduler_job.monitor.name
}

output "monitor_service_url" {
  value = google_cloud_run_v2_service.monitor.uri
}

output "monitor_image_repo" {
  description = "build / push monitor-app image 的路徑前綴"
  value       = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.monitor.repository_id}"
}

output "resync_job_name" {
  description = "整個重來 Cloud Run Job 名稱（手動觸發：gcloud run jobs execute <name> --region <region>）"
  value       = google_cloud_run_v2_job.resync.name
}

