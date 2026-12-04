resource "google_storage_bucket" "tee_proxy" {
  # checkov:skip=CKV_GCP_62: private bucket used only by tee-proxy's own service account; a separate log bucket adds cost for no reader
  # checkov:skip=CKV_GCP_78: private bucket written only by tee-proxy; versioning is left off on purpose
  name                        = join("-", compact([var.project, "tee-proxy", var.deploy_suffix]))
  project                     = var.project
  location                    = var.region
  force_destroy               = false
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"

  versioning {
    enabled = false
  }
}

# The tee-proxy VM already runs as var.service_account_email (see proxy_server.tf),
# so it can read/write the bucket directly without a separate identity or
# workload-identity binding, unlike upstream's Kubernetes-based deployment.
resource "google_storage_bucket_iam_member" "tee_proxy" {
  bucket = google_storage_bucket.tee_proxy.name
  role   = "roles/storage.objectUser"
  member = "serviceAccount:${var.service_account_email}"
}
