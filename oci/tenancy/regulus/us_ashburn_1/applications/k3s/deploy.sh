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
K3S_VERSION="v1.36.4+k3s1"
K3S_INSTALL_URL="https://raw.githubusercontent.com/k3s-io/k3s/v1.36.4+k3s1/install.sh"
K3S_INSTALL_SHA256="46177d4c99440b4c0311b67233823a8e8a2fc09693f6c89af1a7161e152fbfad"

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
# Minecraft, TeamSpeak) e e lido direto do output onde e preciso (helms, dns).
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
  # As portas publicas da vm-regulus (80/443 so da Cloudflare, Minecraft,
  # TeamSpeak, honeypot) vivem num NSG anexado so a VNIC dela; a security list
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
# --node-label workload=minecraft e o que prende o Minecraft aqui. Sem o label,
# a colocacao dependeria apenas de o request de 7Gi nao caber na vm-regulus
# (2/8) — aritmetica de scheduler que quebra em silencio no dia que alguem
# mexer no request ou no tamanho da VM.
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
  echo "==> Configurando credenciais minimas do Longhorn e RCON no 1Password/Kubernetes..."
  bash "$SCRIPT_DIR/bootstrap-longhorn-backup.sh"
}

restore_minecraft_data() {
  local kubectl_cmd=(kubectl --kubeconfig "$KUBECONFIG_PATH")
  local backup_target_manifest="$SCRIPT_DIR/argocd/manifests/longhorn-backup-config/backup-target.yaml"
  local pvc_manifest="$SCRIPT_DIR/argocd/manifests/minecraft/pvc.yaml"

  if "${kubectl_cmd[@]}" -n minecraft get pvc minecraft-data >/dev/null 2>&1; then
    echo "==> PVC do Minecraft ja existe; restauracao nao e necessaria."
    return 0
  fi

  echo "==> Sincronizando o catalogo remoto de backups do Longhorn..."
  "${kubectl_cmd[@]}" apply -f "$backup_target_manifest"

  local target_available="false"
  for i in $(seq 1 60); do
    target_available=$("${kubectl_cmd[@]}" -n longhorn-system get backuptarget default \
      -o jsonpath='{.status.available}' 2>/dev/null || true)
    if [ "$target_available" = "true" ]; then
      break
    fi
    echo "  BackupTarget ainda indisponivel ($i/60); aguardando 10s..."
    sleep 10
  done
  if [ "$target_available" != "true" ]; then
    echo "ERROR: BackupTarget do Longhorn nao ficou disponivel; PVC nao sera criado vazio."
    exit 1
  fi

  # Restaura o backup que o pre-destroy registrou, NAO "o mais recente".
  #
  # O catalogo do Longhorn e populado por uma sincronizacao assincrona a partir
  # do backupstore (OCI), e num cluster recem-criado ele comeca vazio e vai enchendo. A versao
  # anterior esperava aparecer QUALQUER backup do minecraft e pegava o mais novo
  # da lista — que, no meio da sincronizacao, e o mais novo dos que ja chegaram,
  # nao o mais novo que existe.
  #
  # Custou o mundo em 04/09/2026: backup final pronto as 18:19 UTC, catalogo o
  # indexou as 19:15, restore rodou entre os dois e escolheu um backup de 02/09.
  # O deploy imprimiu "Backup do Minecraft restaurado" e estava tecnicamente
  # certo — restaurou, so que o errado.
  #
  # Esperar mais tempo nao resolveria: nao existe sinal de "a sincronizacao
  # terminou", so de "ainda nao terminou". Esperar por um NOME especifico, sim:
  # ou ele aparece, ou o deploy falha alto em vez de restaurar outra coisa.
  local backup_record="$SCRIPT_DIR/.ultimo-backup-minecraft"
  local wanted_backup=""
  [ -f "$backup_record" ] && wanted_backup=$(tr -d '[:space:]' < "$backup_record")

  if [ -z "$wanted_backup" ]; then
    echo "ERROR: $backup_record nao existe ou esta vazio."
    echo "  Esse arquivo e escrito pelo pre-destroy.sh com o nome do backup final."
    echo "  Sem ele, restaurar significaria adivinhar — e foi adivinhando que o"
    echo "  mundo voltou dois dias e meio em 04/09/2026. Deploy cancelado."
    echo "  Para restaurar um backup especifico a mao, escreva o nome dele ali."
    exit 1
  fi

  echo "==> Aguardando o backup $wanted_backup aparecer no catalogo..."
  local backup_url=""
  for i in $(seq 1 60); do
    # O BackupTarget (OCI) faz poll a cada 6h para caber na franquia de
    # requisicoes; sem pedir sync, o catalogo de um cluster recem-criado so
    # chegaria no proximo timer. A cada minuto, pede de novo.
    if [ $(( (i - 1) % 6 )) -eq 0 ]; then
      "${kubectl_cmd[@]}" -n longhorn-system patch backuptarget default --type merge \
        -p "{\"spec\":{\"syncRequestedAt\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}}" >/dev/null
    fi
    backup_url=$("${kubectl_cmd[@]}" -n longhorn-system get backups.longhorn.io \
      "$wanted_backup" -o jsonpath='{.status.url}' 2>/dev/null || true)
    local state
    state=$("${kubectl_cmd[@]}" -n longhorn-system get backups.longhorn.io \
      "$wanted_backup" -o jsonpath='{.status.state}' 2>/dev/null || true)
    if [ -n "$backup_url" ] && [ "$state" = "Completed" ]; then
      break
    fi
    backup_url=""
    echo "  ainda nao sincronizado (estado='${state:-ausente}') ($i/60); aguardando 10s..."
    sleep 10
  done
  if [ -z "$backup_url" ]; then
    echo "ERROR: o backup $wanted_backup nao apareceu Completed no catalogo em 10 min."
    echo "  Recusando restaurar outro backup no lugar dele, e recusando criar"
    echo "  volume vazio. Verifique o backupstore na OCI (lab-longhorn-backup) antes de prosseguir."
    exit 1
  fi
  echo "  encontrado: $backup_url"

  echo "==> Criando StorageClass de restauracao e PVC do Minecraft..."
  jq -n --arg from_backup "$backup_url" '{
    apiVersion: "storage.k8s.io/v1",
    kind: "StorageClass",
    metadata: {name: "minecraft-data"},
    provisioner: "driver.longhorn.io",
    allowVolumeExpansion: true,
    reclaimPolicy: "Delete",
    volumeBindingMode: "Immediate",
    parameters: {
      numberOfReplicas: "1",
      staleReplicaTimeout: "30",
      fromBackup: $from_backup,
      fsType: "ext4"
    }
  }' | "${kubectl_cmd[@]}" apply -f -
  "${kubectl_cmd[@]}" apply -f "$pvc_manifest"
  "${kubectl_cmd[@]}" -n minecraft wait --for=jsonpath='{.status.phase}'=Bound \
    pvc/minecraft-data --timeout=45m

  local volume_name restore_required
  volume_name=$("${kubectl_cmd[@]}" -n minecraft get pvc minecraft-data \
    -o jsonpath='{.spec.volumeName}')
  volume_name=$("${kubectl_cmd[@]}" get pv "$volume_name" \
    -o jsonpath='{.spec.csi.volumeHandle}')
  for i in $(seq 1 180); do
    restore_required=$("${kubectl_cmd[@]}" -n longhorn-system get volume "$volume_name" \
      -o jsonpath='{.status.restoreRequired}' 2>/dev/null || true)
    if [ "$restore_required" = "false" ]; then
      echo "Backup do Minecraft restaurado no volume $volume_name."
      return 0
    fi
    echo "  Restauracao Longhorn em andamento ($i/180); aguardando 10s..."
    sleep 10
  done

  echo "ERROR: restauracao do Minecraft nao terminou dentro de 30 minutos."
  exit 1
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
    elif [ -n "${MINECRAFT_VERIFIED_BACKUP:-}" ]; then
      # Retomada explicita: a tentativa anterior ja concluiu pre-destroy, Helm e
      # uninstall, mas falhou no provider OCI ao destruir compute. Sem K3s nao
      # ha API para repetir/validar cleanup; o backup informado foi validado
      # enquanto o cluster ainda estava vivo.
      cluster_cleanup=false
      echo "==> K3s ja ausente; retomando destroy apos backup verificado."
    else
      echo "ERROR: K3s ausente e nenhum backup verificado foi informado; destroy cancelado."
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

usage() {
  echo "Usage: $0 [--use-mercurio-key] [deploy|configure-hosts|ssh-crypto|flannel-wireguard|helms-only|verify|destroy]"
  echo ""
  echo "  ssh-crypto          exige KEX pos-quantico e host key ed25519 no sshd das"
  echo "                       duas VMs, sem reprovisionar nada."
  echo "  flannel-wireguard   troca o overlay de vxlan para wireguard com PSK"
  echo "                       (reinicia o k3s dos dois nodes; reverte se falhar)."
  echo ""
  echo "  --use-mercurio-key  usa a chave dedicada do Mercurio; sem a flag,"
  echo "                       usa a chave pessoal do operador (padrao)."
  echo ""
  echo "Fala com as VMs pelo IP privado: rode de dentro da VCN (no mercurio; de"
  echo "fora, via sessao do OCI Bastion ate o mercurio). SSH e 6443 nao sao"
  echo "abertos para a internet."
}

MODE="deploy"
MODE_SET=false
for arg in "$@"; do
  case "$arg" in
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
    deploy|configure-hosts|ssh-crypto|flannel-wireguard|helms-only|verify|destroy)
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
    restore_minecraft_data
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
    restore_minecraft_data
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
  *)
    usage
    exit 1
    ;;
esac
