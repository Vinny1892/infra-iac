locals {
  # Chave estavel por regra (nsg|protocolo|origem|porta), nao o indice da lista:
  # com indice, inserir uma faixa no meio recriaria todas as regras seguintes.
  ingress_rules = merge([
    for nsg_name, nsg in var.network_security_groups : {
      for rule in nsg.ingress_rules :
      "${nsg_name}|${rule.protocol}|${rule.source}|${rule.port}" => merge(rule, { nsg = nsg_name })
    }
  ]...)
}

resource "oci_core_network_security_group" "this" {
  for_each = var.network_security_groups

  compartment_id = var.compartment_id
  vcn_id         = var.vcn_id
  display_name   = each.key
}

resource "oci_core_network_security_group_security_rule" "ingress" {
  for_each = local.ingress_rules

  network_security_group_id = oci_core_network_security_group.this[each.value.nsg].id
  direction                 = "INGRESS"
  protocol                  = each.value.protocol
  source                    = each.value.source
  source_type               = "CIDR_BLOCK"
  stateless                 = false
  description               = each.value.description

  dynamic "tcp_options" {
    for_each = each.value.protocol == "6" ? [1] : []

    content {
      destination_port_range {
        min = each.value.port
        max = each.value.port
      }
    }
  }

  dynamic "udp_options" {
    for_each = each.value.protocol == "17" ? [1] : []

    content {
      destination_port_range {
        min = each.value.port
        max = each.value.port
      }
    }
  }
}
