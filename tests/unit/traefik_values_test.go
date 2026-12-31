//go:build unit

package unit

import (
	"path/filepath"
	"reflect"
	"testing"
)

// Faixas oficiais da Cloudflare (https://www.cloudflare.com/ips-v4 e
// https://www.cloudflare.com/ips-v6, conferidas em 2026-12-13). Se a
// Cloudflare publicar faixas novas, atualize aqui e em values/traefik.yaml.
var cloudflareRanges = []any{
	"173.245.48.0/20",
	"103.21.244.0/22",
	"103.22.200.0/22",
	"103.31.4.0/22",
	"141.101.64.0/18",
	"108.162.192.0/18",
	"190.93.240.0/20",
	"188.114.96.0/20",
	"197.234.240.0/22",
	"198.41.128.0/17",
	"162.158.0.0/15",
	"104.16.0.0/13",
	"104.24.0.0/14",
	"172.64.0.0/13",
	"131.0.72.0/22",
	"2400:cb00::/32",
	"2606:4700::/32",
	"2803:f800::/32",
	"2405:b500::/32",
	"2405:8100::/32",
	"2a06:98c0::/29",
	"2c0f:f248::/32",
}

func traefikValues(t *testing.T) map[string]any {
	t.Helper()
	docs := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "values", "traefik.yaml"))
	if len(docs) != 1 {
		t.Fatalf("values/traefik.yaml: want 1 YAML document, got %d", len(docs))
	}
	return docs[0]
}

// O Traefik so preserva o X-Forwarded-Proto que chega da Cloudflare (o
// esquema que o visitante usou) quando a conexao vem de um IP confiavel; de
// qualquer outro IP ele apaga os X-Forwarded-* e regrava com o esquema da
// conexao Cloudflare -> origin. Sem isso, um redirectScheme loopa em Flexible
// e nunca dispara em Full/Strict.
func TestTraefikTrustsOnlyCloudflareForwardedHeaders(t *testing.T) {
	t.Parallel()
	values := traefikValues(t)
	for _, ep := range []string{"web", "websecure"} {
		fh := dig(values, "ports", ep, "forwardedHeaders")
		if fh == nil {
			t.Errorf("ports.%s.forwardedHeaders missing", ep)
			continue
		}
		if insecure := dig(fh, "insecure"); insecure == true {
			t.Errorf("ports.%s.forwardedHeaders.insecure must not be true: any client could spoof X-Forwarded-*", ep)
		}
		got, _ := dig(fh, "trustedIPs").([]any)
		if !reflect.DeepEqual(got, cloudflareRanges) {
			t.Errorf("ports.%s.forwardedHeaders.trustedIPs = %v, want exactly the official Cloudflare ranges %v", ep, got, cloudflareRanges)
		}
	}
}

// Ninguem fora da Cloudflare pode virar "confiavel": nada de 0.0.0.0/0, ::/0
// ou faixas privadas nos entrypoints HTTP.
func TestTraefikTrustedIPsHaveNoCatchAll(t *testing.T) {
	t.Parallel()
	values := traefikValues(t)
	for _, ep := range []string{"web", "websecure"} {
		ips, _ := dig(values, "ports", ep, "forwardedHeaders", "trustedIPs").([]any)
		for _, ip := range ips {
			switch ip {
			case "0.0.0.0/0", "::/0", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16":
				t.Errorf("ports.%s.forwardedHeaders.trustedIPs must not contain %v", ep, ip)
			}
		}
	}
}

// Trava o que ja existia e nao pode regredir com a mudanca acima.
func TestTraefikKeepsHostPortsAndPostQuantumTLS(t *testing.T) {
	t.Parallel()
	values := traefikValues(t)
	checks := map[string][2]any{
		"web hostPort":       {dig(values, "ports", "web", "hostPort"), 80},
		"websecure hostPort": {dig(values, "ports", "websecure", "hostPort"), 443},
		"tls minVersion":     {dig(values, "tlsOptions", "default", "minVersion"), "VersionTLS13"},
	}
	for name, c := range checks {
		if c[0] != c[1] {
			t.Errorf("traefik values %s = %v, want %v", name, c[0], c[1])
		}
	}
	// TLSOption default: so grupos com ML-KEM, nenhuma curva classica pura.
	wantCurves := []any{"X25519MLKEM768", "SecP384r1MLKEM1024", "SecP256r1MLKEM768"}
	if got, _ := dig(values, "tlsOptions", "default", "curvePreferences").([]any); !reflect.DeepEqual(got, wantCurves) {
		t.Errorf("traefik tlsOptions.default.curvePreferences = %v, want exactly %v", got, wantCurves)
	}
}

// O chart 42.3.1+ recusa service.type (schema) e le o tipo de service.spec.
// Sem LoadBalancer o MetalLB nao publica IP no Ingress status e o
// external-dns para de criar registros.
func TestTraefikServiceIsLoadBalancer(t *testing.T) {
	t.Parallel()
	values := traefikValues(t)
	if got := dig(values, "service", "spec", "type"); got != "LoadBalancer" {
		t.Errorf("traefik values service.spec.type = %v, want LoadBalancer", got)
	}
	if got := dig(values, "service", "type"); got != nil {
		t.Errorf("traefik values service.type = %v: removed in chart 42.3.1, use service.spec.type", got)
	}
}

// O upload em pedacos do Bifrost manda PUTs de ate ~33 MB e precisa de >= 10
// min por requisicao; o padrao do Traefik v3 (readTimeout=60s) corta antes em
// conexao lenta. So o readTimeout do websecure muda: writeTimeout/idleTimeout
// ficam no padrao e o entrypoint web (so redireciona) nao ganha timeout longo.
func TestTraefikWebsecureReadTimeoutForChunkedUploads(t *testing.T) {
	t.Parallel()
	values := traefikValues(t)
	rt := dig(values, "ports", "websecure", "transport", "respondingTimeouts")
	if got := dig(rt, "readTimeout"); got != "600s" {
		t.Errorf("ports.websecure.transport.respondingTimeouts.readTimeout = %v, want 600s", got)
	}
	for _, k := range []string{"writeTimeout", "idleTimeout"} {
		if got := dig(rt, k); got != nil {
			t.Errorf("ports.websecure.transport.respondingTimeouts.%s = %v, want unset (Traefik default)", k, got)
		}
	}
	if got := dig(values, "ports", "web", "transport", "respondingTimeouts"); got != nil {
		t.Errorf("ports.web.transport.respondingTimeouts = %v, want unset", got)
	}
}
