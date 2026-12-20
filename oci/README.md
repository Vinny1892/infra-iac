# OCI (Oracle Cloud Infrastructure)

## Pré-requisitos

### 1. Instalar o OCI CLI

```bash
bash -c "$(curl -L https://raw.githubusercontent.com/oracle/oci-cli/master/scripts/install/install.sh)"
```

### 2. Configurar credenciais

Execute o setup interativo:

```bash
oci setup config
```

Isso cria o arquivo `~/.oci/config` com o seguinte formato:

```ini
[DEFAULT]
user=ocid1.user.oc1..aaaaaaa...
fingerprint=aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99
tenancy=ocid1.tenancy.oc1..aaaaaaa...
region=us-ashburn-1
key_file=~/.oci/oci_api_key.pem
```

O provider Terraform OCI lê automaticamente de `~/.oci/config` (profile DEFAULT).

### Alternativa: Variáveis de ambiente

Caso prefira não usar o config file, exporte as variáveis:

```bash
export TF_VAR_compartment_id="ocid1.compartment.oc1..aaaaaaa..."

# Autenticação do provider (alternativa ao ~/.oci/config)
export OCI_TENANCY_OCID="ocid1.tenancy.oc1..aaaaaaa..."
export OCI_USER_OCID="ocid1.user.oc1..aaaaaaa..."
export OCI_FINGERPRINT="aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99"
export OCI_PRIVATE_KEY_PATH="~/.oci/oci_api_key.pem"
export OCI_REGION="us-ashburn-1"
```

## Variáveis obrigatórias

| Variável | Descrição | Como obter |
|---|---|---|
| `compartment_id` | OCID do compartment | Console OCI > Identity > Compartments |
| `image_id` (para VM) | OCID da imagem do SO | Console OCI > Compute > Custom Images, ou use `oci compute image list` |

### Descobrir o compartment_id

```bash
oci iam compartment list --compartment-id-in-subtree true --query 'data[].{name:name, id:id}' --output table
```

### Descobrir imagens disponíveis (Oracle Linux ARM para Always Free)

```bash
oci compute image list \
  --compartment-id <compartment_id> \
  --operating-system "Oracle Linux" \
  --shape "VM.Standard.A1.Flex" \
  --query 'data[].{name:"display-name", id:id}' \
  --output table
```

### Descobrir Availability Domains

```bash
oci iam availability-domain list --query 'data[].{name:name}' --output table
```

Os nomes retornados (ex: `vSbr:US-ASHBURN-AD-1`) devem ser usados na variável `availability_domains` do módulo de rede.

## Ordem de apply

1. **Network/VCN** — rede virtual, subnets, gateways
2. **Applications** — instâncias compute

## Comandos

### Network

```bash
# Inicializar
terraform -chdir=oci/tenancies/regulus/us_ashburn_1/network/vcn init

# Planejar
terraform -chdir=oci/tenancies/regulus/us_ashburn_1/network/vcn plan \
  -var="compartment_id=<COMPARTMENT_OCID>"

# Aplicar
terraform -chdir=oci/tenancies/regulus/us_ashburn_1/network/vcn apply \
  -var="compartment_id=<COMPARTMENT_OCID>"
```

### Compute VM

```bash
# Inicializar
terraform -chdir=oci/tenancies/regulus/us_ashburn_1/applications/compute/vm init

# Planejar
terraform -chdir=oci/tenancies/regulus/us_ashburn_1/applications/compute/vm plan \
  -var="compartment_id=<COMPARTMENT_OCID>" \
  -var="image_id=<IMAGE_OCID>"

# Aplicar
terraform -chdir=oci/tenancies/regulus/us_ashburn_1/applications/compute/vm apply \
  -var="compartment_id=<COMPARTMENT_OCID>" \
  -var="image_id=<IMAGE_OCID>"
```

### Destruir (ordem reversa)

```bash
terraform -chdir=oci/tenancies/regulus/us_ashburn_1/applications/compute/vm destroy \
  -var="compartment_id=<COMPARTMENT_OCID>" \
  -var="image_id=<IMAGE_OCID>"

terraform -chdir=oci/tenancies/regulus/us_ashburn_1/network/vcn destroy \
  -var="compartment_id=<COMPARTMENT_OCID>"
```

## Estrutura de módulos

```
oci/
├── modules/
│   ├── network/vcn/         # VCN, subnets, IGW, NAT, route tables, security list
│   └── compute/instance/    # Instância OCI (VM.Standard.A1.Flex por padrão)
└── tenancies/
    └── regulus/us_ashburn_1/
        ├── network/vcn/             # Instância concreta da rede
        └── applications/compute/vm/ # Instância concreta da VM
```

## Always Free Tier

O shape padrão `VM.Standard.A1.Flex` (ARM Ampere) faz parte do Always Free tier da OCI:
- Até **4 OCPUs** e **24 GB RAM** gratuitos (podem ser divididos em múltiplas instâncias)
- A configuração padrão usa 1 OCPU e 6 GB RAM

## State do Terraform

Todo o state do repositório (OCI, AWS e GCP) usa o backend `oci` nativo do
Terraform (>= 1.12; o repo fixa 1.14.9) no bucket `lab-tfstate`, em
`us-ashburn-1`. As keys seguem o caminho da unit (`path_relative_to_include()`):
```
oci/tenancy/regulus/us_ashburn_1/{componente}/terraform.tfstate
aws/accounts/personal/us_east_1/{componente}/terraform.tfstate
```

- **Lock nativo:** o backend cria `<key>.lock` com escrita condicional; não há
  tabela externa. Um segundo `plan`/`apply` na mesma unit espera
  (`-lock-timeout`) ou falha com `Error acquiring the state lock`. Lock preso se
  diagnostica antes; `force-unlock` só com o motivo registrado, nunca em script.
- **Sem chave:** no mercurio, exporte `OCI_TERRAFORM_AUTH=InstancePrincipal`
  (mesma variável do provider). O dono usa a API key do profile local (padrão
  `APIKey`).
- **Namespace fora do git:** o backend exige o namespace literal e o repo é
  público; o `root.hcl` o obtém com `scripts/oci-objectstorage-namespace.sh`
  (`OCI_OBJECTSTORAGE_NAMESPACE`, cache local ou `oci os ns get`).
- **Histórico:** o bucket tem versioning e o Leo não tem
  `OBJECT_VERSION_DELETE`; state sobrescrito ou apagado continua recuperável
  como versão anterior (`oci os object list-object-versions`).
- Ao trocar versão do Terraform ou backend, rode `terragrunt init -reconfigure`
  antes de qualquer outro comando: o `.terraform/` gravado pela 1.9.2 com
  backend s3 não é lido pela 1.14.

### Migração do S3 (14/12/2026) e rollback

Até 14/12/2026 o state vivia no S3 `infra-terraform-state-seila` (us-east-1),
com lock na tabela DynamoDB `infra-terraform-lock-table` (nota histórica). A
migração foi uma cópia crua de todos os objetos correntes para `lab-tfstate`,
com as mesmas keys e sha256 conferido (inclusive states órfãos sem unit),
seguida de `terragrunt init -reconfigure`, `state pull` com o mesmo sha256 e
`plan` idêntico ao de antes em cada unit. O S3, o bucket
`backup-longhorn-k3s` e a tabela ficaram **congelados, sem escritores, desde
20/12/2026** como fallback por 30 dias. A limpeza final fica liberada em
19/01/2027 00:00 UTC por `scripts/aws-s3-decommission.sh`.

Rollback:

1. Congele applies.
2. Restaure o `root.hcl` anterior (backend `s3`; a 1.14 continua falando s3).
3. Se **nenhum apply** aconteceu desde a migração, basta
   `terragrunt init -reconfigure` em cada unit e conferir que o `plan` não
   ganhou diff.
4. Se houve apply numa unit, copie o `terraform.tfstate` corrente da OCI para a
   mesma key no S3 **e** apague o item `<bucket>/<key>-md5` da tabela DynamoDB
   (senão o backend s3 recusa o state por digest diferente). Depois
   `init -reconfigure` e `plan`.
5. Nunca copie state por cima de um lock ativo.
