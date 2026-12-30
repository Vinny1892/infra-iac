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

# DNS records for HTTP(S) apps are managed by external-dns in K3s. O registro
# minecraft (DNS-only) saiu com o descomissionamento de 29/12/2026 (t_2dd743dc).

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
    expression  = "(http.host in {\"memory.vinny.dev.br\" \"grafana-mcp.vinny.dev.br\" \"grafana-k3s.vinny.dev.br\" \"argocd-k3s.vinny.dev.br\" \"fortuna.vinny.dev.br\" \"render.vinny.dev.br\" \"bifrost.vinny.dev.br\" \"airdrop.vinny.dev.br\"})"
    ref         = "k3s-origin-full-strict"

    action_parameters {
      ssl = "strict"
    }
  }

  # O Rocket Loader da zona reescreve os <script> do HTML na borda (muda o type
  # e injeta /cdn-cgi/.../rocket-loader.min.js). No bifrost isso quebra o
  # bootstrap do bundle WASM do Dioxus; desligado so para os hosts dele.
  # O ref ficou com o nome antigo de proposito: trocar o ref recria a regra.
  # airdrop.vinny.dev.br so redireciona (301) para bifrost.vinny.dev.br desde
  # t_df68fca2; sai daqui quando o Vinicius mandar tirar o redirect.
  rules {
    action      = "set_config"
    description = "bifrost: sem Rocket Loader (bootstrap WASM)"
    enabled     = true
    expression  = "(http.host in {\"bifrost.vinny.dev.br\" \"airdrop.vinny.dev.br\"})"
    ref         = "airdrop-no-rocket-loader"

    action_parameters {
      rocket_loader = false
    }
  }
}

# --- Cloudflare Access: render.vinny.dev.br (t_bd27a4d4) --------------------
# Plano Zero Trust Free (teams_free, US$ 0, até 50 usuários). O IdP GitHub já
# existia na conta (criado no painel); só o referenciamos pelo id, porque
# gerenciá-lo aqui poria o client_secret do OAuth App no state.
#
# Os service tokens NÃO são recursos Terraform: o client_secret só aparece na
# criação e iria parar no state. Foram criados pela API com o segredo gravado
# direto no 1Password (Lab-IAC/Render Server, campos cf-access-<nome>-id/-secret).
# Aqui entram só os ids (UUID do token, que não é credencial). Os tokens vencem
# em 2027-12-30 (duration 8760h): renovar com "rotate" na API e regravar no 1P.
variable "render_access_allowed_email" {
  type      = string
  sensitive = true
}
variable "github_idp_id"            { type = string }
variable "render_service_token_ids" { type = map(string) }

# Painel web (/, /login, /jobs*, /workers*, /upload, assets): login GitHub,
# só a conta do Vinicius. O login por senha do painel continua por trás.
resource "cloudflare_zero_trust_access_application" "render_panel" {
  account_id                = var.cloudflare_account_id
  name                      = "render-panel"
  type                      = "self_hosted"
  domain                    = "render.vinny.dev.br"
  self_hosted_domains       = ["render.vinny.dev.br"]
  session_duration          = "24h"
  allowed_idps              = [var.github_idp_id]
  auto_redirect_to_identity = true
  app_launcher_visible      = false
}

resource "cloudflare_zero_trust_access_policy" "render_panel_github" {
  account_id     = var.cloudflare_account_id
  application_id = cloudflare_zero_trust_access_application.render_panel.id
  name           = "render-panel-github-vinny1892"
  precedence     = 1
  decision       = "allow"

  include {
    email = [var.render_access_allowed_email]
  }
  # Mesmo e-mail por outro IdP (OTP etc.) não entra: exige o login GitHub.
  require {
    login_method = [var.github_idp_id]
  }
}

# API das máquinas (/api/v1/*), MCP (/mcp) e /healthz: só service tokens. O
# caminho mais específico vence o app do painel no mesmo host. O Bearer do
# render-server continua valendo por trás (defesa em profundidade).
resource "cloudflare_zero_trust_access_application" "render_api" {
  account_id           = var.cloudflare_account_id
  name                 = "render-api"
  type                 = "self_hosted"
  domain               = "render.vinny.dev.br/api/v1"
  self_hosted_domains  = ["render.vinny.dev.br/api/v1", "render.vinny.dev.br/mcp", "render.vinny.dev.br/healthz"]
  session_duration     = "1h"
  app_launcher_visible = false
}

resource "cloudflare_zero_trust_access_policy" "render_api_service_tokens" {
  account_id     = var.cloudflare_account_id
  application_id = cloudflare_zero_trust_access_application.render_api.id
  name           = "render-api-service-tokens"
  precedence     = 1
  decision       = "non_identity"

  include {
    service_token = values(var.render_service_token_ids)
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

  # Access do render (t_bd27a4d4). O e-mail é PII e o repo é público: vem do 1P.
  github_idp_id               = "3b62f6ac-f9a0-4de8-a173-4a6fc9536f8b"
  render_access_allowed_email = run_cmd("--terragrunt-quiet", "op", "read", "op://Lab-IAC/Render Server/cf-access-allowed-email")
  render_service_token_ids = {
    render-leo          = "3fe48778-86a8-4d84-be59-92369cdab45d"
    render-pc-windows-1 = "88e340a6-02b7-4e04-8a8d-a6631492859e"
    render-pc-linux-1   = "468225d5-692e-4f5a-b2c2-be2d52c0201a"
  }
}