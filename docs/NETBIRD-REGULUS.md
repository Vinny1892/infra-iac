# NetBird Cloud Free — Regulus, somente TCP/6443

**track: platform · t_9f79be63 · draft, sem apply.** O diretório `oci/tenancy/regulus/us_ashburn_1/applications/compute/vm/netbird` é inerte: sem Terragrunt, cloud-init, Argo, workflow ou chamada de `deploy.sh configure-hosts` (que alcança Regulus **e** Danebola). Destino de administração é o host Regulus ARM64 via acesso já autorizado/VNIC privada, com Bastion OCI como recuperação. Mercurio não participa do caminho PC → NetBird Cloud → Regulus. Não provisionar VM, regra de ingress, IAM, DNS, rotas, exit node, proxy nem SSH (NetBird ou nativo) na overlay.

## Gates — não executar os passos abaixo neste draft

1. Troia revisa o diff e CI do SHA exato em `t_e846fcac`. Leo registra SHA, janela e **dois GO independentes** em `t_f8f96db0`: primeiro tenant/host/PC, depois identidade/CSR/RBAC. Atlas dá sinal explícito de estabilidade dos incidentes `t_94e64b84`/`t_72720ade` com baseline atual, incluindo pressão CPU/I/O, alertas, API, nós e Longhorn. Uma amostra verde não é estabilidade.
2. Operador **já autorizado** lê tenant, plano **Free €0**, limites efetivos e folga (oferta anunciada: 5 usuários/100 máquinas; confirmar na conta), IDs dos peers, grupos, políticas/regras ativas, redes/rotas, grupos propagados por usuário/IdP e setup keys. Não pedir segredo ou criar token/conta para superar falta de acesso. Sem leitura, confirmação de zero custo (inclusive margem OCI para tráfego) ou se `Default` for usada por terceiros: **NO-GO**. Não desativar política de terceiro para fazer o teste passar.
3. Snapshot redigido de VNIC/NSGs/security lists IPv4/IPv6, porta UDP 51821 livre, VCN, rotas/rules/tabelas, CNI/Flannel, CIDR Service e PC (inclusive VPN/CGNAT), DNS e saída existente; confirmar IPs/prefixos atribuídos dos dois lados sem sobreposição. Regulus usa UDP 51820 no Flannel: **não usar** o default NetBird. Confirmar nftables `inet` disponível e coexistência com NetBird e os hooks K3s; nunca `flush ruleset`, nunca confiar toda a interface. Validar que nenhum reload/reconciliador remove essa tabela enquanto o daemon roda; sem garantia operacional, NO-GO. Provar canal Bastion port-forward já autorizado até SSH VCN da Regulus antes de modificar o host, sem criar sessão neste draft. Capturar baseline inter-nós e acesso API existente.
4. Saída Cloud: DNS e TCP/443 Management `api.netbird.io`, Signal `signal.netbird.io`, relay `relay.netbird.io` / endpoints reais `*.relay.netbird.io`. Preferir relay forçado no host; validar transporte WebSocket/443 real com ambos os peers, sem depender de P2P, ingress ou TURN legado. TLS/443 no domínio base não prova transporte de relay. Se egress adicional, recurso pago, mudança SAN/restart, quota, lock-out, outro dispositivo/grupo ou mudança fora da Regulus forem necessários, pare e leve ao Leo. Não use TLS inseguro.

## A. Tenant e host (GO de rede; sem RBAC)

- Em tenant sem dependências afetadas, desative `Default` (`All` → `All`) **antes** do cadastro da Regulus. `All` é automático; não é grupo de destino. Políticas são aditivas. Não basta uma regra restrita se outra alcança um dos dois peers; nenhum allow adicional, recurso anunciado, DNS gerenciado, VNC, SSH ou propagação de grupos deve tocar o par. Cadastre o PC autorizado por SSO como dispositivo aprovado e a Regulus por setup key de uso único, menor TTL viável, sem grupos automáticos. Não habilite autoatribuição. Mantenha a Regulus isolada no cadastro e o guard fechado.
- Após os dois cadastros, crie dois grupos dedicados (API `POST /api/groups` ou dashboard), `regulus-claude-pc-only` e `regulus-host-only`, cada um com **exatamente um ID de peer**, associação direta. Leia de volta grupos/peers e todas as políticas efetivas; hostname, IP ou login não bastam. Renderize `python3 render.py policy "$PC_GROUP_ID" "$REG_GROUP_ID"` e crie política desativada (`POST /api/policies`; salve só ID público em trilha operacional), depois releia `GET /api/policies/{id}`. Para ativar, renderize com `--enable` e aplique ao mesmo ID (`PUT /api/policies/{id}`), somente após conferir novamente grupos, IPs, quotas e inexistência de sobreposição. Não execute POST a cada reconciliação; descubra ID e pare se duplicado. Use sessão administrativa já autorizada sem registrar cookies/tokens. Se API não estiver autorizada, o operador equivalente aplica os mesmos campos pelo dashboard e registra o read-back redigido. Não usar setup key como credencial administrativa.

### Instalação futura, exclusivamente no host Regulus

O Atlas baixa o artefato **fora da Regulus**, no staging 0700 do SHA aprovado, confere o SHA-256 abaixo contra o digest publicado pela release e transfere artefato + arquivos do diretório pelo canal autenticado com host key validada; a Regulus não precisa de egress ao GitHub. Nunca copiar scripts para Danebola, nem injetar a credencial na unit ou repassar ao PC/Mercurio como parte da overlay. Use shell sem `xtrace`, gravação de sessão ou histórico de segredos e rode cada bloco como **script** (`bash -euo pipefail arquivo`), não colado num shell interativo. Se existir binário/serviço NetBird concorrente, perfil inesperado, porta ocupada, `nftables.service` habilitado/ativo (a unit tem `Conflicts=` com ele, porque um reload global apagaria o guard), tabela de mesmo nome não pertencente à mudança ou identidade diferente, pare (não tome posse dos arquivos/regras). Flags conferidas contra `netbird 0.86.1 up --help` e `service run --help` do binário arm64 verificado; reconfira no host antes do GO. Shell abaixo é procedimento **após GO**, não CI:

```bash
# staging (fora da Regulus)
archive=netbird_0.86.1_linux_arm64.tar.gz
curl --fail --location --proto '=https' --max-time 120 -o "$archive" \
  "https://github.com/netbirdio/netbird/releases/download/v0.86.1/$archive"
printf '%s  %s\n' 7715a3e396af81231412bfe63dbbd5ce6d1121532b8a56d0302f8a811da5b065 "$archive" | sha256sum -c -
```

```bash
# na Regulus, como root, no diretório 0700 recebido
set -euo pipefail
umask 077
test "$(hostname -s)" = vm-regulus-vnic
test "$(uname -m)" = aarch64
test -n "$REGULUS_PRIVATE_IP" # de `terragrunt output -raw instance_private_ip`, lido antes do GO
ip -4 -o addr show dev enp0s6 | grep -F " $REGULUS_PRIVATE_IP/24 " >/dev/null
test -z "$(ss -Hlun 'sport = :51821')"
if systemctl is-enabled --quiet nftables.service || systemctl is-active --quiet nftables.service; then exit 1; fi
# B1 (t_e846fcac): NetBird 0.86.1 importa identidade legada na 1a partida mesmo com
# NB_STATE_DIR (oldDefaultConfigPath=/etc/netbird/config.json fixo; handleRebrand copia
# /etc/wiretrustee -> /etc/netbird). Qualquer resto de NetBird aborta; nunca tomar posse.
for p in /etc/netbird /etc/wiretrustee /var/lib/netbird /var/run/netbird /run/netbird \
  /var/lib/netbird-regulus /run/netbird-regulus /etc/systemd/system/netbird-regulus.service; do
  if test -e "$p" || test -L "$p"; then printf 'abortar: %s existe (estado/perfil NetBird previo)\n' "$p" >&2; exit 1; fi
done
if command -v netbird >/dev/null || systemctl cat netbird.service >/dev/null 2>&1; then
  printf 'abortar: binario/servico NetBird concorrente\n' >&2; exit 1
fi
archive=netbird_0.86.1_linux_arm64.tar.gz
printf '%s  %s\n' 7715a3e396af81231412bfe63dbbd5ce6d1121532b8a56d0302f8a811da5b065 "$archive" | sha256sum -c -
tar -xzf "$archive" -- netbird
install -d -m 0755 /usr/local/libexec
install -m 0755 netbird /usr/local/libexec/netbird-regulus-0.86.1
install -m 0644 render.py /usr/local/libexec/regulus-netbird-render.py
install -m 0755 guard.sh /usr/local/libexec/regulus-netbird-guard
install -m 0644 netbird-regulus.service /etc/systemd/system/netbird-regulus.service
systemctl daemon-reload
/usr/local/libexec/regulus-netbird-guard close
systemctl start netbird-regulus.service # nunca enable, nunca a unit do fornecedor
```

- Forneça a setup key diretamente do canal de segredos autorizado a **arquivo root 0600 efêmero em `/run/netbird-regulus/setup-key`**, sem texto no terminal, argv (só o caminho), Git, Terraform state, env persistente, journal, artefato ou chat. Não crie uma chave antes do GO. Configure, primeiro, com inbound bloqueado. A chave é removida mesmo em falha; confirme uso/expiração no painel (apagar a key não revoga peer cadastrado). O perfil privado do cliente permanece somente no host, root 0700/0600; é identidade do peer, não estado IaC. Verifique modo/proprietário sem exibir seu conteúdo.

```bash
NB=/usr/local/libexec/netbird-regulus-0.86.1
SOCK=unix:///run/netbird-regulus/control.sock
# Mesmo isolamento da unit; o estado de CLI (perfil ativo do usuário) fica no
# RuntimeDirectory 0700, apagado no stop, e não em /root/.config/netbird.
export NB_STATE_DIR=/var/lib/netbird-regulus NB_RUNTIME_DIR=/run/netbird-regulus \
  XDG_CONFIG_HOME=/run/netbird-regulus/cli
flags=(--management-url https://api.netbird.io:443 --hostname regulus
  --interface-name nb-regulus --wireguard-port 51821 --force-relay
  --disable-auto-connect --disable-ipv6 --disable-dns --disable-client-routes
  --disable-server-routes --block-lan-access --disable-firewall=false
  --allow-server-ssh=false --allow-server-vnc=false --allow-remote-jobs=false --no-browser)
(
  trap 'rm -f /run/netbird-regulus/setup-key' EXIT
  test -s /run/netbird-regulus/setup-key
  timeout 60 "$NB" --daemon-addr "$SOCK" up "${flags[@]}" --block-inbound=true \
    --setup-key-file /run/netbird-regulus/setup-key
)
```

- Confirme peer ID no tenant, IPv4 exato no host/PC, interface kernel WireGuard `nb-regulus`, rota over relay, saída existente e nenhuma mudança à VCN/CNI/SSH/Bastion; não prosseguir com fallback userspace, interface incorreta ou normalização de erro. A cadeia `inet` limita os dois sentidos a um único par IPv4 e resposta stateful, derruba encaminhamento, DNAT, SSH/IPv6 e demais tráfegos da interface; não toca tráfego externo à overlay. K3s :6443 serve também supervisor: ACL **não** filtra paths. `ACCEPT` nessa tabela dedicada não passa por cima de `DROP` noutra base chain.
- Ainda fechado no host, habilite ACL estreita no tenant e verifique leitura. Depois faça `"$NB" --daemon-addr "$SOCK" down` e `timeout 60 "$NB" --daemon-addr "$SOCK" up "${flags[@]}" --block-inbound=false` (mesma identidade, sem nova key; no mesmo script com os `export` acima); sem convite SSO inesperado. Reconfirme depois `nft list table inet regulus_netbird` e os dois peers, e só então `regulus-netbird-guard open "$PC_OVERLAY_IP" "$REG_OVERLAY_IP"` (binário em `/usr/local/libexec`). Ao parar ou falhar, a unit volta o guard para fechado (`ExecStopPost`); ao reiniciar também. Não automatizar reabertura. Não editar nftables global, iptables K3s, sshd, `sysctl`, rotas ou NSG para tornar o smoke verde.
- Do PC, sem cert cliente ainda, valide cadeia e SAN com `openssl s_client -connect "$REG_OVERLAY_IP:6443" -servername k3s.vinny.dev.br -verify_hostname k3s.vinny.dev.br -CAfile regulus-server-ca.pem -verify_return_error </dev/null`. A CA **pública de servidor** deve vir de fonte autenticada (`/var/lib/rancher/k3s/server/tls/server-ca.crt`, comparar fingerprint com kubeconfig administrativo confiável sem copiá-lo). Testes negativos autorizados de conectividade (peer distinto, iniciação Regulus→PC, SSH nativo/NetBird, roteamento/IPv6) e manutenção Bastion/VCN são gates de QA, não executados nesta etapa de draft. SAN DNS `k3s.vinny.dev.br` já foi verificado no endpoint privado com SNI e CA; o dial overlay é futuro. Divergiu, pare; SAN/restart requer decisão separada.

## B. Identidade dedicada (segundo GO; antes de emissão)

No **PC** do Claude em diretório de acesso privado (exemplo shell compatível com OpenSSL), gere chave nova e CSR PKCS#10. Somente CSR pública sai do PC, pelo canal autenticado; operador confirma SHA e prova de posse/assinatura com o PC autorizado antes de aprovar. Nunca copie o kubeconfig admin, chave ou CA privada. CN reservado para este vínculo, sem `O`:

```bash
umask 077
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out claude.key
openssl req -new -key claude.key -subj /CN=claude-netbird-regulus -out claude.csr
```

Operador privilegiado valida `openssl req -in claude.csr -verify -noout -subject -nameopt RFC2253` (somente `CN=claude-netbird-regulus`), extensões e fingerprint por canal autenticado, inexistência de outro vínculo de usuário e identidade usada só por este PC. Revisar também permissões de `system:authenticated` e authorizers. Após GO, crie uma CSR nova de nome único (`$CSR_NAME`), **somente** `client auth`, `expirationSeconds: 28800`, `signerName: kubernetes.io/kube-apiserver-client`; exemplo com `kubectl` apontado ao contexto administrativo autorizado:

```bash
jq -n --arg name "$CSR_NAME" --arg req "$(base64 -w0 claude.csr)" \
  '{apiVersion:"certificates.k8s.io/v1",kind:"CertificateSigningRequest",metadata:{name:$name},spec:{request:$req,signerName:"kubernetes.io/kube-apiserver-client",expirationSeconds:28800,usages:["client auth"]}}' \
  | kubectl create -f -
kubectl get csr "$CSR_NAME" -o json
# Só após comparar o conteúdo/read-back, identidade do submitter e ausência de aprovação inesperada:
kubectl certificate approve "$CSR_NAME"
for _ in $(seq 1 30); do
  kubectl get csr "$CSR_NAME" -o jsonpath='{.status.certificate}' | base64 -d > claude.crt
  test -s claude.crt && break
  sleep 2
done
test -s claude.crt
```

A emissão é assíncrona: aguarde com prazo, confira cert não vazio, subject/EKU `TLS Web Client Authentication`, assinatura contra a **CA cliente** real (`openssl verify -purpose sslclient -CAfile regulus-client-ca.pem claude.crt`) e chave pública igual à da CSR. Confira `openssl x509 -in claude.crt -noout -startdate -enddate -subject -ext extendedKeyUsage`: validade efetiva >0 e ≤28800 s entre `notBefore` e `notAfter`, válida agora; registre NotAfter UTC e verifique no PC antes de uso. Sem signer efetivo, TTL correto ou certificado emitido/confirmado: não conceder vínculo. Só após a verificação, aplicar o manifesto inerte `kubectl create -f claude-access.yaml` (se já existir, pare e inspecione; sem reconciliação automática). `cluster-admin` é administração total, não apenas leitura. Renovação = chave/CSR nova controlada, aprovação nominal e mesma checagem de TTL; sem autoaprovação ou uso da identidade Claude para se aprovar. Se comprometida, nunca restaurar o binding do mesmo CN enquanto cert antigo puder autenticar.

Kubeconfig separado, privado, com referências a arquivos locais; substituir marcador pelo IP atribuído e verificado. Não usar `insecure-skip-tls-verify`, proxy ou DNS público como destino:

```yaml
apiVersion: v1
kind: Config
clusters:
  - name: regulus-overlay
    cluster:
      server: https://REGULUS_OVERLAY_IP:6443
      tls-server-name: k3s.vinny.dev.br
      certificate-authority: regulus-server-ca.pem
users:
  - name: claude-netbird-regulus
    user:
      client-certificate: claude.crt
      client-key: claude.key
contexts:
  - name: claude-regulus-overlay
    context:
      cluster: regulus-overlay
      user: claude-netbird-regulus
current-context: claude-regulus-overlay
```

## Contenção e reversão — por Bastion/VNIC, nunca pela overlay

1. **Corte imediato local**, sem esperar identidade/propagação: `regulus-netbird-guard close` (substitui só a tabela e bloqueia inclusive estabelecidos), seguido de `systemctl stop netbird-regulus.service`; confirmar unit parada, interface ausente, tabela ainda fechada e contadores/resultado. Não confundir timeout com cluster morto: validar API privada, Bastion, ambos nós, Longhorn e tráfego inter-nós. Se fechar falhar, ainda parar a unit; se interface sobrar, manter guard e escalar, sem remover tabela ou mexer no CNI.
2. Desativar a ACL aplicável, remover associação e revogar peer(s) pertinente(s), impedindo recadastro; invalidar key de cadastro pendente. Ler de volta ACL, grupos e peers; se remoção não propagar, o guard/serviço continuam fechados. Validar novas conexões **e** stream/port-forward já aberto, marcar UTC início/fim e expiração; nenhuma promessa de tempo de propagação no Free.
3. Revogar autorização: `kubectl delete clusterrolebinding claude-netbird-regulus --ignore-not-found=true` pelo canal admin e impedir reconciliação/recriação. Verificar com lista/read-back e nova autorização negada (rede/revogação são controles distintos); não reabrir overlay para testar cert suspeito. Remover a CSR se desejado para higiene **não invalida X.509**; remover o binding também não, nem encerra streams por si só. Cert pode autenticar até NotAfter; outros vínculos/credenciais podem sobreviver. Em comprometimento admin preserve evidência e inicie resposta a incidente (credenciais derivadas, mudanças, sessões, exec/watch/streams); rotação de CA é decisão separada.
4. Descomissionamento só após corte + peer revogado: `regulus-netbird-guard remove` (idempotente, recusa unit ativa/em transição e interface presente). Remover arquivos **exatos** instalados (`/etc/systemd/system/netbird-regulus.service`, `/usr/local/libexec/{netbird-regulus-0.86.1,regulus-netbird-guard,regulus-netbird-render.py}`), `systemctl daemon-reload`, e apagar perfil/estado privado `/var/lib/netbird-regulus` após política de evidência, sem remover diretórios de outro serviço. Com `NB_STATE_DIR`/`NB_RUNTIME_DIR` da unit, os caminhos efetivos de estado do 0.86.1 são: em `/var/lib/netbird-regulus/` → `default.json` (chave WG/identidade), `state.json` (residual state), `active_profile.json`, `profiles.v1/`, `resolv.conf`, `service.json` e subdiretório por usuário; em `/run/netbird-regulus/` → `control.sock`, `setup-key` (efêmera) e `cli/` (XDG da CLI), apagados pelo systemd no stop (`RuntimeDirectory`, sem preserve). Como o precheck exigiu ausência de `/etc/netbird`, `/etc/wiretrustee`, `/var/lib/netbird` e `/run/netbird` na instalação, confirme que **continuam ausentes** após o stop; se algum existir, é vazamento de estado fora do isolamento: preserve como evidência, não apague às cegas e escale. Retirar material local do PC após contenção. Reverter PR/commit futuro para prevenir reaplicação. Anexar antes/depois redigido, teste de dupla execução e evidência de que Bastion/VCN/K3s preservaram o baseline. Zero nova VM, regra OCI, trial ou cobrança aprovada.

Referências: parecer `t_e4450018`, [NetBird CLI](https://docs.netbird.io/get-started/cli), [ACL](https://docs.netbird.io/manage/access-control/manage-network-access), [policies API](https://docs.netbird.io/api/resources/policies), [egress](https://docs.netbird.io/about-netbird/ports-and-firewalls), [release v0.86.1](https://github.com/netbirdio/netbird/releases/tag/v0.86.1), [Kubernetes CSR](https://kubernetes.io/docs/reference/access-authn-authz/certificate-signing-requests/), [kubeconfig](https://kubernetes.io/docs/reference/config-api/kubeconfig.v1/).
