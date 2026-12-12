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
da tenancy, como as outras units do lab. São 14 recursos, todos **create**
(os 13 da revisão anterior + o lifecycle do `lab-longhorn-backup`):

| Bucket (Standard, privado) | Versioning | Retention | Lifecycle |
|---|---|---|---|
| `lab-tfstate` | Enabled | — | versões antigas de `*.lock` → 1 d; versões antigas → 365 d; multipart → 2 d |
| `lab-longhorn-backup` | Enabled | — (a doc do Longhorn proíbe) | só versões **não atuais** → 14 d; multipart → 2 d. Nenhuma regra mira a versão atual |
| `lab-mercurio-backup` | Disabled | 7 d, **sem lock** | `daily/` → 8 d; `weekly/` → 29 d; multipart → 2 d |

Os três têm `prevent_destroy`.

**Por que o Longhorn ganhou lifecycle:** com versioning, cada overwrite de
`.cfg` e cada bloco podado viram versão antiga. Sem expiração, a poda do
Longhorn não libera espaço e o bucket cresce sem limite. A doc do Longhorn
proíbe *retention* no backupstore, não a expiração de versões antigas. A regra
`previous-versions-14d` só age sobre versões não atuais, então o Longhorn
continua vendo o backupstore inteiro. Os 14 dias são a janela de recuperação
caso a CSK vaze.

**Por que a policy de serviço não filtra bucket:** a statement é a variante
de menor privilégio publicada em *Object Lifecycle Management → Service
Permissions*. Ela usa só `request.permission`. O filtro `target.bucket.name`
para o principal de serviço não aparece na doc e nunca foi testado ao vivo. Se
falhasse, o lifecycle quebraria no apply e exigiria um segundo apply do dono.
O serviço só executa as regras que o dono grava em cada bucket.

| Policy | Principal | O que dá |
|---|---|---|
| `lab-objectstorage-lifecycle` | `service objectstorage-us-ashburn-1` | somente BUCKET_INSPECT/READ e OBJECT_INSPECT/UPDATE_TIER/DELETE/VERSION_DELETE, na forma **documentada** pela OCI (`where any {request.permission=...}`), sem filtro de bucket |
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
versões antigas do `lab-tfstate`. O script cria a CSK, grava no cofre e prova o
caminho S3-compat **antes** de revogar a access key AWS legada. A sobreposição
transitória ocorre só dentro da execução (ou até um rerun se o teste falhar),
evita deixar o Longhorn sem credencial e termina com exatamente uma chave. Ele
grava direto em
`Lab-IAC / Longhorn OCI Object Storage`:

| Campo | Conteúdo |
|---|---|
| `username` | `AWS_ACCESS_KEY_ID` (id da CSK) |
| `password` | `AWS_SECRET_ACCESS_KEY` |
| `AWS_ENDPOINTS` | `https://<namespace>.compat.objectstorage.us-ashburn-1.oraclecloud.com` |
| `VIRTUAL_HOSTED_STYLE` | `false` (path-style) |
| `AWS_REGION` | `us-ashburn-1` |

### Cópia inicial do Longhorn sem ampliar a policy do Leo

Multipart no Object Storage exige `OBJECT_OVERWRITE`; o Leo não recebe essa
permissão permanente no bucket do Longhorn. O inventário lido em 10/12/2026
tinha maior objeto de **100.518.239 bytes**, abaixo do limite single-part de
5 GiB do backend OCI do rclone. O card de migração deve repetir a guarda
imediatamente antes da cópia e abortar se surgir objeto maior:

```bash
max_size="$(AWS_PROFILE=personal aws s3api list-objects-v2 \
  --bucket backup-longhorn-k3s --query 'max(Contents[].Size)' --output text)"
[ "$max_size" -le 5368709120 ] || { echo "objeto > 5 GiB: pare; não amplie IAM" >&2; exit 1; }
rclone copy s3:backup-longhorn-k3s oci:lab-longhorn-backup \
  --immutable --oos-upload-cutoff 5Gi
```

A guarda + cutoff força PUT único no inventário validado. Se o limite for
ultrapassado, a migração para e volta ao desenho; não se concede OVERWRITE ao
Leo e não se cria policy temporária que exigiria outro apply do dono.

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
6. **IAM da AWS para aposentar a chave legada, provado de verdade:** com a
   credencial ativa do profile `personal`, o script roda
   `iam list-access-keys` no `longhorn-backup-k3s` e exige no máximo uma chave
   ativa. Depois roda `iam delete-access-key` num id de sonda que não existe
   (`AKIAZZZZZZZZZZZZZZZZ`). A AWS avalia a autorização antes de procurar a
   chave. `NoSuchEntity` prova a permissão, e `AccessDenied` aborta. Nada é
   apagado, a chave real não é tocada e nada é escrito na OCI até aqui. A
   mensagem da AWS (com ARN e conta) não é impressa.
7. Email do `longhorn-backup`: identity domains exigem email único. O script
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
4. A CSK OCI é criada e gravada no item. Se o `op` falhar, o script apaga a CSK
   recém-criada, para não deixar chave órfã, e pede para rodar de novo.
5. A credencial OCI faz HEAD/PUT/HEAD/DELETE pelo endpoint S3-compat. O trap do
   script enumera e apaga explicitamente a versão do objeto e o delete marker;
   isso também roda se o teste falhar no meio. Só depois do teste funcional a
   chave AWS é revogada e seu item é arquivado.
6. Resumo, sem segredo, OCID ou namespace:

```
=== Resumo verificado (sem segredos, OCIDs ou namespace) ===
Terraform: 14 recursos convergentes; 0 alterar; 0 destruir
Buckets: 3 privados; versioning/retention/lifecycle conferidos
Policies: 3 conferidas pelo plan sem diff; lifecycle so com request.permission (forma documentada)
Chaves estaticas ativas: 1 OCI; 0 AWS legado
1Password: 5/5 campos conferidos; teste S3-compat HEAD/PUT/GET/DELETE passou
```

## Como verificar depois (os agentes fazem; o dono não precisa)

- **Plan sem diff:** rodar `terragrunt plan` em `identity/object-storage` e
  `identity/leo` deve dar *No changes*. Com `OCI_TERRAFORM_AUTH=InstancePrincipal`
  isso roda no próprio mercurio.
- **Leo:** `PutObject` em `lab-mercurio-backup` funciona; sobrescrever ou apagar
  ali dá 403/409 (retention). Em `lab-tfstate`, escrever, sobrescrever e apagar
  funcionam, mas `DeleteObjectVersion` dá 403.
- **Longhorn:** o próprio script falha se HEAD/PUT/HEAD/DELETE pelo S3-compat
  com a CSK não funcionar, se qualquer campo do item divergir ou se alguma
  versão/delete marker do objeto de teste sobreviver à limpeza pelo dono.
- O primeiro run do lifecycle pode levar até 24 h (doc da OCI).

## Rollback

O state segue no S3. A chave AWS legada do Longhorn é revogada pelo apply. Por
isso o rollback para a AWS **não** reativa chave antiga: exige uma nova access
key AWS criada pelo dono **depois** de apagar a CSK OCI, mantendo no máximo uma
chave ativa. O caminho preferido é corrigir para frente no card de cutover.
O rollback dos recursos OCI também é ação do dono:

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

- **Janela de cutover do Longhorn:** depois de validar a OCI, o apply revoga a
  chave AWS para terminar com uma chave estática ativa. Do apply até o card que troca o `BackupTarget` e o
  Secret para a OCI, os backups do Longhorn para o S3 falham e nenhum
  `deploy.sh deploy`/`helms-only` deve rodar, porque o bootstrap agora só
  materializa a credencial OCI. Os dados antigos continuam no S3 e a cópia usa
  o profile `personal`, não a chave revogada. Mantenha a janela curta e agende
  o apply junto do card de cutover.
- A CSK não expira. Rotação futura precisa de runbook próprio; este cutover
  proíbe sobreposição e mantém exatamente uma chave estática ativa.
- O uid do Leo alcança o `Lab-IAC` pela Service Account do 1Password (R1, já
  aceito), e quem lê Secrets em `longhorn-system` lê a CSK.
- Com a CSK vazada, o atacante apaga ou sobrescreve o backupstore. O versioning
  preserva o histórico por **14 dias**. Depois disso, as versões antigas
  expiram, então o vazamento precisa ser notado dentro dessa janela. Falta
  alarme de queda de objetos/bytes (follow-up).
- Enquanto o H1 não vier, o `read all-resources` do Leo ainda lê objetos de
  qualquer bucket. O segundo apply de IAM resolve isso.
