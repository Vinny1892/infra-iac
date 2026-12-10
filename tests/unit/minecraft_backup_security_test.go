//go:build unit

package unit

import (
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"
)

const minecraftBackupSA = "system:serviceaccount:minecraft:minecraft-backup"

type k8sRule struct {
	APIGroups     []string `yaml:"apiGroups"`
	Resources     []string `yaml:"resources"`
	ResourceNames []string `yaml:"resourceNames"`
	Verbs         []string `yaml:"verbs"`
}

type k8sDoc struct {
	Kind     string `yaml:"kind"`
	Metadata struct {
		Name      string `yaml:"name"`
		Namespace string `yaml:"namespace"`
	} `yaml:"metadata"`
	Rules []k8sRule `yaml:"rules"`
	Spec  yaml.Node `yaml:"spec"`
}

func readMinecraftManifest(t *testing.T, name string) string {
	t.Helper()
	path := filepath.Join("..", "..", "oci", "tenancy", "regulus", "us_ashburn_1", "applications", "k3s", "argocd", "manifests", "minecraft", name)
	contents, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read %s: %v", path, err)
	}
	return string(contents)
}

func decodeMinecraftDocs(t *testing.T, name string) []k8sDoc {
	t.Helper()
	decoder := yaml.NewDecoder(strings.NewReader(readMinecraftManifest(t, name)))
	var docs []k8sDoc
	for index := 1; ; index++ {
		var doc k8sDoc
		err := decoder.Decode(&doc)
		if err == io.EOF {
			return docs
		}
		if err != nil {
			t.Fatalf("%s document %d is invalid YAML: %v", name, index, err)
		}
		docs = append(docs, doc)
	}
}

func containsMinecraftBackupValue(values []string, want string) bool {
	for _, value := range values {
		if value == want {
			return true
		}
	}
	return false
}

func TestMinecraftBackupRBACHasNoProxyExecOrClusterGrants(t *testing.T) {
	for _, doc := range decodeMinecraftDocs(t, "backup-rbac.yaml") {
		if doc.Kind == "ClusterRole" || doc.Kind == "ClusterRoleBinding" {
			t.Errorf("backup SA must not receive cluster-wide grants (%s/%s)", doc.Kind, doc.Metadata.Name)
		}
		for _, rule := range doc.Rules {
			for _, resource := range rule.Resources {
				if resource == "services/proxy" || resource == "pods/exec" || resource == "pods" || resource == "persistentvolumes" {
					t.Errorf("%s/%s must not grant %s", doc.Kind, doc.Metadata.Name, resource)
				}
			}
			if containsMinecraftBackupValue(rule.Verbs, "delete") && !(len(rule.Resources) == 1 && rule.Resources[0] == "snapshots") {
				t.Errorf("%s/%s may delete only Longhorn snapshots, got %v", doc.Kind, doc.Metadata.Name, rule.Resources)
			}
			if containsMinecraftBackupValue(rule.Verbs, "*") || containsMinecraftBackupValue(rule.Resources, "*") {
				t.Errorf("%s/%s must not use wildcards", doc.Kind, doc.Metadata.Name)
			}
		}
	}
}

func TestMinecraftBackupSnapshotDeleteIsGuardedByAdmissionPolicy(t *testing.T) {
	policyFile := readMinecraftManifest(t, "backup-admission-policy.yaml")
	docs := decodeMinecraftDocs(t, "backup-admission-policy.yaml")

	kinds := map[string]bool{}
	for _, doc := range docs {
		kinds[doc.Kind] = true
	}
	for _, kind := range []string{"ValidatingAdmissionPolicy", "ValidatingAdmissionPolicyBinding"} {
		if !kinds[kind] {
			t.Errorf("missing %s", kind)
		}
	}

	for _, required := range []string{
		minecraftBackupSA,
		"request.operation == 'DELETE' ? oldObject : object",
		"variables.target.metadata.labels",
		"app.kubernetes.io/managed-by",
		"\"DELETE\"",
		"\"CREATE\"",
		"failurePolicy: Fail",
		"validationActions: [\"Deny\"]",
	} {
		if !strings.Contains(policyFile, required) {
			t.Errorf("admission policy is missing %q", required)
		}
	}
}

func TestMinecraftBackupCronJobUsesCRDsAndInternalRCON(t *testing.T) {
	cronjob := readMinecraftManifest(t, "backup-cronjob.yaml")
	service := readMinecraftManifest(t, "service.yaml")
	decodeMinecraftDocs(t, "backup-cronjob.yaml")
	decodeMinecraftDocs(t, "service.yaml")

	for _, forbidden := range []string{"hostNetwork:", "kubectl -n minecraft exec", "services/http:longhorn-backend", "create --raw"} {
		if strings.Contains(cronjob, forbidden) {
			t.Errorf("backup CronJob must not contain %q", forbidden)
		}
	}

	for _, required := range []string{
		"kind: Snapshot",
		"kind: Backup",
		"snapshotName:",
		"app.kubernetes.io/managed-by: minecraft-backup",
		"--host minecraft",
		"name: RCON_PASSWORD",
	} {
		if !strings.Contains(cronjob, required) {
			t.Errorf("backup CronJob is missing %q", required)
		}
	}

	// Servidor pausado nao pode mais pular o backup: o volume desanexado e
	// anexado pelo Longhorn (ticket snapshot/backup-controller) e o mundo esta
	// parado, portanto consistente sem RCON.
	if strings.Contains(cronjob, "nada novo para salvar") {
		t.Error("paused server must still produce a Longhorn backup")
	}

	if !strings.Contains(service, "targetPort: rcon") {
		t.Error("internal Minecraft Service must expose the RCON container port")
	}
}

func TestMinecraftRCONIsReachableOnlyFromBackupPods(t *testing.T) {
	policy := readMinecraftManifest(t, "networkpolicy.yaml")
	decodeMinecraftDocs(t, "networkpolicy.yaml")
	for _, required := range []string{
		"kind: NetworkPolicy",
		"app: minecraft",
		"port: 25565",
		"port: 25575",
		"app: minecraft-backup",
	} {
		if !strings.Contains(policy, required) {
			t.Errorf("RCON NetworkPolicy is missing %q", required)
		}
	}
}
