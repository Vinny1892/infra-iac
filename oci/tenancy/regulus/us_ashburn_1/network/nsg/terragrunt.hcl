include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "provider" {
  path = find_in_parent_folders("_provider.hcl")
}

locals {
  region_vars = read_terragrunt_config(find_in_parent_folders("_locals.hcl"))

  # Faixas IPv4 oficiais da Cloudflare (https://www.cloudflare.com/ips-v4,
  # conferidas em 2026-12-14). Sao as mesmas de forwardedHeaders.trustedIPs em
  # argocd/values/traefik.yaml; tests/unit/oci_nsg_test.go exige que as duas
  # listas batam. A VCN nao tem IPv6, entao as faixas v6 nao entram aqui.
  cloudflare_ipv4 = [
    "173.245.48.0/20",
    "103.21.244.0/22",
    "103.22.200.0/22",
    "103.31.4.0/22",
    "141.101.64.0/18",
    "108.162.192.0/18",
    "190.93.240.0/20",
    "188.114.96.0/20",
    "197.234.240.0/22",
    "198.41.128.0/17",
    "162.158.0.0/15",
    "104.16.0.0/13",
    "104.24.0.0/14",
    "172.64.0.0/13",
    "131.0.72.0/22",
  ]
}

dependency "vcn" {
  config_path = "../vcn"

  mock_outputs = {
    vcn_id = "ocid1.vcn.mock"
  }
  mock_outputs_allowed_terraform_commands = ["validate", "plan"]
}

terraform {
  source = "../../../../../../atoms/oci/network/nsg"
}

# Ingress publico por VM, nao por subnet.
#
# A security list da subnet publica vale para as tres VMs que vivem nela
# (vm-regulus, danebola e mercurio), entao qualquer porta aberta ali abre nas
# tres. Por isso ela so libera trafego da VCN, e cada porta publica mora num NSG
# anexado so a VNIC que precisa dela:
#
# - regulus-public -> vm-regulus. 80/443 SO das faixas da Cloudflare: os hosts
#   HTTP do k3s sao proxied, e um origin aberto ao mundo deixava contornar a
#   Cloudflare (WAF, cache) e forjar X-Forwarded-For contra o rate limit.
#   Minecraft, TeamSpeak e o honeypot da 22 seguem DNS-only/abertos: protocolo
#   nao-HTTP nao passa pelo proxy da Cloudflare. Excecao aprovada pelo dono em
#   2026-12-09 (card t_2eae7fd8).
# - mercurio-public -> mercurio. 80/443 do mundo: mercurio.vinny.dev.br e
#   DNS-only, servido pelo nginx da propria VM, com certificado renovado por
#   HTTP-01 na 80. Mudar isso exige trocar DNS, fora do escopo aprovado.
# - danebola: NENHUM NSG. Ela so recebe trafego da VCN. O DNS publico aponta
#   para o IP da vm-regulus; o IP publico da danebola existe so para egress
#   (pull de imagem, apt, backup), e o Traefik DaemonSet com hostPort 80/443
#   nela deixou de ser um segundo origin alcancavel da internet.
inputs = {
  compartment_id = local.region_vars.locals.compartment_id
  vcn_id         = dependency.vcn.outputs.vcn_id

  network_security_groups = {
    "regulus-public" = {
      ingress_rules = concat(
        [for cidr in local.cloudflare_ipv4 : { source = cidr, protocol = "6", port = 80, description = "HTTP via Cloudflare" }],
        [for cidr in local.cloudflare_ipv4 : { source = cidr, protocol = "6", port = 443, description = "HTTPS via Cloudflare" }],
        [
          # Minecraft Java. O RCON (25575) continua exclusivamente interno no K3s.
          { source = "0.0.0.0/0", protocol = "6", port = 25565, description = "Minecraft Java (DNS-only)" },
          # TeamSpeak 6. Web/SSH Query continuam exclusivamente internos.
          { source = "0.0.0.0/0", protocol = "17", port = 9987, description = "TeamSpeak 6 - voz (DNS-only)" },
          { source = "0.0.0.0/0", protocol = "6", port = 30033, description = "TeamSpeak 6 - transferencia de arquivo (DNS-only)" },
          # A 22 nao serve SSH real (sshd na 62222, so pela VCN): cai no Cowrie,
          # hostPort 22 no namespace honeypot.
          { source = "0.0.0.0/0", protocol = "6", port = 22, description = "Honeypot Cowrie" },
        ],
      )
    }

    "mercurio-public" = {
      ingress_rules = [
        { source = "0.0.0.0/0", protocol = "6", port = 80, description = "mercurio.vinny.dev.br (DNS-only) + HTTP-01 do certbot" },
        { source = "0.0.0.0/0", protocol = "6", port = 443, description = "mercurio.vinny.dev.br (DNS-only)" },
      ]
    }
  }
}
