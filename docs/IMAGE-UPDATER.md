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

## Write-back `git` direto no `master` (decisão do Vinícius)

**Mudou em 31/12/2026, no t_2e5798aa.** O desenho original era write-back `argocd`. O Vinícius decidiu por commit direto no `master`, sem PR ("commit direto, sem PR"), e o Leo confirmou essa escolha quando ela colidiu com o desenho anterior. O Updater grava o digest ou a tag nova em `images[]` do `manifests/<app>/kustomization.yaml` (`writeBackTarget: kustomization`) e faz commit no `master` do infra-iac.

- **Credencial:** deploy key SSH dedicada (`Lab-IAC/Argo Image Updater Deploy Key`, ed25519 gerada pelo 1P, id 175128888 no GitHub), com escrita **só** em `Vinny1892/infra-iac`. Chega ao Secret `argocd/argocd-image-updater-git` pelo ExternalSecret em `manifests/argocd-image-updater/external-secret-git.yaml`, em formato OpenSSH e com host key conferida (`insecure: "false"`, `argocd-ssh-known-hosts-cm`). Testes: `TestImageUpdaterGitWriteBackCredentialFromVault`.
- **Ruleset:** o `master-protecao-gitops` (29147634) recebe bypass **só para o ator DeployKey**. Humanos e agentes continuam passando por PR com Linting e Unit Testing. Esse bypass é aplicado antes da primeira CR com write-back git.
- **Commit identificável:** autor `argocd-image-updater` e mensagem padrão (`chore(k3s/<app>): deploy automatico por digest (argocd-image-updater)`, com a troca `old -> new`, a revision upstream quando houver label OCI e `track: fast`). Teste: `TestImageUpdaterGitCommitIdentity`.
- **Por que não `argocd`:** com write-back git, a versão viva fica no Git. Recriar a Application não volta à imagem base, o rollback por Git funciona como antes (PR trocando o digest) e o `git log` mostra cada deploy.
- O root continua com `ignoreDifferences` em `/spec/source/kustomize/images` (inofensivo com write-back git). Nenhuma Application declara `kustomize.images` no Git (`TestOCIRootAppIgnoresImageUpdaterOverride`).
- **Validação por deploy:** cada app gerida tem um hook PostSync de smoke. Se ele falhar, o sync fica Failed, o Notifications dispara `on-sync-failed`, o alerta vai ao Alertmanager e a ponte manda para o Telegram. Não há rollback automático. Piloto: bifrost (#146).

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
- `platforms: [linux/arm64]`, mas o filtro **só vale na estratégia `digest`** (bifrost). Na v1.4.1, com `semver` o `GetTags` (`registry-scanner/pkg/registry/registry.go`, linha 104) sai pelo atalho sem buscar manifesto, e `WantsPlatform` só roda no `TagMetadata`: o Updater aceita a tag `X.Y.Z` mesmo que a imagem não tenha arm64. No render-server, quem protege é a convenção de build do repo render-worker (o `release.yml` publica toda tag `v*` em `linux/amd64,linux/arm64`), não o CR. Mudar isso lá sem trocar a estratégia aqui deixa o Updater subir imagem sem arm64. O campo fica no CR por uniformidade e para valer se a estratégia mudar.
- Write-back `argocd`, ou `git`/`git:repocreds`/`git:secret:argocd/<secret>` só no infra-iac, branch `master`, com `writeBackTarget` vazio, `kustomization` ou `kustomization:<p>` que resolva para o **path da própria app** (semântica do `parseKustomizeBase` da v1.4.1: relativo ao path da app, `/` = raiz do repo). Nunca `helmvalues:` nem arquivo arbitrário: a deploy key tem bypass do ruleset do master, e este teste é o que impede um CR de commitar em manifest de plataforma. O `<secret>` tem de ser um nome DNS-1123 válido e não vazio. `gitConfig.pullRequest` (modo PR) é recusado, porque o desenho aprovado é commit direto no master; adotá-lo é decisão de plataforma.
- Sem `useAnnotations` (legado) e sem `latest`.
- `config.watch.namespaces` proibido nos values (`TestImageUpdaterWatchesOnlyItsNamespace`): com `createClusterRoles: false` o controller entraria em crashloop.
- Configuração em uso (t_2e5798aa): `git:secret:argocd/argocd-image-updater-git`, com `writeBackTarget: kustomization` e branch `master`.

| App | Estratégia | Observações |
|---|---|---|
| bifrost (piloto, t_66fb19da) | `digest` na tag `edge` | É como o Vinícius publica: cada merge na master vai para produção |
| render-server (t_741646b3) | `semver` com `imageName: ghcr.io/vinny1892/render-server:~0.3` (minor travado) e `allowTags: regexp:^[0-9]+\.[0-9]+\.[0-9]+$` (as tags saem sem `v`; o filtro recusa `0.3` e `sha-*`) | Em 0.x, minor novo traz migração de SQLite. Patch sai sozinho. Minor novo é um PR de trilha rápida que muda juntos o tag do `deployment.yaml`, o `newTag` do kustomization, a restrição do CR e `renderLiveMinor` no teste, com snapshot antes. Na estratégia semver a v1.4.1 grava só `newTag` e não grava digest: o 1º ciclo troca `0.3.9@sha256:…` por `0.3.9`, a mesma imagem, com um restart |
| fortuna, mcp, ai-memory | fora | Imagens de terceiros (`nginxinc/nginx-unprivileged`, `grafana/mcp-grafana` e `akitaonrails/ai-memory`), sem código do Vinícius. O teste exige `ghcr.io/vinny1892/` |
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

## Rollback

**Da plataforma (este PR):**
1. Abrir um PR revertendo o commit. Com prune, o root remove as Applications `argocd-image-updater` e `image-updater-config` e os dois AppProjects. Os finalizers removem Deployment e RBAC. A CRD tem a anotação `helm.sh/resource-policy: keep`; confira no drill se o Argo CD a respeita no prune. Se ela sair, os CRs `ImageUpdater` saem junto, o que não importa neste PR, porque ainda não existe nenhum.
2. **Reaplicar o root anterior:** `kubectl apply -f root-app.yaml` da revisão revertida (o `deploy_root_app`). Sem isso, o root mantém `ignoreDifferences`, o que é inofensivo sem Updater mas diverge do Git.
3. O ExternalSecret sai com a Application. O Secret fica (`deletionPolicy: Retain`) e pode ser apagado à mão, com registro no card.

**De uma app (write-back `git`; validado no drill do bifrost, t_b8e3a37b, 01/01/2027):**
1. **Pausa e digest anterior no mesmo PR** (`track: fast`): ponha `ignoreTags: ["*"]` no `commonUpdateSettings` do CR e troque o `images[].digest` do `kustomization.yaml` da app pelo anterior. O digest anterior está na mensagem do último commit do `argocd-image-updater` (`<antigo> -> <novo>`). O `ignoreTags: ["*"]` funciona com a estratégia `digest`: o log mostra `images_skipped=1` e nenhum `git push`.
2. **Race (visto no drill):** as Applications da app e `image-updater-config` fazem refresh cada uma por conta própria (poll de ~3 min). No drill, o `bifrost` sincronizou 1m47s antes de o CR pausado chegar ao cluster. Se um ciclo do Updater cair entre o pod novo e a pausa, ele recoloca o `:edge`. Por isso, logo depois do merge, force o refresh do config com `kubectl -n argocd annotate app image-updater-config argocd.argoproj.io/refresh=normal --overwrite` (é só refresh, não hot patch). Confira `images_skipped=1` no log do controller antes de dar o rollback por concluído. Para não ter race nenhuma: PR de pausa primeiro, PR de digest depois.
3. **Retorno:** um PR que só tira o `ignoreTags`. O Updater faz o commit de write-back no primeiro ciclo depois do sync do CR e leva ao `:edge` **atual**, que pode ser mais novo que o de antes do rollback (no drill foi).
4. **Não faça:** `kubectl delete` do CR (o selfHeal recria), patch manual da Application, `--admin`.
5. *App com migração* (render, Oráculo, bifrost): voltar a imagem não desfaz a migração. Use o snapshot Longhorn conforme o runbook da app.

**Gotchas do drill:**
- **Hook PostSync falho com auto-sync:** o Argo repete a operação (5 tentativas com backoff, ~10 min) e **segura revisões novas** até as tentativas acabarem. No drill, o commit `808a7b7` do Updater ficou OutOfSync de 00:33:51Z a 00:41:00Z. Ou seja, smoke vermelho atrasa o deploy seguinte em ~10 min.
- Enquanto o digest do Git diverge do vivo (sync pendente), o Updater loga `Committing 1 parameter update(s)` a cada ciclo e o `lastUpdatedAt` avança, mas não faz `git push` se o arquivo já estiver certo. Não é loop de commit.

**Tempos do drill (bifrost, 01/01/2027, sem migration entre os digests):**

| Perna | PR verde | Merge | Pod Ready | Verde → Ready |
|---|---|---|---|---|
| Rollback #155 (`576e1e96` → `f1889493`) | 00:14:48Z | 00:15:28Z | 00:17:31Z | 2m43s (pausa ativa às 00:18:25Z; 6 ciclos seguidos sem reaplicar) |
| Retorno #156 (despausa; commit `0810380` do Updater às 00:28:39Z → `576e1e96`) | 00:24:47Z | 00:25:04Z | 00:31:38Z | 6m51s (só o CR levou 3m32s para sincronizar) |

Nas duas pernas o smoke PostSync ficou vermelho por uma causa **anterior ao drill**: `login -> 401` da conta `smoke@`, nos 3 digests (follow-up t_7c19d013).

## Riscos aceitos

- O bifrost em `edge` vai para produção a cada merge, sem snapshot prévio automático.
- Se uma Application for recriada, ela roda a imagem base do Git por cerca de 2 min.
- A v1.4.1 está uma minor atrás da última release (v1.5.1), por causa do fix do #1926.
