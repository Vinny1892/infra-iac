# Rolling reboot com Longhorn (vm-regulus + danebola)

A danebola tem **1 OCPU**. Depois que um node volta de um reboot, o Longhorn
reconstrói as réplicas que ficaram para trás, e esse rebuild é o que mais pesa
na CPU desse node. No rolling reboot de 15/12/2026 (t_9ae29620, t_d6eeede1):

- PSI de CPU acima de 90%, load entre 20 e 37, steal perto de 20% e iowait
  perto de 0, ou seja, gargalo de CPU e não de disco;
- o rebuild do `pvc-9cc455f2` (vlsingle) falhou 10 vezes e só ficou Healthy
  cerca de 50 min depois;
- na mesma janela caíram por probe curto o speaker do MetalLB (18 restarts), o
  engine-image (12), o csi-plugin (21) e a readiness do longhorn-manager.

## O que já está no git (t_3133410d, t_25fdd028)

| Onde | O quê |
|---|---|
| `argocd/values/longhorn.yaml` + seed | `concurrentReplicaRebuildPerNodeLimit: 1` (era 5): os rebuilds rodam em série por node |
| `argocd/values/longhorn.yaml` | `engineImagePodLivenessProbeTimeout: 10` e `...FailureThreshold: 5` (eram 4s x 3) |
| `argocd/values/metallb.yaml` + `apps/metallb.yaml` + seed | speaker com liveness/readiness `timeoutSeconds: 5`, `failureThreshold: 6` (era 1s x 3). Antes da Application `metallb` isso só existia no seed e não chegava ao cluster sem apply manual |

Ficam de fora:

- **Limite de banda do rebuild.** `replica-rebuilding-bandwidth-limit` só vale
  para o data engine v2, e aqui tudo é v1. `rebuild-concurrent-sync-limit` já
  está no mínimo (1).
- **Probes do csi-plugin e do longhorn-manager.** Não há setting do Longhorn
  para eles. Com o rebuild em série, a saturação que os derrubou deve cair
  junto. Se voltarem a cair, abra card próprio em vez de editar o DaemonSet na
  mão, porque o manager reconcilia.
- **Shape maior para a danebola.** Tem custo e depende de decisão do Leo (gate
  de custo no `CLAUDE.md`).

## Procedimento

1. **Antes de começar**, confirme que todos os volumes estão `healthy`:
   ```bash
   kubectl -n longhorn-system get volumes.longhorn.io \
     -o custom-columns=NAME:.metadata.name,STATE:.status.state,ROBUSTNESS:.status.robustness
   ```
   Qualquer `degraded` antes do reboot vira volume de réplica única durante a
   janela. Não comece assim.
2. **Um node por vez.** Faça cordon e drain, reinicie e espere o node voltar
   `Ready`.
3. **Espere o rebuild terminar volume a volume** antes de mexer no próximo
   node. O critério é todos os volumes `healthy`, não só os pods `Running`:
   ```bash
   watch -n 30 'kubectl -n longhorn-system get volumes.longhorn.io \
     -o custom-columns=NAME:.metadata.name,ROBUSTNESS:.status.robustness | grep -v healthy'
   ```
   Com o limite em 1, a danebola reconstrói uma réplica por vez. Conte com
   30 a 50 min de CPU alta nela. Isso é esperado e não pede ação.
4. **Só então** faça uncordon e passe ao próximo node.
5. Ao final, confira os restarts parados (`kubectl get pods -A` duas vezes, com
   10 min de intervalo) e o Argo `Synced/Healthy`.

## vlagent/vlsingle em 0 durante a janela?

**Não, por padrão.** Avaliação:

- Com `offline-replica-rebuilding=false`, um volume desanexado **não** faz
  rebuild. Escalar o vlsingle para 0 só adia o rebuild dele, que acontece de
  qualquer jeito quando o pod volta, agora fora da janela observada.
- Com o limite de 1 rebuild por node, o vlsingle já não disputa CPU com os
  outros volumes: entra na fila.
- Os logs da janela são justamente os que servem para diagnosticar o reboot,
  e zerar o vlagent cria um buraco de ingestão. O incidente de 04/12 a
  14/12/2026 já mostrou o custo de ficar sem logs sem ninguém perceber.
- O vlsingle é um CR do operator (`VLSingle`). Escalar à mão é drift que o
  ArgoCD reverte, e fazer pelo git dá dois PRs por janela.

Só vale reconsiderar se, **com o limite de 1 rebuild já aplicado**, o rebuild
do vlsingle voltar a falhar em sequência. Nesse caso a alternativa é deixar a
réplica dele só na vm-regulus durante a janela, e isso pede card e decisão
próprios.
