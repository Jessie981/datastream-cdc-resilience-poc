# State bucket 由 gcloud 手動建立（見 README），backend 區塊不能使用變數。
terraform {
  backend "gcs" {
    bucket = "techcenter-dev-tfstate-cdc-poc"
    prefix = "datastream-cdc-poc"
  }
}
