# State do Terraform no OCI Object Storage (bucket `lab-tfstate`), backend `oci`
# nativo do Terraform (>= 1.12). Lock nativo: objeto `<key>.lock` criado com
# If-None-Match, sem tabela externa. Autenticacao igual a do provider OCI
# (`_provider.hcl`): o mercurio exporta OCI_TERRAFORM_AUTH=InstancePrincipal e
# nao usa chave nenhuma; o dono aplica com a API key do profile local.
#
# O bucket tem versioning e ninguem alem do dono tem OBJECT_VERSION_DELETE:
# state sobrescrito ou apagado continua recuperavel como versao antiga. Quem
# cria bucket e policies e a unit `identity/object-storage`.
#
# As keys sao as mesmas de quando o state vivia no S3 da AWS (historico e
# rollback em oci/README.md, secao "State do Terraform").
locals {
  state_bucket = "lab-tfstate"
  state_region = "us-ashburn-1"

  # O backend exige o namespace literal e o repo e publico: o valor vem da API
  # (ou de OCI_OBJECTSTORAGE_NAMESPACE), nunca do git.
  state_namespace = run_cmd(
    "--terragrunt-quiet", "bash",
    "${dirname(find_in_parent_folders("root.hcl"))}/scripts/oci-objectstorage-namespace.sh"
  )
}

remote_state {
  backend = "oci"
  generate = {
    path      = "backend.tf"
    if_exists = "overwrite_terragrunt"
  }
  config = {
    bucket    = local.state_bucket
    namespace = local.state_namespace
    region    = local.state_region
    key       = "${path_relative_to_include()}/terraform.tfstate"
    auth      = get_env("OCI_TERRAFORM_AUTH", "APIKey")
  }
}
