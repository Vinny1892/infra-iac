# Backup remoto do mercurio (`/opt/data` → OCI `lab-mercurio-backup`)

Fonte: `oci/tenancy/regulus/us_ashburn_1/applications/compute/mercurio/scripts/mercurio-backup/`.
Desenho: parecer `t_785ee072`, seção 5. Bucket, retention e lifecycle: unit
`oci/tenancy/regulus/us_ashburn_1/identity/object-storage` (apply do dono,
verificado em `t_a2cc4945`).

## O que é

| Item | Valor |
|---|---|
| Quando | diário, 04:17 UTC (+ até 20 min aleatórios), `Persistent=true` |
| Onde | `daily/mercurio-<UTC>.tar.zst.gpg`; a primeira execução de cada 7 dias também grava `weekly/…` |
| Formato | `tar` → `zstd -12 --long=27` → `gpg --encrypt` (OpenPGP, cv25519) |
| Chave | pública versionada em `backup-pubkey.asc` (fingerprint `84CD4CAC…FEB8C`, fixado no script); privada e passphrase só em `op://Lab-IAC/AI Memory Backup GPG` |
| Autenticação OCI | instance principal do mercurio. **Nenhuma chave estática.** |
| Escrita | um único PUT `--no-multipart --no-overwrite`. O Leo só tem INSPECT/READ/CREATE no bucket |
| Retenção | retention rule de 7 dias (sem lock): ninguém apaga nem sobrescreve. Lifecycle: `daily/` em 8 d e `weekly/` em 29 d |
| Teto | o script aborta **sem enviar** se o objeto passar de 200 MB. São no máximo ~10 diários + 5 semanais = 15 × 200 MB = 3 GB |
| Restore de teste | semanal (domingo 06:07 UTC), `mercurio-backup-verify.timer` |

**Entra:** tudo em `/opt/data`: profiles (`state.db`, memórias, skills, config), `kanban.db`, `kanban/`, `memories/`, `skills/`, `cron/`, `.env`, `auth.json`, `.ssh/`, `.kube/config`, etc.

**Fica de fora** (reconstruível ou cópia viva): `.cache/`, `.local/`, `.npm/`, `go/`, `tools/`, `.terraform.d/`, `.rancher/`, `.tflint.d/`, `.rustup/`, `.cargo/`, `runtime/`, `image_cache/`, `audio_cache/`, `bin/tirith` (binário reinstalável), `*/skills/.curator_backups/` (tarballs das próprias skills, já incluídas), `kanban/boards/*/workspaces/` (scratch e clones dos cards, que vêm do GitHub), `backups/hermes-*` (snapshot local de upgrade, que já é cópia de `/opt/data`), `bin/render-engine.*` e `bin/render-worker.*` (versões antigas, reconstruíveis pela tag; o binário atual entra), `.disk_reserve` (arquivo de reserva de espaço) e `Documents/*/videos/*/{build,out}/` (render intermediário e final dos vídeos, refeitos a partir das fontes da mesma pasta; o vídeo entregue fica em `prontos/`, que entra). Também ficam de fora, em qualquer nível: `workspace/`, `cache/`, `scratch/`, `.worktrees/`, `node_modules/`, `.venv/`, `venv/`, `lsp/`, `index-cache/`, `scan-cache/`, `state-snapshots/`, `__pycache__/`, `*.bak*`, cópias manuais de banco `*.db.pre-*`, logs rotacionados `*.log.N`, `models_dev_cache.json`, `*-wal`, `*-shm` e `*-journal`. A lista está em um só lugar: `select_paths()`.

**Contagem:** a metadata `files` vem do `--index-file` do tar, ou seja, do que foi de fato gravado. Um arquivo que o `find` listou e sumiu antes do tar não entra na conta, por exemplo uma sessão efêmera do `.claude/sessions`. Sem isso, o `verify` reprovaria um backup bom. O primeiro objeto (`daily/mercurio-20261214T051920Z`) foi gravado antes dessa correção e declara 5 arquivos a mais do que contém.

**SQLite:** cada arquivo com cabeçalho `SQLite format 3` vira um snapshot com `VACUUM INTO`, numa única transação de leitura. O `.backup` do CLI copia de 100 em 100 páginas e recomeça a cada escrita de outra conexão. No `state.db` do Hermes, que é escrito o tempo todo, ele nunca terminou.

**FTS derivado fora da cópia:** na cópia, e só nela, o script apaga as tabelas virtuais `messages_fts*` e os triggers delas, e depois roda `VACUUM`. O banco vivo não é tocado. Esses índices são reconstruíveis a partir de `messages` e ocupavam 65% do `state.db` raiz: 376 MB caíram para 131 MB, e o trigram quase não comprime. Só o `state.db` raiz, comprimido, passou de ~190 MB para 28,8 MB. No restore não há passo manual: no primeiro `SessionDB()`, o Hermes vê os triggers FTS faltando, recria as tabelas e reindexa (`hermes_state.py`, `triggers_need_repair` → `_rebuild_fts_indexes`). Medido em 2026-12-30 com uma cópia do `state.db` do atlas: 9010/9010 linhas em `messages_fts` e em `messages_fts_trigram`, 6 triggers, 34 s para abrir. Para desligar: `MERCURIO_BACKUP_STRIP_FTS=0`.

## Instalação (sem root, sem passo do Vinícius)

```bash
bash oci/tenancy/regulus/us_ashburn_1/applications/compute/mercurio/scripts/mercurio-backup/install-mercurio-backup.sh
```

O comando roda como `hermes`. Instala o `oci-cli==3.98.0` via `uv tool`, copia o script e a chave pública para `~/.local/lib/mercurio-backup/` e habilita os timers **de usuário** em `~/.config/systemd/user/`. É idempotente: depois de mudar algo no repo, basta rodar de novo.

Timer de usuário funciona sem linger porque o `hermes-gateway.service` declara `Wants=user@10000.service`. O systemd do hermes sobe no boot junto com o gateway. O instalador confere isso e falha se deixar de valer.

## Operação

```bash
export XDG_RUNTIME_DIR=/run/user/$(id -u)
systemctl --user list-timers 'mercurio-backup*'
systemctl --user start mercurio-backup.service        # rodar agora (pula se já houver daily de hoje)
journalctl --user -u mercurio-backup.service -n 50
cat ~/.local/state/mercurio-backup/last.json          # status, nome, bytes, sha256, contagem
~/.local/lib/mercurio-backup/mercurio-backup.sh list  # o que entraria, sem enviar
```

Falha = unit `failed` (`systemctl --user --failed`) e `last.json` com `status != ok`. Exit 3 significa teto estourado: revise as exclusões, porque provavelmente entrou algo novo grande em `/opt/data`.

## Restore

### Teste (scratch, não toca em nada)

```bash
~/.local/lib/mercurio-backup/mercurio-backup.sh verify            # daily mais recente
~/.local/lib/mercurio-backup/mercurio-backup.sh verify --keep daily/mercurio-<UTC>.tar.zst.gpg
```

Esse comando baixa o objeto, confere o sha256 da metadata e prova que é OpenPGP cifrado para a subchave de backup. Depois decifra com a chave lida do 1Password, num keyring descartável em `$XDG_RUNTIME_DIR` (tmpfs), e extrai em `~/.cache/mercurio-backup/verify.*/restore`. Por fim roda `PRAGMA integrity_check` em cada banco e compara três contagens de arquivos: metadata, `tar -t` e disco. Sem `--keep`, apaga o scratch. Com `--keep`, **apague você**, porque o diretório tem `.env` em claro.

### Real (mercurio perdido ou `/opt/data` corrompido)

Pré-requisito: o `op` autenticado com acesso de leitura ao `Lab-IAC` e uma identidade com OBJECT_READ no bucket (o instance principal de um mercurio novo, ou o dono).

```bash
NS=$(oci os ns get --query data --raw-output)
oci os object list -bn lab-mercurio-backup -ns "$NS" --all --fields name,size,timeCreated
oci os object get  -bn lab-mercurio-backup -ns "$NS" --name daily/mercurio-<UTC>.tar.zst.gpg --file /tmp/m.gpg

export GNUPGHOME=$(mktemp -d /run/user/$(id -u)/gpg.XXXXXX)
op read "op://Lab-IAC/AI Memory Backup GPG/private_key" |
  gpg --batch --pinentry-mode loopback --passphrase-fd 3 --import 3< <(op read "op://Lab-IAC/AI Memory Backup GPG/passphrase")
gpg --batch --pinentry-mode loopback --passphrase-fd 3 --decrypt /tmp/m.gpg \
    3< <(op read "op://Lab-IAC/AI Memory Backup GPG/passphrase") |
  zstd -d --long=27 | tar -C /opt/data.restore --numeric-owner -xf -
gpgconf --kill gpg-agent; rm -rf "$GNUPGHOME" /tmp/m.gpg
```

Depois, com o gateway **parado**: confira `PRAGMA integrity_check` dos `.db`, mova `/opt/data.restore` para o lugar de `/opt/data` e preserve `workspace/`, que não está no backup e vem do GitHub. Na primeira subida, o gateway reconstrói o FTS de cada `state.db` (dezenas de segundos por perfil); a busca de sessões só fica completa depois disso. Os caches e toolchains excluídos se recriam sozinhos ou pelo instalador.

`--long=27` é obrigatório no `zstd -d`: sem ele, a descompressão recusa a janela de 128 MB.

## Por que gpg e não age (o parecer sugeria age)

O token 1Password do mercurio é **somente leitura** no `Lab-IAC`, então não dá para gravar uma identidade age nova. O par `AI Memory Backup GPG` já é a chave permanente de backup cifrado do lab. O host só precisa da parte pública, e o `gpg` já vem na imagem. Não há credencial nova, nem de nuvem nem no cofre.

## Prova de append-only

Com o mesmo instance principal que grava:

```bash
oci os object delete -bn lab-mercurio-backup -ns "$NS" --name <obj> --force
#   404 BucketNotFound "... or you are not authorized" (sem OBJECT_DELETE)
oci os object put -bn lab-mercurio-backup -ns "$NS" --name <obj> --file x --force --no-multipart
#   403 RetentionRuleViolation "The operation was blocked by a retention rule."
```

Medido em 2026-12-14 no objeto `daily/mercurio-20261214T054751Z`, que continuou com o mesmo tamanho e sha256 depois das duas tentativas. Além da policy (sem OBJECT_OVERWRITE/DELETE), a retention rule de 7 dias bloqueia delete e overwrite até para quem tem a permissão.

**Armadilha do oci-cli 3.98:** quando `put --no-overwrite` encontra o nome ocupado, ele sai com **0 e não envia nada**. Por isso o `put_object` confere, depois do PUT, o tamanho e o `opc-meta-sha256` com um HEAD. Se o nome já existia, o backup falha alto em vez de anunciar sucesso.

## Medições (2026-12-14)

| | |
|---|---|
| Primeira execução (`mercurio-backup.service`, TriggeredBy timer) | 191,5 MB, 7723 arquivos, 38 SQLite, ~3,5 min |
| Depois das exclusões extras (`index-cache`, `.curator_backups`, logs rotacionados, `tirith`) | **127,5 MB**, 7716 arquivos, 38 SQLite, ~2 min |
| Restore de teste (`mercurio-backup-verify.service`) | 38/38 `integrity_check ok`; metadata = tar = disco = 7716 |
| Projeção no bucket | ≤ ~10 daily + 5 weekly ≈ 15 × 128 MB ≈ 1,9 GB (teto 3 GB garantido pelos 200 MB/objeto) |

## Medições (2026-12-30, t_e4a3a1f3)

O backup falhou com exit 3 de 15/12 a 30/12, com objetos entre 1,42 e 2,17 GB. Os daily/ expiraram e o verify de 27/12 não achou objeto. Dry-run sem envio, com o mesmo pipeline:

| | Objeto |
|---|---|
| Script de 14/12 (5,42 GB brutos selecionados) | 1.708.710.357 B (timer de 30/12) |
| + exclusões de arquivo (workspaces do kanban, `backups/hermes-*`, `*.db.pre-*`, binários versionados, `.disk_reserve`) | 311.477.661 B |
| + FTS derivado fora da cópia do SQLite | 201.552.015 B |
| + render `build/` e `out/` dos vídeos | **168.314.771 B**, 11375 arquivos, 40 SQLite |

A folga é de 16% e o `state.db` cresce com o uso. Se voltar a encostar no teto, a próxima alavanca é o tamanho de `messages`, não o teto (decisão do Leo).
