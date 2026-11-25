resource "google_bigquery_dataset" "cdc" {
  dataset_id  = var.bq_dataset_id
  location    = var.region
  description = "Datastream CDC 目的地（PoC）"
  labels      = var.labels

  # PoC：destroy 時連同 Datastream 建立的表一起刪
  delete_contents_on_destroy = true

  depends_on = [google_project_service.this]
}
