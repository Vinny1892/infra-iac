# Argo CD Image Updater no k3s OCI

Espelho do desenho aceito pela Athena em 31/12/2026 (`hermes/athena:decisions/argocd-image-updater-desenho.md`, card t_bdee148d). Fonte de verdade das decisões: aquela página. Este arquivo descreve o que está no repo e como operar.

## O que está instalado

| Peça | Onde | Notas |
|---|---|---|
| Application `argocd-image-updater` | `oci/.../k3s/argocd/apps/argocd-image-updater.yaml` | Chart `argo/argocd-image-updater` **1.5.4**, namespace `argocd`, project `oci-image-updater` |
| Values | `oci/.../k3s/argocd/values/argocd-image-updater.yaml` | Imagem `quay.io/argoprojlabs/argocd-image-updater:v1.4.1@sha256:aff2f97f…5181` (multi-arch, com arm64) |
| ExternalSecret `ghcr-image-updater` | `oci/.../k3s/argocd/manifests/argocd-image-updater/` | dockerconfigjson a partir de `Lab-IAC/Github/credential`, o mesmo item do `ghcr-render` |
| Application `image-updater-config` | mesmo arquivo de app, path `manifests/image-updater-config/` | Um CR `ImageUpdater` por app. Nasce vazio (só README) |
| AppProject `oci-image-updater` | `apps/projects.yaml` | Cluster: só a CRD. Namespaced (allowlist): ConfigMap, ServiceAccount, Deployment, Role, RoleBinding e ExternalSecret, em `argocd`. Application, AppProject e ApplicationSet ficam bloqueados |
| AppProject `oci-image-updater-config` | `apps/projects.yaml` | Só o kind `ImageUpdater` em `argocd`, só deste repo, nada de cluster. Application, AppProject e ApplicationSet bloqueados |
| Root `k3s-oci-apps` | `argocd/root-app.yaml` | `ignoreDifferences` em `argoproj.io/Application` `/spec/source/kustomize/images` + `RespectIgnoreDifferences=true` |
| ClusterSecretStore `onepassword` | `manifests/external-secrets/` | `argocd` entrou nas `conditions` |

### Por que a imagem é v1.4.1 e não a v1.5.1 do chart

A v1.5.1 (appVersion do chart 1.5.4) **não tem** o fix do [#1926](https://github.com/argoproj-labs/argocd-image-updater/issues/1926). Sem ele, o write-back `argocd` regrava o `spec` inteiro da Application e desfaz em silêncio qualquer mudança concorrente. O fix ([PR #1938](https://github.com/argoproj-labs/argocd-image-updater/pull/1938)) entrou só na branch `release-1.4` e saiu na v1.4.1. No código, `ErrConcurrentSpecChange` aparece 8 vezes na v1.4.1 e nenhuma na v1.5.1. O bloqueio veio do Oráculo, no t_bdee148d.

Por que chart 1.5.4 com imagem v1.4.1 é seguro:
- O CRD `ImageUpdater` (`config/crd/`) é idêntico nas duas tags.
- O `cmd/run.go` aceita as mesmas flags nas duas.
- Nenhum chart empacota a v1.4.1 com appVersion própria.

Só suba para 1.5.x ou 1.6.x quando as release notes trouxerem o fix do #1926. Os testes travam o par chart/imagem (`TestImageUpdaterChartPinnedAndCompatible`).

### Compatibilidade com o Argo CD

O cluster roda o chart `argo-cd` 10.20.12, que instala o Argo CD v3.6.6. A v1.4.1 do Updater foi compilada contra o argo-cd 3.5.8. A v1.x fala com o Argo CD só pela API do Kubernetes (lê e faz patch no CR `Application`), sem token do argocd-server, e o CRD `Application` não mudou de forma incompatível entre 3.5 e 3.6. **Verificação obrigatória no piloto:** compare o `spec` da Application antes e depois da primeira escrita; só `spec.source.kustomize.images` pode mudar.

### RBAC

`createClusterRoles: false`: o Updater ganha só Role e RoleBinding em `argocd`, com leitura de secrets e configmaps, patch em `applications` e gestão de `imageupdaters`. Ele não tem ClusterRole. Webhook, Service de métricas e Ingress ficam desligados.

## Write-back `argocd`, e por quê

O Updater grava a imagem nova como override em `spec.source.kustomize.images` da Application. Ele não faz commit no Git.

- Write-back `git` numa branch dedicada não implanta nada, porque as Applications seguem a `master`. Para fechar o ciclo seria preciso um PR automático com auto-merge, o que exige bot ou Actions e é push indireto na `master`, que está vetado.
- Custo aceito: a versão viva fica na Application, não no Git. Se a Application for recriada, ela volta à imagem base do Git até o próximo ciclo do Updater (cerca de 2 min). Por isso a imagem base no Git fica no mesmo minor da versão viva.
- O write-back `argocd` só funciona com fonte Kustomize ou Helm. Toda app gerida ganha `manifests/<app>/kustomization.yaml`, e a imagem base continua no Deployment como piso.
- O root `k3s-oci-apps` precisa ignorar o override. Sem isso, o selfHeal do root desfaz a escrita do Updater a cada sync. O `RespectIgnoreDifferences=true` estende o ignore ao sync, não só ao diff. Nenhuma Application declara `kustomize.images` no Git (`TestOCIRootAppIgnoresImageUpdaterOverride`).

## Credencial do ghcr

`registries.conf` (no values):

```yaml
- name: GitHub Container Registry
  api_url: https://ghcr.io
  prefix: ghcr.io
  ping: no
  credentials: pullsecret:argocd/ghcr-image-updater
```

O Secret vem do ExternalSecret `ghcr-image-updater`, que lê `Lab-IAC/Github/credential` (o mesmo token de leitura do `ghcr-render`; o usuário, que não é segredo, fica fixo no template). Nada vai em claro no Git (`TestImageUpdaterGhcrExternalSecretHasNoPlaintext`). Pendência não bloqueante do desenho: confirmar que o PAT do item tem só `read:packages`. Se tiver mais escopo, trocar o token é um passo único do Vinícius.

## Estratégia por app (CRs `ImageUpdater`)

Um arquivo por app em `manifests/image-updater-config/<app>.yaml`. Regras travadas por `TestImageUpdaterCRsFollowDesignRules`:

- **Diretório (QA t_6f3bda82):** a Application não declara `directory`, então o Argo CD (v3.6.6) lê todo `.yaml`, `.yml`, `.json` e `.jsonnet` da raiz, e um `kustomization.yaml`/`.yml`/`Kustomization` ou `*Chart.yaml` troca a fonte para Kustomize/Helm. O teste varre `.yaml`/`.yml`/`.json` e recusa todo o resto, exceto o `README.md`: jsonnet, subdiretório, kustomization, Chart e qualquer outro arquivo. Mutações em `TestImageUpdaterDirScanCoversEveryArgoManifest`.
- `namePattern` com o nome **exato** da Application, sem glob.
- **Escopo (t_1c7345c3):** o alvo tem de existir em `apps/*.yaml`, estar num project da allowlist de workload (`imageUpdaterWorkloadProjects`, hoje só `oci-workloads`) e ser Kustomize deste repo (fonte única, sem `chart`/`helm`/`plugin`/`directory`, com `kustomization.yaml` no path). O root `k3s-oci-apps` e toda app de plataforma ficam de fora. Ampliar a allowlist é PR de plataforma. Mutações travadas em `TestImageUpdaterCRScopeRejectsPlatformTargets`.
- `imageName` sempre em `ghcr.io/vinny1892/`.
- `allowTags` sempre com o prefixo `regexp:`.
- `platforms: [linux/arm64]`.
- Write-back `argocd`, ou `git`/`git:repocreds`/`git:secret:argocd/<secret>` só no infra-iac, branch `master`, com `writeBackTarget` vazio, `kustomization` ou `kustomization:<p>` que resolva para o **path da própria app** (semântica do `parseKustomizeBase` da v1.4.1: relativo ao path da app, `/` = raiz do repo). Nunca `helmvalues:` nem arquivo arbitrário: a deploy key tem bypass do ruleset do master, e este teste é o que impede um CR de commitar em manifest de plataforma. O `<secret>` tem de ser um nome DNS-1123 válido e não vazio. `gitConfig.pullRequest` (modo PR) é recusado, porque o desenho aprovado é commit direto no master; adotá-lo é decisão de plataforma.
- Sem `useAnnotations` (legado) e sem `latest`.
- `config.watch.namespaces` proibido nos values (`TestImageUpdaterWatchesOnlyItsNamespace`): com `createClusterRoles: false` o controller entraria em crashloop.

| App | Estratégia | Observações |
|---|---|---|
| bifrost (piloto, t_66fb19da) | `digest` na tag `edge` | É como o Vinícius publica: cada merge na master vai para produção |
| render-server | `semver` `~0.3` (minor travado), `allowTags: regexp:^v?\d+\.\d+\.\d+$` | Em 0.x o minor traz migração de SQLite. Patch sai sozinho; minor novo é um PR de 1 linha (trilha rápida), com snapshot antes |
| Oráculo e as próximas | `semver ~<minor atual>` se houver tag semver imutável; `digest` só se a app publicar em tag móvel | Na 1.x em diante, `^<major>`. Nunca `latest` |

Nenhum CR para K3s, Longhorn, rede, cert-manager, ArgoCD ou chart de terceiros: a plataforma fica fora por construção. Criar ou alterar o CR de **uma** app é trilha rápida. Controller, RBAC, AppProject, ClusterSecretStore e root são plataforma.

O intervalo é o padrão de 2 min.

## Rollout desta plataforma (Atlas, t_9e710b21)

1. Fazer o squash merge do PR (sem `--admin`).
2. Sincronizar `argocd-image-updater` e `image-updater-config`. Dar refresh em `external-secrets-config` e force-sync no ExternalSecret `ghcr-image-updater`.
3. Rodar `deploy_root_app` (`kubectl apply -f root-app.yaml`): o root só recebe `ignoreDifferences` e `RespectIgnoreDifferences` por esse caminho. A ordem oci-bootstrap → root → default continua a mesma.
4. Verificar:
   - Pod Ready com 0 restarts.
   - Secret `ghcr-image-updater` presente (conferir só as keys).
   - Log sem erro de auth e sem nenhuma Application processada.
   - Todas as Applications Synced/Healthy.

## Rollback (rascunho; o runbook final é do Atlas, validado com drill no piloto)

**Da plataforma (este PR):**
1. Abrir um PR revertendo o commit. Com prune, o root remove as Applications `argocd-image-updater` e `image-updater-config` e os dois AppProjects. Os finalizers removem Deployment e RBAC. A CRD tem a anotação `helm.sh/resource-policy: keep`; confira no drill se o Argo CD a respeita no prune. Se ela sair, os CRs `ImageUpdater` saem junto, o que não importa neste PR, porque ainda não existe nenhum.
2. **Reaplicar o root anterior:** `kubectl apply -f root-app.yaml` da revisão revertida (o `deploy_root_app`). Sem isso, o root mantém `ignoreDifferences`, o que é inofensivo sem Updater mas diverge do Git.
3. O ExternalSecret sai com a Application. O Secret fica (`deletionPolicy: Retain`) e pode ser apagado à mão, com registro no card.

**De uma app (após o piloto):**
- *Emergência (minutos):* pausar o Updater para a app (remover ou desabilitar o CR por PR; se o PR não couber, desligar o CR no cluster e registrar) e fazer patch da Application para a imagem anterior em `spec.source.kustomize.images`.
- *Durável:* PR fixando a versão no CR (`allowTags` exato ou restrição semver), ou removendo o CR e fixando a imagem base no Git. Depois, limpar o override vivo da Application.
- *App com migração* (render, Oráculo, bifrost): voltar a imagem não desfaz a migração. Use o snapshot Longhorn conforme o runbook da app.

## Riscos aceitos

- O bifrost em `edge` vai para produção a cada merge, sem snapshot prévio automático.
- Se uma Application for recriada, ela roda a imagem base do Git por cerca de 2 min.
- A v1.4.1 está uma minor atrás da última release (v1.5.1), por causa do fix do #1926.
