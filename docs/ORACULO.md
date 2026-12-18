# Oráculo no K3s

O app `oraculo` publica o inventário privado em <https://oraculo.vinny.dev.br>.
Não é o perfil Hermes “Oráculo de Delfos” e não compartilha namespace, item ou
identidade com ele.

## Contrato do workload

- namespace `oraculo`, uma réplica, estratégia `Recreate`;
- agendamento obrigatório em `vm-regulus`;
- requests `100m`/`128Mi`; limits `500m`/`256Mi`;
- um único PVC Longhorn RWO de `1Gi`, montado em `/data` (duas réplicas pela
  StorageClass padrão, ou `2Gi` físicos, dentro dos cerca de `13Gi` livres);
- rootfs read-only, UID/GID `65532`, `/app/storage` e `/tmp` em `emptyDir`;
- readiness, liveness e startup em `GET /up` na porta 8000;
- TLS pelo `letsencrypt-prod`, DNS pelo external-dns e HTTP redirecionado para
  HTTPS pelo Traefik. O host também pertence ao ruleset Cloudflare
  `k3s-origin-full-strict`.

O digest de zeros no manifesto é um **placeholder deliberado** e a automação do
Application fica explicitamente desabilitada enquanto ele existir. O rollout
só pode fazer merge depois de substituí-lo pelo digest multi-arch publicado
para a `v0.1.0` **e habilitar `syncPolicy.automated.enabled` no mesmo commit**.
Assim, mesmo um merge acidental antes da release não tenta baixar uma imagem
inexistente. O pacote GHCR privado usa um Secret
`kubernetes.io/dockerconfigjson` materializado pelo ESO a partir de
`Lab-IAC/Github`; nenhuma credencial fica no repositório.

## Segredos

O `ClusterSecretStore/onepassword` fica liberado explicitamente para o namespace
`oraculo`. O `ExternalSecret/oraculo` lê somente:

- `Oraculo App/app-key` → `APP_KEY`;
- `Oraculo App/admin-password` → `ADMIN_PASSWORD`;
- `Oraculo App/api-token` → `API_TOKEN`.

O item é criado no rollout. Não use nenhum item do perfil Oráculo de Delfos.

## Projeção de requests OCI

O soak medido em 16–17/12 (`t_2d42aab0`) dá **961 requests/dia**, ou
**28.830/mês**, para o regime existente. O teto aprovado é **57.000/mês**, logo
a folga é `1.900 - 961 = 939 requests/dia`.

O PVC padrão usa blocos de backup de 2 MiB. No pior caso aprovado (1 GiB cheio e
alterado), há 512 blocos. O GC do backupstore tem piso medido de `N + 257`, ou
769 requests; gravar os 512 blocos leva a um incremento mínimo conservador de
`769 + 512 = 1.281 requests/dia`, antes de metadados. A projeção mínima fica:

```text
(961 + 1.281) × 30 = 67.260 requests/mês
```

Como **67.260 > 57.000**, este PR não adiciona label nem `RecurringJob` do
Longhorn ao Oráculo. O snapshot diário interno em `/data/backups`, com retenção
3, continua cobrindo o RPO local. O monitor diário é tratado no card
`t_f635bbf7` e exige idade menor que 26 horas.
