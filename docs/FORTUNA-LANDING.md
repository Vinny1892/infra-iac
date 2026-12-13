# Landing FORTUNA — https://fortuna.vinny.dev.br

Site estático público servido pelo k3s OCI. Tudo via GitOps: a Application
`fortuna` (project `oci-workloads`) sincroniza
`oci/tenancy/regulus/us_ashburn_1/applications/k3s/argocd/manifests/fortuna/`.

## O que roda

| Recurso | Detalhe |
|---|---|
| Deployment `fortuna` | `nginxinc/nginx-unprivileged:1.30.6-alpine` pinado por digest de índice multi-arch (contém linux/arm64). 1 réplica, UID/GID 101, `runAsNonRoot`, seccomp `RuntimeDefault`, rootfs read-only, `drop: [ALL]`, sem escalada, sem token de ServiceAccount. Requests 10m/16Mi, limits 100m/64Mi. Probes HTTP em `/healthz`. |
| ConfigMap `fortuna-site` | `index.html` + `curva10.svg` (montado em `assets/`). |
| ConfigMap `fortuna-nginx` | `default.conf`: porta 8080, `server_tokens off`, CSP autocontida e headers de segurança, `/healthz`. |
| Service `fortuna` | ClusterIP 80 → 8080. |
| Certificate `fortuna-vinny-dev-br` | ClusterIssuer `letsencrypt-prod` (DNS-01 Cloudflare), Secret `fortuna-tls`. |
| Ingress `fortuna` | `ingressClassName: traefik`; o external-dns cria o A proxied no Cloudflare. Middleware `fortuna-redirect-https@kubernetescrd`. |
| Middleware `redirect-https` | `redirectScheme` https permanente (301 em GET, 308 nos demais). Só o Ingress da Fortuna o usa. |
| NetworkPolicy | `default-deny-all` + `fortuna`: entrada só de pods do Traefik na 8080; **egress vazio**. |

Namespace criado pela Application com PSA `restricted` (enforce/warn/audit)
via `managedNamespaceMetadata`. Sem PVC, sem LoadBalancer, sem serviço pago:
reaproveita Traefik, cert-manager e external-dns. Custo incremental: zero.

## Atualizar o conteúdo

A fonte é o repo `fortuna`, `docs/site/`. O ConfigMap é cópia byte a byte;
regenere com o comando do cabeçalho de `configmap-site.yaml` e confira:

```bash
yq '.data["index.html"] | @base64' configmap-site.yaml | base64 -d | sha256sum
sha256sum <fortuna>/docs/site/index.html
```

HTML/SVG novos chegam ao pod sem rollout (volume de ConfigMap sem `subPath`,
o kubelet atualiza em ~1 min). Mudança em `fortuna-nginx` exige incrementar a
annotation `fortuna.vinny.dev.br/nginx-config-revision` do Deployment — o
nginx só lê a config no start.

O site é autocontido: não carrega fontes, imagens ou scripts de terceiros. Se um
recurso externo for introduzido no futuro, ele precisa ser justificado e entrar
na CSP de `configmap-nginx.yaml`; caso contrário o navegador o bloqueia.

**`Cache-Control: no-transform` é obrigatório.** A zona tem o Rocket Loader
ligado: na borda, o Cloudflare troca o `type` do `<script>` inline e injeta
`/cdn-cgi/.../rocket-loader.min.js`, que a CSP bloqueia. O script de reveal
não roda e todas as seções `.reveal` ficam com opacity 0, ou seja, página em
branco com HTTP 200 e pod saudável. Para conferir, compare o sha256 do HTML
servido em `https://fortuna.vinny.dev.br/` com o da fonte: precisam ser
iguais. O sha de dentro do pod não serve, porque a reescrita acontece depois
dele.

## Redirect http → https (no Traefik, não na zona)

`http://fortuna.vinny.dev.br/` responde `301 Location: https://fortuna.vinny.dev.br/`
a partir do Traefik. O Middleware `redirect-https` decide o esquema atual pelo
`X-Forwarded-Proto` (Traefik v3.7, `pkg/middlewares/redirect/redirect_scheme.go`:
o header tem precedência sobre `req.TLS`).

O detalhe que faz isso funcionar é o `forwardedHeaders.trustedIPs` dos
entrypoints `web` e `websecure` em `values/traefik.yaml`, com as faixas oficiais
da Cloudflare (`https://www.cloudflare.com/ips-v4` e `ips-v6`). Sem ele, o
Traefik apaga o `X-Forwarded-Proto` de quem não é confiável e regrava com o
esquema da conexão Cloudflare → origin, e aí:

- em **Flexible** a Cloudflare sempre chega por http → redirect em loop;
- em **Full/Strict** a Cloudflare sempre chega por https → o redirect nunca dispara.

Com a confiança, o header é o esquema que o **visitante** usou e o redirect é
correto nos dois modos. Cliente que bate direto no IP da origem não está na
lista e não consegue forjar `X-Forwarded-*`.

Se a Cloudflare publicar faixas novas, atualize `values/traefik.yaml` e
`tests/unit/traefik_values_test.go` juntos. Faixa faltando significa, para
visitas que entrem por ela, redirect em loop (Flexible) ou ausente
(Full/Strict); não há exposição de segurança.

Efeito colateral: o `X-Forwarded-For` da Cloudflare passa a ser preservado, e
o rate limit do `mcp` (`ipStrategy.depth: 1`) agora enxerga o cliente real em
vez de um único balde global.

## TLS no Cloudflare

O host está no ruleset `k3s-origin-full-strict` da unit
`oci/tenancy/regulus/us_ashburn_1/applications/k3s/dns` (Full strict + PQC
até o Traefik). Essa unit é Terraform, não GitOps: aplicar exige o token
`op://Lab-IAC/Cloudflare API Token/credential`. Enquanto não for aplicada, o
host funciona, mas o trecho Cloudflare → origin fica no modo global da zona
(Flexible, HTTP).

## Testes

`tests/unit/fortuna_landing_test.go` (Application, Deployment, ConfigMaps,
Ingress/Certificate, redirect, NetworkPolicy e ruleset),
`tests/unit/traefik_values_test.go` (faixas Cloudflare confiáveis, hostPorts e
TLS pós-quântico) e
`tests/unit/argocd_appprojects_test.go` (allowlist do `oci-workloads`).

```bash
make test-unit
```
