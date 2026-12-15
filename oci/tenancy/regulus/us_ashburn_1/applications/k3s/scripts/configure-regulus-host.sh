#!/usr/bin/env bash
set -euo pipefail

DEVICE="/dev/oracleoci/oraclevdb"
LONGHORN_DIR="/var/lib/longhorn"
TEMP_MOUNT="/mnt/longhorn-data"

authorize_key() {
  local public_key="$1" label="$2"

  install -d -m 700 -o ubuntu -g ubuntu /home/ubuntu/.ssh
  touch /home/ubuntu/.ssh/authorized_keys
  if grep -qxF "$public_key" /home/ubuntu/.ssh/authorized_keys; then
    echo "  chave de $label ja autorizada."
  else
    printf '%s\n' "$public_key" >> /home/ubuntu/.ssh/authorized_keys
    echo "  chave de $label adicionada."
  fi
  chown ubuntu:ubuntu /home/ubuntu/.ssh/authorized_keys
  chmod 600 /home/ubuntu/.ssh/authorized_keys
}

install_ssh_key() {
  if [ -z "${REGULUS_SSH_PUBLIC_KEY_B64:-}" ]; then
    echo "ERROR: REGULUS_SSH_PUBLIC_KEY_B64 nao foi informado."
    exit 1
  fi
  authorize_key "$(printf '%s' "$REGULUS_SSH_PUBLIC_KEY_B64" | base64 --decode)" "operador"

  # Chave do mercurio, a VM de administracao. Opcional de proposito: um host
  # configurado sem ela continua funcionando, so nao aceita o agente.
  #
  # Instalada aqui, e NAO em `ssh_authorized_keys` da unit, por um motivo que
  # nao e obvio: aquele campo vira metadata da instancia, e mudar metadata
  # FORCA REPLACEMENT na OCI. Declara-la lá faria o proximo `deploy.sh deploy`
  # destruir e recriar as duas VMs do cluster — num apply que parece rotina.
  # Aqui a instalacao e pos-boot e idempotente, sem tocar na instancia.
  #
  # Vai no usuario `ubuntu`, que tem sudo sem senha nas imagens da OCI: e
  # acesso de root, que e o que "administrar o ambiente" exige. O que a chave
  # separada preserva nao e o privilegio, e a REVOGACAO (apagar uma linha, sem
  # mexer na chave do operador) e a ATRIBUICAO (o sshd registra qual
  # fingerprint autenticou, entao da para distinguir operador de agente).
  if [ -n "${MERCURIO_SSH_PUBLIC_KEY_B64:-}" ]; then
    authorize_key "$(printf '%s' "$MERCURIO_SSH_PUBLIC_KEY_B64" | base64 --decode)" "mercurio"
  else
    echo "  MERCURIO_SSH_PUBLIC_KEY_B64 ausente; o mercurio nao tera SSH neste host."
  fi
}

configure_application_firewall() {
  # A security list e compartilhada pela subnet, mas somente o IP reservado da
  # vm-regulus deve receber trafego de aplicacao. A danebola continua fechada no
  # INPUT, mesmo com o Traefik DaemonSet usando os mesmos hostPorts nela.
  if [ "${HOST_ROLE:-}" != "vm-regulus" ]; then
    echo "  Portas publicas de aplicacao permanecem fechadas em ${HOST_ROLE:-host desconhecido}."
    return 0
  fi

  iptables -C INPUT -p udp --dport 9987 -j ACCEPT 2>/dev/null || \
    iptables -I INPUT -p udp --dport 9987 -j ACCEPT
  iptables -C INPUT -p tcp --dport 30033 -j ACCEPT 2>/dev/null || \
    iptables -I INPUT -p tcp --dport 30033 -j ACCEPT
  netfilter-persistent save
  echo "  Portas do TeamSpeak 6 liberadas na vm-regulus."
}

# Janela de patching dos hosts K3s (incidente t_97e86149, 15/12/2026). Religar
# os timers com o default do Ubuntu (Persistent=true) disparou NA HORA o
# apt-daily-upgrade nos dois nos ao mesmo tempo: ~200 pacotes represados desde
# fevereiro, um a um, com o needrestart reiniciando daemons e o postinst do
# open-iscsi reiniciando o iscsid. A danebola (1 OCPU) foi a load 37 e levou
# junto o traefik, o longhorn-csi-plugin e o speaker do MetalLB. Por isso:
#   - Persistent=false: timer atrasado espera a janela, nao recupera no enable;
#   - janelas de madrugada (UTC) e escalonadas por no: nunca os dois juntos;
#   - Nice/IO idle e peso baixo de cgroup: o apt nao disputa CPU com os probes;
#   - blacklist do que derruba storage/no (kernel, open-iscsi, multipath): esses
#     vao por janela manual com drain, nao pelo unattended-upgrades;
#   - needrestart nunca reinicia iscsid/multipathd/k3s/containerd;
#   - sem reboot automatico.
# PATCH_ETC_DIR existe so para o teste rodar contra um /etc temporario.
configure_patch_window() {
  local etc="${PATCH_ETC_DIR:-/etc}" window svc
  case "${HOST_ROLE:-}" in
    vm-regulus) window="*-*-* 04:30:00" ;;
    danebola)   window="*-*-* 05:30:00" ;;
    *)          window="*-*-* 05:00:00" ;;
  esac
  mkdir -p "$etc/systemd/system/apt-daily.timer.d" \
    "$etc/systemd/system/apt-daily-upgrade.timer.d" \
    "$etc/apt/apt.conf.d" "$etc/needrestart/conf.d"

  printf '%s\n' '[Timer]' 'OnCalendar=' 'OnCalendar=*-*-* 03:30:00' \
    'RandomizedDelaySec=30m' 'Persistent=false' \
    > "$etc/systemd/system/apt-daily.timer.d/50-k3s-window.conf"
  printf '%s\n' '[Timer]' 'OnCalendar=' "OnCalendar=$window" \
    'RandomizedDelaySec=10m' 'Persistent=false' \
    > "$etc/systemd/system/apt-daily-upgrade.timer.d/50-k3s-window.conf"
  for svc in apt-daily apt-daily-upgrade; do
    mkdir -p "$etc/systemd/system/$svc.service.d"
    printf '%s\n' '[Service]' 'Nice=19' 'IOSchedulingClass=idle' \
      'CPUWeight=10' 'IOWeight=10' \
      > "$etc/systemd/system/$svc.service.d/50-k3s-throttle.conf"
  done

  # Listas do apt.conf se somam entre arquivos: isto acrescenta ao
  # Package-Blacklist (vazio) do 50unattended-upgrades. Regex ancorada no inicio.
  printf '%s\n' \
    'Unattended-Upgrade::Package-Blacklist {' \
    '    "linux-";' \
    '    "open-iscsi$";' \
    '    "libopeniscsiusr$";' \
    '    "multipath-tools$";' \
    '    "kpartx$";' \
    '};' \
    'Unattended-Upgrade::Automatic-Reboot "false";' \
    > "$etc/apt/apt.conf.d/52k3s-unattended-upgrades"

  # shellcheck disable=SC2016 # sintaxe Perl do needrestart, literal
  printf '%s\n' \
    '$nrconf{override_rc}{qr(^iscsid)} = 0;' \
    '$nrconf{override_rc}{qr(^open-iscsi)} = 0;' \
    '$nrconf{override_rc}{qr(^multipathd)} = 0;' \
    '$nrconf{override_rc}{qr(^k3s)} = 0;' \
    '$nrconf{override_rc}{qr(^containerd)} = 0;' \
    > "$etc/needrestart/conf.d/50-k3s.conf"

  # Recarrega ANTES de qualquer enable --now: senao o timer sobe com o
  # Persistent=true antigo e o catch-up dispara na hora.
  systemctl daemon-reload
  echo "  janela de patching: apt-daily 03:30Z, apt-daily-upgrade ${window#*-*-* }Z (Persistent=false)."
}

configure_security_updates() {
  # O cloud-init para estes units para evitar a corrida do lock do apt. Este
  # script e o ponto idempotente pos-boot: depois que os pacotes terminaram,
  # devolve ao Ubuntu os timers e o daemon de patching automatico, ja dentro
  # da janela (configure_patch_window).
  configure_patch_window
  systemctl enable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer
  if [ "$(systemctl show apt-daily-upgrade.timer -p Persistent --value)" != "no" ]; then
    echo "ERROR: apt-daily-upgrade.timer ainda com Persistent=yes." >&2
    return 1
  fi
  echo "  unattended-upgrades e timers apt religados."
}

# O chmod do secure_kubeconfig sozinho nao persiste: o K3s reescreve o k3s.yaml
# e reaplica o modo de --write-kubeconfig-mode em todo start do server
# (pkg/server/server.go, writeKubeConfig), e o k3s.service da vm-regulus veio
# do user_data com 644. A flag vence o config.yaml, entao a correcao e no
# proprio ExecStart. Cobre o formato do get.k3s.io (um argumento por linha,
# entre aspas simples) e a forma inline `--write-kubeconfig-mode[ =]644`.
# So daemon-reload: o modo novo vale no proximo start, e o chmod abaixo cobre
# o arquivo atual. Sem restart do k3s. Na danebola (agent) a unit nao existe.
pin_k3s_kubeconfig_mode() {
  local unit="${K3S_UNIT:-/etc/systemd/system/k3s.service}"
  local flag_re="(--write-kubeconfig-mode'?([[:space:]]|\\\\|=)+'?)0?644"

  [ -f "$unit" ] || return 0
  if grep -qzE -- "$flag_re" "$unit"; then
    sed -z -E -i "s/$flag_re/\\1600/g" "$unit"
    systemctl daemon-reload
    echo "  k3s.service: --write-kubeconfig-mode 600 (antes 644)."
  fi
}

secure_kubeconfig() {
  if [ -e /etc/rancher/k3s/k3s.yaml ]; then
    chmod 600 /etc/rancher/k3s/k3s.yaml
    echo "  kubeconfig do K3s em modo 600."
  fi
}

configure_multipath() {
  # O Ubuntu da OCI vem com multipathd ativo e sem blacklist. Os volumes do
  # Longhorn chegam ao host como discos iSCSI do tgt local (vendor "IET",
  # product "VIRTUAL-DISK"); quando o multipathd captura um deles num mapa
  # dm-mpath, o /dev/sdX fica "em uso" e o NodeStageVolume do CSI falha para
  # sempre com "already mounted or mount point busy". Foi o que deixou o
  # vlsingle-vmks em ContainerCreating de 04/12 a 14/12/2026 (sdc -> mpatha).
  # Ref.: https://longhorn.io/kb/troubleshooting-volume-with-multipath/
  #
  # O blacklist e por vendor/product, e nao por devnode "^sd", para nao
  # depender da numeracao dos discos da OCI.
  if ! command -v multipathd >/dev/null 2>&1; then
    echo "  multipathd ausente; nada a configurar."
    return 0
  fi

  local conf="/etc/multipath.conf" desired
  desired=$(cat <<'CONF'
defaults {
    user_friendly_names yes
}
# Gerenciado pelo configure-regulus-host.sh (infra-iac). Discos do Longhorn
# (tgt/iSCSI local) nao podem virar dm-mpath, senao o CSI nao monta o volume.
blacklist {
    device {
        vendor "IET"
        product "VIRTUAL-DISK"
    }
}
CONF
)

  if [ -f "$conf" ] && [ "$(cat "$conf")" = "$desired" ]; then
    echo "  $conf ja tem o blacklist do Longhorn."
  else
    printf '%s\n' "$desired" > "$conf"
    echo "  blacklist do Longhorn gravado em $conf."
  fi
  multipathd reconfigure >/dev/null 2>&1 || true

  # Solta mapas ja criados em cima de discos do Longhorn. `multipath -f` recusa
  # mapa em uso, entao nao derruba nada montado; so libera o /dev/sdX para o CSI.
  local map
  for map in $(dmsetup ls --target multipath 2>/dev/null | awk '{print $1}'); do
    if multipath -ll "$map" 2>/dev/null | grep -q 'IET,VIRTUAL-DISK'; then
      multipath -f "$map" && echo "  mapa $map (Longhorn) removido." || \
        echo "  mapa $map em uso; nao removido."
    fi
  done
}

configure_pod_forward() {
  # A imagem da OCI fecha o FORWARD com `REJECT --reject-with
  # icmp-host-prohibited`, e esse REJECT fica ANTES do FLANNEL-FWD (que o k3s
  # anexa com -A e e quem aceita o trafego de pod). Na pratica, pacote de pod
  # so passa pelo FORWARD com a marca 0x20000 do kube-router — e o kube-router
  # so marca pod que ele ja sincronizou. Durante ~0,3-1 s apos o pod subir,
  # todo trafego ROTEADO dele (Service com endpoint em outro host, pod de outro
  # node, internet) toma "no route to host". Em 14/12/2026 isso derrubava o
  # RecurringJob do Longhorn na danebola: a 1a chamada a API (10.43.0.1 ->
  # regulus:6443) falhava, o job saia com exit 0 e o backup sumia sem alarme.
  #
  # O ACCEPT entra logo antes do REJECT da Oracle, nunca no topo: o
  # KUBE-ROUTER-FORWARD (posicao 1, reafirmada pelo kube-router a cada sync)
  # continua avaliando e REJEITANDO o que a NetworkPolicy proibe antes de o
  # pacote chegar aqui. So pacotes de pod que vem da bridge local (cni0) ou do
  # tunel (flannel-wg) — trafego de fora com origem forjada nao casa.
  #
  # E SO para destino que era um Service (--ctorigdst = ClusterIP antes do
  # DNAT). A janela antes do 1o sync do kube-router existe em qualquer k3s;
  # aqui ela fica aberta so para Service (API, DNS, longhorn-backend — o que um
  # pod usa ao subir). Internet e IP direto continuam no REJECT ate o sync, o
  # que preserva o default-deny (ex.: honeypot) nessa janela. A 1a versao
  # (comentario k3s-pod-forward-before-oci-reject, sem --ctorigdst) aceitava
  # todo destino; ela e removida abaixo.
  local pod_cidr="10.42.0.0/16" svc_cidr="10.43.0.0/16"
  local comment="k3s-pod-to-svc-before-oci-reject" legacy="k3s-pod-forward-before-oci-reject"
  local ifc reject_pos router_pos accept_pos
  local -a match=(-s "$pod_cidr" -m conntrack --ctorigdst "$svc_cidr" -m comment --comment "$comment" -j ACCEPT)

  # Idempotente e auto-corretivo de posicao: remove e reinsere.
  for ifc in cni0 flannel-wg; do
    while iptables -D FORWARD -i "$ifc" "${match[@]}" 2>/dev/null; do :; done
    while iptables -D FORWARD -i "$ifc" -s "$pod_cidr" -m comment --comment "$legacy" -j ACCEPT 2>/dev/null; do :; done
  done

  reject_pos=$(iptables -L FORWARD -n --line-numbers | awk '$2=="REJECT" && /icmp-host-prohibited/ {print $1; exit}')
  if [ -z "$reject_pos" ]; then
    echo "  FORWARD sem o REJECT da imagem OCI; nada a fazer."
    netfilter-persistent save >/dev/null
    return 0
  fi

  for ifc in flannel-wg cni0; do
    iptables -I FORWARD "$reject_pos" -i "$ifc" "${match[@]}"
  done

  # Guarda: se o kube-router ja estiver ativo, o ACCEPT tem de ficar DEPOIS do
  # salto para KUBE-ROUTER-FORWARD; do contrario a NetworkPolicy seria pulada.
  router_pos=$(iptables -L FORWARD -n --line-numbers | awk '$2=="KUBE-ROUTER-FORWARD" {print $1; exit}')
  accept_pos=$(iptables -L FORWARD -n --line-numbers | awk -v c="$comment" '$0 ~ c {print $1; exit}')
  if [ -n "$router_pos" ] && [ "$accept_pos" -le "$router_pos" ]; then
    for ifc in cni0 flannel-wg; do
      iptables -D FORWARD -i "$ifc" "${match[@]}" 2>/dev/null || true
    done
    echo "ERROR: ACCEPT de pod ficaria antes do KUBE-ROUTER-FORWARD ($accept_pos <= $router_pos); revertido."
    exit 1
  fi

  netfilter-persistent save >/dev/null
  echo "  FORWARD: trafego de pod para Service aceito antes do REJECT da OCI (posicao $accept_pos; kube-router em ${router_pos:-ausente})."
}

configure_node_exporter_input() {
  # node-exporter (DaemonSet hostNetwork) escuta em *:9100 nos dois hosts, e o
  # vmagent raspa de um pod que pode estar em qualquer node. O INPUT da imagem
  # OCI termina em `REJECT --reject-with icmp-host-prohibited`: sem ACCEPT, o
  # scrape cross-node toma "Host is unreachable". Foi o que deixou up=0 para
  # regulus:9100 por 7 dias e o TargetDown ativo ate 14/12/2026 — a regra da
  # porta so existia no cloud-init da danebola.
  #
  # Origem SO da VCN (10.20.0.0/16: pod em outro node chega mascarado com o IP
  # do host) e do pod CIDR (10.42.0.0/16: pod no MESMO node chega com IP de
  # pod pela cni0, sem masquerade). Nunca 0.0.0.0/0 — 9100 expoe inventario do
  # host. A regra sem origem que o cloud-init da danebola cria
  # (`-p tcp --dport 9100 -j ACCEPT`) e removida aqui, nos dois hosts.
  #
  # Entra logo antes do REJECT da OCI, nunca no topo: o KUBE-ROUTER-INPUT
  # (posicao 1) continua aplicando NetworkPolicy antes.
  local comment="node-exporter-9100-before-oci-reject" src reject_pos
  local -a sources=(10.20.0.0/16 10.42.0.0/16)

  while iptables -D INPUT -p tcp -m tcp --dport 9100 -j ACCEPT 2>/dev/null; do :; done
  for src in "${sources[@]}"; do
    while iptables -D INPUT -s "$src" -p tcp -m tcp --dport 9100 -m comment --comment "$comment" -j ACCEPT 2>/dev/null; do :; done
  done

  reject_pos=$(iptables -L INPUT -n --line-numbers | awk '$2=="REJECT" && /icmp-host-prohibited/ {print $1; exit}')
  if [ -z "$reject_pos" ]; then
    echo "  INPUT sem o REJECT da imagem OCI; 9100 ja alcancavel."
    netfilter-persistent save >/dev/null
    return 0
  fi

  for src in "${sources[@]}"; do
    iptables -I INPUT "$reject_pos" -s "$src" -p tcp -m tcp --dport 9100 -m comment --comment "$comment" -j ACCEPT
  done

  netfilter-persistent save >/dev/null
  echo "  INPUT: 9100/tcp aceito de ${sources[*]} antes do REJECT da OCI (posicao $reject_pos)."
}

configure_metallb_memberlist_input() {
  # Os speakers do MetalLB (hostNetwork) formam o cluster memberlist em
  # <IP do node>:7946 tcp+udp. Com o REJECT da imagem OCI no fim do INPUT, o
  # join cross-node toma "no route to host" e cada speaker se ve sozinho:
  # split-brain no layer2. Os dois passam a se achar donos do IP do traefik e
  # brigam pelo ServiceL2Status (DELETE+POST+PATCH em loop, ate ~430
  # escritas/s no apiserver). Em 14/12/2026 isso respondia por ~96% das
  # escritas do cluster e era a causa do Slow SQL/compactacao lenta do kine
  # (SQLite) na regulus.
  #
  # Origem SO da VCN (10.20.0.0/16): os speakers usam o IP do host. Mesma
  # posicao da regra do 9100: logo antes do REJECT da OCI.
  local comment="metallb-memberlist-7946-before-oci-reject" proto reject_pos
  local src="10.20.0.0/16"

  for proto in tcp udp; do
    while iptables -D INPUT -s "$src" -p "$proto" -m "$proto" --dport 7946 -m comment --comment "$comment" -j ACCEPT 2>/dev/null; do :; done
  done

  reject_pos=$(iptables -L INPUT -n --line-numbers | awk '$2=="REJECT" && /icmp-host-prohibited/ {print $1; exit}')
  if [ -z "$reject_pos" ]; then
    echo "  INPUT sem o REJECT da imagem OCI; 7946 ja alcancavel."
    netfilter-persistent save >/dev/null
    return 0
  fi

  for proto in tcp udp; do
    iptables -I INPUT "$reject_pos" -s "$src" -p "$proto" -m "$proto" --dport 7946 -m comment --comment "$comment" -j ACCEPT
  done

  netfilter-persistent save >/dev/null
  echo "  INPUT: 7946/tcp+udp (memberlist MetalLB) aceito de $src antes do REJECT da OCI (posicao $reject_pos)."
}

wait_for_device() {
  for attempt in $(seq 1 60); do
    if [ -b "$DEVICE" ]; then
      return 0
    fi
    echo "Aguardando $DEVICE ($attempt/60)..."
    sleep 5
  done

  echo "ERROR: block volume nao apareceu como $DEVICE."
  exit 1
}

configure_longhorn_volume() {
  wait_for_device

  if ! blkid "$DEVICE" >/dev/null 2>&1; then
    mkfs.ext4 -F -L longhorn-data "$DEVICE"
  fi

  local volume_uuid
  volume_uuid=$(blkid -s UUID -o value "$DEVICE")

  # O volume OCI pode crescer in-place via Terragrunt. Tenta a expansao online;
  # se o ext4 exigir fsck depois do detach/attach da OCI, para o K3s, desmonta,
  # corrige e expande offline antes de devolver o volume ao Longhorn.
  if ! resize2fs "$DEVICE"; then
    local mounted_target=""
    local resize_k3s_unit=""
    local fsck_rc=0

    mounted_target=$(findmnt -rn -S "UUID=$volume_uuid" -o TARGET || true)
    if systemctl is-active --quiet k3s; then
      resize_k3s_unit="k3s"
    elif systemctl is-active --quiet k3s-agent; then
      resize_k3s_unit="k3s-agent"
    fi

    if [ -n "$resize_k3s_unit" ]; then
      systemctl stop "$resize_k3s_unit"
      # shellcheck disable=SC2064 # captura agora a unit detectada acima.
      trap "systemctl start $resize_k3s_unit >/dev/null 2>&1 || true" EXIT
    fi
    if [ -n "$mounted_target" ]; then
      umount "$mounted_target"
    fi

    e2fsck -pf "$DEVICE" || fsck_rc=$?
    if [ "$fsck_rc" -gt 1 ]; then
      echo "ERROR: e2fsck falhou em $DEVICE (rc=$fsck_rc)."
      exit "$fsck_rc"
    fi
    resize2fs "$DEVICE"

    if [ -n "$mounted_target" ]; then
      mount "$mounted_target"
    fi
    if [ -n "$resize_k3s_unit" ]; then
      systemctl start "$resize_k3s_unit"
      trap - EXIT
    fi
  fi

  if findmnt -rn -S "UUID=$volume_uuid" -T "$LONGHORN_DIR" >/dev/null 2>&1; then
    echo "$DEVICE ja esta montado em $LONGHORN_DIR."
    return 0
  fi

  install -d -m 755 "$TEMP_MOUNT" "$LONGHORN_DIR"
  # Idempotente: uma execucao anterior interrompida depois do mount deixa o
  # dispositivo montado no TEMP_MOUNT, e `mount` de novo falharia com "already
  # mounted" — derrubando o script pelo set -e.
  if ! findmnt -rn -S "UUID=$volume_uuid" -T "$TEMP_MOUNT" >/dev/null 2>&1; then
    mount "$DEVICE" "$TEMP_MOUNT"
  else
    echo "$DEVICE ja estava montado em $TEMP_MOUNT (execucao anterior)."
  fi

  # Se houver K3s rodando, ele para para a copia sair consistente. Se nao
  # houver, nao ha o que parar nem o que migrar.
  #
  # A versao anterior fazia `until systemctl is-active --quiet k3s` sem limite,
  # e isso escondia duas suposicoes que deixaram de valer com o cluster em dois
  # nodes:
  #
  #   1. que este script roda sempre no server. Na danebola ele roda ANTES do
  #      join — o mount tem de existir antes do Longhorn — entao esperava por um
  #      k3s que ainda nao existia, para sempre. Travou o deploy de 04/09/2026.
  #   2. que o servico se chama `k3s`. No agent ele e `k3s-agent`, entao nem
  #      depois do join a condicao bateria.
  local k3s_unit=""
  if systemctl is-active --quiet k3s; then
    k3s_unit="k3s"
  elif systemctl is-active --quiet k3s-agent; then
    k3s_unit="k3s-agent"
  fi

  if [ -n "$k3s_unit" ]; then
    echo "Parando $k3s_unit para copiar $LONGHORN_DIR de forma consistente..."
    systemctl stop "$k3s_unit"
    # shellcheck disable=SC2064 # expansao imediata e intencional: o trap tem de
    # saber QUAL unit religar, mesmo se a variavel mudar depois.
    trap "systemctl start $k3s_unit >/dev/null 2>&1 || true" EXIT
  else
    echo "Nenhum k3s ativo; nada a migrar (node novo)."
  fi

  cp -a "$LONGHORN_DIR/." "$TEMP_MOUNT/"
  sync
  umount "$TEMP_MOUNT"

  sed -i '\|[[:space:]]/var/lib/longhorn[[:space:]]|d' /etc/fstab
  printf 'UUID=%s %s ext4 defaults,_netdev,nofail 0 2\n' \
    "$volume_uuid" "$LONGHORN_DIR" >> /etc/fstab
  mount "$LONGHORN_DIR"

  if [ -n "$k3s_unit" ]; then
    systemctl start "$k3s_unit"
    trap - EXIT
  fi
}

install_ssh_key
configure_application_firewall
configure_multipath
configure_pod_forward
configure_node_exporter_input
configure_metallb_memberlist_input
configure_longhorn_volume
pin_k3s_kubeconfig_mode
secure_kubeconfig
configure_security_updates

findmnt "$LONGHORN_DIR"
