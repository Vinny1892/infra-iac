# Apply único de IAM — OCI Object Storage (migração S3 → OCI)

**Quem roda:** só o dono (Vinícius), com a API key dele, **uma vez**. É a única
ação humana obrigatória da migração. Os agentes não têm IAM nem
`manage buckets`, e é exatamente isso que este apply cria.

**Fora deste apply, de propósito:** o isolamento H1 da instance principal do
mercurio (`read all-resources` → reads por família). Por decisão do Vinícius
(09/12/2026), ele vai num segundo apply de IAM depois da migração. Por isso a
policy `leo-mercurio-lab` (`identity/leo`) **não muda** aqui.

## O comando

```bash
cd infra-iac            # checkout do master, já com o PR mergeado
bash scripts/oci-apply-iam-object-storage.sh
```

Opções: `--plan-only` só mostra o plan; `--yes` pula a confirmação.

O script é idempotente. Rodar de novo não cria nada, e a segunda CSK nunca é
criada.

## O que ele cria

Unit `oci/tenancy/regulus/us_ashburn_1/identity/object-storage/`, toda na raiz
da tenancy, como as outras units do lab. São 14 recursos, todos **create**:

| Bucket (Standard, privado) | Versioning | Retention | Lifecycle |
|---|---|---|---|
| `lab-tfstate` | Enabled | — | versões antigas de `*.lock` → 1 d; versões antigas → 365 d; multipart → 2 d |
| `lab-longhorn-backup` | Enabled | — (a doc do Longhorn proíbe) | versões antigas → 14 d; `ai-memory/daily/` (legado) → 30 d; multipart → 2 d |
| `lab-mercurio-backup` | Disabled | 7 d, **sem lock** | `daily/` → 8 d; `weekly/` → 29 d; multipart → 2 d |

Os três têm `prevent_destroy`.

| Policy | Principal | O que dá |
|---|---|---|
| `lab-objectstorage-lifecycle` | `service objectstorage-us-ashburn-1` | `manage object-family in tenancy`: é a forma exata da doc. O único ator é o serviço, executando regras que só o dono consegue escrever (`BUCKET_UPDATE`) |
| `leo-mercurio-object-storage` | `dynamic-group leo-mercurio` | `read buckets` nos 3 buckets; objetos: `lab-tfstate` INSPECT/READ/CREATE/OVERWRITE/DELETE, `lab-mercurio-backup` e `lab-longhorn-backup` só INSPECT/READ/CREATE |
| `lab-longhorn-backup` | `group lab-longhorn-backup` | `read buckets` + objetos INSPECT/READ/CREATE/OVERWRITE/DELETE, **só** em `lab-longhorn-backup` |

O usuário `longhorn-backup` fica no grupo `lab-longhorn-backup`. A única
capability dele é `can_use_customer_secret_keys`: não tem console, API key,
auth token nem SMTP.

Nenhum agente recebe `BUCKET_UPDATE`, `BUCKET_DELETE`, `RETENTION_RULE_*`,
`OBJECT_VERSION_DELETE`, `PAR_MANAGE` ou `OBJECT_UPDATE_TIER`. Nenhum node do
k3s recebe statement. O teste `tests/unit/oci_object_storage_policy_test.go`
garante isso no CI.

**A única chave estática do lab** é a Customer Secret Key (CSK) do
`longhorn-backup`. O Longhorn só fala S3, o k3s não tem workload identity e o
principal do node está vetado (IMDS aberto aos pods). A CSK **não** é recurso
Terraform, porque o segredo ficaria no state, que o Leo lê, e em todas as
versões antigas do `lab-tfstate`. O script cria a CSK e grava direto em
`Lab-IAC / Longhorn OCI Object Storage`:

| Campo | Conteúdo |
|---|---|
| `username` | `AWS_ACCESS_KEY_ID` (id da CSK) |
| `password` | `AWS_SECRET_ACCESS_KEY` |
| `AWS_ENDPOINTS` | `https://<namespace>.compat.objectstorage.us-ashburn-1.oraclecloud.com` |
| `VIRTUAL_HOSTED_STYLE` | `false` (path-style) |
| `AWS_REGION` | `us-ashburn-1` |

## Custo (gate do CLAUDE.md) 💸

- Rodar o apply não custa nada: buckets vazios, IAM e lifecycle são gratuitos.
- A conta é **PAYG**. Por isso a franquia Always Free é de **10 GB Standard**
  (+10 IA, +10 Archive), não 20 somados, e 50 mil requisições/mês.
- Pico estimado (parecer do Oráculo, `t_785ee072`): ~15,4 GB com os backups
  órfãos do Minecraft. Isso dá ~5,4 GB acima da franquia, **≈ US$ 0,14/mês
  (≈ R$ 0,78)**. Se os 8,5 GB órfãos forem podados depois da cópia verificada,
  o pico cai para ~6,9 GB, **US$ 0**.
- Requisições: ~36 mil/mês em regime, com o `pollInterval` do Longhorn em 6 h.
- **Alternativa sem custo:** aprovar a poda dos órfãos do Minecraft (decisão
  pendente do Vinícius).

Rodar o script é o consentimento do dono para esse impacto.

### Budget (item 7 do card), fora do apply

A tenancy **já tem** um budget de US$ 1/mês, criado fora do IaC, com o gasto
real do mês em ~US$ 8,31 e a previsão em ~US$ 28,52 (leitura de 09/12/2026).
Ou seja, o alerta já dispara por outros serviços. A OCI não consegue fazer um
budget só de Object Storage sem uma tag de cost-tracking. Tag recém-criada é
eventualmente consistente, e o bucket que a usa no mesmo apply pode falhar, o
que transformaria este apply em dois. Por isso o budget específico ficou para
depois e virou follow-up. **Investigar os US$ 8/mês atuais** é outro assunto,
fora desta migração.

## Pré-checagens (o script faz todas e para na primeira falha)

1. `oci`, `op`, `jq`, `aws` e `mise` (ou `terragrunt`) no PATH.
2. `OCI_TERRAFORM_AUTH` vazio ou `APIKey`, e a API key do profile
   `OCI_CLI_PROFILE` (padrão `DEFAULT`) autenticando.
3. Profile AWS `personal` respondendo. **O state ainda vive no S3** e segue lá
   até o card S (migração do state). O state desta unit nasce em
   `infra-terraform-state-seila`, na key
   `oci/tenancy/regulus/us_ashburn_1/identity/object-storage/terraform.tfstate`.
   O card S precisa copiá-lo junto com os demais.
4. `op` com sessão e acesso ao vault `Lab-IAC`.
5. `identity/leo` com plan **sem diff**. Este apply só lê o nome do dynamic
   group de lá.
6. Email do `longhorn-backup`: identity domains exigem email único. O script
   deriva `<seu-usuario>+longhorn-backup@<seu-domínio>` do email do usuário
   dono. Para usar outro, exporte `LONGHORN_BACKUP_USER_EMAIL`. Nada disso
   aparece na saída nem vai para o git.

## Fluxo e saída esperada

1. Plan com guarda. Qualquer ação diferente de `create` (update, replace,
   destroy) aborta **antes** de aplicar. Saída:
   `Plan: 14 recursos a criar, 0 alterar, 0 destruir`, mais a lista dos
   endereços.
2. Confirmação: digite `aplicar`.
3. Apply. Há uma espera de 90 s embutida (`terraform_data`) para a policy de
   serviço propagar antes do lifecycle. Se a OCI ainda recusar, o script espera
   120 s e repete sozinho (até 3 tentativas), sempre com a mesma guarda.
4. A CSK é criada e gravada no item. Se o `op` falhar, o script apaga a CSK
   recém-criada, para não deixar chave órfã, e pede para rodar de novo.
5. Resumo, sem segredo, OCID ou namespace:

```
=== Resumo (sem segredos, OCIDs ou namespace) ===
bucket lab-tfstate: versioning=Enabled public=NoPublicAccess tier=Standard
  lifecycle: previous-lock-versions-1d, previous-versions-365d, abort-multipart-2d
bucket lab-longhorn-backup: versioning=Enabled public=NoPublicAccess tier=Standard
  lifecycle: previous-versions-14d, legacy-ai-memory-daily-30d, abort-multipart-2d
bucket lab-mercurio-backup: versioning=Disabled public=NoPublicAccess tier=Standard
  retention append-only-7d: 7 DAYS locked=false
  lifecycle: daily-8d, weekly-29d, abort-multipart-2d
policies: lab-objectstorage-lifecycle, leo-mercurio-object-storage, lab-longhorn-backup
usuario longhorn-backup: capabilities api_keys=false console=false csk=true
customer secret keys do longhorn-backup: 1 (esperado: 1)
item Lab-IAC/Longhorn OCI Object Storage: 4/4 campos preenchidos (...)
```

## Como verificar depois (os agentes fazem; o dono não precisa)

- **Plan sem diff:** rodar `terragrunt plan` em `identity/object-storage` e
  `identity/leo` deve dar *No changes*. Com `OCI_TERRAFORM_AUTH=InstancePrincipal`
  isso roda no próprio mercurio.
- **Leo:** `PutObject` em `lab-mercurio-backup` funciona; sobrescrever ou apagar
  ali dá 403/409 (retention). Em `lab-tfstate`, escrever, sobrescrever e apagar
  funcionam, mas `DeleteObjectVersion` dá 403.
- **Longhorn:** HEAD/LIST/PUT pelo S3-compat com a CSK. Vale no card do
  Archimedes; o `pollInterval` fica em 6 h.
- O primeiro run do lifecycle pode levar até 24 h (doc da OCI).

## Rollback

Não há nada de produção apontando para os buckets ainda: o state segue no S3 e
o Longhorn ainda usa a AWS. O rollback só limpa o que foi criado e também é
ação do dono:

1. **CSK:** `oci iam customer-secret-key delete --user-id <longhorn-backup> --customer-secret-key-id <id> --force`
   e arquivar o item `Lab-IAC/Longhorn OCI Object Storage`.
2. **Buckets:** os buckets têm `prevent_destroy`. Para destruir, remova o
   `prevent_destroy` num PR, esvazie os buckets (incluindo versões; a retention
   de 7 d do `lab-mercurio-backup` precisa ser removida antes, porque está sem
   lock) e rode `terragrunt destroy` na unit.
3. **IAM** (policies, grupo, usuário): `terragrunt destroy` na unit, depois do
   passo 2, ou um PR que reverta a unit. Nada disso afeta `identity/leo` nem
   compute.

**Recuperação de estado inconsistente** (o script aponta qual caso é):

- *Item existe, mas há 0 ou 2 CSKs:* arquive o item, apague a(s) CSK(s) e rode
  o script de novo.
- *CSK existe e o item não:* o segredo se perdeu. Apague a CSK e rode de novo.
  O script nunca cria uma segunda chave por conta própria.

## Riscos residuais

- A CSK não expira. Rotação é sempre pelo dono, com sobreposição permitida pelo
  limite de 2 por usuário: cria a nova, troca no item, apaga a velha.
- O uid do Leo alcança o `Lab-IAC` pela Service Account do 1Password (R1, já
  aceito), e quem lê Secrets em `longhorn-system` lê a CSK.
- Com a CSK vazada, o atacante apaga ou sobrescreve o backupstore, mas as
  versões antigas ficam 14 dias. Falta um alarme de queda de objetos/bytes
  (follow-up).
- Enquanto o H1 não vier, o `read all-resources` do Leo ainda lê objetos de
  qualquer bucket. O segundo apply de IAM resolve isso.
