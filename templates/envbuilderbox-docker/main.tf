terraform {
  required_providers {
    coder = {
      source  = "coder/coder"
      version = "~> 2.0"
    }
    docker = {
      source = "kreuzwerker/docker"
    }
    envbuilder = {
      source = "coder/envbuilder"
    }
  }
}

variable "docker_socket" {
  type        = string
  default     = ""
  description = "(Optional) Docker socket URI (e.g. unix:///var/run/docker.sock) - leave empty to use host default"
}

variable "enable_kvm" {
  type    = bool
  default = true
}

variable "enable_libvirt" {
  type    = bool
  default = true
}

variable "enable_tun" {
  type    = bool
  default = true
}

variable "cache_repo" {
  type    = string
  default = ""
  description = "(Optional) Use a container registry as a cache to speed up builds."
}

variable "insecure_cache_repo" {
  type    = bool
  default = false
  description = "Enable this option if your cache registry does not serve HTTPS."
}

provider "coder" {}
provider "docker" {
  host = var.docker_socket != "" ? var.docker_socket : null
}
provider "envbuilder" {}

data "coder_provisioner" "me" {}
data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

data "coder_parameter" "repo_url" {
  description  = "Enter a repository URL."
  display_name = "Repository URL"
  name         = "repo_url"
  mutable      = true
  order        = 0
}

data "coder_parameter" "fallback_image" {
  default      = "codercom/enterprise-base:ubuntu"
  description  = "This image runs if the devcontainer fails to build."
  display_name = "Fallback Image"
  mutable      = true
  name         = "fallback_image"
  order        = 3
}

data "coder_parameter" "devcontainer_builder" {
  default      = docker_image.devcontainer_builder_image.name
  description  = "Image that will build the devcontainer (envbuilder)."
  display_name = "Devcontainer Builder"
  mutable      = true
  name         = "devcontainer_builder"
  order        = 4
}

data "local_sensitive_file" "cache_repo_dockerconfigjson" {
  count    = var.cache_repo == "" ? 0 : 1
  filename = "" # set this if you provide an alternative docker config path
}

locals {
  repo_url = data.coder_parameter.repo_url.value

  workspace_cache_repo = var.cache_repo == "" ? "" : "${var.cache_repo}:${data.coder_workspace.me.id}"
  workspace_image     = var.cache_repo == "" ? data.coder_parameter.fallback_image.value : envbuilder_cached_image.cached[0].image

  envbuilder_env = {
    "ENVBUILDER_GIT_URL"            = local.repo_url
    "ENVBUILDER_CACHE_REPO"         = var.cache_repo
    "ENVBUILDER_PUSH_IMAGE"         = var.cache_repo == "" ? "" : "true"
    "ENVBUILDER_INSECURE"           = var.insecure_cache_repo
    "ENVBUILDER_FALLBACK_IMAGE"     = data.coder_parameter.fallback_image.value
    "ENVBUILDER_INIT_SCRIPT"        = replace(coder_agent.main.init_script, "/localhost|127\\.0\\.0\\.1/", "host.docker.internal")
    "ENVBUILDER_DOCKER_CONFIG_BASE64" = try(data.local_sensitive_file.cache_repo_dockerconfigjson[0].content_base64, "")
    "CODER_AGENT_TOKEN"             = coder_agent.main.token
    "CODER_AGENT_URL"               = replace(data.coder_workspace.me.access_url, "/localhost|127\\.0\\.0\\.1/", "host.docker.internal")
  }

  # docker_env       = [for k, v in local.envbuilder_env : "${k}=${v}"]

  inner_image = (
    var.cache_repo == "" ?
    docker_image.devcontainer_builder_image.name :
    envbuilder_cached_image.cached[0].image
  )

  outer_envbox_env = [
    "CODER_INNER_IMAGE=${local.inner_image}",
    "CODER_INNER_USERNAME=coder",
    "CODER_BOOTSTRAP_SCRIPT=${coder_agent.main.init_script}",
    "CODER_MOUNTS=${local.coder_mounts}",
    "CODER_INNER_HOSTNAME=${data.coder_workspace.me.name}",
    "CODER_ADD_TUN=${var.enable_tun}",
    "CODER_ADD_FUSE=false",
  ]

  coder_envbox_outer_env = concat(
    local.outer_envbox_env,
    [for k, v in local.envbuilder_env : "${k}=${v}"]
  )

  coder_envbox_inner_env_names = join(",", keys(local.envbuilder_env))

  coder_mounts = join(",", compact(concat([
    "/workspaces:/workspaces",
  ], [
      var.enable_kvm     ? "/dev/kvm:/dev/kvm"                 : "",
      var.enable_libvirt ? "/var/run/libvirt:/var/run/libvirt" : "",
      var.enable_tun     ? "/dev/net/tun:/dev/net/tun"         : "",
    "/lib/modules:/lib/modules:ro",
    "/usr/src:/usr/src:ro"
  ])))
}

resource "docker_image" "devcontainer_builder_image" {
  name         = "brickmasterhunt/envbuilder:latest"
  keep_locally = true
}

resource "docker_volume" "home_volume" {
  name = "coder-${data.coder_workspace.me.id}-home"
  # Protect the volume from being deleted due to changes in attributes.
  lifecycle {
    ignore_changes = all
  }
  # Add labels in Docker to keep track of orphan resources.
  labels {
    label = "coder.owner"
    value = data.coder_workspace_owner.me.name
  }
  labels {
    label = "coder.owner_id"
    value = data.coder_workspace_owner.me.id
  }
  labels {
    label = "coder.workspace_id"
    value = data.coder_workspace.me.id
  }
  # This field becomes outdated if the workspace is renamed but can
  # be useful for debugging or cleaning out dangling volumes.
  labels {
    label = "coder.workspace_name_at_creation"
    value = data.coder_workspace.me.name
  }
}

resource "docker_volume" "workspaces" {
  name = "coder-${data.coder_workspace.me.id}"
  # Protect the volume from being deleted due to changes in attributes.
  lifecycle {
    ignore_changes = all
  }
  # Add labels in Docker to keep track of orphan resources.
  labels {
    label = "coder.owner"
    value = data.coder_workspace_owner.me.name
  }
  labels {
    label = "coder.owner_id"
    value = data.coder_workspace_owner.me.id
  }
  labels {
    label = "coder.workspace_id"
    value = data.coder_workspace.me.id
  }
  # This field becomes outdated if the workspace is renamed but can
  # be useful for debugging or cleaning out dangling volumes.
  labels {
    label = "coder.workspace_name_at_creation"
    value = data.coder_workspace.me.name
  }
}

# Check for the presence of a prebuilt image in the cache repo
# that we can use instead.
resource "envbuilder_cached_image" "cached" {
  count         = var.cache_repo == "" ? 0 : data.coder_workspace.me.start_count
  builder_image = data.coder_parameter.devcontainer_builder.value
  git_url       = data.coder_parameter.repo_url.value
  cache_repo    = local.workspace_cache_repo
  extra_env     = local.envbuilder_env
  insecure      = var.insecure_cache_repo
}

resource "docker_volume" "docker" {
  name = "coder-${data.coder_workspace.me.id}-docker"

  lifecycle {
    ignore_changes = all
  }

  labels {
    label = "coder.owner"
    value = data.coder_workspace_owner.me.name
  }
  labels {
    label = "coder.owner_id"
    value = data.coder_workspace_owner.me.id
  }
  labels {
    label = "coder.workspace_id"
    value = data.coder_workspace.me.id
  }
  labels {
    label = "coder.workspace_name_at_creation"
    value = data.coder_workspace.me.name
  }
}

resource "docker_volume" "containers" {
  name = "coder-${data.coder_workspace.me.id}-containers"

  lifecycle {
    ignore_changes = all
  }

  labels {
    label = "coder.owner"
    value = data.coder_workspace_owner.me.name
  }
  labels {
    label = "coder.owner_id"
    value = data.coder_workspace_owner.me.id
  }
  labels {
    label = "coder.workspace_id"
    value = data.coder_workspace.me.id
  }
  labels {
    label = "coder.workspace_name_at_creation"
    value = data.coder_workspace.me.name
  }
}

resource "docker_volume" "sysbox" {
  name = "coder-${data.coder_workspace.me.id}-sysbox"

  lifecycle {
    ignore_changes = all
  }

  labels {
    label = "coder.owner"
    value = data.coder_workspace_owner.me.name
  }
  labels {
    label = "coder.owner_id"
    value = data.coder_workspace_owner.me.id
  }
  labels {
    label = "coder.workspace_id"
    value = data.coder_workspace.me.id
  }
  labels {
    label = "coder.workspace_name_at_creation"
    value = data.coder_workspace.me.name
  }
}

resource "docker_volume" "docker_data" {
  name = "coder-${data.coder_workspace.me.id}-docker_data"

  lifecycle {
    ignore_changes = all
  }

  labels {
    label = "coder.owner"
    value = data.coder_workspace_owner.me.name
  }
  labels {
    label = "coder.owner_id"
    value = data.coder_workspace_owner.me.id
  }
  labels {
    label = "coder.workspace_id"
    value = data.coder_workspace.me.id
  }
  labels {
    label = "coder.workspace_name_at_creation"
    value = data.coder_workspace.me.name
  }
}

resource "docker_image" "envbox_image" {
  name         = "ghcr.io/coder/envbox:latest"
  keep_locally = true
}

module "dotfiles" {
  source   = "dev.registry.coder.com/coder/dotfiles/coder"
  version  = "1.2.3"
  agent_id = coder_agent.main.id
}

module "personalize" {
  source   = "dev.registry.coder.com/coder/personalize/coder"
  version  = "1.0.32"
  agent_id = coder_agent.main.id
}

# See https://registry.coder.com/modules/coder/code-server
module "code-server" {
  count  = data.coder_workspace.me.start_count
  source = "registry.coder.com/coder/code-server/coder"

  # This ensures that the latest non-breaking version of the module gets downloaded, you can also pin the module version to prevent breaking changes in production.
  version = "~> 1.0"

  agent_id = coder_agent.main.id
  order    = 1

  display_name = "VS Code Web"
}

# See https://registry.coder.com/modules/coder/jetbrains
module "jetbrains" {
  count      = data.coder_workspace.me.start_count
  source     = "registry.coder.com/coder/jetbrains/coder"
  version    = "~> 1.0"
  agent_id   = coder_agent.main.id
  agent_name = "main"
  folder     = "/workspaces"
}

resource "coder_agent" "main" {
  arch           = data.coder_provisioner.me.arch
  os             = "linux"
  startup_script = <<-EOT
    set -e
    sudo chown -R 1000:1000 /home/coder /workspaces
  EOT
  dir            = "/workspaces"

  # These environment variables allow you to make Git commits right away after creating a
  # workspace. Note that they take precedence over configuration defined in ~/.gitconfig!
  # You can remove this block if you'd prefer to configure Git manually or using
  # dotfiles. (see docs/dotfiles.md)
  env = {
    GIT_AUTHOR_NAME     = coalesce(data.coder_workspace_owner.me.full_name, data.coder_workspace_owner.me.name)
    GIT_AUTHOR_EMAIL    = data.coder_workspace_owner.me.email
    GIT_COMMITTER_NAME  = coalesce(data.coder_workspace_owner.me.full_name, data.coder_workspace_owner.me.name)
    GIT_COMMITTER_EMAIL = data.coder_workspace_owner.me.email
  }

  # The following metadata blocks are optional. They are used to display
  # information about your workspace in the dashboard. You can remove them
  # if you don't want to display any information.
  # For basic resources, you can use the `coder stat` command.
  # If you need more control, you can write your own script.
  metadata {
    display_name = "CPU Usage"
    key          = "0_cpu_usage"
    script       = "coder stat cpu"
    interval     = 10
    timeout      = 1
  }

  metadata {
    display_name = "RAM Usage"
    key          = "1_ram_usage"
    script       = "coder stat mem"
    interval     = 10
    timeout      = 1
  }

  metadata {
    display_name = "Home Disk"
    key          = "3_home_disk"
    script       = "coder stat disk --path $HOME"
    interval     = 60
    timeout      = 1
  }

  metadata {
    display_name = "CPU Usage (Host)"
    key          = "4_cpu_usage_host"
    script       = "coder stat cpu --host"
    interval     = 10
    timeout      = 1
  }

  metadata {
    display_name = "Memory Usage (Host)"
    key          = "5_mem_usage_host"
    script       = "coder stat mem --host"
    interval     = 10
    timeout      = 1
  }

  metadata {
    display_name = "Load Average (Host)"
    key          = "6_load_host"
    # get load avg scaled by number of cores
    script   = <<EOT
      echo "`cat /proc/loadavg | awk '{ print $1 }'` `nproc`" | awk '{ printf "%0.2f", $1/$2 }'
    EOT
    interval = 60
    timeout  = 1
  }

  metadata {
    display_name = "Swap Usage (Host)"
    key          = "7_swap_host"
    script       = <<EOT
      free -b | awk '/^Swap/ { printf("%.1f/%.1f", $3/1024.0/1024.0/1024.0, $2/1024.0/1024.0/1024.0) }'
    EOT
    interval     = 10
    timeout      = 1
  }
}

resource "coder_metadata" "container_info" {
  count       = data.coder_workspace.me.start_count
  resource_id = coder_agent.main.id
  item {
    key   = "workspace image"
    value = var.cache_repo == "" ? docker_image.devcontainer_builder_image.name : envbuilder_cached_image.cached.0.image
  }
  item {
    key   = "git url"
    value = local.repo_url
  }
  item {
    key   = "cache repo"
    value = var.cache_repo == "" ? "not enabled" : var.cache_repo
  }
}

resource "docker_container" "envbox" {
  count = data.coder_workspace.me.start_count

  name     = "coder-${data.coder_workspace_owner.me.name}-${lower(data.coder_workspace.me.name)}-envbox"
  image    = docker_image.envbox_image.name
  hostname = data.coder_workspace.me.name

  entrypoint = ["/envbox"]
  command    = ["docker"]

  cgroupns_mode = "host"
  privileged = true
  # restart = "unless-stopped"
  must_run = true
  rm       = false

  # environment variables passed to the outer envbox container
  # env = [
  #   "CODER_AGENT_TOKEN=${coder_agent.main.token}",
  #   "CODER_AGENT_URL=${replace(data.coder_workspace.me.access_url, "/localhost|127\\.0\\.0\\.1/", "host.docker.internal")}",
  #   "CODER_INNER_IMAGE=${local.inner_image}",
  #   "CODER_INNER_USERNAME=coder",
  #   "CODER_BOOTSTRAP_SCRIPT=${coder_agent.main.init_script}",
  #   "CODER_MOUNTS=${local.coder_mounts}",
  #   "CODER_INNER_HOSTNAME=${data.coder_workspace.me.name}",
  #   "CODER_ADD_TUN=${var.enable_tun}",
  #   "CODER_ADD_FUSE=false",
  #   "CODER_INNER_ENVS=${local.coder_inner_env}"
  # ]
  env = concat(
    local.coder_envbox_outer_env,
    [
      "CODER_INNER_ENVS=${local.coder_envbox_inner_env_names}"
    ]
  )

  # make sure the agent exists before envbox starts
  depends_on = [
    coder_agent.main
  ]

  volumes {
    container_path = "/workspaces"
    volume_name    = docker_volume.workspaces.name
    read_only      = false
  }

  mounts {
    target    = "/var/lib/coder/docker"
    source    = docker_volume.docker.name
    type      = "volume"
    read_only = false
  }
  mounts {
    target    = "/var/lib/coder/containers"
    source    = docker_volume.containers.name
    type      = "volume"
    read_only = false
  }
  mounts {
    target    = "/var/lib/sysbox"
    source    = docker_volume.sysbox.name
    type      = "volume"
    read_only = false
  }
  mounts {
    target    = "/var/lib/docker"
    source    = docker_volume.docker_data.name
    type      = "volume"
    read_only = false
  }
  mounts {
    target = "/usr/src"
    source = "/usr/src"
    type = "bind"
    read_only = true
  }
  mounts {
    target = "/lib/modules"
    source = "/lib/modules"
    type = "bind"
    read_only = true
  }

  dynamic "mounts" {
    for_each = var.cache_repo != "" ? [1] : []
    content {
      target    = "/root/.docker/config.json"
      source    = "/var/run/coder-secrets/docker-config-json"  # Coder mounts secrets here
      type      = "bind"
      read_only = true
    }
  }

  dynamic "mounts" {
    for_each = var.enable_kvm ? [1] : []
    content {
      target    = "/dev/kvm"
      source    = "/dev/kvm"
      type      = "bind"
      read_only = false
    }
  }
  dynamic "mounts" {
    for_each = var.enable_libvirt ? [1] : []
    content {
      target    = "/var/run/libvirt"
      source    = "/var/run/libvirt"
      type      = "bind"
      read_only = false
    }
  }
  dynamic "mounts" {
    for_each = var.enable_tun ? [1] : []
    content {
      target    = "/dev/net/tun"
      source    = "/dev/net/tun"
      type      = "bind"
      read_only = false
    }
  }

  # Add labels in Docker to keep track of orphan resources.
  labels {
    label = "coder.owner"
    value = data.coder_workspace_owner.me.name
  }
  labels {
    label = "coder.owner_id"
    value = data.coder_workspace_owner.me.id
  }
  labels {
    label = "coder.workspace_id"
    value = data.coder_workspace.me.id
  }
  labels {
    label = "coder.workspace_name"
    value = data.coder_workspace.me.name
  }
}