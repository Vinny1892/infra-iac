# Host keys SSH dos hosts OCI K3s

O `deploy.sh` e o `get-kubeconfig.sh` usam `StrictHostKeyChecking=yes`. Eles não fazem TOFU: a chave coletada por `ssh-keyscan` só é aceita quando o SHA256 coincide com um fingerprint obtido por um canal vinculado ao OCID da instância.

## Canal confiável

Use **um** destes canais antes da primeira conexão SSH do script:

1. **Console serial OCI** (canal out-of-band do hipervisor): abra uma conexão de console para o OCID correto e obtenha o fingerprint da host key Ed25519 com `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub -E sha256`.
2. **OCI Bastion**: crie uma sessão para o OCID/IP privado correto, obtenha a chave Ed25519 pelo túnel e calcule o fingerprint com `ssh-keygen -lf - -E sha256`. A vinculação da sessão ao target é a âncora; não aceite um `ssh-keyscan` direto pela internet como prova.

Confira no Console OCI o nome e o OCID de `vm-regulus` e `danebola` antes de copiar os valores. Fingerprints começam com `SHA256:` e não são secretos.

## Execução idempotente em hosts existentes

```bash
export REGULUS_SSH_HOST_KEY_SHA256='SHA256:<fingerprint-obtido-no-console-ou-bastion>'
export DANEBOLA_SSH_HOST_KEY_SHA256='SHA256:<fingerprint-obtido-no-console-ou-bastion>'
bash deploy.sh configure-hosts
```

Esse modo não altera metadata, não reprovisiona instâncias e não rotaciona o node-token. Ele reaplica o script pós-boot, corrige o kubeconfig para modo `600`, religa `unattended-upgrades` e os timers `apt-daily`, e falha se as verificações finais não confirmarem esses estados.

O `get-kubeconfig.sh` exige `SSH_KEY`, `REGULUS_SSH_HOST_KEY_SHA256` e, se necessário, `REGULUS_SSH_PORT`.

## Replacement legítimo

Replacement troca a host key mesmo quando o IP reservado não muda. O primeiro `deploy.sh deploy` após a troca deve parar por divergência/ausência de fingerprint. Obtenha os novos fingerprints pelo console/Bastion, exporte-os e rode `deploy.sh deploy` novamente; os applies são idempotentes. Nunca “resolva” a divergência removendo `known_hosts` ou usando `StrictHostKeyChecking=no` — isso transforma IP reservado em crachá para qualquer MITM.
