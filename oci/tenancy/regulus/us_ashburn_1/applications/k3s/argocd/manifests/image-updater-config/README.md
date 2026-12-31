# image-updater-config

Um CR `ImageUpdater` (`argocd-image-updater.argoproj.io/v1alpha1`) por app, em
`<app>.yaml`, sincronizado pela Application `image-updater-config` (project
`oci-image-updater-config`).

- So entram aqui `README.md` e CRs em `.yaml`, `.yml` ou `.json`, na raiz. O
  Argo CD carrega as tres extensoes (e `.jsonnet`), e um `kustomization.yaml`
  ou `*Chart.yaml` troca o tipo da fonte; o teste
  `TestImageUpdaterCRsFollowDesignRules` recusa jsonnet, subdiretorio,
  kustomization, Chart e qualquer outro arquivo.
- Write-back git so no master, sem `gitConfig.pullRequest`.

- O project so aceita o kind `ImageUpdater` no namespace `argocd`; qualquer
  outro kind falha no sync e no teste `TestOCIImageUpdaterConfigProjectOnlyAllowsImageUpdater`.
- So app com CR e tocada. Nenhum CR para K3s, Longhorn, rede, cert-manager,
  ArgoCD ou chart de terceiros.
- Criar ou alterar o CR de **uma** app e trilha rapida; controller, RBAC,
  AppProject, ClusterSecretStore e root sao plataforma.

Desenho, estrategias por app e rollback: `docs/IMAGE-UPDATER.md`.
