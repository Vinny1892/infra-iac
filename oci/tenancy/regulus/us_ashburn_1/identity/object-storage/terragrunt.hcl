include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "provider" {
  path = find_in_parent_folders("_provider.hcl")
}

locals {
  region_vars = read_terragrunt_config(find_in_parent_folders("_locals.hcl"))
}

# APLICADA SO PELO DONO, com a API key dele, via
# `scripts/oci-apply-iam-object-storage.sh` (runbook em
# docs/OCI-APPLY-IAM-OBJECT-STORAGE.md). O Leo nao tem IAM nem `manage buckets`
# e nunca vai ter: esta unit cria exatamente as fronteiras que o contem.
#
# A dependencia serve so para ler o nome do dynamic group. As statements do Leo
# ficam numa policy PROPRIA, aqui, e nao em `identity/leo`: assim esta unit nao
# toca na policy `leo-mercurio-lab` (o isolamento do H1 e outro apply, depois da
# migracao) e o plan de `identity/leo` continua sem diff.
dependency "leo" {
  config_path = "../leo"

  mock_outputs = {
    dynamic_group_name = "leo-mercurio"
  }
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init", "output"]
}

generate "main" {
  path      = "main.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<-EOF
    variable "tenancy_ocid" {
      description = "OCID da tenancy. Buckets, usuario, grupo e policies vivem na raiz, como as outras units do lab."
      type        = string
    }

    variable "leo_dynamic_group_name" {
      description = "Nome do dynamic group do Leo (instance principal do mercurio), lido de identity/leo"
      type        = string
    }

    # Tenancy com identity domains costuma exigir email unico por usuario. O
    # script do dono deriva o valor do proprio usuario dele (plus-address) e
    # passa por TF_VAR; nunca fica no git. So vale na criacao: o ignore_changes
    # deixa os plans seguintes (inclusive os do Leo) sem diff mesmo sem ele.
    variable "longhorn_backup_user_email" {
      description = "Email do usuario longhorn-backup (so na criacao; vem do script do dono)"
      type        = string
      default     = null
      nullable    = true
    }

    # Namespace do Object Storage. Sem compartment_id de proposito: assim a
    # chamada nao exige OBJECTSTORAGE_NAMESPACE_READ e o plan roda tambem com o
    # instance principal do Leo (que so le).
    data "oci_objectstorage_namespace" "ns" {}

    locals {
      namespace = data.oci_objectstorage_namespace.ns.namespace

      bucket_tfstate  = "lab-tfstate"
      bucket_longhorn = "lab-longhorn-backup"
      bucket_mercurio = "lab-mercurio-backup"

      leo = "dynamic-group $${var.leo_dynamic_group_name}"
    }

    # ---------------------------------------------------------------------------
    # Buckets
    #
    # Protecao de historico em camadas:
    #   - versioning nos buckets que precisam de overwrite/delete (state, Longhorn):
    #     DeleteObject vira delete marker; apagar VERSAO exige OBJECT_VERSION_DELETE,
    #     que nenhum agente recebe;
    #   - retention rule (sem lock) no bucket append-only do mercurio, onde nao ha
    #     versioning (os dois nao convivem na OCI);
    #   - BUCKET_UPDATE / BUCKET_DELETE / RETENTION_RULE_* / PAR_MANAGE ficam so
    #     com o dono — nenhuma statement abaixo os concede;
    #   - prevent_destroy: um `terragrunt destroy` distraido nao leva o bucket.
    # ---------------------------------------------------------------------------

    # State do Terraform (backend `oci`, a partir do card S). Lock nativo por
    # objeto `<key>.lock`, sem DynamoDB.
    resource "oci_objectstorage_bucket" "tfstate" {
      compartment_id        = var.tenancy_ocid
      namespace             = local.namespace
      name                  = local.bucket_tfstate
      access_type           = "NoPublicAccess"
      storage_tier          = "Standard"
      auto_tiering          = "Disabled"
      versioning            = "Enabled"
      object_events_enabled = false

      lifecycle {
        prevent_destroy = true
      }
    }

    # Backupstore do Longhorn (S3-compat, path-style). SEM retention rule: o
    # Longhorn reescreve .cfg e apaga blocos no prune, e a doc dele proibe
    # retention no backupstore. A protecao e o versioning: se a CSK vazar,
    # apagamentos e overwrites continuam recuperaveis por 14 dias. O lifecycle
    # abaixo so expira versoes NAO atuais; a versao atual nunca e tocada.
    resource "oci_objectstorage_bucket" "longhorn" {
      compartment_id        = var.tenancy_ocid
      namespace             = local.namespace
      name                  = local.bucket_longhorn
      access_type           = "NoPublicAccess"
      storage_tier          = "Standard"
      auto_tiering          = "Disabled"
      versioning            = "Enabled"
      object_events_enabled = false

      lifecycle {
        prevent_destroy = true
      }
    }

    # Backup de /opt/data do mercurio: append-only para o Leo (so CREATE, um PUT
    # por arquivo com --no-multipart). Retention de 7 dias SEM lock — lock e
    # irreversivel e prende custo; sem lock, so o dono (RETENTION_RULE_MANAGE)
    # consegue remover.
    resource "oci_objectstorage_bucket" "mercurio" {
      compartment_id        = var.tenancy_ocid
      namespace             = local.namespace
      name                  = local.bucket_mercurio
      access_type           = "NoPublicAccess"
      storage_tier          = "Standard"
      auto_tiering          = "Disabled"
      versioning            = "Disabled"
      object_events_enabled = false

      retention_rules {
        display_name = "append-only-7d"
        duration {
          time_amount = 7
          time_unit   = "DAYS"
        }
      }

      lifecycle {
        prevent_destroy = true
      }
    }

    # ---------------------------------------------------------------------------
    # Lifecycle
    #
    # O servico de lifecycle age em nome do dono e precisa de policy propria na
    # raiz. A statement e, literalmente, a variante de menor privilegio
    # documentada pela OCI (usinglifecyclepolicies.htm, "Service Permissions"):
    # so `request.permission`, sem filtro de bucket. `target.bucket.name` nao
    # aparece na doc para o principal de servico e, se a OCI o avaliasse de
    # outro jeito, o lifecycle falharia no apply e forcaria um segundo apply do
    # dono. O escopo efetivo segue restrito: o servico so executa as regras que
    # o dono grava em cada bucket, e os tres buckets do lab tem lifecycle.
    # ---------------------------------------------------------------------------
    resource "oci_identity_policy" "lifecycle_service" {
      compartment_id = var.tenancy_ocid
      name           = "lab-objectstorage-lifecycle"
      description    = "Permite ao servico de Object Storage executar as regras de lifecycle dos buckets do lab"

      statements = [
        "Allow service objectstorage-us-ashburn-1 to manage object-family in tenancy where any {request.permission='BUCKET_INSPECT', request.permission='BUCKET_READ', request.permission='OBJECT_INSPECT', request.permission='OBJECT_UPDATE_TIER', request.permission='OBJECT_DELETE', request.permission='OBJECT_VERSION_DELETE'}",
      ]
    }

    # Policy de IAM e eventualmente consistente: o lifecycle criado no mesmo
    # segundo que a policy de servico pode ser recusado. A espera evita que o
    # apply unico do dono vire dois. `terraform_data` + sleep em vez do
    # provider `time`: o `_provider.hcl` ja declara required_providers e o
    # Terraform recusa um segundo bloco. O script do dono ainda repete o apply
    # sozinho se a propagacao demorar mais que isso.
    resource "terraform_data" "lifecycle_policy_propagation" {
      triggers_replace = [oci_identity_policy.lifecycle_service.id]

      provisioner "local-exec" {
        command = "sleep 90"
      }
    }

    resource "oci_objectstorage_object_lifecycle_policy" "tfstate" {
      depends_on = [terraform_data.lifecycle_policy_propagation]
      namespace  = local.namespace
      bucket     = oci_objectstorage_bucket.tfstate.name

      # Cada lock do backend deixa uma versao antiga de `.lock`: lixo em 1 dia.
      rules {
        name        = "previous-lock-versions-1d"
        action      = "DELETE"
        target      = "previous-object-versions"
        time_amount = 1
        time_unit   = "DAYS"
        is_enabled  = true
        object_name_filter {
          inclusion_patterns = ["*.lock"]
        }
      }

      # Historico de state: 1 ano para voltar no tempo.
      rules {
        name        = "previous-versions-365d"
        action      = "DELETE"
        target      = "previous-object-versions"
        time_amount = 365
        time_unit   = "DAYS"
        is_enabled  = true
      }

      rules {
        name        = "abort-multipart-2d"
        action      = "ABORT"
        target      = "multipart-uploads"
        time_amount = 2
        time_unit   = "DAYS"
        is_enabled  = true
      }
    }

    # Backupstore vivo do Longhorn: so versoes NAO atuais (deixadas pelo
    # overwrite de .cfg e pelo prune) expiram, 14 dias depois de virarem
    # antigas — a janela de recuperacao se a CSK vazar. Nenhuma regra com
    # target "objects": a versao atual de cada objeto nunca e apagada, entao o
    # Longhorn segue enxergando o backupstore inteiro. Sem isso, com
    # versioning, a poda do Longhorn nao libera espaco e o bucket cresce sem
    # limite.
    resource "oci_objectstorage_object_lifecycle_policy" "longhorn" {
      depends_on = [terraform_data.lifecycle_policy_propagation]
      namespace  = local.namespace
      bucket     = oci_objectstorage_bucket.longhorn.name

      rules {
        name        = "previous-versions-14d"
        action      = "DELETE"
        target      = "previous-object-versions"
        time_amount = 14
        time_unit   = "DAYS"
        is_enabled  = true
      }

      rules {
        name        = "abort-multipart-2d"
        action      = "ABORT"
        target      = "multipart-uploads"
        time_amount = 2
        time_unit   = "DAYS"
        is_enabled  = true
      }
    }

    # Teto de 3 GB: <= 8 diarios + <= 5 semanais de ate 230 MB. Ambos > 7 dias,
    # porque o lifecycle nao apaga objeto sob retention ativa.
    resource "oci_objectstorage_object_lifecycle_policy" "mercurio" {
      depends_on = [terraform_data.lifecycle_policy_propagation]
      namespace  = local.namespace
      bucket     = oci_objectstorage_bucket.mercurio.name

      rules {
        name        = "daily-8d"
        action      = "DELETE"
        target      = "objects"
        time_amount = 8
        time_unit   = "DAYS"
        is_enabled  = true
        object_name_filter {
          inclusion_prefixes = ["daily/"]
        }
      }

      rules {
        name        = "weekly-29d"
        action      = "DELETE"
        target      = "objects"
        time_amount = 29
        time_unit   = "DAYS"
        is_enabled  = true
        object_name_filter {
          inclusion_prefixes = ["weekly/"]
        }
      }

      rules {
        name        = "abort-multipart-2d"
        action      = "ABORT"
        target      = "multipart-uploads"
        time_amount = 2
        time_unit   = "DAYS"
        is_enabled  = true
      }
    }

    # ---------------------------------------------------------------------------
    # Leo (instance principal do mercurio): so objetos, so nos buckets do lab.
    #
    # Nada de `manage buckets`, BUCKET_UPDATE/DELETE, RETENTION_RULE_*,
    # OBJECT_VERSION_DELETE, PAR_MANAGE ou OBJECT_UPDATE_TIER. O pior que o Leo
    # comprometido faz: sobrescrever/apagar state (recuperavel pelas versoes) e
    # encher o bucket de backup (append-only, teto por lifecycle).
    #
    # Toda statement `manage objects` lista as permissoes uma a uma: o verbo
    # sozinho daria OBJECT_VERSION_DELETE. O teste
    # tests/unit/oci_object_storage_policy_test.go trava isso.
    # ---------------------------------------------------------------------------
    resource "oci_identity_policy" "leo_object_storage" {
      compartment_id = var.tenancy_ocid
      name           = "leo-mercurio-object-storage"
      description    = "Acesso do agente Leo aos objetos dos buckets do lab, sem permissao de bucket, retention ou versao"

      statements = [
        # Metadados dos tres buckets (versioning, retention, lifecycle) para o
        # backend e para conferir protecao. Leitura, nao altera nada.
        "Allow $${local.leo} to read buckets in tenancy where any {target.bucket.name='$${local.bucket_tfstate}', target.bucket.name='$${local.bucket_longhorn}', target.bucket.name='$${local.bucket_mercurio}'}",
        # Backend `oci`: le, cria e reescreve o state; cria e apaga o `.lock`.
        # OVERWRITE e obrigatorio (PutObject sobre objeto existente) e falta na
        # doc da HashiCorp. DELETE com versioning so cria delete marker.
        "Allow $${local.leo} to manage objects in tenancy where all {target.bucket.name='$${local.bucket_tfstate}', any {request.permission='OBJECT_INSPECT', request.permission='OBJECT_READ', request.permission='OBJECT_CREATE', request.permission='OBJECT_OVERWRITE', request.permission='OBJECT_DELETE'}}",
        # Backup do mercurio: append-only. Sem OVERWRITE, sem DELETE.
        "Allow $${local.leo} to manage objects in tenancy where all {target.bucket.name='$${local.bucket_mercurio}', any {request.permission='OBJECT_INSPECT', request.permission='OBJECT_READ', request.permission='OBJECT_CREATE'}}",
        # Copia inicial S3 -> OCI e restore: so cria e le. O runbook valida que
        # cada objeto cabe em PUT unico e fixa --oos-upload-cutoff 5Gi; multipart
        # exigiria OVERWRITE e e recusado em vez de ampliar esta policy.
        "Allow $${local.leo} to manage objects in tenancy where all {target.bucket.name='$${local.bucket_longhorn}', any {request.permission='OBJECT_INSPECT', request.permission='OBJECT_READ', request.permission='OBJECT_CREATE'}}",
      ]
    }

    # ---------------------------------------------------------------------------
    # Longhorn: a UNICA chave estatica do lab.
    #
    # Por que existe: o backupstore do Longhorn so fala S3/NFS/SMB/Azure; o k3s
    # nao e OKE (sem workload identity); e o instance principal do node esta
    # vetado, porque qualquer pod alcanca o IMDS. Nenhum node do cluster ganha
    # statement nesta unit.
    #
    # A Customer Secret Key NAO e recurso Terraform: o segredo ficaria em texto
    # no state, que o Leo le — e em todas as versoes antigas do lab-tfstate,
    # mesmo depois de rotacionado. Quem cria e o script do dono, direto para o
    # item `Lab-IAC/Longhorn OCI Object Storage`.
    # ---------------------------------------------------------------------------
    resource "oci_identity_user" "longhorn_backup" {
      compartment_id = var.tenancy_ocid
      name           = "longhorn-backup"
      description    = "Usuario de servico do backupstore do Longhorn (S3-compat). Sem console, sem API key; so Customer Secret Key."
      email          = var.longhorn_backup_user_email

      lifecycle {
        ignore_changes = [email]
      }
    }

    resource "oci_identity_user_capabilities_management" "longhorn_backup" {
      user_id                      = oci_identity_user.longhorn_backup.id
      can_use_api_keys             = false
      can_use_auth_tokens          = false
      can_use_console_password     = false
      can_use_customer_secret_keys = true
      can_use_smtp_credentials     = false
    }

    resource "oci_identity_group" "longhorn_backup" {
      compartment_id = var.tenancy_ocid
      name           = "lab-longhorn-backup"
      description    = "Backupstore do Longhorn: so objetos do bucket lab-longhorn-backup"
    }

    resource "oci_identity_user_group_membership" "longhorn_backup" {
      user_id  = oci_identity_user.longhorn_backup.id
      group_id = oci_identity_group.longhorn_backup.id
    }

    resource "oci_identity_policy" "longhorn_backup" {
      compartment_id = var.tenancy_ocid
      name           = "lab-longhorn-backup"
      description    = "Backupstore do Longhorn: le o proprio bucket e escreve objetos nele, nada alem"

      statements = [
        "Allow group $${oci_identity_group.longhorn_backup.name} to read buckets in tenancy where target.bucket.name='$${local.bucket_longhorn}'",
        # CREATE+OVERWRITE tambem cobrem multipart. DELETE e o prune do
        # Longhorn; com versioning, vira delete marker e a versao antiga fica
        # recuperavel por 14 dias (lifecycle previous-versions-14d).
        "Allow group $${oci_identity_group.longhorn_backup.name} to manage objects in tenancy where all {target.bucket.name='$${local.bucket_longhorn}', any {request.permission='OBJECT_INSPECT', request.permission='OBJECT_READ', request.permission='OBJECT_CREATE', request.permission='OBJECT_OVERWRITE', request.permission='OBJECT_DELETE'}}",
      ]
    }

    # ---------------------------------------------------------------------------
    # Saidas (nenhuma e segredo; o namespace fica fora do git, nao fora do state)
    # ---------------------------------------------------------------------------
    output "namespace" {
      description = "Namespace do Object Storage (backend oci e endpoint S3-compat)"
      value       = local.namespace
    }

    output "bucket_names" {
      description = "Buckets do lab"
      value = {
        tfstate  = oci_objectstorage_bucket.tfstate.name
        longhorn = oci_objectstorage_bucket.longhorn.name
        mercurio = oci_objectstorage_bucket.mercurio.name
      }
    }

    output "s3_compat_endpoint" {
      description = "Endpoint S3-compat (AWS_ENDPOINTS do Longhorn, path-style)"
      value       = "https://$${local.namespace}.compat.objectstorage.us-ashburn-1.oraclecloud.com"
    }

    output "longhorn_backup_user_id" {
      description = "OCID do usuario longhorn-backup (o script do dono cria a CSK nele)"
      value       = oci_identity_user.longhorn_backup.id
    }
  EOF
}

inputs = {
  tenancy_ocid           = local.region_vars.locals.compartment_id
  leo_dynamic_group_name = dependency.leo.outputs.dynamic_group_name
}
