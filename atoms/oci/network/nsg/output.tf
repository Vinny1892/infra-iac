output "nsg_ids" {
  description = "OCID de cada NSG, por nome"
  value       = { for name, nsg in oci_core_network_security_group.this : name => nsg.id }
}
