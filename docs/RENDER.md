# render-server no k3s da OCI

Servidor da fila de renders: o Leo envia jobs e os PCs com `render-worker` executam. O código está em
`Vinny1892/render-worker`, que é privado, e o contrato de execução está no `docs/DEPLOY.md` de lá.

| Item | Valor |
|---|---|
| Application | `argocd/apps/render.yaml` (projeto `oci-workloads`, PSA `restricted`) |
| Manifests | `argocd/manifests/render/` |
| Namespace | `render` |
| Imagem | `ghcr.io/vinny1892/render-server`, privada, puxada com `imagePullSecret` `ghcr-render` (ESO, `Lab-IAC/Github`). A versão viva fica **só** em `images[]` de `manifests/render/kustomization.yaml`, e o `deployment.yaml` guarda apenas o minor (`:0.3`) |
| Deploy | Argo CD Image Updater (CR `manifests/image-updater-config/render.yaml`): `semver ~0.3`, só tags `X.Y.Z`, commit direto no master. O `platforms: [linux/arm64]` do CR não filtra nada em semver na v1.4.1: o arm64 é garantido pela convenção de build do render-worker (ver `docs/IMAGE-UPDATER.md`). Patch sai sozinho; minor novo exige PR com snapshot antes (ver `docs/IMAGE-UPDATER.md`) |
| Workload | 1 réplica, `Recreate`, uid/gid 10001 com `fsGroup`, rootfs read-only, `/tmp` em emptyDir de 128Mi |
| Recursos | requests 50m/64Mi, limits 500m/512Mi (o `submit_job` do MCP segura até ~200 MiB) |
| Probes | startup/readiness/liveness `GET /healthz` na 8080 (liveness com `failureThreshold: 6`) |
| Volume | PVC `render-data`, Longhorn RWO de **5Gi** (2 réplicas pela SC, 10Gi físicos) em `/data` |
| Segredos | ExternalSecret `render-server` ← `Lab-IAC/Render Server` (`admin-password`, `leo-token`, `session-secret`) |
| Rede | Ingress Traefik `render.vinny.dev.br`, cert-manager `letsencrypt-prod`, redirect HTTP→HTTPS; NetworkPolicy só com Traefik→8080 e sem egress |
| DNS | external-dns cria o A proxied a partir do Ingress. O host está no ruleset `k3s-origin-full-strict` (unit `k3s/dns`) |

## Rollout (Atlas)

1. Criar o item `Lab-IAC/Render Server` com os campos `admin-password`, `leo-token` (≥ 24 caracteres) e
   `session-secret` (≥ 32 caracteres).
2. Com o release `v0.1.1` publicado (a v0.1.0 falha no envio de resultado acima de 60 s), troque o digest zerado do `deployment.yaml` pelo digest multi-arch e
   **remova `enabled: false`** de `apps/render.yaml` no mesmo commit. O teste `TestRenderDeploymentHonorsRuntimeContract`
   só aceita o digest zerado enquanto o sync automático estiver desligado.
3. `terragrunt apply` na unit `k3s/dns`, que põe `render.vinny.dev.br` em Full (strict).
4. Merge, sync e `GET https://render.vinny.dev.br/healthz`.

Se o pacote do ghcr virar público, remova juntos o ExternalSecret `ghcr-render` e o `imagePullSecrets`.

## Tamanho de upload: Cloudflare é o gargalo, não o Traefik

O app aceita uploads de até 1 GiB (`RENDER_MAX_UPLOAD_BYTES`) e o `/mcp` até 72 MiB.

- **Traefik:** não limita o corpo. O limite só existe com o Middleware `buffering`, que também bufferiza o
  request inteiro, e por isso ele é proibido aqui (teste `TestRenderIngressStreamsLargeUploadsOverTLS`). O
  corpo vai em streaming até o app, o equivalente a `proxy-body-size` ilimitado com `proxy-request-buffering: off`.
- **Cloudflare:** o host é proxied (`--cloudflare-proxied` no external-dns), e o proxy dos planos Free/Pro
  recusa corpo acima de **100 MB** com 413 antes de chegar à origem. Enquanto o host for proxied, um upload
  maior que isso não passa.
- **Timeout:** no Traefik v3, `entryPoints.*.transport.respondingTimeouts.readTimeout` vale 60 s por padrão.
  Com a Cloudflare na frente, o upload chega à origem pela rede da Cloudflare e cabe nesse prazo. Se o host
  deixar de ser proxied, um upload de 1 GiB de um cliente lento estoura os 60 s e o `readTimeout` do
  `websecure` precisa subir.

Para passar de 100 MB, as saídas são:

1. Upload em partes (< 100 MB cada) no app.
2. Tirar o host do proxy (`external-dns.alpha.kubernetes.io/cloudflare-proxied: "false"`). Isso expõe o IP da
   origem, exige subir o `readTimeout` global e exige cliente com ML-KEM: o mercurio, com OpenSSL 3.0, não
   fecha TLS direto com o Traefik.
3. Plano pago da Cloudflare.

A escolha é de rollout e fica fora deste PR.

## Backup: sem RecurringJob do Longhorn

O app grava um snapshot diário do banco em `/data/backups/render-AAAAMMDD.db` (`VACUUM INTO`, 3 mantidos), e o
volume tem 2 réplicas no Longhorn. **Não há backup remoto no bucket `lab-longhorn-backup`**: na projeção, os
requests passam do teto de 57k/mês (alarme em 72k; decisões t_31ece40c e t_a8024818).

### Estimativa de requests/mês no `lab-longhorn-backup`

Premissas:

- Regime atual medido em `t_2d42aab0`: **961 req/dia = 28.830/mês**. A folga até 57k é de 939 req/dia.
- Volume com `backupBlockSize` de 16Mi (SC `longhorn-backup-16mi`): N ≤ 5Gi / 16Mi = **320 blocos**.
- Com `retain: 3`, cada backup diário apaga um backup antigo, e esse delete faz o walk do GC
  (`getBlockNamesForVolume`), estimado em ≈ N + 257 = **577 List/dia** (longhorn/longhorn#9817). Com hashes
  aleatórios, a conta exata dá ~502 (1 + 183 diretórios L1 + ~318 L2). A conta usa o piso conservador.
- Para cada bloco alterado (C), o backup faz um `Head` de existência e um `Put`, e o GC depois faz um `Delete`:
  ≈ 3C. Cada GiB novo por dia equivale a 64 blocos. Lock, cfg e listagem de backups somam ~30 por dia.
- A carga do app é rotativa por desenho: blobs de até 1 GiB, apagados 3 dias depois do fim do job ou na hora,
  no `ack`.

| Cenário | render req/dia | render req/mês | total no bucket/mês |
|---|---:|---:|---:|
| Só o walk, sem churn | 607 | 18.210 | 47.040 |
| 1 GiB novo/dia | 799 | 23.970 | 52.800 |
| Método do Oráculo (walk + 1 escrita cheia de N) | 897 | 26.910 | 55.740 |
| 2 GiB novos/dia | 991 | 29.730 | **58.560** |
| 4 GiB novos/dia (volume girando inteiro) | 1.375 | 41.250 | **70.080** |

Além disso, a decisão t_a8024818 projeta o próprio regime do bucket em ~50k/mês daqui a +90 dias, por causa do
crescimento do ai-memory. Mesmo no cenário mais leve, o render (≥ 18k) leva o total a ~68k. A conclusão é que
não há margem para um volume de 5Gi com churn diário. Reabrir isso exige nova decisão (Athena/Vinícius); o teste
`TestRenderHasExactlyOneFiveGiVolumeAndNoRemoteBackup` trava a regressão.

### Restaurar

Com o pod parado (escale para 0), copie `/data/backups/render-AAAAMMDD.db` para `/data/render.db` e apague
`render.db-wal` e `render.db-shm`. Os blobs não têm backup: jobs em andamento são reenviados pelo Leo.
