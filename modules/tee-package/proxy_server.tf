locals {
  # tee-proxy's two listening ports, stated once. The rendered config, the
  # systemd unit and the firewall rules below all read them, and tee_machine.tf
  # builds its PROXY_URL from local.internal_port.
  internal_port = 6661
  external_port = 6662

  # Artifact Registry needs a credential helper before `docker pull`; public
  # registries (ghcr.io, Docker Hub) do not. Konlet configured this for us, so
  # the systemd unit has to do it now - extension images generally live in
  # Artifact Registry even when the stock ones do not. Empty for public images,
  # which keeps the ExecStartPre out of the unit entirely.
  proxy_image_registry = endswith(split("/", var.tee_proxy_docker_image)[0], "-docker.pkg.dev") ? split("/", var.tee_proxy_docker_image)[0] : ""
  # Rendered as one interpolation rather than a %{ if } inside the unit heredoc:
  # template directives there disturb the <<- dedent and, worse, silently ate the
  # line-continuation backslash off the ExecStart line above them.
  registry_auth_line = local.proxy_image_registry == "" ? "" : "ExecStartPre=/usr/bin/docker-credential-gcr configure-docker --registries=${local.proxy_image_registry}\n"

  config_toml = templatefile("${path.module}/templates/tee-proxy/config.toml.tftpl", {
    redis_host                = google_redis_instance.tee_proxy_redis.host
    redis_port                = google_redis_instance.tee_proxy_redis.port
    chain_source              = var.chain_source
    indexer_host              = try(var.tee_indexer_database.hostname, "") # null in rpc mode, where [db] is not written
    indexer_port              = try(var.tee_indexer_database.port, 0)
    indexer_database_name     = try(var.tee_indexer_database.databaseName, "")
    indexer_database_user     = try(var.tee_indexer_database.user, "")
    indexer_database_password = try(var.tee_indexer_database.password, "")
    internal_port             = local.internal_port
    external_port             = local.external_port
    chain_id                  = var.chain_id
    flare_systems_manager     = var.flare_systems_manager
    relay                     = var.relay
    voter_registry            = var.voter_registry
    gcs_bucket                = google_storage_bucket.tee_proxy.name
    gcs_prefix                = var.deploy_suffix
    # "" means "no machine-path-list service"; tee-proxy spells that as the
    # zero address rather than an absent key.
    machine_path_manager   = var.machine_path_manager == "" ? "0x0000000000000000000000000000000000000000" : var.machine_path_manager
    governance_signers     = var.governance_signers
    governance_threshold   = var.governance_threshold
    governance_safe        = var.governance_safe
    governance_tee_manager = var.governance_tee_manager
    direct_api_key         = var.direct_api_key
  })

  # PRIVATE_KEY reaches the container through a 0600 EnvironmentFile rather
  # than the unit itself, so it is not visible in `systemctl cat tee-proxy`
  # or in the process table. NODE_URL and NODE_API_KEY go the same way: an
  # RPC URL can carry credentials in its path or query. Built from a map
  # rather than a heredoc with %{ if } directives, which indented every
  # conditional line. Empty values are left out.
  tee_proxy_env = join("", [
    for key, value in {
      PRIVATE_KEY    = var.tee_proxy_private_key
      DIRECT_API_KEY = var.direct_api_key
      NODE_URL       = var.chain_source == "rpc" ? var.chain_rpc_url : ""
      NODE_API_KEY   = var.chain_source == "rpc" ? var.chain_rpc_api_key : ""
    } : "${key}=${value}\n" if value != ""
  ])

  # systemd unit that runs the tee-proxy container. This replaces the Konlet
  # `gce-container-declaration` metadata key, which GCE stopped accepting on
  # 2026-07-31 ("the option to deploy a container during VM instance creation
  # that relies on a container startup agent is discontinued"). Instances
  # created before then keep running, so the breakage only shows up on the
  # first apply into a project that has none.
  # https://docs.cloud.google.com/compute/docs/containers/migrate-containers
  #
  # Ports are published with --publish rather than --network host, as Konlet
  # did: COS runs its iptables INPUT chain with policy DROP, so a host-networked
  # listener is reachable on localhost but not from tee-machine or the internet.
  #
  # Artifact Registry images get a docker-credential-gcr ExecStartPre ahead of
  # the pull; public ones (ghcr.io) do not need it. See local.proxy_image_registry.
  tee_proxy_service = <<-EOT
    [Unit]
    Description=tee-proxy
    Requires=docker.service
    After=docker.service network-online.target
    Wants=network-online.target

    [Service]
    Restart=always
    RestartSec=5
    EnvironmentFile=/etc/tee-proxy/tee-proxy.env
    # COS mounts / read-only, so docker-credential-gcr cannot write root's
    # default ~/.docker. Point both it and docker at a writable directory.
    Environment=DOCKER_CONFIG=/var/lib/tee-proxy-docker
    ExecStartPre=/bin/mkdir -p /var/lib/tee-proxy-docker
    ExecStartPre=-/usr/bin/docker rm -f tee-proxy
    ${local.registry_auth_line}ExecStartPre=/usr/bin/docker pull ${var.tee_proxy_docker_image}
    ExecStart=/usr/bin/docker run --rm --name tee-proxy \
      --cap-drop ALL \
      --security-opt no-new-privileges \
      --log-opt max-size=10m \
      --log-opt max-file=5 \
      --env PRIVATE_KEY \
      --env DIRECT_API_KEY \
      --env NODE_URL \
      --env NODE_API_KEY \
      --publish ${local.internal_port}:${local.internal_port} \
      --publish 80:${local.external_port} \
      --volume /etc/tee-proxy/config.toml:/app/config/config.toml:ro \
      ${var.tee_proxy_docker_image}
    ExecStop=/usr/bin/docker stop tee-proxy

    [Install]
    WantedBy=multi-user.target
  EOT

  # Cloud-init writes the config, the key and the unit, then starts it. All
  # three go in base64 so nothing in the rendered values can break the YAML.
  #
  # write_files always completes before runcmd, which is what guarantees the
  # bind-mount source exists before `docker run` reads it. Under Konlet the two
  # raced, and losing that race left Docker to create /etc/tee-proxy/config.toml
  # as an empty directory instead ("read config.toml: is a directory").
  cloud_config = <<-EOT
    #cloud-config
    write_files:
    - path: /etc/tee-proxy/config.toml
      permissions: '0644'
      owner: root
      encoding: b64
      content: ${base64encode(local.config_toml)}
    - path: /etc/tee-proxy/tee-proxy.env
      permissions: '0600'
      owner: root
      encoding: b64
      content: ${base64encode(local.tee_proxy_env)}
    - path: /etc/systemd/system/tee-proxy.service
      permissions: '0644'
      owner: root
      encoding: b64
      content: ${base64encode(local.tee_proxy_service)}

    runcmd:
    - systemctl daemon-reload
    - systemctl enable --now tee-proxy.service
  EOT
}

# Static IP for tee-proxy VM
resource "google_compute_address" "tee_proxy_ip" {
  name   = join("-", compact(["tee-proxy-ip", var.deploy_suffix]))
  region = var.region
}

# Container-Optimized OS VM for tee-proxy
resource "google_compute_instance" "tee_proxy" {
  # checkov:skip=CKV_GCP_38: CSEK would put the raw disk key in Terraform state; the disk uses Google-managed encryption
  # checkov:skip=CKV_GCP_40: the static public IP is tee-proxy's registered external endpoint
  name         = join("-", compact(["tee-proxy", var.deploy_suffix]))
  zone         = var.zone
  machine_type = var.tee_proxy_machine_type

  allow_stopping_for_update = true

  boot_disk {
    initialize_params {
      image = "projects/cos-cloud/global/images/family/cos-stable"
    }
  }

  service_account {
    email  = var.service_account_email
    scopes = ["cloud-platform"]
  }

  network_interface {
    network = var.network
    access_config {
      nat_ip = google_compute_address.tee_proxy_ip.address
    }
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  tags = ["tee-proxy"]

  metadata = {
    user-data = local.cloud_config
    # Only keys on the instance itself are accepted, so a project-wide key
    # cannot reach tee-proxy.
    block-project-ssh-keys = true
  }

  # `gcloud compute ssh` adds its key to the instance once project keys are
  # blocked. Ignore it, or every apply would remove it again.
  lifecycle {
    ignore_changes = [metadata["ssh-keys"]]
  }
}

# Firewall rule for tee-proxy's external API, published on host port 80 rather
# than 6662: callers' egress policies often allow standard ports only. Plain
# HTTP - never redirect it to https, Go clients turn a redirected POST into a GET.
resource "google_compute_firewall" "allow_tee_proxy_external" {
  # checkov:skip=CKV_GCP_106: tee-proxy's public API is served on port 80 by design, see the comment above
  name          = join("-", compact(["allow-tee-proxy-external", var.deploy_suffix]))
  network       = var.network
  direction     = "INGRESS"
  priority      = 1000
  source_ranges = ["0.0.0.0/0"]
  target_tags   = ["tee-proxy"]

  allow {
    protocol = "tcp"
    ports    = ["80"]
  }

  description = "Allow external port 80 for tee-proxy"
}

# Firewall rule for tee-proxy's internal port - only from tee-machine
resource "google_compute_firewall" "allow_tee_proxy_internal" {
  name          = join("-", compact(["allow-tee-proxy-internal", var.deploy_suffix]))
  network       = var.network
  direction     = "INGRESS"
  priority      = 1000
  source_ranges = ["${google_compute_instance.tee_machine.network_interface[0].network_ip}/32"]
  target_tags   = ["tee-proxy"]

  allow {
    protocol = "tcp"
    ports    = [local.internal_port]
  }

  description = "Allow internal port ${local.internal_port} for tee-proxy from tee-machine only"
}

# Firewall rule for operator SSH access to tee-proxy.
#
# Deliberately not gated on tee_machine_debug_mode. tee-proxy is a plain COS VM
# with no attestation posture to protect, and coupling the two meant turning off
# debug on the Confidential Space VM also removed the only way to reach the
# proxy - which bites exactly when you need it, since a restarted tee-machine
# leaves tee-proxy serving its cached payload and never re-pairing.
resource "google_compute_firewall" "allow_tee_proxy_ssh" {
  count = var.allow_tee_proxy_ssh ? 1 : 0

  name      = join("-", compact(["allow-tee-proxy-ssh", var.deploy_suffix]))
  network   = var.network
  direction = "INGRESS"
  priority  = 1000
  # Google's IAP TCP-forwarding range, not 0.0.0.0/0 - see allow_tee_machine_ports
  # in tee_machine.tf for why.
  source_ranges = ["35.235.240.0/20"]
  target_tags   = ["tee-proxy"]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }

  description = "Allow operator SSH access to tee-proxy, via IAP only"
}
