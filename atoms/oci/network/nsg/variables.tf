variable "compartment_id" {
  description = "OCID do compartment onde os NSGs serao criados"
  type        = string
}

variable "vcn_id" {
  description = "OCID da VCN dos NSGs"
  type        = string
}

variable "network_security_groups" {
  description = <<-EOT
    NSGs por nome, cada um com suas regras de ingress (stateful, origem CIDR,
    porta unica). O NSG so vale para a VNIC que o lista em nsg_ids: e assim que
    uma VM ganha porta publica sem abri-la para as vizinhas da subnet, o que a
    security list (por subnet) nao consegue. Sem regra de egress aqui: o egress
    vem da security list da subnet, e as duas se somam.
  EOT
  type = map(object({
    ingress_rules = list(object({
      source      = string
      protocol    = string # "6" TCP, "17" UDP
      port        = number
      description = optional(string)
    }))
  }))

  validation {
    condition = alltrue(flatten([
      for nsg in values(var.network_security_groups) : [
        for rule in nsg.ingress_rules : contains(["6", "17"], rule.protocol)
      ]
    ]))
    error_message = "Este atom so aceita TCP (\"6\") ou UDP (\"17\") com porta unica."
  }
}
