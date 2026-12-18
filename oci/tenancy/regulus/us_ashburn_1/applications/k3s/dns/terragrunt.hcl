include "root" {
  path = find_in_parent_folders("root.hcl")
}

dependency "vm" {
  config_path = "../../compute/vm"

  mock_outputs = {
    instance_public_ip = "1.2.3.4"
  }
  mock_outputs_allowed_terraform_commands = ["validate", "plan"]
}

generate "provider" {
  path      = "provider.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<EOF
terraform {
  required_version = ">= 1.14.9"
  required_providers {
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 4.41.0"
    }
  }
}

variable "cloudflare_api_token" {
  type      = string
  sensitive = true
}

provider "cloudflare" {
  api_token = var.cloudflare_api_token
}
EOF
}

generate "main" {
  path      = "main.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<EOF
variable "zone_id"  { type = string }
variable "vm_ip"    { type = string }
variable "cloudflare_account_id" { type = string }

# DNS records for HTTP(S) apps are managed by external-dns in K3s. Minecraft
# uses a direct TCP connection, so its record must stay DNS-only.
resource "cloudflare_record" "minecraft" {
  zone_id = var.zone_id
  name    = "minecraft"
  type    = "A"
  content = var.vm_ip
  proxied = false
  ttl     = 1
}

# TeamSpeak tambem usa conexoes diretas UDP/TCP, que o proxy HTTP da Cloudflare
# nao transporta no plano comum. Por isso o registro e DNS-only.
resource "cloudflare_record" "teamspeak" {
  zone_id = var.zone_id
  name    = "teamspeak"
  type    = "A"
  content = var.vm_ip
  proxied = false
  ttl     = 1
}

# A zona usa SSL Flexible globalmente. Este ruleset já existia no painel;
# importamo-lo para preservar sua regra legada e aplicar Full (strict) aos
# hosts servidos pelo k3s.
resource "cloudflare_ruleset" "http_config_settings" {
  zone_id     = var.zone_id
  name        = "default"
  description = ""
  kind        = "zone"
  phase       = "http_config_settings"

  rules {
    action      = "set_config"
    description = "ssl rule rewrite"
    enabled     = false
    expression  = "(http.host eq \"seila.vinny.dev.br\")"
    ref         = "fce8ae6674dd4a38b318d0798b9deae1"

    action_parameters {
      ssl = "full"
    }
  }

  # Flexible faz o Cloudflare falar HTTP puro com o origin: o trecho
  # Cloudflare -> regulus atravessa a internet sem cifra nenhuma (senha de
  # login, bearer token, tudo). Full (strict) para todo host servido pelo
  # Traefik do k3s, que tem certificado válido do cert-manager para cada um.
  # E o Traefik só aceita TLS 1.3 com ML-KEM (TLSOption default em
  # argocd/values/traefik.yaml), então esse trecho passa a ser pós-quântico.
  #
  # Host novo no k3s entra nesta lista. Host fora do k3s NÃO entra: sem
  # certificado válido no origin, strict responde 526.
  rules {
    action      = "set_config"
    description = "k3s origin TLS (strict + PQC no Traefik)"
    enabled     = true
    expression  = "(http.host in {\"memory.vinny.dev.br\" \"grafana-mcp.vinny.dev.br\" \"grafana-k3s.vinny.dev.br\" \"argocd-k3s.vinny.dev.br\" \"fortuna.vinny.dev.br\" \"oraculo.vinny.dev.br\"})"
    ref         = "k3s-origin-full-strict"

    action_parameters {
      ssl = "strict"
    }
  }
}

output "k3s_ip" {
  value = var.vm_ip
}
EOF
}

inputs = {
  zone_id               = "1e9c3dce628d58fa69c21d0f67480d58"
  cloudflare_account_id = "cde8e50a06dd73be33b9bfd8d7e16860"
  vm_ip                 = dependency.vm.outputs.instance_public_ip
  cloudflare_api_token  = run_cmd("--terragrunt-quiet", "op", "read", "op://Lab-IAC/Cloudflare API Token/credential")
}