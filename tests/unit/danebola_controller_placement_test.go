//go:build unit

package unit

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"sort"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	ctyjson "github.com/zclconf/go-cty/cty/json"
	"gopkg.in/yaml.v3"
)

// Contencao A1 da danebola (t_45884c76, parecer t_8e8ab9e5). Em 7 dias o
// manager do CNPG reiniciou 35 vezes e o controller do MetalLB 4, todos na
// danebola (1 OCPU, steal de ate 38%). Os tres controladores stateless passam
// a PREFERIR a vm-regulus e declaram requests modestos (CPU shares sob
// contencao, sem limite de CPU). Isto reduz o blast radius; nao devolve CPU a
// danebola nem corrige o CSI do Longhorn.
//
// Os testes renderizam os charts reais com os values do git (helm template,
// helm vem do mise.toml) e travam: so preferencia peso 100 (nunca required),
// requests exatos, nenhum limite novo e nada alem de affinity/resources do
// controlador alvo mudando — speaker e demais DaemonSets, probes e replicas
// incluidos.

const controlPlaneLabel = "node-role.kubernetes.io/control-plane"

type a1Target struct {
	app        string // arquivo em argocd/apps
	deployment string // Deployment renderizado
	container  string
	cpu, mem   string
}

var a1Targets = []a1Target{
	{app: "cnpg.yaml", deployment: "cnpg-cloudnative-pg", container: "manager", cpu: "25m", mem: "64Mi"},
	{app: "cnpg-barman-plugin.yaml", deployment: "barman-cloud-plugin-barman-cloud", container: "barman-cloud", cpu: "10m", mem: "32Mi"},
	{app: "metallb.yaml", deployment: "metallb-controller", container: "controller", cpu: "10m", mem: "64Mi"},
}

type helmSource struct {
	repo, chart, version, release, namespace string
	values                                   map[string]any
}

// a1Source le chart, versao, release e values efetivos da Application. CNPG e
// Barman usam helm.valuesObject (o AppProject oci-cnpg so aceita o repo do
// chart); o MetalLB usa o values file versionado.
func a1Source(t *testing.T, appFile string) helmSource {
	t.Helper()
	docs := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "apps", appFile))
	require.Len(t, docs, 1)
	app := docs[0]
	src, ok := dig(app, "spec", "source").(map[string]any)
	if !ok {
		src, ok = dig(app, "spec", "sources", 0).(map[string]any)
	}
	require.True(t, ok, "%s sem source", appFile)

	values := map[string]any{}
	if vo, ok := dig(src, "helm", "valuesObject").(map[string]any); ok {
		values = vo
	}
	if files, ok := dig(src, "helm", "valueFiles").([]any); ok {
		require.Len(t, files, 1, "%s: um values file", appFile)
		const prefix = "$values/"
		f := files[0].(string)
		require.Equal(t, prefix, f[:len(prefix)])
		vdocs := loadYAMLDocs(t, filepath.Join(repoRoot(t), f[len(prefix):]))
		require.Len(t, vdocs, 1)
		values = vdocs[0]
	}
	return helmSource{
		repo:      src["repoURL"].(string),
		chart:     src["chart"].(string),
		version:   src["targetRevision"].(string),
		release:   dig(src, "helm", "releaseName").(string),
		namespace: dig(app, "spec", "destination", "namespace").(string),
		values:    values,
	}
}

// helmTemplate renderiza o chart real. Sem helm no PATH o teste falha (nao
// pula): a garantia do A1 so vale com o render.
func helmTemplate(t *testing.T, s helmSource, values map[string]any) []map[string]any {
	t.Helper()
	helm, err := exec.LookPath("helm")
	require.NoError(t, err, "helm ausente no PATH; instale pelo mise.toml")

	dir := t.TempDir()
	raw, err := yaml.Marshal(values)
	require.NoError(t, err)
	vf := filepath.Join(dir, "values.yaml")
	require.NoError(t, os.WriteFile(vf, raw, 0o600))

	cmd := exec.Command(helm, "template", s.release, s.chart,
		"--repo", s.repo, "--version", s.version, "--namespace", s.namespace,
		"--values", vf)
	cmd.Env = append(os.Environ(),
		"HELM_CACHE_HOME="+filepath.Join(dir, "cache"),
		"HELM_CONFIG_HOME="+filepath.Join(dir, "config"),
		"HELM_DATA_HOME="+filepath.Join(dir, "data"))
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	require.NoError(t, err, "helm template %s: %s", s.chart, stderr.String())

	dec := yaml.NewDecoder(bytes.NewReader(out))
	var docs []map[string]any
	for {
		var doc map[string]any
		err := dec.Decode(&doc)
		if errors.Is(err, io.EOF) {
			break
		}
		require.NoError(t, err)
		if doc != nil {
			docs = append(docs, normalizeJSON(t, doc).(map[string]any))
		}
	}
	return docs
}

func normalizeJSON(t *testing.T, v any) any {
	t.Helper()
	raw, err := json.Marshal(v)
	require.NoError(t, err)
	var out any
	require.NoError(t, json.Unmarshal(raw, &out))
	return out
}

func findDoc(docs []map[string]any, kind, name string) map[string]any {
	for _, d := range docs {
		if d["kind"] == kind && dig(d, "metadata", "name") == name {
			return d
		}
	}
	return nil
}

func findContainer(deploy map[string]any, name string) map[string]any {
	cs, _ := dig(deploy, "spec", "template", "spec", "containers").([]any)
	for _, c := range cs {
		if m, ok := c.(map[string]any); ok && m["name"] == name {
			return m
		}
	}
	return nil
}

// a1Values separa os values que o A1 introduz (affinity/resources do
// controlador) do resto. CNPG/Barman: o valuesObject inteiro e A1, o resto e o
// default do chart que ja rodava. MetalLB: so o bloco controller e A1.
func a1Values(t *testing.T, s helmSource) (a1 map[string]any, rest map[string]any) {
	t.Helper()
	if s.chart == "metallb" {
		rest = map[string]any{}
		for k, v := range s.values {
			rest[k] = v
		}
		a1, _ = rest["controller"].(map[string]any)
		delete(rest, "controller")
		return a1, rest
	}
	return s.values, map[string]any{}
}

func mapKeys(m map[string]any) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

// O A1 so declara affinity e resources: qualquer outra chave (replicas,
// probes, imagem, tolerations) mudaria o controlador alem do aprovado.
func TestDanebolaA1DeclaresOnlyAffinityAndResources(t *testing.T) {
	t.Parallel()
	for _, tg := range a1Targets {
		a1, _ := a1Values(t, a1Source(t, tg.app))
		assert.Equal(t, []string{"affinity", "resources"}, mapKeys(a1),
			"%s: o A1 declara apenas affinity e resources do controlador", tg.app)
	}
}

// Preferencia peso 100 pelo control-plane, nunca required: com a regulus fora,
// o controlador ainda sobe na danebola.
func TestDanebolaA1ControllersPreferControlPlane(t *testing.T) {
	t.Parallel()
	for _, tg := range a1Targets {
		tg := tg
		t.Run(tg.deployment, func(t *testing.T) {
			t.Parallel()
			s := a1Source(t, tg.app)
			deploy := findDoc(helmTemplate(t, s, s.values), "Deployment", tg.deployment)
			require.NotNil(t, deploy, "Deployment %s nao renderizado", tg.deployment)

			affinity, ok := dig(deploy, "spec", "template", "spec", "affinity").(map[string]any)
			require.True(t, ok, "%s sem affinity", tg.deployment)
			assert.Equal(t, []string{"nodeAffinity"}, mapKeys(affinity),
				"%s: so nodeAffinity; anti-affinity nao faz parte do A1", tg.deployment)
			na := affinity["nodeAffinity"].(map[string]any)
			assert.Nil(t, na["requiredDuringSchedulingIgnoredDuringExecution"],
				"%s: required prenderia o controlador fora da danebola se a regulus cair", tg.deployment)

			want := normalizeJSON(t, []any{map[string]any{
				"weight": 100,
				"preference": map[string]any{"matchExpressions": []any{map[string]any{
					"key": controlPlaneLabel, "operator": "In", "values": []any{"true"},
				}}},
			}})
			assert.Equal(t, want, na["preferredDuringSchedulingIgnoredDuringExecution"],
				"%s: preferencia peso 100 por %s=true", tg.deployment, controlPlaneLabel)
		})
	}
}

// Requests exatos dao CPU shares sob contencao; limite de CPU criaria
// throttle num node ja estrangulado. Os charts nao impoem limite de memoria.
func TestDanebolaA1ControllerRequestsWithoutLimits(t *testing.T) {
	t.Parallel()
	for _, tg := range a1Targets {
		tg := tg
		t.Run(tg.deployment, func(t *testing.T) {
			t.Parallel()
			s := a1Source(t, tg.app)
			deploy := findDoc(helmTemplate(t, s, s.values), "Deployment", tg.deployment)
			require.NotNil(t, deploy, "Deployment %s nao renderizado", tg.deployment)
			c := findContainer(deploy, tg.container)
			require.NotNil(t, c, "%s sem container %s", tg.deployment, tg.container)

			assert.Equal(t, map[string]any{"cpu": tg.cpu, "memory": tg.mem}, dig(c, "resources", "requests"),
				"%s/%s: requests do A1", tg.deployment, tg.container)
			assert.Nil(t, dig(c, "resources", "limits"),
				"%s/%s: o A1 nao adiciona limites (CPU limit = throttle)", tg.deployment, tg.container)
		})
	}
}

// Renderizado com e sem os values do A1, so a affinity do pod e os resources
// do container alvo podem diferir. Trava speaker e demais DaemonSets, probes,
// replicas, imagens e qualquer objeto novo ou removido.
func TestDanebolaA1ChangesNothingElseInRender(t *testing.T) {
	t.Parallel()
	for _, tg := range a1Targets {
		tg := tg
		t.Run(tg.deployment, func(t *testing.T) {
			t.Parallel()
			s := a1Source(t, tg.app)
			_, rest := a1Values(t, s)
			after := helmTemplate(t, s, s.values)
			before := helmTemplate(t, s, rest)
			require.Equal(t, len(before), len(after), "%s: o A1 nao cria nem remove objetos", tg.app)

			strip := func(docs []map[string]any) []map[string]any {
				for _, d := range docs {
					if d["kind"] != "Deployment" || dig(d, "metadata", "name") != tg.deployment {
						continue
					}
					delete(dig(d, "spec", "template", "spec").(map[string]any), "affinity")
					if c := findContainer(d, tg.container); c != nil {
						delete(c, "resources")
					}
				}
				return docs
			}
			before, after = strip(before), strip(after)
			for i := range before {
				kind, name := before[i]["kind"], dig(before[i], "metadata", "name")
				assert.True(t, reflect.DeepEqual(before[i], after[i]),
					"%s: %v/%v mudou alem de affinity/resources do %s", tg.app, kind, name, tg.deployment)
			}
			// Prova explicita do criterio: o speaker continua identico.
			if s.chart == "metallb" {
				require.NotNil(t, findDoc(after, "DaemonSet", "metallb-speaker"))
				assert.Equal(t, findDoc(before, "DaemonSet", "metallb-speaker"), findDoc(after, "DaemonSet", "metallb-speaker"))
			}
		})
	}
}

// O speaker e node-local e fica fora do A1: mesmas chaves de antes (probes de
// t_3133410d + toleration do control-plane) e seed/values identicos.
func TestMetalLBSpeakerUntouchedByA1(t *testing.T) {
	t.Parallel()
	speaker, ok := dig(metallbArgoValues(t), "speaker").(map[string]any)
	require.True(t, ok, "values/metallb.yaml sem speaker")
	assert.Equal(t, []string{"livenessProbe", "readinessProbe", "tolerations"}, mapKeys(speaker),
		"speaker: o A1 nao adiciona affinity/resources/nodeSelector ao DaemonSet")

	raw, err := ctyjson.SimpleJSONValue{Value: ctyAttr(t, seedHelmValues(t, "metallb"), "speaker")}.MarshalJSON()
	require.NoError(t, err)
	var seedSpeaker any
	require.NoError(t, json.Unmarshal(raw, &seedSpeaker))
	assert.Equal(t, normalizeJSON(t, speaker), seedSpeaker, "speaker: seed e values/metallb.yaml em par")
}

// O seed instala o MetalLB antes do ArgoCD: o controller tem de nascer com a
// mesma preferencia e requests, senao o primeiro sync o reagenda.
func TestMetalLBSeedControllerMatchesArgoValues(t *testing.T) {
	t.Parallel()
	seed := ctyAttr(t, seedHelmValues(t, "metallb"), "controller")
	raw, err := ctyjson.SimpleJSONValue{Value: seed}.MarshalJSON()
	require.NoError(t, err)
	var seedController any
	require.NoError(t, json.Unmarshal(raw, &seedController))

	assert.Equal(t, normalizeJSON(t, dig(metallbArgoValues(t), "controller")), seedController,
		"controller: seed (organisms/oci/k3s/helms/main.tf) e values/metallb.yaml em par")
}
