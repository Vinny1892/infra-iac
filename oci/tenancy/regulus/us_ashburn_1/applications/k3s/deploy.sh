#!/usr/bin/env bash
# shellcheck disable=SC2086
# SSH_OPTS e comandos SSH compostos sao bundles deliberadamente divididos em
# palavras; transformar este script inteiro em arrays fica fora deste hardening.
set -euo pipefail

# Ferramentas instaladas no escopo do usuario (como o kubectl usado pelo
# pre-destroy) precisam estar disponiveis tambem em shells nao interativos.
export PATH="$HOME/.local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OCI_UNIT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"  # us_ashburn_1/

OPERATOR_SSH_KEY_REF="op://Personal/Pessoal/private key?ssh-format=openssh"
OPERATOR_SSH_PUBLIC_KEY_REF="op://Personal/Pessoal/public key"
# Chave dedicada da VM de administracao (mercurio). Separada da chave do
# operador de proposito: o mercurio executa comandos arbitrarios em containers,
# entao a credencial dele tem de ser revogavel sozinha, sem tocar na sua.
MERCURIO_SSH_KEY_REF="op://Lab-IAC/Mercurio SSH/private key"
MERCURIO_SSH_PUBLIC_KEY_REF="op://Lab-IAC/Mercurio SSH/public key"
# Por padrao o deploy continua usando a chave pessoal do operador. Agentes e
# automacoes sem acesso ao vault Personal passam --use-mercurio-key e usam o
# par dedicado do mercurio tanto para conectar quanto para configurar os hosts.
SSH_KEY_REF="$OPERATOR_SSH_KEY_REF"
SSH_PUBLIC_KEY_REF="$OPERATOR_SSH_PUBLIC_KEY_REF"
SSH_KEY=""
# Porta usada durante o bootstrap. A VM nasce com o sshd na 22; so no fim do
# deploy, com o cluster de pe, o harden_ssh_port move para HARDENED_SSH_PORT e
# atualiza esta variavel. Assim nenhuma etapa do deploy depende de uma porta que
# ainda nao foi comprovada alcancavel.
SSH_PORT="${REGULUS_SSH_PORT:-22}"

# Porta definitiva do SSH. Precisa bater com ssh_port da unit network/vcn e com
# local.ssh_port da unit applications/compute/vm (que libera o iptables).
HARDENED_SSH_PORT="${REGULUS_HARDENED_SSH_PORT:-62222}"
SSH_USER="ubuntu"
KUBECONFIG_PATH="${K3S_OCI_KUBECONFIG:-$HOME/.kube/k3s-oci.yaml}"
TEMP_SSH_KEY=""
TEMP_KUBECONFIG=""
KNOWN_HOSTS_FILE=""
REGULUS_SSH_HOST_KEY_SHA256="${REGULUS_SSH_HOST_KEY_SHA256:-}"
DANEBOLA_SSH_HOST_KEY_SHA256="${DANEBOLA_SSH_HOST_KEY_SHA256:-}"
SSH_OPTS=""

# O instalador e imutavel (tag da mesma versao do binario) e seu conteudo e
# autenticado antes de executar. Atualizar a versao exige atualizar o hash no
# mesmo commit; baixar get.k3s.io e executar no pipe nao e uma cadeia de supply
# chain aceitavel.
K3S_VERSION="v1.36.7+k3s1"
K3S_INSTALL_URL="https://raw.githubusercontent.com/k3s-io/k3s/v1.36.7+k3s1/install.sh"
K3S_INSTALL_SHA256="46177d4c99440b4c0311b67233823a8e8a2fc09693f6c89af1a7161e152fbfad"
# O sha do install.sh nao pina o binario: o instalador confere o k3s-arm64
# contra o sha256sum-arm64.txt da mesma release. Este e o hash do k3s-arm64
# conferido na release (parecer t_004d2f63) e exigido pelo upgrade-k3s/join.
K3S_BINARY_SHA256="07c1f431b6fb6a809092a530fe3050215592b6a853f1918b8273dcfc9406b21b"

# Versao anterior fixada, alvo do rollback-k3s. Mesmo esquema de pin: ao subir
# K3S_VERSION, a versao que sai vem para ca no mesmo commit.
K3S_PREV_VERSION="v1.36.4+k3s1"
K3S_PREV_INSTALL_URL="https://raw.githubusercontent.com/k3s-io/k3s/v1.36.4+k3s1/install.sh"
K3S_PREV_INSTALL_SHA256="46177d4c99440b4c0311b67233823a8e8a2fc09693f6c89af1a7161e152fbfad"
K3S_PREV_BINARY_SHA256="c920706346d5ad4e5cd3c7bf1bb09ce71ebe07fec829e513e40f1caf98aed8bb"

cleanup() {
  if [ -n "$TEMP_SSH_KEY" ] && [ -f "$TEMP_SSH_KEY" ]; then
    rm -f "$TEMP_SSH_KEY"
  fi
  if [ -n "$KNOWN_HOSTS_FILE" ] && [ -f "$KNOWN_HOSTS_FILE" ]; then
    rm -f "$KNOWN_HOSTS_FILE"
  fi
  if [ -n "$TEMP_KUBECONFIG" ] && [ -f "$TEMP_KUBECONFIG" ]; then
    rm -f "$TEMP_KUBECONFIG"
  fi
}

trap cleanup EXIT

preflight_check() {
  if ! op vault list &>/dev/null; then
    echo "ERROR: 1Password CLI nao esta autenticado."
    echo "  Exporte OP_SERVICE_ACCOUNT_TOKEN ou rode: eval \$(op signin)"
    exit 1
  fi
}

prepare_ssh_key() {
  TEMP_SSH_KEY=$(mktemp "${TMPDIR:-/tmp}/regulus-ssh-key.XXXXXX")
  op read --out-file "$TEMP_SSH_KEY" --file-mode 0600 --force "$SSH_KEY_REF" >/dev/null
  SSH_KEY="$TEMP_SSH_KEY"
  KNOWN_HOSTS_FILE=$(mktemp "${TMPDIR:-/tmp}/regulus-known-hosts.XXXXXX")
  chmod 600 "$KNOWN_HOSTS_FILE"
  SSH_OPTS="-o StrictHostKeyChecking=yes -o UserKnownHostsFile=$KNOWN_HOSTS_FILE -o LogLevel=ERROR -o ConnectTimeout=15"
}

# O ssh-keyscan sozinho e vulneravel a MITM. A chave coletada pela rede so entra
# no known_hosts se seu SHA256 bater com o fingerprint obtido previamente por um
# canal confiavel (console serial OCI ou sessao OCI Bastion vinculada ao OCID).
# Veja docs/OCI-SSH-HOST-KEYS.md. O fingerprint nao e segredo e deve ser passado
# no ambiente; o deploy para antes do primeiro SSH se ele estiver ausente.
prepare_known_host() {
  local vm_ip="$1" expected="$2" role="$3"
  local candidates line actual matched=false p

  if [[ ! "$expected" =~ ^SHA256:[A-Za-z0-9+/]+={0,2}$ ]]; then
    echo "ERROR: fingerprint SSH de $role ausente ou invalido."
    echo "  Defina ${role^^}_SSH_HOST_KEY_SHA256 conforme docs/OCI-SSH-HOST-KEYS.md."
    return 1
  fi

  candidates=$(mktemp "${TMPDIR:-/tmp}/ssh-host-key-candidates.XXXXXX")
  # Retry curto: logo apos o boot o sshd pode ainda nao responder. A validacao
  # do fingerprint abaixo continua sendo o que decide a confianca.
  local attempt
  for attempt in 1 2 3 4 5; do
    for p in 22 "$HARDENED_SSH_PORT"; do
      ssh-keyscan -T 10 -p "$p" -t ed25519 "$vm_ip" 2>/dev/null >> "$candidates" || true
    done
    [ -s "$candidates" ] && break
    echo "  ssh-keyscan em $role sem resposta (tentativa $attempt/5)..."
    sleep 10
  done

  while IFS= read -r line; do
    [ -n "$line" ] || continue
    actual=$(printf '%s\n' "$line" | ssh-keygen -lf - -E sha256 | awk '{print $2}')
    if [ "$actual" = "$expected" ]; then
      # Autoriza a MESMA chave validada nas duas portas. Isto permite que o
      # harden_ssh_port valide a porta nova sem fazer novo TOFU depois da troca.
      printf '%s %s %s\n' "$vm_ip" "$(awk '{print $2}' <<< "$line")" "$(awk '{print $3}' <<< "$line")" >> "$KNOWN_HOSTS_FILE"
      printf '[%s]:%s %s %s\n' "$vm_ip" "$HARDENED_SSH_PORT" "$(awk '{print $2}' <<< "$line")" "$(awk '{print $3}' <<< "$line")" >> "$KNOWN_HOSTS_FILE"
      matched=true
    fi
  done < "$candidates"
  rm -f "$candidates"

  if [ "$matched" != true ]; then
    echo "ERROR: host key de $role ($vm_ip) nao confere com o fingerprint confiavel."
    echo "  Conexao recusada; confirme replacement/console antes de atualizar o fingerprint."
    return 1
  fi
}

# Endereco pelo qual o script fala com a VM: SEMPRE o IP privado.
#
# A security list nao abre mais SSH (62222) nem a API do k3s (6443) para a
# internet — so para a VCN. Este script, portanto, roda de dentro da VCN, no
# mercurio. De fora, o operador abre uma sessao de port forwarding do OCI
# Bastion ate a 62222 do mercurio e roda o script de la: ele fala com duas VMs
# e duas portas, o que um tunel simples para um unico IP:porta nao cobre. Pelo
# IP publico, SSH e kubectl dariam timeout.
# O IP publico continua existindo para o trafego de aplicacao (80/443,
# TeamSpeak) e e lido direto do output onde e preciso (helms, dns).
get_vm_ip() {
  terragrunt output -raw instance_private_ip 2>/dev/null
}

# Descobre em qual porta o sshd desta VM atende.
#
# Uma VM recem-criada esta na 22; uma que ja passou pelo harden_ssh_port esta na
# porta alta. O destroy precisa falar com as duas, e fixar 22 fazia o uninstall
# do K3s falhar silenciosamente contra qualquer VM ja endurecida. Testa a porta
# alta primeiro porque e o estado normal de uma VM em producao.
# Ecoa a porta no stdout em vez de gravar em variavel global.
#
# Com uma VM so, uma global funcionava. Com duas, ela vira estado compartilhado
# errado: descobrir a porta da vm-regulus e depois usar esse valor para falar
# com a danebola acerta por acidente enquanto as duas estao iguais e erra em
# silencio no momento em que divergem — que e exatamente durante o harden.
detect_ssh_port() {
  local vm_ip="$1"
  local p
  for p in "$HARDENED_SSH_PORT" 22; do
    if ssh -i "$SSH_KEY" -p "$p" $SSH_OPTS -o ConnectTimeout=8 "$SSH_USER@$vm_ip" true 2>/dev/null; then
      echo "==> $vm_ip: sshd atende na porta $p." >&2
      echo "$p"
      return 0
    fi
  done
  echo "AVISO: $vm_ip: sshd nao respondeu em $HARDENED_SSH_PORT nem na 22; assumindo $SSH_PORT." >&2
  echo "$SSH_PORT"
}

# O .terragrunt-cache guarda a config de backend de quando foi gerado. Quando a
# copia local fica velha em relacao ao repositorio, o terraform recusa qualquer
# comando com "Backend configuration changed" e o -auto-approve nao tem como
# responder. Ja custou o destroy dos helm releases uma vez: o `|| true` engoliu
# a falha e o state seguiu com releases apontando para um cluster destruido.
# O state real vive no OCI Object Storage, entao reconfigurar apenas os
# metadados locais do backend e inofensivo.
tg_init() {
  terragrunt init -reconfigure --non-interactive >/dev/null
}

provision_vm() {
  echo "==> Provisionando VMs do cluster..."
  cd "$OCI_UNIT_DIR/network/vcn"
  tg_init
  terragrunt apply --auto-approve
  # IP reservado precisa existir antes da VM: seu endereco entra no user_data
  # (--tls-san) e e anexado a VNIC apos a criacao da instancia.
  cd "$OCI_UNIT_DIR/network/reserved_ip"
  tg_init
  terragrunt apply --auto-approve
  # As portas publicas da vm-regulus (80/443 so da Cloudflare, TeamSpeak,
  # honeypot) vivem num NSG anexado so a VNIC dela; a security list
  # da subnet libera apenas a VCN. Sem o NSG a VM nasce sem ingress publico.
  cd "$OCI_UNIT_DIR/network/nsg"
  tg_init
  terragrunt apply --auto-approve

  # vm-regulus: o user_data instala o k3s server sozinho.
  echo "==> Provisionando vm-regulus (control plane)..."
  cd "$OCI_UNIT_DIR/applications/compute/vm"
  tg_init
  terragrunt apply --auto-approve

  # danebola: o user_data NAO instala k3s. Ela sobe preparada (open-iscsi,
  # iptables) e o join acontece em join_agent, por SSH, porque o token do
  # server nao pode passar por user_data — ver o comentario na unit.
  echo "==> Provisionando danebola (node escravo)..."
  cd "$OCI_UNIT_DIR/applications/compute/danebola"
  tg_init
  terragrunt apply --auto-approve
}

# IP privado da danebola (pelo mesmo motivo de get_vm_ip). Separado de get_vm_ip porque as duas units tem
# diretorios distintos e o output e lido no diretorio da unit.
#
# Valida o formato em vez de apenas testar se veio vazio: quando a unit nao tem
# state, o terragrunt decora o erro no STDOUT, entao a substituicao de comando
# captura moldura ANSI em vez de string vazia. Visto no destroy de 04/09/2026,
# que anunciou "Desinstalando o k3s agent na danebola (╷" e gastou um ciclo de
# SSH contra um host inexistente. Mesmo defeito do stdout poluido do
# wait_for_k3s, com outra origem.
get_danebola_ip() {
  local ip
  ip=$( (cd "$OCI_UNIT_DIR/applications/compute/danebola" && terragrunt output -raw instance_private_ip 2>/dev/null) )
  if [[ "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
    echo "$ip"
  fi
}

# Instala o k3s agent na danebola e a junta ao cluster.
#
# O token vive em /var/lib/rancher/k3s/server/node-token no server e so existe
# depois de ele subir. Ele viaja server -> aqui -> danebola sempre por SSH:
# nunca entra em user_data (legivel em metadata de instancia) nem em state do
# Terraform.
#
# --node-label workload=minecraft prendia o Minecraft aqui. O Minecraft foi
# descomissionado em 29/12/2026 (t_2dd743dc) e nenhum workload seleciona mais
# o label; ele fica porque o k3s-node-upgrade.sh confere o ExecStart do agent e
# mudar a flag exige reinstalar o agent. Retirar e um card proprio.
join_agent() {
  local server_ip="$1" agent_ip="$2" version remote_script remote_script_b64

  # O agent usa a versao fixada e autenticada deste script. Antes de instalar,
  # recusa um server divergente para nao formar cluster com minor/patch mistos.
  version=$(ssh -i "$SSH_KEY" -p "$SSH_PORT" $SSH_OPTS "$SSH_USER@$server_ip" \
    "k3s --version | head -1 | awk '{print \$3}'")
  if [ "$version" != "$K3S_VERSION" ]; then
    echo "ERROR: server roda '${version:-desconhecida}', esperado '$K3S_VERSION'."
    exit 1
  fi
  echo "==> Server roda a versao fixada $K3S_VERSION."

  echo "==> Instalando k3s agent na danebola ($agent_ip)..."
  # O MTU nao vai como flag: K3s v1.36 nao oferece --flannel-mtu. O cloud-init
  # da unit danebola ja limitou enp0s6 a 1500 antes daqui, entao o Flannel deriva
  # MTU 1450 para o VXLAN e para os veths.
  # O script remoto chega codificado no argumento (nao e sensivel); o stdin fica
  # reservado ao token. O token nunca entra em argv/local variable desta maquina:
  # flui server -> stdin do agent -> arquivo 0600, removido pelo trap. No agent,
  # ele vai ao ambiente preservado do sudo, nao a linha de comando. O instalador
  # persiste o ambiente do servico em arquivo root-only para futuros restarts.
  remote_script=$(cat <<REMOTE_SCRIPT
set -euo pipefail
umask 077
token_file=\$(mktemp "\${TMPDIR:-/tmp}/k3s-token.XXXXXX")
installer=\$(mktemp "\${TMPDIR:-/tmp}/k3s-install.XXXXXX")
cleanup_join() { rm -f "\$token_file" "\$installer"; }
trap cleanup_join EXIT
chmod 600 "\$token_file"
cat > "\$token_file"
test -s "\$token_file"
curl -fsSL '$K3S_INSTALL_URL' -o "\$installer"
printf '%s  %s\n' '$K3S_INSTALL_SHA256' "\$installer" | sha256sum -c -
INSTALL_K3S_VERSION='$K3S_VERSION'
K3S_URL='https://$server_ip:6443'
K3S_TOKEN=\$(cat "\$token_file")
export INSTALL_K3S_VERSION K3S_URL K3S_TOKEN
sudo --preserve-env=INSTALL_K3S_VERSION,K3S_URL,K3S_TOKEN \
  sh "\$installer" agent --node-label workload=minecraft
sudo chmod 600 /etc/systemd/system/k3s-agent.service.env
printf '%s  %s\n' '$K3S_BINARY_SHA256' /usr/local/bin/k3s | sha256sum -c -
unset K3S_TOKEN
REMOTE_SCRIPT
)
  remote_script_b64=$(printf '%s' "$remote_script" | base64 -w0)
  ssh -i "$SSH_KEY" -p "$SSH_PORT" $SSH_OPTS "$SSH_USER@$server_ip" "sudo cat /var/lib/rancher/k3s/server/node-token" | ssh -i "$SSH_KEY" -p "$SSH_PORT" $SSH_OPTS "$SSH_USER@$agent_ip" "bash -c \"\$(printf '%s' '$remote_script_b64' | base64 --decode)\""

  echo "==> Aguardando a danebola aparecer Ready no cluster..."
  local i
  for i in $(seq 1 40); do
    if ssh -i "$SSH_KEY" -p "$SSH_PORT" $SSH_OPTS "$SSH_USER@$server_ip" \
         "sudo k3s kubectl get nodes --no-headers 2>/dev/null | grep -c ' Ready'" 2>/dev/null \
         | grep -q '^2$'; then
      echo "  cluster com 2 nodes Ready."
      return 0
    fi
    echo "  tentativa $i/40 — ainda nao ha 2 nodes Ready; aguardando 15s..."
    sleep 15
  done
  echo "ERROR: a danebola nao entrou no cluster."
  exit 1
}

configure_regulus_host() {
  local vm_ip="$1"
  local host_role="${2:-vm-regulus}"
  # Porta explicita, e nao a global $SSH_PORT, pelo mesmo motivo do
  # detect_ssh_port: no modo configure-hosts as duas VMs ja estao endurecidas e
  # cada uma pode estar numa porta diferente da outra. No modo deploy o
  # argumento e omitido e o default reproduz o comportamento antigo.
  local port="${3:-$SSH_PORT}"
  local script_b64 public_key_b64 mercurio_key_b64

  # O plugin "Compute Instance Run Command" nao e exposto nesta instancia
  # (a API responde "not present"), entao a configuracao vai por SSH — que ja
  # funciona porque o Terraform injeta ssh_authorized_keys na criacao da VM.
  script_b64=$(base64 -w0 "$SCRIPT_DIR/scripts/configure-regulus-host.sh")
  public_key_b64=$(op read "$SSH_PUBLIC_KEY_REF" | base64 -w0)

  # Falha alto se a chave do mercurio nao estiver no cofre, em vez de seguir
  # calado: um cluster sem ela e um cluster que o mercurio nao administra, e
  # descobrir isso depois custa mais do que abortar aqui.
  mercurio_key_b64=$(op read "$MERCURIO_SSH_PUBLIC_KEY_REF" | base64 -w0)
  if [ -z "${mercurio_key_b64:-}" ]; then
    echo "ERROR: nao consegui ler $MERCURIO_SSH_PUBLIC_KEY_REF do cofre."
    exit 1
  fi

  echo "==> Configurando chaves SSH, firewall e volume do Longhorn em $host_role..."
  ssh -i "$SSH_KEY" -p "$port" $SSH_OPTS "$SSH_USER@$vm_ip" \
    "printf '%s' '$script_b64' | base64 --decode | sudo HOST_ROLE='$host_role' REGULUS_SSH_PUBLIC_KEY_B64='$public_key_b64' MERCURIO_SSH_PUBLIC_KEY_B64='$mercurio_key_b64' bash"
  echo "Host $host_role configurado."
}

verify_host_baseline() {
  local vm_ip="$1" host_role="$2" port="$3"
  local kubeconfig_check="true"
  # O stat sozinho e falso verde: o K3s reaplica o modo da flag a cada start.
  # Reprova se o ExecStart pedir qualquer modo diferente de 600.
  local exec_mode_check="! systemctl show -p ExecStart k3s | grep -oE -- \"--write-kubeconfig-mode[ =][0-7]+\" | grep -qvE \"[ =]0?600\$\""

  if [ "$host_role" = "vm-regulus" ]; then
    kubeconfig_check="test \"\$(stat -c '%a' /etc/rancher/k3s/k3s.yaml)\" = 600 && $exec_mode_check"
  fi
  echo "==> Verificando baseline pos-boot em $host_role..."
  ssh -i "$SSH_KEY" -p "$port" $SSH_OPTS "$SSH_USER@$vm_ip" \
    "sudo sh -c '$kubeconfig_check' && systemctl is-enabled unattended-upgrades.service && systemctl is-enabled apt-daily.timer && systemctl is-enabled apt-daily-upgrade.timer && systemctl is-active unattended-upgrades.service && systemctl is-active apt-daily.timer && systemctl is-active apt-daily-upgrade.timer && test \"\$(systemctl show apt-daily-upgrade.timer -p Persistent --value)\" = no && test -f /etc/apt/apt.conf.d/52k3s-unattended-upgrades"
  if [ "$host_role" = "vm-regulus" ]; then
    echo "  kubeconfig: $(ssh -i "$SSH_KEY" -p "$port" $SSH_OPTS "$SSH_USER@$vm_ip" "sudo stat -c '%a' /etc/rancher/k3s/k3s.yaml")"
  fi
  echo "  unattended-upgrades: enabled"
}

# Reaplica o configure-regulus-host.sh nas duas VMs, sem tocar em mais nada.
#
# Existe porque autorizar ou revogar uma chave nao pode custar um ciclo de
# destroy/deploy. A chave do mercurio ficou de fora do authorized_keys por uma
# janela de 4 minutos: o deploy de 04/09/2026 configurou os hosts as 15:08 e o
# commit que instala a chave entrou as 15:12. O script estava certo — so nunca
# rodou com ele, porque configure_regulus_host so era alcancavel pelo modo
# `deploy`, que reprovisiona VM, reinstala helms e re-endurece o sshd.
#
# A porta e descoberta por VM: aqui as maquinas ja passaram pelo harden, entao
# assumir a 22 falaria com o Cowrie — que aceita a conexao e nao configura
# nada.
configure_hosts() {
  local vm_ip danebola_ip vm_port danebola_port

  vm_ip=$( (cd "$OCI_UNIT_DIR/applications/compute/vm" && get_vm_ip) )
  if [ -z "${vm_ip:-}" ]; then
    echo "ERROR: IP da vm-regulus indisponivel; a unit tem state?"
    exit 1
  fi

  danebola_ip=$(get_danebola_ip)
  if [ -z "${danebola_ip:-}" ]; then
    echo "ERROR: IP da danebola indisponivel; a unit tem state?"
    exit 1
  fi

  prepare_known_host "$vm_ip" "$REGULUS_SSH_HOST_KEY_SHA256" REGULUS
  prepare_known_host "$danebola_ip" "$DANEBOLA_SSH_HOST_KEY_SHA256" DANEBOLA
  vm_port=$(detect_ssh_port "$vm_ip")
  danebola_port=$(detect_ssh_port "$danebola_ip")
  configure_regulus_host "$vm_ip" "vm-regulus" "$vm_port"
  configure_regulus_host "$danebola_ip" "danebola" "$danebola_port"
  verify_host_baseline "$vm_ip" "vm-regulus" "$vm_port"
  verify_host_baseline "$danebola_ip" "danebola" "$danebola_port"
}

# Move o sshd da 22 para a porta alta, liberando a 22 para o honeypot.
#
# Roda no fim do deploy, e nao no cloud-init, por uma razao aprendida do jeito
# caro: dentro da VM nao da para saber se a porta nova ficou alcancavel de fora.
# Uma tentativa anterior conferia com `ss -lnt`, viu a porta escutando, seguiu
# adiante — e a VM ficou inacessivel nas duas portas, sem Run Command para
# resgatar. Aqui o teste e feito do lado de fora da VM, e ha para onde voltar se
# ele falhar. "De fora" e pela VCN, contra o IP privado: e o unico caminho que a
# security list abre para a porta alta, entao e o que precisa ser provado.
harden_ssh_port() {
  local vm_ip="$1"
  local port_now

  # Sonda ESTA VM em vez de consultar a global. A versao anterior lia $SSH_PORT
  # e, no fim, gravava $HARDENED_SSH_PORT nela — o que funcionava com uma VM e
  # quebrava calado com duas: apos endurecer a primeira, a global ja valia
  # 62222, a segunda chamada caia neste atalho e a VM ficava com sshd real na
  # 22 enquanto o script anunciava "nada a fazer".
  port_now=$(detect_ssh_port "$vm_ip")
  if [ "$port_now" = "$HARDENED_SSH_PORT" ]; then
    echo "==> $vm_ip ja atende na porta $HARDENED_SSH_PORT; nada a fazer."
    return 0
  fi

  local ssh_base="ssh -i $SSH_KEY -p $port_now $SSH_OPTS $SSH_USER@$vm_ip"

  # Antes de tocar no sshd, provar que a porta alta e alcancavel de fora — com
  # um listener descartavel, nao por inferencia.
  #
  # A versao anterior tentava deduzir isso da mensagem de erro do TCP: tratava
  # "connection refused" como caminho livre e "No route to host" como iptables
  # barrando. Errado. Nesta VM uma porta liberada e SEM listener responde
  # "No route to host", e o teste abortava um caminho que estava perfeito.
  # Mensagem de erro de porta fechada nao distingue "sem processo" de
  # "bloqueado"; so um processo aceitando conexao distingue.
  echo "==> Provando que a porta $HARDENED_SSH_PORT e alcancavel de fora..."
  $ssh_base "nohup setsid timeout 60 python3 -c \"import socket;s=socket.socket();s.setsockopt(1,2,1);s.bind(('0.0.0.0',$HARDENED_SSH_PORT));s.listen(1);c,_=s.accept();c.send(b'PROBE-OK');c.close()\" >/dev/null 2>&1 < /dev/null &" \
    || { echo "ERROR: nao foi possivel subir o listener de teste na VM."; return 1; }
  sleep 5

  local probe=""
  local i
  for i in $(seq 1 6); do
    probe=$(timeout 10 bash -c "exec 3<>/dev/tcp/$vm_ip/$HARDENED_SSH_PORT; head -c 8 <&3" 2>/dev/null || true)
    [ "$probe" = "PROBE-OK" ] && break
    sleep 3
  done

  if [ "$probe" != "PROBE-OK" ]; then
    echo "ERROR: a porta $HARDENED_SSH_PORT nao respondeu nem com um listener ativo."
    echo "  Algo no caminho barra a porta: security list, iptables da VM ou rota."
    echo "  O sshd continua na 22 e o cluster segue acessivel; corrija o caminho"
    echo "  de rede antes de tentar de novo."
    return 1
  fi
  echo "  porta $HARDENED_SSH_PORT alcancavel; seguindo com a troca."

  # Dead man's switch: agenda a reversao DENTRO da VM antes de mexer no sshd.
  #
  # A versao anterior revertia de fora, por SSH na 22 — a mesma porta que a
  # troca derruba no instante em que e aplicada. Quando precisou reverter,
  # encontrou "No route to host" e a VM ficou inacessivel. Um canal de
  # recuperacao que depende do que a mudanca quebra nao e canal de recuperacao.
  #
  # Agora a VM se conserta sozinha: se este script nao cancelar o timer em 3
  # minutos, os drop-ins somem e o sshd volta para a 22, sem depender de rede,
  # de SSH ou de o operador estar por perto.
  echo "==> Armando rollback automatico na VM (3 min)..."
  $ssh_base "sudo systemd-run --unit=ssh-rollback --on-active=180 \
    /bin/sh -c 'rm -f /etc/ssh/sshd_config.d/99-regulus.conf /etc/systemd/system/ssh.socket.d/override.conf; systemctl daemon-reload; systemctl restart ssh.socket 2>/dev/null || systemctl restart ssh'" \
    || { echo "ERROR: nao foi possivel armar o rollback; abortando com a 22 intacta."; return 1; }

  echo "==> Movendo o sshd para a porta $HARDENED_SSH_PORT..."
  # Drop-in em vez de editar sshd_config: o arquivo principal do Ubuntu abre com
  # Include /etc/ssh/sshd_config.d/*.conf e o cloud-image ja escreve ali.
  #
  # O override do ssh.socket e obrigatorio no Ubuntu 24.04: com socket
  # activation, a porta vem do ListenStream da unit e a diretiva Port do
  # sshd_config e ignorada sem aviso. O ListenStream= vazio zera a 22 herdada;
  # sem ele o systemd soma as duas portas.
  $ssh_base "sudo bash -s" <<REMOTE
set -euo pipefail
install -d -m 755 /etc/ssh/sshd_config.d
printf '%s\n' \
  "Port $HARDENED_SSH_PORT" \
  "PermitRootLogin no" \
  "PasswordAuthentication no" \
  "KbdInteractiveAuthentication no" \
  "PubkeyAuthentication yes" \
  > /etc/ssh/sshd_config.d/99-regulus.conf
sshd -t
if systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
  install -d -m 755 /etc/systemd/system/ssh.socket.d
  # As duas familias precisam ser declaradas EXPLICITAMENTE.
  #
  # "ListenStream=<porta>" sozinho parece dual-stack, mas nesta imagem produz
  # apenas "[::]:<porta>" — so IPv6. Toda conexao IPv4 morre e o sintoma externo
  # e "No route to host", indistinguivel de firewall. Pior: "ss -lnt | grep
  # ':<porta> '" casa com a linha do IPv6 e reporta sucesso, entao qualquer
  # verificacao local passa enquanto ninguem consegue conectar. Foram duas VMs
  # perdidas ate isto aparecer em "systemctl show ssh.socket -p Listen".
  printf '%s\n' "[Socket]" "ListenStream=" \
    "ListenStream=0.0.0.0:$HARDENED_SSH_PORT" \
    "ListenStream=[::]:$HARDENED_SSH_PORT" \
    > /etc/systemd/system/ssh.socket.d/override.conf
  systemctl daemon-reload
  systemctl restart ssh.socket
else
  systemctl restart ssh
fi
REMOTE

  echo "==> Validando o SSH na porta $HARDENED_SSH_PORT (de fora)..."
  local ok=false
  local i
  for i in $(seq 1 12); do
    if ssh -i "$SSH_KEY" -p "$HARDENED_SSH_PORT" $SSH_OPTS "$SSH_USER@$vm_ip" true 2>/dev/null; then
      ok=true
      break
    fi
    echo "  tentativa $i/12 — ainda sem resposta em $HARDENED_SSH_PORT; aguardando 5s..."
    sleep 5
  done

  if [ "$ok" = false ]; then
    # Nada a fazer aqui alem de sair: o timer armado na VM devolve o sshd para a
    # 22 sozinho. Tentar reverter de fora seria justamente o erro anterior.
    echo "AVISO: $HARDENED_SSH_PORT nao respondeu."
    echo "  O rollback automatico na VM devolve o sshd para a 22 em ate 3 min."
    echo "  Aguarde e tente 'ssh -p 22'; nao e preciso recriar a VM."
    echo "ERROR: a mudanca de porta falhou. O honeypot NAO deve subir."
    return 1
  fi

  # Só agora o timer pode ser desarmado: a porta nova esta comprovadamente
  # respondendo de fora, com o SSH real e nao com um listener de teste.
  echo "==> Porta validada; desarmando o rollback automatico..."
  ssh -i "$SSH_KEY" -p "$HARDENED_SSH_PORT" $SSH_OPTS "$SSH_USER@$vm_ip" \
    "sudo systemctl stop ssh-rollback.timer 2>/dev/null; sudo systemctl reset-failed ssh-rollback.timer 2>/dev/null; true" \
    || echo "  AVISO: nao foi possivel desarmar o timer; o sshd pode voltar para a 22 em ate 3 min."

  SSH_PORT="$HARDENED_SSH_PORT"
  echo "SSH na porta $HARDENED_SSH_PORT confirmado; a 22 esta livre para o honeypot."
}

# Troca de chaves pos-quantica obrigatoria no sshd e host key so ed25519.
#
# O OpenSSH 9.6 do Ubuntu 24.04 tem um unico KEX pos-quantico,
# sntrup761x25519-sha512@openssh.com (NTRU Prime + X25519). Ele ja e o
# preferido por padrao, mas o sshd ainda aceita curve25519/ECDH/DH se o cliente
# pedir — e trafego gravado hoje com KEX classico e o alvo de "coletar agora,
# decifrar depois". Aqui o sshd passa a aceitar SO o pos-quantico: cliente sem
# sntrup761 (OpenSSH < 8.5, Go x/crypto/ssh, varios apps de celular) fica de
# fora. mlkem768x25519-sha256 so existe a partir do OpenSSH 9.9; entra quando
# as VMs forem para o Ubuntu 26.04.
#
# A host key RSA sai: so ed25519 continua. Autenticacao de usuario nao muda
# (OpenSSH ainda nao tem assinatura pos-quantica).
#
# O drop-in chama 10-pqc.conf porque no sshd vale o PRIMEIRO valor lido, e os
# drop-ins entram em ordem lexica antes do sshd_config principal.
#
# Mesmo protocolo do harden_ssh_port: dead man's switch armado antes, validacao
# de fora (positiva E negativa), so entao o timer e desarmado.
harden_ssh_crypto() {
  local vm_ip="$1"
  local port
  port=$(detect_ssh_port "$vm_ip")
  local ssh_base="ssh -i $SSH_KEY -p $port $SSH_OPTS $SSH_USER@$vm_ip"
  local pq_kex="sntrup761x25519-sha512@openssh.com"

  echo "==> $vm_ip: armando rollback automatico do KEX (3 min)..."
  $ssh_base "sudo systemd-run --unit=ssh-pqc-rollback --on-active=180 \
    /bin/sh -c 'rm -f /etc/ssh/sshd_config.d/10-pqc.conf; systemctl restart ssh'" \
    || { echo "ERROR: nao foi possivel armar o rollback; nada foi alterado."; return 1; }

  echo "==> $vm_ip: exigindo KEX pos-quantico no sshd..."
  $ssh_base "sudo bash -s" <<REMOTE
set -euo pipefail
printf '%s\n' \
  "KexAlgorithms $pq_kex" \
  "HostKey /etc/ssh/ssh_host_ed25519_key" \
  "HostKeyAlgorithms ssh-ed25519,ssh-ed25519-cert-v01@openssh.com" \
  > /etc/ssh/sshd_config.d/10-pqc.conf
sshd -t
[ "\$(sshd -T | awk '/^kexalgorithms /{print \$2}')" = "$pq_kex" ]
systemctl restart ssh
REMOTE

  echo "==> $vm_ip: validando de fora (positivo e negativo)..."
  local ok=false i
  for i in $(seq 1 6); do
    if ssh -i "$SSH_KEY" -p "$port" $SSH_OPTS -o KexAlgorithms="$pq_kex" \
        "$SSH_USER@$vm_ip" true 2>/dev/null; then
      ok=true
      break
    fi
    sleep 5
  done
  if [ "$ok" = false ]; then
    echo "ERROR: $vm_ip nao aceitou SSH com $pq_kex. O rollback na VM desfaz em ate 3 min."
    return 1
  fi
  # O negativo prova que a mudanca vale: KEX classico tem de ser recusado.
  # Captura a saida antes de avaliar (sem pipe com grep -q sob pipefail).
  #
  # O LogLevel=INFO vem ANTES do $SSH_OPTS de proposito: o SSH_OPTS traz
  # LogLevel=ERROR, que engole o "no matching key exchange method", e no ssh
  # vale o primeiro -o lido. Sem isso o negativo sempre reprova — inclusive com
  # o sshd corretamente endurecido, que foi como a primeira execucao falhou.
  local neg
  neg=$(ssh -o LogLevel=INFO -i "$SSH_KEY" -p "$port" $SSH_OPTS -o KexAlgorithms=curve25519-sha256 \
        "$SSH_USER@$vm_ip" true 2>&1 || true)
  case "$neg" in
    *"no matching key exchange method"*) ;;
    *)
      echo "ERROR: $vm_ip ainda aceita KEX classico. O rollback na VM desfaz em ate 3 min."
      return 1
      ;;
  esac

  $ssh_base "sudo systemctl stop ssh-pqc-rollback.timer 2>/dev/null; sudo systemctl reset-failed ssh-pqc-rollback.timer 2>/dev/null; true" \
    || echo "  AVISO: nao foi possivel desarmar o timer; o KEX volta ao padrao em ate 3 min."
  echo "OK: $vm_ip so aceita $pq_kex, host key ed25519."
}

harden_ssh_crypto_hosts() {
  local vm_ip danebola_ip
  vm_ip=$( (cd "$OCI_UNIT_DIR/applications/compute/vm" && get_vm_ip) )
  danebola_ip=$(get_danebola_ip)
  if [ -z "${vm_ip:-}" ] || [ -z "${danebola_ip:-}" ]; then
    echo "ERROR: IP da vm-regulus ou da danebola indisponivel; as units tem state?"
    exit 1
  fi
  prepare_known_host "$vm_ip" "$REGULUS_SSH_HOST_KEY_SHA256" REGULUS
  prepare_known_host "$danebola_ip" "$DANEBOLA_SSH_HOST_KEY_SHA256" DANEBOLA
  # Uma VM por vez: se a primeira falhar, a segunda nem e tocada.
  harden_ssh_crypto "$vm_ip"
  harden_ssh_crypto "$danebola_ip"
}

# Overlay do flannel em wireguard com PSK (ver scripts/configure-flannel-wireguard.sh).
#
# Ordem: server primeiro, API de pe, depois o agent. Entre os dois restarts o
# trafego pod a pod entre nodes fica cortado (~1 min); SSH e API nao dependem do
# overlay, entao o acesso administrativo nunca cai. Se a verificacao falhar, as
# duas VMs voltam para vxlan sozinhas.
FLANNEL_WG_PSK_REF="op://Lab-IAC/K3s Flannel WireGuard PSK/credential"

flannel_node_step() {
  local ip="$1" mode="$2" script_b64 port
  script_b64=$(base64 -w0 "$SCRIPT_DIR/scripts/configure-flannel-wireguard.sh")
  # A porta e descoberta ANTES da pipe do PSK: o detect_ssh_port abre SSH
  # proprio, e dentro de $(...) na pipe ele herdava o stdin e comia o PSK —
  # o script remoto recebia vazio. Foi como a primeira execucao abortou.
  port=$(detect_ssh_port "$ip" </dev/null)
  if [ "$mode" = rollback ]; then
    ssh -n -i "$SSH_KEY" -p "$port" $SSH_OPTS "$SSH_USER@$ip" \
      "printf '%s' '$script_b64' | base64 --decode > /tmp/flannel-wg.sh && sudo bash /tmp/flannel-wg.sh rollback; rm -f /tmp/flannel-wg.sh"
  else
    # PSK por stdin: nao aparece em argumento nem aqui nem no host.
    op read "$FLANNEL_WG_PSK_REF" | ssh -i "$SSH_KEY" -p "$port" $SSH_OPTS "$SSH_USER@$ip" \
      "printf '%s' '$script_b64' | base64 --decode > /tmp/flannel-wg.sh && sudo bash /tmp/flannel-wg.sh $mode; rc=\$?; rm -f /tmp/flannel-wg.sh; exit \$rc"
  fi
}

verify_flannel_wireguard() {
  local vm_ip="$1" danebola_ip="$2"
  local kc="sudo k3s kubectl"
  local s_vm s_db i out cidr_vm cidr_db
  s_vm="ssh -i $SSH_KEY -p $(detect_ssh_port "$vm_ip") $SSH_OPTS $SSH_USER@$vm_ip"
  s_db="ssh -i $SSH_KEY -p $(detect_ssh_port "$danebola_ip") $SSH_OPTS $SSH_USER@$danebola_ip"

  # 1. Os dois nodes Ready e anunciando backend wireguard.
  for i in $(seq 1 30); do
    out=$($s_vm "$kc get nodes -o jsonpath='{range .items[*]}{.metadata.annotations.flannel\.alpha\.coreos\.com/backend-type}:{.status.conditions[?(@.type==\"Ready\")].status} {end}'" 2>/dev/null || true)
    [ "$out" = "wireguard:True wireguard:True " ] && break
    sleep 10
  done
  if [ "$out" != "wireguard:True wireguard:True " ]; then
    echo "ERROR: nodes nao convergiram para wireguard/Ready: '$out'"
    return 1
  fi

  # 2. Ping DF pelo overlay nos dois sentidos, com o maior payload que cabe no
  #    MTU do wireguard (1420 - 28 de IP/ICMP). Gateway da subnet de pods = .1.
  cidr_vm=$($s_vm "$kc get node vm-regulus-vnic -o jsonpath='{.spec.podCIDR}'")
  cidr_db=$($s_vm "$kc get node danebola-vnic -o jsonpath='{.spec.podCIDR}'")
  local gw_vm="${cidr_vm%.0/24}.1" gw_db="${cidr_db%.0/24}.1"
  for i in $(seq 1 12); do
    if $s_vm "ping -c2 -W2 -M do -s 1392 $gw_db >/dev/null" && \
       $s_db "ping -c2 -W2 -M do -s 1392 $gw_vm >/dev/null"; then
      break
    fi
    [ "$i" = 12 ] && { echo "ERROR: overlay nao passa trafego entre os nodes."; return 1; }
    sleep 5
  done

  # 3. O tunel usa o PSK (nenhum peer com '(none)') e fez handshake.
  local h
  for h in "$s_vm" "$s_db"; do
    out=$($h "sudo wg show flannel-wg preshared-keys; echo ---; sudo wg show flannel-wg latest-handshakes; echo ---; ip -o link show flannel.1 2>/dev/null | wc -l")
    case "$out" in
      *"(none)"*) echo "ERROR: peer sem PSK."; return 1 ;;
    esac
    if ! printf '%s\n' "$out" | awk '/---/{s++;next} s==1 && $2>0{ok=1} END{exit !ok}'; then
      echo "ERROR: sem handshake no flannel-wg."; return 1
    fi
    if [ "$(printf '%s\n' "$out" | tail -1)" != 0 ]; then
      echo "ERROR: flannel.1 (vxlan) ainda existe."; return 1
    fi
  done
  echo "OK: overlay em wireguard com PSK nos dois nodes; ping DF 1392 nos dois sentidos."
}

configure_flannel_wireguard() {
  local vm_ip danebola_ip psk_len
  vm_ip=$( (cd "$OCI_UNIT_DIR/applications/compute/vm" && get_vm_ip) )
  danebola_ip=$(get_danebola_ip)
  if [ -z "${vm_ip:-}" ] || [ -z "${danebola_ip:-}" ]; then
    echo "ERROR: IP da vm-regulus ou da danebola indisponivel; as units tem state?"
    exit 1
  fi
  prepare_known_host "$vm_ip" "$REGULUS_SSH_HOST_KEY_SHA256" REGULUS
  prepare_known_host "$danebola_ip" "$DANEBOLA_SSH_HOST_KEY_SHA256" DANEBOLA
  # Preflight antes de qualquer mudanca: o PSK precisa estar legivel.
  psk_len=$(op read "$FLANNEL_WG_PSK_REF" | base64 -d 2>/dev/null | wc -c)
  if [ "$psk_len" != 32 ]; then
    echo "ERROR: nao consegui ler um PSK valido em $FLANNEL_WG_PSK_REF."
    exit 1
  fi

  echo "==> vm-regulus: flannel -> wireguard..."
  if ! flannel_node_step "$vm_ip" server; then
    echo "ERROR: falhou na vm-regulus; revertendo."
    flannel_node_step "$vm_ip" rollback || true
    return 1
  fi
  local i
  for i in $(seq 1 30); do
    ssh -i "$SSH_KEY" -p "$(detect_ssh_port "$vm_ip")" $SSH_OPTS "$SSH_USER@$vm_ip" \
      "sudo k3s kubectl get --raw /readyz >/dev/null 2>&1" && break
    sleep 5
  done
  echo "==> danebola: flannel -> wireguard..."
  if ! flannel_node_step "$danebola_ip" agent; then
    echo "ERROR: falhou na danebola; revertendo as duas."
    flannel_node_step "$danebola_ip" rollback || true
    flannel_node_step "$vm_ip" rollback || true
    return 1
  fi

  if ! verify_flannel_wireguard "$vm_ip" "$danebola_ip"; then
    echo "==> Verificacao falhou; voltando as duas VMs para vxlan..."
    flannel_node_step "$danebola_ip" rollback || true
    flannel_node_step "$vm_ip" rollback || true
    return 1
  fi
}

wait_for_k3s() {
  local vm_ip
  vm_ip=$(cd "$OCI_UNIT_DIR/applications/compute/vm" && get_vm_ip)
  local SSH="ssh -i $SSH_KEY -p $SSH_PORT $SSH_OPTS $SSH_USER@$vm_ip"

  echo "==> VM IP: $vm_ip — aguardando K3s ficar Ready (cloud-init)..." >&2
  local retries=60
  for i in $(seq 1 $retries); do
    if $SSH "sudo k3s kubectl get nodes 2>/dev/null | grep -q ' Ready'" 2>/dev/null; then
      echo "K3s pronto." >&2
      echo "$vm_ip"
      return 0
    fi
    echo "  Tentativa $i/$retries — aguardando 15s..." >&2
    sleep 15
  done
  echo "ERROR: K3s nao ficou Ready." >&2
  exit 1
}

fetch_kubeconfig() {
  local vm_ip="$1"
  echo "==> Buscando kubeconfig da VM..."
  mkdir -p "$(dirname "$KUBECONFIG_PATH")"
  TEMP_KUBECONFIG=$(mktemp "${TMPDIR:-/tmp}/k3s-oci-raw.XXXXXX")
  chmod 600 "$TEMP_KUBECONFIG"

  local retries=20
  local success=false
  for i in $(seq 1 $retries); do
    if ssh -i "$SSH_KEY" -p "$SSH_PORT" $SSH_OPTS "$SSH_USER@$vm_ip" "sudo cat /etc/rancher/k3s/k3s.yaml" > "$TEMP_KUBECONFIG" 2>/dev/null; then
      success=true
      break
    fi
    echo "  Tentativa $i/$retries - aguardando SSH e K3s ficarem disponíveis..."
    sleep 15
  done

  if [ "$success" = false ]; then
    echo "ERROR: Não foi possível conectar via SSH após $retries tentativas"
    exit 1
  fi

  sed "s/127.0.0.1/$vm_ip/g" "$TEMP_KUBECONFIG" > "$KUBECONFIG_PATH"
  chmod 600 "$KUBECONFIG_PATH"
  rm -f "$TEMP_KUBECONFIG"
  TEMP_KUBECONFIG=""
  echo "Kubeconfig salvo em $KUBECONFIG_PATH"
}

# Limpa Helm releases pendentes. O lock de state (nativo do backend `oci`, um
# objeto `<key>.lock` no bucket) nunca e removido automaticamente: o apply e o
# destroy esperam ate 2 min com -lock-timeout e, se o lock persistir, falham.
# force-unlock exige diagnostico e motivo registrado.
cleanup_helms_state() {
  echo "==> Limpando helm releases pendentes..."
  cd "$SCRIPT_DIR/helms"
  tg_init

  # Clean up pending-install/pending-upgrade helm releases
  for ns in metallb-system cert-manager longhorn-system argocd; do
    kubectl --kubeconfig "$KUBECONFIG_PATH" -n "$ns" get secret -l owner=helm -o jsonpath='{range .items[?(@.metadata.labels.status!="deployed")]}{.metadata.name}{"\n"}{end}' 2>/dev/null | while read -r secret; do
      if [ -n "$secret" ]; then
        echo "  Removendo helm secret pendente: $ns/$secret"
        kubectl --kubeconfig "$KUBECONFIG_PATH" -n "$ns" delete secret "$secret" 2>/dev/null || true
      fi
    done
  done
}

deploy_helms() {
  echo "==> Deploy helm releases (cert-manager, longhorn, argocd)..."
  cleanup_helms_state
  cd "$SCRIPT_DIR/helms"
  K3S_OCI_KUBECONFIG="$KUBECONFIG_PATH" terragrunt apply --auto-approve -lock-timeout=2m
}

bootstrap_backup_secrets() {
  echo "==> Configurando credenciais minimas do Longhorn no Kubernetes..."
  bash "$SCRIPT_DIR/bootstrap-longhorn-backup.sh"
}

deploy_root_app() {
  # O root app precisa do repo-server de pe para gerar manifests. Aplicado antes
  # disso, o ArgoCD grava um ComparisonError ("connection refused" na 8081) e a
  # Application fica em Unknown ate alguem forcar um refresh na mao.
  echo "==> Aguardando ArgoCD ficar pronto..."
  kubectl --kubeconfig "$KUBECONFIG_PATH" -n argocd wait --for=condition=Available \
    deploy/argocd-repo-server deploy/argocd-server --timeout=300s || true

  echo "==> Aplicando ArgoCD root app-of-apps..."
  kubectl --kubeconfig "$KUBECONFIG_PATH" apply -f "$SCRIPT_DIR/argocd/root-app.yaml"

  prune_orphan_storageclasses
}

# StorageClasses que o deploy.sh criava de forma imperativa (fora do ArgoCD) e
# cujo consumidor saiu do cluster. Ninguem mais as recria, e o ArgoCD nao poda
# o que nunca gerenciou — sem este passo elas sobrevivem para sempre.
#
#   minecraft-data: criada pelo antigo restore_minecraft_data, com `fromBackup`
#   apontando para o backup AWS legado. O Minecraft foi descomissionado em
#   29/12/2026 (t_2dd743dc). Parametros de StorageClass sao imutaveis: se o
#   rollback M7 a encontrasse, restauraria o mundo errado.
#
# Idempotente: ausente => nada a fazer. Com qualquer PV/PVC usando a classe, nao
# apaga (so avisa): apagar a SC nao mexe em volume, mas um consumidor vivo
# significa que a premissa "orfa" caiu e alguem precisa olhar.
ORPHAN_STORAGECLASSES=(minecraft-data)

prune_orphan_storageclasses() {
  local kc=(kubectl --kubeconfig "$KUBECONFIG_PATH")
  local sc pv_classes pvc_classes consumers
  for sc in "${ORPHAN_STORAGECLASSES[@]}"; do
    if ! "${kc[@]}" get storageclass "$sc" >/dev/null 2>&1; then
      continue
    fi
    # Falha fechada: sem conseguir listar PV/PVC nao ha como provar que a classe
    # esta orfa, entao nao apaga.
    if ! pv_classes=$("${kc[@]}" get pv \
           -o jsonpath='{range .items[*]}{.spec.storageClassName}{"\n"}{end}') \
       || ! pvc_classes=$("${kc[@]}" get pvc -A \
           -o jsonpath='{range .items[*]}{.spec.storageClassName}{"\n"}{end}'); then
      echo "AVISO: nao consegui listar PV/PVC; StorageClass $sc nao removida."
      continue
    fi
    consumers=$(printf '%s\n%s\n' "$pv_classes" "$pvc_classes" | grep -cxF -- "$sc" || true)
    if [ "${consumers:-0}" -gt 0 ]; then
      echo "AVISO: StorageClass $sc ainda tem $consumers PV/PVC; nao removida."
      continue
    fi
    echo "==> Removendo StorageClass orfa $sc (sem PV/PVC)..."
    "${kc[@]}" delete storageclass "$sc" --ignore-not-found
  done
}

verify() {
  # Antes esta funcao apenas imprimia estado e sempre "passava" — o deploy podia
  # terminar com exit 0 sobre um cluster quebrado. Agora ela afirma.
  local kc=(kubectl --kubeconfig "$KUBECONFIG_PATH")
  local falhas=0

  echo "==> Verificando cluster..."
  echo "--- Nodes ---"
  "${kc[@]}" get nodes
  echo "--- Storage classes ---"
  "${kc[@]}" get sc
  echo "--- ArgoCD apps ---"
  "${kc[@]}" get applications -n argocd 2>/dev/null || echo "(ArgoCD ainda nao sincronizou)"
  echo "--- Pods ---"
  "${kc[@]}" get pods -A

  echo "--- Verificacoes ---"

  # Nao usar `kubectl | grep -q` sob pipefail: quando grep encontra a primeira
  # linha ele fecha o pipe, kubectl recebe SIGPIPE e a pipeline vira falha mesmo
  # com nodes Ready. Capture a saida inteira antes de avaliar.
  local ready_conditions
  ready_conditions=$("${kc[@]}" get nodes \
    -o jsonpath='{range .items[*]}{range .status.conditions[?(@.type=="Ready")]}{.status}{"\n"}{end}{end}')
  if [[ "$ready_conditions" == *"True"* ]]; then
    echo "OK: node Ready."
  else
    echo "FALHA: nenhum node Ready."
    falhas=$((falhas + 1))
  fi

  # O IPAddressPool e o unico motivo de um Service LoadBalancer ganhar
  # EXTERNAL-IP neste cluster. Sem ele o Traefik nao publica IP no status do
  # Ingress e o external-dns para de atualizar o DNS — o cluster fica
  # inalcancavel por nome sem nada obvio quebrar.
  if "${kc[@]}" -n metallb-system get ipaddresspool default-pool >/dev/null 2>&1; then
    echo "OK: IPAddressPool do MetalLB presente."
  else
    echo "FALHA: IPAddressPool do MetalLB ausente."
    falhas=$((falhas + 1))
  fi

  # Prova de ponta a ponta de que o MetalLB esta entregando: so passa quando o
  # Service do Traefik realmente recebe o endereco.
  local ip=""
  for i in $(seq 1 60); do
    ip=$("${kc[@]}" -n traefik get svc traefik \
      -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
    if [ -n "$ip" ]; then
      break
    fi
    echo "  aguardando EXTERNAL-IP no Service do Traefik ($i/60)..."
    sleep 10
  done
  if [ -n "$ip" ]; then
    echo "OK: Traefik com EXTERNAL-IP $ip."
  else
    echo "FALHA: Service do Traefik sem EXTERNAL-IP apos 10 min."
    "${kc[@]}" -n traefik get svc traefik 2>/dev/null || true
    falhas=$((falhas + 1))
  fi

  if [ "$falhas" -gt 0 ]; then
    echo "ERROR: verificacao encontrou $falhas problema(s); o cluster NAO esta funcional."
    exit 1
  fi
  echo "Cluster verificado."
}

destroy() {
  # O pre-destroy usa kubectl local. Atualizar o kubeconfig aqui evita depender
  # de um arquivo deixado por deploy anterior — ele pode nao existir em uma
  # maquina de administracao nova ou apontar para IP antigo apos replacement.
  local cleanup_vm_ip cleanup_vm_port cluster_cleanup=true
  cleanup_vm_ip=$(cd "$OCI_UNIT_DIR/applications/compute/vm" && get_vm_ip) || true
  if [ -n "${cleanup_vm_ip:-}" ]; then
    prepare_known_host "$cleanup_vm_ip" "$REGULUS_SSH_HOST_KEY_SHA256" REGULUS
    cleanup_vm_port=$(detect_ssh_port "$cleanup_vm_ip")
    SSH_PORT="$cleanup_vm_port"
    if ssh -i "$SSH_KEY" -p "$SSH_PORT" $SSH_OPTS "$SSH_USER@$cleanup_vm_ip" \
         "sudo test -r /etc/rancher/k3s/k3s.yaml"; then
      fetch_kubeconfig "$cleanup_vm_ip"
    elif [ "${DESTROY_RESUME_WITHOUT_K3S:-}" = 1 ]; then
      # Retomada explicita: a tentativa anterior ja concluiu pre-destroy, Helm e
      # uninstall, mas falhou no provider OCI ao destruir compute. Sem K3s nao
      # ha API para repetir/validar cleanup, entao o operador declara que ele
      # ja rodou. (Ate 29/12/2026 esta retomada era a MINECRAFT_VERIFIED_BACKUP,
      # que tambem provava o backup final do mundo; saiu com o Minecraft.)
      cluster_cleanup=false
      echo "==> K3s ja ausente; retomando destroy (DESTROY_RESUME_WITHOUT_K3S=1)."
    else
      echo "ERROR: K3s ausente na vm-regulus; destroy cancelado. Se uma tentativa"
      echo "  anterior ja fez o cleanup do cluster, retome com DESTROY_RESUME_WITHOUT_K3S=1."
      exit 1
    fi
  elif [ ! -f "$KUBECONFIG_PATH" ]; then
    echo "ERROR: VM indisponivel e kubeconfig local inexistente; cleanup inseguro."
    exit 1
  fi

  if [ "$cluster_cleanup" = true ]; then
    echo "==> Pre-destroy cleanup..."
    bash "$SCRIPT_DIR/pre-destroy.sh"

    echo "==> Destruindo helm releases..."
    cd "$SCRIPT_DIR/helms"
    tg_init
    if ! K3S_OCI_KUBECONFIG="$KUBECONFIG_PATH" terragrunt destroy --auto-approve -lock-timeout=2m; then
      echo "AVISO: destroy dos helm releases falhou. Coletando diagnostico..."
      local kc=(kubectl --kubeconfig "$KUBECONFIG_PATH" -n longhorn-system)
      "${kc[@]}" get jobs 2>/dev/null || true
      "${kc[@]}" logs job/longhorn-uninstall --tail=40 2>/dev/null \
        || echo "  (sem job longhorn-uninstall — a falha veio de outro release)"
      "${kc[@]}" get volumes.longhorn.io 2>/dev/null || true
    fi
  fi

  # Uninstall do K3s so agora: antes do destroy acima o cluster precisa estar
  # vivo, senao os helm releases ficam orfaos no state.
  #
  # A danebola primeiro, e de proposito: ela roda o agent, que depende do
  # server. Desinstalar o server antes deixaria o agent falando com um endereco
  # morto e o k3s-agent-uninstall.sh esperando timeout sem necessidade.
  local danebola_ip danebola_port
  danebola_ip=$(get_danebola_ip) || true
  if [ -n "${danebola_ip:-}" ]; then
    prepare_known_host "$danebola_ip" "$DANEBOLA_SSH_HOST_KEY_SHA256" DANEBOLA
    danebola_port=$(detect_ssh_port "$danebola_ip")
    echo "==> Desinstalando o k3s agent na danebola ($danebola_ip)..."
    timeout 300 ssh -i "$SSH_KEY" -p "$danebola_port" $SSH_OPTS \
      "$SSH_USER@$danebola_ip" "sudo /usr/local/bin/k3s-agent-uninstall.sh" 2>/dev/null \
      || echo "  agent nao instalado, ja removido, ou uninstall expirou (a VM sera destruida a seguir)."
  else
    echo "==> Pulando uninstall do agent (IP da danebola indisponivel)."
  fi

  local vm_ip vm_port
  vm_ip=$(cd "$OCI_UNIT_DIR/applications/compute/vm" && get_vm_ip) || true
  if [ -n "${vm_ip:-}" ]; then
    vm_port=$(detect_ssh_port "$vm_ip")
    SSH_PORT="$vm_port"
    echo "==> Desinstalando K3s na VM ($vm_ip)..."
    # timeout: o k3s-uninstall.sh desmonta os mounts CSI do Longhorn com
    # `umount -f`. Se o longhorn-manager ja morreu, esse umount fica em estado D
    # — sono ininterrompivel, imune ate a SIGKILL — e o script nunca retorna.
    # Sem o timeout o `|| echo` abaixo jamais dispara e o destroy trava para
    # sempre a um passo de destruir a VM (visto na pratica: 28 min parado).
    # O uninstall e best-effort de qualquer forma: quem remove o cluster de fato
    # e o destroy da instancia, logo abaixo.
    timeout 300 ssh -i "$SSH_KEY" -p "$SSH_PORT" $SSH_OPTS \
      "$SSH_USER@$vm_ip" "sudo /usr/local/bin/k3s-uninstall.sh" 2>/dev/null \
      || echo "K3s nao instalado, ja removido, ou uninstall expirou (a VM sera destruida a seguir)."
  else
    echo "==> Pulando uninstall do K3s (IP da VM indisponivel)."
  fi

  # A danebola primeiro: ela nao tem dependencia que a prenda, e destrui-la
  # antes libera a franquia de A1 caso o destroy da vm-regulus precise de nova
  # tentativa.
  echo "==> Destruindo danebola..."
  cd "$OCI_UNIT_DIR/applications/compute/danebola"
  tg_init
  terragrunt destroy --auto-approve

  echo "==> Destruindo vm-regulus..."
  cd "$OCI_UNIT_DIR/applications/compute/vm"
  tg_init
  terragrunt destroy --auto-approve
}

# ---------------------------------------------------------------------------
# Upgrade/rollback do K3s, um node por chamada (upgrade-k3s / rollback-k3s).
#
# Metodo fechado no plano t_48869332: o pin vive aqui, o rollout roda so por
# este script (nada de system-upgrade-controller nem SSH manual). Containers
# sobrevivem ao restart do k3s (KillMode=process, Delegate=yes), entao basta
# cordon, sem drain. O passo root no host e o scripts/k3s-node-upgrade.sh.
# ---------------------------------------------------------------------------

# Volumes Longhorn anexados que precisam estar healthy (7/7 no plano). Os
# detached ficam com robustness "unknown" e nao contam. Se um volume novo
# entrar no cluster, ajuste aqui ou exporte LONGHORN_EXPECTED_HEALTHY.
LONGHORN_EXPECTED_HEALTHY="${LONGHORN_EXPECTED_HEALTHY:-7}"
ALERTMANAGER_ALERTS_PATH="/api/v1/namespaces/monitoring/services/vmalertmanager-vmks:9093/proxy/api/v2/alerts?active=true&silenced=false&inhibited=false"
# Espera maxima da pos-checagem (Longhorn reconstruindo replicas etc.).
UPGRADE_POST_TIMEOUT_S="${UPGRADE_POST_TIMEOUT_S:-1800}"
UPGRADE_POLL_S="${UPGRADE_POLL_S:-30}"
UPGRADE_LOCK_FILE="${UPGRADE_LOCK_FILE:-${TMPDIR:-/tmp}/k3s-upgrade.lock}"
K3S_UPGRADE_BACKUP_ROOT="/var/lib/rancher/k3s/upgrade-backup"

kc() {
  kubectl --kubeconfig "$KUBECONFIG_PATH" "$@"
}

k3s_node_name() {
  case "$1" in
    regulus) echo vm-regulus-vnic ;;
    danebola) echo danebola-vnic ;;
    *) return 1 ;;
  esac
}

k3s_node_role() {
  case "$1" in
    regulus) echo server ;;
    danebola) echo agent ;;
    *) return 1 ;;
  esac
}

# Janela proibida 03:15-05:00Z: backup do Longhorn as 04:00Z e patching
# (apt-daily-upgrade) as 03:30Z numa VM e 04:30Z na outra. Reiniciar o k3s no
# meio de um backup ou de um patch e somar dois eventos que derrubam volume.
# Recebe HHMM em UTC.
in_upgrade_blackout() {
  local t=$((10#$1))
  [ "$t" -ge 315 ] && [ "$t" -lt 500 ]
}

gate_window() {
  local now
  now=$(date -u +%H%M)
  if in_upgrade_blackout "$now"; then
    echo "FALHA: ${now:0:2}:${now:2:2}Z esta dentro da janela proibida 03:15-05:00Z (backup 04:00Z, patching 03:30/04:30Z)."
    return 1
  fi
  echo "OK: ${now:0:2}:${now:2:2}Z fora da janela 03:15-05:00Z."
}

gate_nodes() {
  local out total ready
  out=$(kc get nodes -o json 2>/dev/null) || { echo "FALHA: API do k3s nao respondeu a 'get nodes'."; return 1; }
  total=$(jq '.items | length' <<< "$out")
  ready=$(jq '[.items[] | select(any(.status.conditions[]; .type == "Ready" and .status == "True"))] | length' <<< "$out")
  if [ "$total" != 2 ] || [ "$ready" != 2 ]; then
    echo "FALHA: nodes Ready $ready/$total (esperado 2/2)."
    return 1
  fi
  echo "OK: nodes Ready 2/2."
}

gate_longhorn() {
  local vols engines healthy bad rebuilding
  vols=$(kc -n longhorn-system get volumes.longhorn.io -o json 2>/dev/null) || { echo "FALHA: nao consegui listar volumes do Longhorn."; return 1; }
  engines=$(kc -n longhorn-system get engines.longhorn.io -o json 2>/dev/null) || { echo "FALHA: nao consegui listar engines do Longhorn."; return 1; }
  healthy=$(jq '[.items[] | select(.status.state == "attached" and .status.robustness == "healthy")] | length' <<< "$vols")
  bad=$(jq -r '[.items[] | select(.status.state == "attached" and .status.robustness != "healthy") | "\(.metadata.name)=\(.status.robustness)"] | join(" ")' <<< "$vols")
  # Rebuild em curso: replica em modo WO ou rebuildStatus com isRebuilding.
  rebuilding=$(jq -r '[.items[] | select(
      ((.status.rebuildStatus // {}) | to_entries | any(.value.isRebuilding == true))
      or ((.status.replicaModeMap // {}) | to_entries | any(.value == "WO"))
    ) | .metadata.name] | join(" ")' <<< "$engines")
  if [ "$healthy" != "$LONGHORN_EXPECTED_HEALTHY" ] || [ -n "$bad" ] || [ -n "$rebuilding" ]; then
    echo "FALHA: Longhorn $healthy/$LONGHORN_EXPECTED_HEALTHY healthy${bad:+; nao healthy: $bad}${rebuilding:+; rebuild em curso: $rebuilding}."
    return 1
  fi
  echo "OK: Longhorn $healthy/$LONGHORN_EXPECTED_HEALTHY volumes healthy, sem rebuild."
}

gate_argocd() {
  local apps total bad
  apps=$(kc -n argocd get applications.argoproj.io -o json 2>/dev/null) || { echo "FALHA: nao consegui listar as Applications do ArgoCD."; return 1; }
  total=$(jq '.items | length' <<< "$apps")
  bad=$(jq -r '[.items[] | select(.status.sync.status != "Synced" or .status.health.status != "Healthy") | "\(.metadata.name)=\(.status.sync.status)/\(.status.health.status)"] | join(" ")' <<< "$apps")
  if [ "$total" -eq 0 ] || [ -n "$bad" ]; then
    echo "FALHA: ArgoCD com apps fora de Synced/Healthy: ${bad:-nenhuma Application encontrada}."
    return 1
  fi
  echo "OK: ArgoCD $total/$total apps Synced/Healthy."
}

# Sem resposta do Alertmanager o gate reprova: "nao consegui perguntar" nao e
# "nao ha alerta".
gate_alerts() {
  local alerts critical
  alerts=$(kc get --raw "$ALERTMANAGER_ALERTS_PATH" 2>/dev/null) || { echo "FALHA: Alertmanager nao respondeu."; return 1; }
  critical=$(jq -r '[.[] | select(.labels.severity == "critical" and .status.state == "active") | .labels.alertname] | unique | join(" ")' <<< "$alerts") \
    || { echo "FALHA: resposta do Alertmanager ilegivel."; return 1; }
  if [ -n "$critical" ]; then
    echo "FALHA: alertas critical firing: $critical."
    return 1
  fi
  echo "OK: nenhum alerta critical firing."
}

# Um node por vez: outro node cordoned indica upgrade em curso (ou abandonado)
# nele. O proprio alvo pode estar cordoned: e a retomada de uma execucao que
# parou no meio.
gate_single_node() {
  local target="$1" others
  others=$(kc get nodes -o json 2>/dev/null \
    | jq -r --arg t "$target" '[.items[] | select(.spec.unschedulable == true and .metadata.name != $t) | .metadata.name] | join(" ")') \
    || { echo "FALHA: API do k3s nao respondeu."; return 1; }
  if [ -n "$others" ]; then
    echo "FALHA: outro node esta cordoned ($others); um node por vez."
    return 1
  fi
  echo "OK: nenhum outro node cordoned."
}

# pre: todos os gates, de uma vez, para o relatorio mostrar tudo que falta.
# post: os mesmos, menos a janela, com espera de ate UPGRADE_POST_TIMEOUT_S.
run_upgrade_gates() {
  local phase="$1" falhas elapsed=0
  while :; do
    falhas=0
    echo "--- gates ($phase) ---"
    if [ "$phase" = pre ]; then gate_window || falhas=$((falhas + 1)); fi
    gate_nodes || falhas=$((falhas + 1))
    gate_longhorn || falhas=$((falhas + 1))
    gate_argocd || falhas=$((falhas + 1))
    gate_alerts || falhas=$((falhas + 1))
    [ "$falhas" -eq 0 ] && return 0
    if [ "$phase" = pre ] || [ "$elapsed" -ge "$UPGRADE_POST_TIMEOUT_S" ]; then
      echo "ERROR: $falhas gate(s) reprovado(s) na fase $phase."
      return 1
    fi
    echo "  $falhas gate(s) pendente(s); nova checagem em ${UPGRADE_POLL_S}s (${elapsed}/${UPGRADE_POST_TIMEOUT_S}s)..."
    sleep "$UPGRADE_POLL_S"
    elapsed=$((elapsed + UPGRADE_POLL_S))
  done
}

node_kubelet_version() {
  kc get node "$1" -o jsonpath='{.status.nodeInfo.kubeletVersion}' 2>/dev/null || true
}

wait_node_version() {
  local name="$1" version="$2" tries="${3:-60}" i out
  for i in $(seq 1 "$tries"); do
    out=$(kc get node "$name" -o jsonpath='{.status.nodeInfo.kubeletVersion} {.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
    if [ "$out" = "$version True" ]; then
      echo "  $name Ready em $version."
      return 0
    fi
    echo "  $name: '${out:-API indisponivel}' ($i/$tries); aguardando 10s..."
    sleep 10
  done
  echo "ERROR: $name nao ficou Ready em $version."
  return 1
}

# Executa um subcomando do k3s-node-upgrade.sh como root no node. Os
# parametros vao como UPG_*=valor; todos sao constantes deste script ou ja
# validados por formato (o diretorio do restore), entao as aspas simples bastam.
k3s_node_exec() {
  local ip="$1" port="$2" sub="$3" script_b64 envs="" kv
  shift 3
  for kv in "$@"; do envs="$envs '$kv'"; done
  script_b64=$(base64 -w0 "$SCRIPT_DIR/scripts/k3s-node-upgrade.sh")
  ssh -n -i "$SSH_KEY" -p "$port" $SSH_OPTS "$SSH_USER@$ip" \
    "f=\$(mktemp); printf '%s' '$script_b64' | base64 --decode > \"\$f\"; sudo env$envs bash \"\$f\" $sub; rc=\$?; rm -f \"\$f\"; exit \$rc"
}

# upgrade_k3s_node <regulus|danebola> <upgrade|rollback> [restore_dir]
upgrade_k3s_node() {
  local node="$1" action="$2" restore_dir="${3:-}"
  local name role ip fingerprint port current status cur_ver cur_sha
  local version url sha bin_sha other other_ver snapshot_dir=""

  name=$(k3s_node_name "$node") || { echo "ERROR: node invalido '$node' (regulus|danebola)."; exit 1; }
  role=$(k3s_node_role "$node")
  if [ "$action" = upgrade ]; then
    version="$K3S_VERSION"; url="$K3S_INSTALL_URL"; sha="$K3S_INSTALL_SHA256"; bin_sha="$K3S_BINARY_SHA256"
  else
    version="$K3S_PREV_VERSION"; url="$K3S_PREV_INSTALL_URL"; sha="$K3S_PREV_INSTALL_SHA256"; bin_sha="$K3S_PREV_BINARY_SHA256"
  fi

  # Duas execucoes simultaneas a partir do mercurio furariam o "um node por
  # vez" antes de qualquer cordon aparecer na API.
  exec 9> "$UPGRADE_LOCK_FILE"
  flock -n 9 || { echo "ERROR: outro upgrade/rollback do k3s em andamento ($UPGRADE_LOCK_FILE)."; exit 1; }

  echo "==> $action do k3s em $node ($name, $role) para $version"

  # Version skew: o kubelet nao pode ficar a frente do apiserver. No upgrade o
  # server vai primeiro; no rollback, o agent.
  if [ "$role" = agent ] && [ "$action" = upgrade ]; then
    other=vm-regulus-vnic
  elif [ "$role" = server ] && [ "$action" = rollback ]; then
    other=danebola-vnic
  fi
  if [ -n "${other:-}" ]; then
    other_ver=$(node_kubelet_version "$other")
    if [ "$other_ver" != "$version" ]; then
      echo "ERROR: $other roda '${other_ver:-desconhecida}'; faca $action nele primeiro (esperado $version)."
      exit 1
    fi
  fi

  gate_single_node "$name" || exit 1
  if [ "$action" = upgrade ]; then
    run_upgrade_gates pre || exit 1
  else
    # Rollback e o caminho de emergencia: os gates provavelmente estao
    # vermelhos justamente pelo que motivou o rollback. Ficam no relatorio,
    # sem bloquear.
    run_upgrade_gates pre || echo "AVISO: gates reprovados; seguindo porque e rollback."
  fi

  if [ "$role" = server ]; then
    ip=$( (cd "$OCI_UNIT_DIR/applications/compute/vm" && get_vm_ip) )
    fingerprint="$REGULUS_SSH_HOST_KEY_SHA256"
  else
    ip=$(get_danebola_ip)
    fingerprint="$DANEBOLA_SSH_HOST_KEY_SHA256"
  fi
  [ -n "${ip:-}" ] || { echo "ERROR: IP de $node indisponivel; a unit tem state?"; exit 1; }
  prepare_known_host "$ip" "$fingerprint" "$(tr '[:lower:]' '[:upper:]' <<< "$node")"
  port=$(detect_ssh_port "$ip")

  status=$(k3s_node_exec "$ip" "$port" status "UPG_ROLE=$role") \
    || { echo "ERROR: nao consegui ler o estado do k3s em $node."; exit 1; }
  cur_ver=$(sed -n 's/^VERSION=//p' <<< "$status")
  cur_sha=$(sed -n 's/^BINARY_SHA256=//p' <<< "$status")
  current=$(node_kubelet_version "$name")
  echo "  node: binario $cur_ver, kubelet $current"

  # Idempotente: ja na versao e com o binario do pin, e nada a restaurar.
  if [ "$cur_ver" = "$version" ] && [ "$cur_sha" = "$bin_sha" ] && [ -z "$restore_dir" ]; then
    echo "==> $node ja roda $version com o binario fixado; nada a instalar."
    kc uncordon "$name"
  else
    kc cordon "$name"
    if [ "$role" = server ] && [ "$action" = upgrade ]; then
      echo "==> Snapshot do datastore (sqlite) antes de trocar o binario..."
      local snap_out
      snap_out=$(k3s_node_exec "$ip" "$port" snapshot "UPG_ROLE=server") || snap_out=""
      snapshot_dir=$(sed -n 's/^SNAPSHOT_DIR=//p' <<< "$snap_out")
      [ -n "$snapshot_dir" ] || { echo "ERROR: snapshot nao confirmado; upgrade abortado com $name cordoned (binario intocado)."; exit 1; }
      echo "  snapshot em $snapshot_dir (use-o em rollback-k3s --restore-datastore)."
      wait_node_version "$name" "$cur_ver" 30 || exit 1
    fi
    if [ -n "$restore_dir" ]; then
      echo "==> RESTAURANDO o datastore de $restore_dir (destrutivo)..."
      k3s_node_exec "$ip" "$port" restore "UPG_ROLE=server" "UPG_RESTORE_DIR=$restore_dir" \
        || { echo "ERROR: restore falhou; confira $restore_dir e o estado do k3s em $node antes de repetir."; exit 1; }
    fi
    echo "==> Instalando $version em $node..."
    if ! k3s_node_exec "$ip" "$port" install "UPG_ROLE=$role" "UPG_VERSION=$version" \
        "UPG_INSTALL_URL=$url" "UPG_INSTALL_SHA256=$sha" "UPG_BINARY_SHA256=$bin_sha"; then
      echo "ERROR: install falhou; $name segue cordoned. Rode de novo ou rollback-k3s --node $node."
      exit 1
    fi
    wait_node_version "$name" "$version" 60 || { echo "  $name segue cordoned."; exit 1; }
    kc uncordon "$name"
  fi

  if ! run_upgrade_gates post; then
    echo "ERROR: pos-checagem reprovada depois de $action em $node.${snapshot_dir:+ Snapshot: $snapshot_dir}"
    exit 1
  fi
  echo "OK: $node em $version, gates verdes.${snapshot_dir:+ Snapshot: $snapshot_dir}"
}

# Controlador declarativo do zram host-only (t_c0b5a66b). SO vm-regulus: a
# danebola esta vedada e esta funcao nem resolve o IP dela.
#
#   install   -> grava /etc/regulus-zram/desired.env (do git), o ctl, as units e
#                o guard kubepods.slice MemorySwapMax=0; habilita o timer e roda
#                um reconcile. Com o desired.env do repo (ZRAM_STATE=absent) o
#                resultado e `state=idle`: nada de swap e criado.
#   uninstall -> so se `regulus-zram-ctl uninstall-check` passar (nenhum device
#                nosso em /proc/swaps). Nunca faz swapoff: quem drena e o ramo
#                guardado do ctl, declarando ZRAM_STATE=absent antes.
#
# Revert de uma ativacao = PR com ZRAM_STATE=absent + `deploy.sh zram-ctl`.
# Nada aqui para/remove swap unit (nao existe) nem chama swapoff.
# Instalar e mudanca de producao: exige gate Leo + revisao Troia (root no host).
install_zram_ctl() {
  local action="${1:-install}" vm_ip port dir payload sum
  dir="$SCRIPT_DIR/scripts/regulus-zram"
  vm_ip=$( (cd "$OCI_UNIT_DIR/applications/compute/vm" && get_vm_ip) )
  if [ -z "${vm_ip:-}" ]; then
    echo "ERROR: IP da vm-regulus indisponivel; a unit tem state?"
    exit 1
  fi
  prepare_known_host "$vm_ip" "$REGULUS_SSH_HOST_KEY_SHA256" REGULUS
  port=$(detect_ssh_port "$vm_ip")
  if [ "$action" = uninstall ]; then
    ssh -i "$SSH_KEY" -p "$port" $SSH_OPTS "$SSH_USER@$vm_ip" "sudo bash -s" <<'REMOTE'
set -euo pipefail
[ "$(hostname -s)" != danebola ] || { echo "ERROR: danebola vedada" >&2; exit 1; }
/usr/local/sbin/regulus-zram-ctl uninstall-check
systemctl disable --now regulus-zram-ctl.timer
rm -f /etc/systemd/system/regulus-zram-ctl.timer /etc/systemd/system/regulus-zram-ctl.service \
      /usr/local/sbin/regulus-zram-ctl /etc/regulus-zram/desired.env
systemctl daemon-reload
echo "regulus-zram-ctl removido; guard kubepods.slice mantido (remocao e decisao separada)"
REMOTE
    return
  fi
  # Payload vai como argumento do bash root (B1, Troia t_3bf212ea): nada passa
  # por caminho fixo em /tmp gravavel pelo usuario SSH; o root decodifica num
  # mktemp -d proprio e confere o sha256 calculado aqui antes de extrair.
  # base64 e sha256 hex nao tem aspas simples: nao injetam no comando remoto.
  payload=$(tar -C "$dir" -czf - regulus-zram-ctl regulus-zram-ctl.service regulus-zram-ctl.timer \
    desired.env kubepods-noswap.conf | base64 -w0)
  sum=$(printf '%s' "$payload" | base64 --decode | sha256sum | cut -d' ' -f1)
  ssh -i "$SSH_KEY" -p "$port" $SSH_OPTS "$SSH_USER@$vm_ip" \
    "sudo bash -s -- '$payload' '$sum'" <<'REMOTE'
set -euo pipefail
[ "$(hostname -s)" != danebola ] || { echo "ERROR: danebola vedada" >&2; exit 1; }
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
printf '%s' "$1" | base64 --decode > "$t/p.tgz"
printf '%s  %s\n' "$2" "$t/p.tgz" | sha256sum -c --quiet - || { echo "ERROR: sha256 do payload diverge" >&2; exit 1; }
tar -C "$t" -xzf "$t/p.tgz"
install -m 755 "$t/regulus-zram-ctl" /usr/local/sbin/regulus-zram-ctl
install -d -m 755 /etc/regulus-zram /etc/systemd/system/kubepods.slice.d
install -m 644 "$t/desired.env" /etc/regulus-zram/desired.env
install -m 644 "$t/regulus-zram-ctl.service" "$t/regulus-zram-ctl.timer" /etc/systemd/system/
install -m 644 "$t/kubepods-noswap.conf" /etc/systemd/system/kubepods.slice.d/90-regulus-noswap.conf
rm -rf "$t"
systemctl daemon-reload
[ "$(cat /sys/fs/cgroup/kubepods.slice/memory.swap.max)" = 0 ] || { echo "ERROR: guard de pods nao ficou efetivo" >&2; exit 1; }
systemctl enable --now regulus-zram-ctl.timer
systemctl start regulus-zram-ctl.service
/usr/local/sbin/regulus-zram-ctl status
REMOTE
}

usage() {
  echo "Usage: $0 [--use-mercurio-key] [deploy|configure-hosts|ssh-crypto|flannel-wireguard|helms-only|verify|destroy|zram-ctl|zram-ctl-uninstall]"
  echo "       $0 [--use-mercurio-key] upgrade-k3s --node <regulus|danebola>"
  echo "       $0 [--use-mercurio-key] rollback-k3s --node <regulus|danebola> [--restore-datastore <dir>]"
  echo ""
  echo "  ssh-crypto          exige KEX pos-quantico e host key ed25519 no sshd das"
  echo "                       duas VMs, sem reprovisionar nada."
  echo "  flannel-wireguard   troca o overlay de vxlan para wireguard com PSK"
  echo "                       (reinicia o k3s dos dois nodes; reverte se falhar)."
  echo "  upgrade-k3s         instala K3S_VERSION em UM node (--node), com gates"
  echo "                       antes/depois e snapshot do datastore no server."
  echo "                       Ordem: regulus, depois danebola."
  echo "  rollback-k3s        reinstala K3S_PREV_VERSION em UM node. Ordem inversa."
  echo "                       --restore-datastore <dir> (so regulus) restaura o"
  echo "                       snapshot: DESTRUTIVO, peca confirmacao ao Leo antes."
  echo ""
  echo "  --use-mercurio-key  usa a chave dedicada do Mercurio; sem a flag,"
  echo "                       usa a chave pessoal do operador (padrao)."
  echo ""
  echo "Fala com as VMs pelo IP privado: rode de dentro da VCN (no mercurio; de"
  echo "fora, via sessao do OCI Bastion ate o mercurio). SSH e 6443 nao sao"
  echo "abertos para a internet."
}

# Modo biblioteca para os testes (tests/k3s_upgrade_test.sh): carrega as
# funcoes e para antes de interpretar argumentos ou falar com qualquer coisa.
if [ "${DEPLOY_SH_LIB_ONLY:-}" = 1 ]; then
  # shellcheck disable=SC2317 # o exit so roda quando executado, nao com source
  return 0 2>/dev/null || exit 0
fi

MODE="deploy"
MODE_SET=false
K3S_NODE=""
RESTORE_DATASTORE_DIR=""
while [ "$#" -gt 0 ]; do
  arg="$1"
  shift
  case "$arg" in
    --node)
      # Um node por chamada: repetir a flag ou passar lista e erro, nao fila.
      if [ -n "$K3S_NODE" ]; then
        echo "ERROR: --node aceita UM node por chamada."
        exit 1
      fi
      K3S_NODE="${1:-}"
      shift || true
      if ! k3s_node_name "$K3S_NODE" >/dev/null; then
        echo "ERROR: --node deve ser regulus ou danebola (veio '$K3S_NODE')."
        exit 1
      fi
      ;;
    --restore-datastore)
      RESTORE_DATASTORE_DIR="${1:-}"
      shift || true
      if [[ ! "$RESTORE_DATASTORE_DIR" =~ ^$K3S_UPGRADE_BACKUP_ROOT/[A-Za-z0-9.+_-]+/?$ ]]; then
        echo "ERROR: --restore-datastore exige um snapshot em $K3S_UPGRADE_BACKUP_ROOT/<versao>-<ts>."
        exit 1
      fi
      ;;
    --use-mercurio-key)
      SSH_KEY_REF="$MERCURIO_SSH_KEY_REF"
      SSH_PUBLIC_KEY_REF="$MERCURIO_SSH_PUBLIC_KEY_REF"
      export K3S_USE_MERCURIO_KEY=true
      export OCI_TERRAFORM_AUTH=InstancePrincipal
      # A mesma service account que da ao agente acesso ao vault Lab-IAC e
      # entregue ao External Secrets Operator. Sem esta exportacao o Terragrunt
      # tentaria buscar no vault IAM o token pessoal do fluxo do operador — um
      # vault que a identidade do Mercurio corretamente nao enxerga.
      if [ -z "${OP_SERVICE_ACCOUNT_TOKEN:-}" ]; then
        echo "ERROR: --use-mercurio-key exige OP_SERVICE_ACCOUNT_TOKEN."
        exit 1
      fi
      export K3S_ONEPASSWORD_SERVICE_ACCOUNT_TOKEN="$OP_SERVICE_ACCOUNT_TOKEN"
      ;;
    deploy|configure-hosts|ssh-crypto|flannel-wireguard|helms-only|verify|destroy|upgrade-k3s|rollback-k3s|zram-ctl|zram-ctl-uninstall)
      if [ "$MODE_SET" = true ]; then
        echo "ERROR: informe apenas um modo de execucao."
        usage
        exit 1
      fi
      MODE="$arg"
      MODE_SET=true
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: parametro desconhecido: $arg"
      usage
      exit 1
      ;;
  esac
done

case "$MODE" in
  upgrade-k3s|rollback-k3s)
    if [ -z "$K3S_NODE" ]; then
      echo "ERROR: $MODE exige --node <regulus|danebola>."
      exit 1
    fi
    ;;
  *)
    if [ -n "$K3S_NODE" ]; then
      echo "ERROR: --node so vale com upgrade-k3s ou rollback-k3s."
      exit 1
    fi
    ;;
esac
if [ -n "$RESTORE_DATASTORE_DIR" ] && { [ "$MODE" != rollback-k3s ] || [ "$K3S_NODE" != regulus ]; }; then
  echo "ERROR: --restore-datastore so vale com rollback-k3s --node regulus (o datastore vive no server)."
  exit 1
fi

case "$MODE" in
  deploy)
    preflight_check
    provision_vm
    prepare_ssh_key
    VM_IP=$( (cd "$OCI_UNIT_DIR/applications/compute/vm" && get_vm_ip) )
    DANEBOLA_IP=$(get_danebola_ip)
    if [ -z "${VM_IP:-}" ] || [ -z "${DANEBOLA_IP:-}" ]; then
      echo "ERROR: IP da vm-regulus ou da danebola indisponivel; o apply falhou?"
      exit 1
    fi
    prepare_known_host "$VM_IP" "$REGULUS_SSH_HOST_KEY_SHA256" REGULUS
    prepare_known_host "$DANEBOLA_IP" "$DANEBOLA_SSH_HOST_KEY_SHA256" DANEBOLA
    VM_IP=$(wait_for_k3s)

    # O volume do Longhorn tem de estar montado nas DUAS VMs antes de o
    # deploy_helms instalar o Longhorn: e o mount que da ao node os 100 GB.
    # Sem isso o Longhorn adota /var/lib/longhorn no boot volume e passa a
    # agendar replica em disco que nao aguenta os PVCs.
    configure_regulus_host "$VM_IP" "vm-regulus"
    configure_regulus_host "$DANEBOLA_IP" "danebola"

    # Antes do deploy_helms tambem: o Longhorn precisa ver os 2 nodes para
    # colocar as 2 replicas de cada volume. Se ele subir com 1 node, os volumes
    # nascem degradados e so reconciliam depois.
    join_agent "$VM_IP" "$DANEBOLA_IP"
    # Overlay cifrado antes de qualquer workload: nada de pod falando em claro
    # entre os nodes nem por um instante.
    configure_flannel_wireguard

    fetch_kubeconfig "$VM_IP"
    deploy_helms
    bootstrap_backup_secrets
    # Obrigatoriamente antes do root app: o Cowrie sobe com hostPort 22 e
    # disputaria a porta com o sshd. Se o harden falhar, ele reverte para a 22 e
    # retorna erro — o set -e aborta aqui de proposito, deixando o cluster sem
    # os apps mas com acesso administrativo intacto. Subir o honeypot com o sshd
    # ainda na 22 seria a unica forma de perder as duas coisas ao mesmo tempo.
    #
    # Nas duas VMs: a danebola nao tem honeypot para ocupar a 22, mas deixar um
    # sshd real exposto la seria o elo mais fraco de um cluster cujo outro node
    # esta na porta alta.
    harden_ssh_port "$VM_IP"
    harden_ssh_port "$DANEBOLA_IP"
    harden_ssh_crypto "$VM_IP"
    harden_ssh_crypto "$DANEBOLA_IP"
    deploy_root_app
    verify
    ;;
  configure-hosts)
    preflight_check
    prepare_ssh_key
    configure_hosts
    ;;
  ssh-crypto)
    preflight_check
    prepare_ssh_key
    harden_ssh_crypto_hosts
    ;;
  flannel-wireguard)
    preflight_check
    prepare_ssh_key
    configure_flannel_wireguard
    ;;
  helms-only)
    preflight_check
    deploy_helms
    bootstrap_backup_secrets
    deploy_root_app
    ;;
  verify)
    verify
    ;;
  destroy)
    preflight_check
    prepare_ssh_key
    destroy
    ;;
  upgrade-k3s)
    preflight_check
    prepare_ssh_key
    upgrade_k3s_node "$K3S_NODE" upgrade
    ;;
  rollback-k3s)
    preflight_check
    prepare_ssh_key
    upgrade_k3s_node "$K3S_NODE" rollback "$RESTORE_DATASTORE_DIR"
    ;;
  zram-ctl)
    preflight_check
    prepare_ssh_key
    install_zram_ctl install
    ;;
  zram-ctl-uninstall)
    preflight_check
    prepare_ssh_key
    install_zram_ctl uninstall
    ;;
  *)
    usage
    exit 1
    ;;
esac
