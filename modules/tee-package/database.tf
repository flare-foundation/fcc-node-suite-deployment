resource "google_redis_instance" "tee_proxy_redis" {
  # checkov:skip=CKV_GCP_95: DIRECT_PEERING only, reachable from inside the VPC alone; tee-proxy config has no Redis password
  # checkov:skip=CKV_GCP_97: DIRECT_PEERING only, reachable from inside the VPC alone; tee-proxy config does not enable Redis TLS
  project        = var.project
  name           = join("-", compact(["tee-proxy-redis", var.deploy_suffix]))
  region         = var.region
  memory_size_gb = 1

  authorized_network = var.network
  connect_mode       = "DIRECT_PEERING"
  auth_enabled       = false

  redis_configs = {
    maxmemory-policy = "noeviction"
  }
}
