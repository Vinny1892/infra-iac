#!/usr/bin/env bash
# Endurecimento pos-boot do mercurio. Roda COMO ROOT no proprio mercurio:
#
#   ssh -p <porta local> ubuntu@127.0.0.1 'sudo bash -s' < harden-mercurio-host.sh
#
# A 62222 nao e aberta para a internet: de fora, abra antes uma sessao de port
# forwarding do OCI Bastion ate o IP privado do mercurio, porta 62222.
#
# Existe porque o agente que vive no mercurio NAO tem root nele (o container
# roda com no-new-privileges), e o user_data da instancia nao pode mudar:
# metadata nova forca REPLACEMENT na OCI e apagaria o /opt/data.
#
# Faz quatro coisas, todas idempotentes:
#   1. sshd so com KEX pos-quantico (sntrup761x25519) e host key ed25519 — o
#      mesmo drop-in que o `deploy.sh ssh-crypto` poe na regulus e na danebola;
#   2. religa unattended-upgrades e os timers apt-daily (sem o needrestart
#      reiniciar o Hermes), que o user_data desliga
#      no primeiro boot (corrida do lock do apt) e nunca devolvia (achado M8c);
#   3. remove pins obsoletos de *.vinny.dev.br no /etc/hosts. O de
#      grafana-mcp apontava para um IP privado antigo da regulus e deixava o MCP
#      do Grafana inacessivel; alem disso, o Traefik agora so aceita ML-KEM, que
#      o OpenSSL 3.0 daqui nao fala, entao o caminho tem de ser pelo Cloudflare;
#   4. zram (swap comprimido em RAM, sem disco) e earlyoom. Em 18/12/2026 um
#      render de video do Leo levou o commit a 131% da RAM (1 vCPU, 6 GB, sem
#      swap): o kernel ficou descartando cache por ~1h20, o OOM killer nunca
#      agiu e a VM so voltou com reset pela OCI. O zram da folga para picos; o
#      earlyoom mata o maior processo antes do travamento, nao o sshd.
#
# A validacao do sshd e local e nao precisa de chave: a troca de chaves
# acontece antes da autenticacao, entao "Permission denied" prova que o KEX
# pos-quantico passou e "no matching key exchange method" prova que o
# classico foi recusado. Dead man's switch de 3 min como nos outros hosts.
set -euo pipefail

PQ_KEX="sntrup761x25519-sha512@openssh.com"
DROPIN=/etc/ssh/sshd_config.d/10-pqc.conf
PORT=$(sshd -T | awk '/^port /{print $2; exit}')
# Com ssh.socket a porta real vem do socket, nao do sshd_config.
if systemctl is-active --quiet ssh.socket; then
  PORT=$(systemctl show ssh.socket -p Listen --value | grep -o '0.0.0.0:[0-9]*' | head -1 | cut -d: -f2)
fi

echo "==> /etc/hosts"
if grep -qE '^[^#].*\.vinny\.dev\.br' /etc/hosts; then
  cp -a /etc/hosts "/etc/hosts.bak.$(date +%Y%m%d%H%M%S)"
  sed -i -E '/^[^#].*\.vinny\.dev\.br/d' /etc/hosts
  echo "  pins de *.vinny.dev.br removidos (backup ao lado)."
else
  echo "  nenhum pin de *.vinny.dev.br."
fi

echo "==> atualizacoes automaticas"
# O runcmd do cloud-init so roda no primeiro boot, entao religar aqui persiste.
# Antes do enable: janela com Persistent=false e apt em prioridade idle. Com o
# Persistent=true do Ubuntu, religar os timers dispara na hora o catch-up de
# meses de patches; foi o que saturou a danebola (1 OCPU) no incidente
# t_97e86149, e o mercurio tambem tem 1 OCPU e hospeda os agentes.
for unit in apt-daily apt-daily-upgrade; do
  mkdir -p "/etc/systemd/system/$unit.timer.d" "/etc/systemd/system/$unit.service.d"
  printf '%s\n' '[Service]' 'Nice=19' 'IOSchedulingClass=idle' 'CPUWeight=10' 'IOWeight=10' \
    > "/etc/systemd/system/$unit.service.d/50-throttle.conf"
done
printf '%s\n' '[Timer]' 'OnCalendar=' 'OnCalendar=*-*-* 03:30:00' 'RandomizedDelaySec=30m' 'Persistent=false' \
  > /etc/systemd/system/apt-daily.timer.d/50-window.conf
printf '%s\n' '[Timer]' 'OnCalendar=' 'OnCalendar=*-*-* 06:30:00' 'RandomizedDelaySec=10m' 'Persistent=false' \
  > /etc/systemd/system/apt-daily-upgrade.timer.d/50-window.conf
# O needrestart do 24.04 reinicia sozinho, depois de cada lib atualizada, os
# servicos que a usam. Em 19/12/2026, no catch-up de ~190 pacotes, isso
# derrubou o gateway do Hermes 4 vezes em 15 min, matando os turnos em curso.
# Os servicos do Hermes so entram na lista; quem os reinicia e o operador.
mkdir -p /etc/needrestart/conf.d
printf '%s\n' '# harden-mercurio-host.sh: nao reiniciar o Hermes sozinho' \
  '$nrconf{override_rc}{qr(^hermes-)} = 0;' > /etc/needrestart/conf.d/50-mercurio-hermes.conf
perl -c /etc/needrestart/conf.d/50-mercurio-hermes.conf >/dev/null 2>&1 || { echo "ERROR: conf do needrestart invalida."; exit 1; }
systemctl daemon-reload
systemctl enable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer
for unit in unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer; do
  systemctl is-enabled --quiet "$unit" || { echo "ERROR: $unit nao esta enabled."; exit 1; }
  systemctl is-active --quiet "$unit" || { echo "ERROR: $unit nao esta ativo."; exit 1; }
done
echo "  unattended-upgrades e timers apt enabled e ativos."

echo "==> sshd (porta $PORT)"
systemd-run --unit=mercurio-pqc-rollback --on-active=180 \
  /bin/sh -c "rm -f $DROPIN; systemctl restart ssh" >/dev/null
printf '%s\n' \
  "KexAlgorithms $PQ_KEX" \
  "HostKey /etc/ssh/ssh_host_ed25519_key" \
  "HostKeyAlgorithms ssh-ed25519,ssh-ed25519-cert-v01@openssh.com" \
  > "$DROPIN"
sshd -t
systemctl restart ssh
sleep 2

KNOWN_HOSTS=$(mktemp "${TMPDIR:-/tmp}/mercurio-known-hosts.XXXXXX")
trap 'rm -f "$KNOWN_HOSTS"' EXIT
chmod 600 "$KNOWN_HOSTS"
# A validacao e contra loopback: fixa diretamente a chave publica local em vez
# de confiar numa coleta pela rede, mesmo sendo a rede local.
printf '[127.0.0.1]:%s %s\n' "$PORT" "$(cat /etc/ssh/ssh_host_ed25519_key.pub)" > "$KNOWN_HOSTS"
O=(-p "$PORT" -o BatchMode=yes -o LogLevel=INFO -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$KNOWN_HOSTS" -o ConnectTimeout=5 -o PreferredAuthentications=none)
pos=$(ssh "${O[@]}" -o KexAlgorithms="$PQ_KEX" nobody@127.0.0.1 true 2>&1 || true)
neg=$(ssh "${O[@]}" -o KexAlgorithms=curve25519-sha256 nobody@127.0.0.1 true 2>&1 || true)
case "$pos" in *"Permission denied"*) ;; *) echo "ERROR: KEX pos-quantico nao passou: $pos"; echo "rollback em ate 3 min."; exit 1;; esac
case "$neg" in *"no matching key exchange method"*) ;; *) echo "ERROR: KEX classico ainda aceito."; echo "rollback em ate 3 min."; exit 1;; esac

systemctl stop mercurio-pqc-rollback.timer 2>/dev/null || true
systemctl reset-failed mercurio-pqc-rollback.timer 2>/dev/null || true
echo "OK: sshd do mercurio so aceita $PQ_KEX, host key ed25519."

echo "==> memoria (zram + earlyoom)"
export DEBIAN_FRONTEND=noninteractive
if ! dpkg -s systemd-zram-generator earlyoom >/dev/null 2>&1; then
  apt-get -o DPkg::Lock::Timeout=300 update -q
  apt-get -o DPkg::Lock::Timeout=300 install -y --no-install-recommends systemd-zram-generator earlyoom
fi
printf '%s\n' '[zram0]' 'zram-size = ram / 2' 'compression-algorithm = zstd' 'swap-priority = 100' \
  > /etc/systemd/zram-generator.conf
# Com zram, swap e barato: swappiness alta e sem readahead de pagina.
printf '%s\n' 'vm.swappiness = 100' 'vm.page-cluster = 0' > /etc/sysctl.d/90-zram.conf
sysctl -q --system
# Mata quando sobrar menos de 8% de RAM E menos de 15% de swap. Sem --avoid
# para `(sd-pam)` (3 MiB, nao libera nada) e `hermes` (comm do gateway), o
# dry-run do earlyoom 1.7 no mercurio escolhia os dois antes do ffmpeg do render.
printf '%s\n' "EARLYOOM_ARGS=\"-r 3600 -m 8 -s 15 --avoid '^(sshd|systemd|systemd-journal|systemd-logind|dbus-daemon|[(]sd-pam[)]|hermes)\$' --prefer '^(ffmpeg|chrome|chromium)\$'\"" \
  > /etc/default/earlyoom
systemctl daemon-reload
systemctl start systemd-zram-setup@zram0.service
systemctl enable --quiet earlyoom
systemctl restart earlyoom
swapon --show=NAME --noheadings | grep -qx /dev/zram0 || { echo "ERROR: zram0 nao virou swap."; exit 1; }
systemctl is-active --quiet earlyoom || { echo "ERROR: earlyoom nao esta ativo."; exit 1; }
echo "  zram0 de $(swapon --show=SIZE --noheadings /dev/zram0) e earlyoom ativos."
