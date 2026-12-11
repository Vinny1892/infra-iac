include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "provider" {
  path = find_in_parent_folders("_provider.hcl")
}

locals {
  region_vars = read_terragrunt_config(find_in_parent_folders("_locals.hcl"))
}

dependency "vcn" {
  config_path = "../vcn"

  mock_outputs = {
    subnet_public = [{ id = "ocid1.subnet.mock", availability_domain = "jnRJ:US-ASHBURN-AD-1" }]
  }
  mock_outputs_allowed_terraform_commands = ["validate", "plan"]
}

# OCI Bastion: o caminho administrativo de fora da VCN depois que a security
# list deixou de abrir SSH (62222) e a API do k3s (6443) para a internet.
#
# Por que Bastion e nao porta publica com CIDR: nao ha IP residencial fixo. O
# Bastion troca "quem conhece o IP e tem a chave" por "quem tem identidade OCI
# com permissao de criar sessao E a chave SSH", com sessao de TTL curto e
# registrada na auditoria da OCI. O servico e gratuito.
#
# Use sessao de PORT_FORWARDING (tunel para IP privado:porta), nao MANAGED_SSH:
# a de port forwarding nao depende do plugin Bastion do Oracle Cloud Agent
# estar RUNNING na VM — e no Ubuntu aarch64 desta tenancy ele aparece STOPPED.
# O endpoint privado do Bastion nasce na subnet publica, entao chega nas VMs
# pela regra 10.20.0.0/16 da security list; nada mais precisa ser aberto.
#
# Aplicar esta unit exige permissao `manage bastion-family`, que o instance
# principal do mercurio NAO tem (de proposito): quem aplica e o operador, com a
# chave de API dele. Comando unico do dono e uso do tunel: scripts/oci-owner-apply.sh.
generate "main" {
  path      = "main.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<-EOF
    variable "compartment_id" {
      description = "OCID do compartment do Bastion"
      type        = string
    }

    variable "target_subnet_id" {
      description = "Subnet onde nasce o endpoint privado do Bastion (a mesma das VMs)"
      type        = string
    }

    variable "name" {
      description = "Nome do Bastion (imutavel apos a criacao)"
      type        = string
    }

    variable "client_cidr_block_allow_list" {
      description = "CIDRs de origem aceitos para abrir conexao com o Bastion"
      type        = list(string)
    }

    variable "max_session_ttl_in_seconds" {
      description = "TTL maximo de uma sessao (o servico aceita ate 10800)"
      type        = number
    }

    resource "oci_bastion_bastion" "this" {
      bastion_type                 = "STANDARD"
      compartment_id               = var.compartment_id
      target_subnet_id             = var.target_subnet_id
      name                         = var.name
      client_cidr_block_allow_list = var.client_cidr_block_allow_list
      max_session_ttl_in_seconds   = var.max_session_ttl_in_seconds
    }

    output "bastion_id" {
      description = "OCID do Bastion, usado em oci bastion session create-port-forwarding"
      value       = oci_bastion_bastion.this.id
    }
  EOF
}

inputs = {
  compartment_id   = local.region_vars.locals.compartment_id
  target_subnet_id = dependency.vcn.outputs.subnet_public[0].id
  name             = "regulusbastion"

  # Sem IP fixo do operador, a origem nao tem como ser restrita. O controle e a
  # identidade OCI (criar sessao exige IAM) + a chave SSH da sessao + o TTL.
  client_cidr_block_allow_list = ["0.0.0.0/0"]

  # 3h, o maximo do servico: cobre um deploy completo dentro de uma sessao.
  max_session_ttl_in_seconds = 10800
}
