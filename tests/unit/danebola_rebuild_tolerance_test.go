//go:build unit

package unit

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"testing"
)

// A danebola tem 1 OCPU. No rolling reboot de 15/12/2026 o rebuild do
// Longhorn saturou a CPU e derrubou os probes curtos do speaker do MetalLB e
// do engine-image (t_d6eeede1, t_25fdd028). Estes testes travam a tolerancia
// para o proximo reboot nao repetir a cascata.

func seedHelmsMainTF(t *testing.T) string {
	t.Helper()
	_, filename, _, _ := runtime.Caller(0)
	repoRoot := filepath.Dir(filepath.Dir(filepath.Dir(filename)))
	raw, err := os.ReadFile(filepath.Join(repoRoot, "organisms", "oci", "k3s", "helms", "main.tf"))
	if err != nil {
		t.Fatal(err)
	}
	return string(raw)
}

// seedHelmRelease devolve o bloco `resource "helm_release" "<name>"` do seed.
func seedHelmRelease(t *testing.T, name string) string {
	t.Helper()
	src := seedHelmsMainTF(t)
	start := strings.Index(src, fmt.Sprintf("resource \"helm_release\" %q {", name))
	if start < 0 {
		t.Fatalf("helm_release.%s not found in seed main.tf", name)
	}
	block := src[start:]
	if end := strings.Index(block[1:], "\nresource \""); end >= 0 {
		block = block[:end+1]
	}
	return block
}

func asInt(v any) (int, bool) {
	switch n := v.(type) {
	case int:
		return n, true
	case int64:
		return int(n), true
	case float64:
		return int(n), true
	}
	return 0, false
}

func TestMetalLBSpeakerProbesTolerateSaturatedNode(t *testing.T) {
	t.Parallel()
	docs := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "values", "metallb.yaml"))
	if len(docs) != 1 {
		t.Fatalf("values/metallb.yaml: want 1 YAML document, got %d", len(docs))
	}
	for _, probe := range []string{"livenessProbe", "readinessProbe"} {
		timeout, _ := asInt(dig(docs[0], "speaker", probe, "timeoutSeconds"))
		failures, _ := asInt(dig(docs[0], "speaker", probe, "failureThreshold"))
		if timeout < 5 {
			t.Errorf("speaker.%s.timeoutSeconds = %d, want >= 5 (1s derrubou o speaker 18x na danebola)", probe, timeout)
		}
		if failures < 5 {
			t.Errorf("speaker.%s.failureThreshold = %d, want >= 5", probe, failures)
		}
	}
	if enabled := dig(docs[0], "frrk8s", "enabled"); enabled != false {
		t.Errorf("frrk8s.enabled = %v, want false (seed desliga o FRR-K8s)", enabled)
	}
}

// O seed instala o MetalLB antes do ArgoCD e a Application assume depois. Se
// divergirem, o selfHeal reverte o seed e um cluster recriado nasce com os
// probes antigos ate o primeiro sync.
func TestMetalLBSeedAndArgoInPair(t *testing.T) {
	t.Parallel()
	seed := seedHelmRelease(t, "metallb")

	version := regexp.MustCompile(`(?m)^\s*version\s*=\s*"([^"]+)"`).FindStringSubmatch(seed)
	if version == nil {
		t.Fatal("helm_release.metallb has no pinned version")
	}

	apps := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "apps", "metallb.yaml"))
	if len(apps) != 1 {
		t.Fatalf("apps/metallb.yaml: want 1 document, got %d", len(apps))
	}
	app := apps[0]
	if name := dig(app, "metadata", "name"); name != "metallb" {
		t.Errorf("Application name = %v, want metallb (igual ao release do seed; seletores sao imutaveis)", name)
	}
	if rel := dig(app, "spec", "sources", 0, "helm", "releaseName"); rel != "metallb" {
		t.Errorf("helm.releaseName = %v, want metallb", rel)
	}
	if rev := dig(app, "spec", "sources", 0, "targetRevision"); rev != version[1] {
		t.Errorf("Application targetRevision = %v, seed version = %s: must match", rev, version[1])
	}
	if ns := dig(app, "spec", "destination", "namespace"); ns != "metallb-system" {
		t.Errorf("destination.namespace = %v, want metallb-system", ns)
	}

	values := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "values", "metallb.yaml"))[0]
	for _, probe := range []string{"livenessProbe", "readinessProbe"} {
		re := regexp.MustCompile(probe + `\s*=\s*\{\s*timeoutSeconds\s*=\s*(\d+)\s*failureThreshold\s*=\s*(\d+)\s*\}`)
		m := re.FindStringSubmatch(seed)
		if m == nil {
			t.Errorf("seed helm_release.metallb: speaker.%s {timeoutSeconds, failureThreshold} not found", probe)
			continue
		}
		wantTimeout, _ := asInt(dig(values, "speaker", probe, "timeoutSeconds"))
		wantFailures, _ := asInt(dig(values, "speaker", probe, "failureThreshold"))
		if m[1] != fmt.Sprint(wantTimeout) || m[2] != fmt.Sprint(wantFailures) {
			t.Errorf("seed speaker.%s = timeout %s / failures %s, values/metallb.yaml = %d / %d", probe, m[1], m[2], wantTimeout, wantFailures)
		}
	}
}

func TestLonghornRebuildLimitsForOneOCPUNode(t *testing.T) {
	t.Parallel()
	docs := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "values", "longhorn.yaml"))
	if len(docs) != 1 {
		t.Fatalf("values/longhorn.yaml: want 1 YAML document, got %d", len(docs))
	}
	settings := dig(docs[0], "defaultSettings")

	if v, ok := asInt(dig(settings, "concurrentReplicaRebuildPerNodeLimit")); !ok || v != 1 {
		t.Errorf("defaultSettings.concurrentReplicaRebuildPerNodeLimit = %v, want 1 (a danebola tem 1 OCPU)", dig(settings, "concurrentReplicaRebuildPerNodeLimit"))
	}
	if v, ok := asInt(dig(settings, "engineImagePodLivenessProbeTimeout")); !ok || v < 10 || v > 60 {
		t.Errorf("defaultSettings.engineImagePodLivenessProbeTimeout = %v, want 10..60 (default 4 estourou no rebuild)", dig(settings, "engineImagePodLivenessProbeTimeout"))
	}
	if v, ok := asInt(dig(settings, "engineImagePodLivenessProbeFailureThreshold")); !ok || v < 5 || v > 60 {
		t.Errorf("defaultSettings.engineImagePodLivenessProbeFailureThreshold = %v, want 5..60", dig(settings, "engineImagePodLivenessProbeFailureThreshold"))
	}
}
