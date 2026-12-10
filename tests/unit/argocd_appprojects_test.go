//go:build unit

package unit

import (
	"io"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"
)

type argoManifest struct {
	Kind     string `yaml:"kind"`
	Metadata struct {
		Name string `yaml:"name"`
	} `yaml:"metadata"`
	Spec struct {
		Project string `yaml:"project"`
		Source  struct {
			RepoURL string `yaml:"repoURL"`
		} `yaml:"source"`
		Sources []struct {
			RepoURL string `yaml:"repoURL"`
		} `yaml:"sources"`
		Destination struct {
			Server    string `yaml:"server"`
			Namespace string `yaml:"namespace"`
		} `yaml:"destination"`
		SourceRepos  []string `yaml:"sourceRepos"`
		Destinations []struct {
			Server    string `yaml:"server"`
			Namespace string `yaml:"namespace"`
		} `yaml:"destinations"`
		ClusterResourceWhitelist []struct {
			Group string `yaml:"group"`
			Kind  string `yaml:"kind"`
		} `yaml:"clusterResourceWhitelist"`
		NamespaceResourceBlacklist []struct {
			Group string `yaml:"group"`
			Kind  string `yaml:"kind"`
		} `yaml:"namespaceResourceBlacklist"`
	} `yaml:"spec"`
}

type projectPolicy struct {
	namespaces   []string
	clusterKinds []string
}

func TestOCIArgoCDApplicationsUseRestrictedProjects(t *testing.T) {
	t.Parallel()

	projects, applications := loadOCIArgoManifests(t)

	expected := map[string]projectPolicy{
		"default":              {},
		"oci-bootstrap":        {namespaces: []string{"argocd"}},
		"oci-argocd":           {namespaces: []string{"argocd"}, clusterKinds: []string{"apiextensions.k8s.io/CustomResourceDefinition", "rbac.authorization.k8s.io/ClusterRole", "rbac.authorization.k8s.io/ClusterRoleBinding"}},
		"oci-cert-manager":     {namespaces: []string{"cert-manager", "kube-system"}, clusterKinds: []string{"admissionregistration.k8s.io/MutatingWebhookConfiguration", "admissionregistration.k8s.io/ValidatingWebhookConfiguration", "apiextensions.k8s.io/CustomResourceDefinition", "cert-manager.io/ClusterIssuer", "rbac.authorization.k8s.io/ClusterRole", "rbac.authorization.k8s.io/ClusterRoleBinding"}},
		"oci-cnpg":             {namespaces: []string{"cnpg-system"}, clusterKinds: []string{"/Namespace", "admissionregistration.k8s.io/MutatingWebhookConfiguration", "admissionregistration.k8s.io/ValidatingWebhookConfiguration", "apiextensions.k8s.io/CustomResourceDefinition", "rbac.authorization.k8s.io/ClusterRole", "rbac.authorization.k8s.io/ClusterRoleBinding"}},
		"oci-external-secrets": {namespaces: []string{"external-secrets"}, clusterKinds: []string{"admissionregistration.k8s.io/ValidatingWebhookConfiguration", "apiextensions.k8s.io/CustomResourceDefinition", "external-secrets.io/ClusterSecretStore", "rbac.authorization.k8s.io/ClusterRole", "rbac.authorization.k8s.io/ClusterRoleBinding"}},
		"oci-minecraft":        {namespaces: []string{"longhorn-system", "minecraft"}, clusterKinds: []string{"/Namespace", "rbac.authorization.k8s.io/ClusterRole", "rbac.authorization.k8s.io/ClusterRoleBinding"}},
		"oci-networking":       {namespaces: []string{"external-dns", "metallb-system", "traefik"}, clusterKinds: []string{"/Namespace", "apiextensions.k8s.io/CustomResourceDefinition", "networking.k8s.io/IngressClass", "rbac.authorization.k8s.io/ClusterRole", "rbac.authorization.k8s.io/ClusterRoleBinding"}},
		"oci-observability":    {namespaces: []string{"kube-system", "monitoring"}, clusterKinds: []string{"/Namespace", "admissionregistration.k8s.io/ValidatingWebhookConfiguration", "apiextensions.k8s.io/CustomResourceDefinition", "rbac.authorization.k8s.io/ClusterRole", "rbac.authorization.k8s.io/ClusterRoleBinding"}},
		"oci-storage":          {namespaces: []string{"longhorn-system"}, clusterKinds: []string{"/Namespace", "apiextensions.k8s.io/CustomResourceDefinition", "rbac.authorization.k8s.io/ClusterRole", "rbac.authorization.k8s.io/ClusterRoleBinding", "scheduling.k8s.io/PriorityClass"}},
		"oci-honeypot":         {namespaces: []string{"honeypot"}, clusterKinds: []string{"/Namespace", "admissionregistration.k8s.io/ValidatingAdmissionPolicy", "admissionregistration.k8s.io/ValidatingAdmissionPolicyBinding"}},
		"oci-workloads":        {namespaces: []string{"ai-memory", "mcp", "teamspeak"}, clusterKinds: []string{"/Namespace"}},
	}

	if len(projects) != len(expected) {
		t.Fatalf("expected %d AppProjects, got %d", len(expected), len(projects))
	}

	for name, policy := range expected {
		project, ok := projects[name]
		if !ok {
			t.Errorf("missing AppProject %q", name)
			continue
		}

		namespaces := make([]string, 0, len(project.Spec.Destinations))
		for _, destination := range project.Spec.Destinations {
			if destination.Server != "https://kubernetes.default.svc" {
				t.Errorf("project %s permits unexpected server %q", name, destination.Server)
			}
			namespaces = append(namespaces, destination.Namespace)
		}
		sort.Strings(namespaces)
		if strings.Join(namespaces, ",") != strings.Join(policy.namespaces, ",") {
			t.Errorf("project %s namespaces = %v, want %v", name, namespaces, policy.namespaces)
		}

		clusterKinds := make([]string, 0, len(project.Spec.ClusterResourceWhitelist))
		for _, resource := range project.Spec.ClusterResourceWhitelist {
			clusterKinds = append(clusterKinds, resource.Group+"/"+resource.Kind)
		}
		sort.Strings(clusterKinds)
		if strings.Join(clusterKinds, ",") != strings.Join(policy.clusterKinds, ",") {
			t.Errorf("project %s cluster kinds = %v, want %v", name, clusterKinds, policy.clusterKinds)
		}

		if name == "default" && (len(project.Spec.SourceRepos) != 0 || len(project.Spec.Destinations) != 0) {
			t.Errorf("default project must deny all source repositories and destinations")
		}
	}

	// So o oci-bootstrap cria Application/AppProject. Qualquer outro project que
	// alcance o namespace argocd precisa bloquear esses kinds, senao um commit
	// declara um AppProject com '*' e escapa de todas as allowlists.
	for name, project := range projects {
		if name == "oci-bootstrap" || !destinationAllowed(project, "https://kubernetes.default.svc", "argocd") {
			continue
		}
		blocked := map[string]bool{}
		for _, resource := range project.Spec.NamespaceResourceBlacklist {
			blocked[resource.Group+"/"+resource.Kind] = true
		}
		for _, kind := range []string{"argoproj.io/Application", "argoproj.io/AppProject", "argoproj.io/ApplicationSet"} {
			if !blocked[kind] {
				t.Errorf("project %s reaches namespace argocd but does not blacklist %s", name, kind)
			}
		}
	}

	for _, app := range applications {
		if app.Spec.Project == "" || app.Spec.Project == "default" {
			t.Errorf("Application %s uses forbidden project %q", app.Metadata.Name, app.Spec.Project)
			continue
		}
		project, ok := projects[app.Spec.Project]
		if !ok {
			t.Errorf("Application %s references missing project %q", app.Metadata.Name, app.Spec.Project)
			continue
		}
		if !destinationAllowed(project, app.Spec.Destination.Server, app.Spec.Destination.Namespace) {
			t.Errorf("Application %s destination %s/%s is not allowed by project %s", app.Metadata.Name, app.Spec.Destination.Server, app.Spec.Destination.Namespace, app.Spec.Project)
		}
		for _, repoURL := range applicationRepoURLs(app) {
			if !contains(project.Spec.SourceRepos, repoURL) {
				t.Errorf("Application %s repository %q is not allowed by project %s", app.Metadata.Name, repoURL, app.Spec.Project)
			}
		}
	}
}

func loadOCIArgoManifests(t *testing.T) (map[string]argoManifest, []argoManifest) {
	t.Helper()
	_, filename, _, _ := runtime.Caller(0)
	repoRoot := filepath.Dir(filepath.Dir(filepath.Dir(filename)))
	argoDir := filepath.Join(repoRoot, "oci", "tenancy", "regulus", "us_ashburn_1", "applications", "k3s", "argocd")
	paths := []string{filepath.Join(argoDir, "root-app.yaml")}
	appPaths, err := filepath.Glob(filepath.Join(argoDir, "apps", "*.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	paths = append(paths, appPaths...)

	projects := make(map[string]argoManifest)
	var applications []argoManifest
	for _, path := range paths {
		file, err := os.Open(path)
		if err != nil {
			t.Fatal(err)
		}
		decoder := yaml.NewDecoder(file)
		for {
			var manifest argoManifest
			err = decoder.Decode(&manifest)
			if err == io.EOF {
				break
			}
			if err != nil {
				file.Close()
				t.Fatalf("decode %s: %v", path, err)
			}
			switch manifest.Kind {
			case "AppProject":
				if _, exists := projects[manifest.Metadata.Name]; exists {
					t.Fatalf("duplicate AppProject %q", manifest.Metadata.Name)
				}
				projects[manifest.Metadata.Name] = manifest
			case "Application":
				applications = append(applications, manifest)
			}
		}
		if err := file.Close(); err != nil {
			t.Fatal(err)
		}
	}
	if len(applications) != 21 {
		t.Fatalf("expected 21 OCI Applications, got %d", len(applications))
	}
	return projects, applications
}

func TestOCIRootAppLeavesDefaultBeforeLockingIt(t *testing.T) {
	t.Parallel()

	_, filename, _, _ := runtime.Caller(0)
	argoDir := filepath.Join(filepath.Dir(filepath.Dir(filepath.Dir(filename))), "oci", "tenancy", "regulus", "us_ashburn_1", "applications", "k3s", "argocd")

	// kubectl apply -f aplica na ordem do arquivo: o root precisa trocar de
	// project antes de o default virar deny-all.
	file, err := os.Open(filepath.Join(argoDir, "root-app.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	var order []string
	decoder := yaml.NewDecoder(file)
	for {
		var manifest argoManifest
		if err := decoder.Decode(&manifest); err == io.EOF {
			break
		} else if err != nil {
			t.Fatal(err)
		}
		order = append(order, manifest.Kind+"/"+manifest.Metadata.Name)
	}
	want := "AppProject/oci-bootstrap,Application/k3s-oci-apps,AppProject/default"
	if got := strings.Join(order, ","); got != want {
		t.Fatalf("root-app.yaml document order = %s, want %s", got, want)
	}

	// O default nunca pode ser sincronizado pelo proprio root: travaria o root.
	appPaths, err := filepath.Glob(filepath.Join(argoDir, "apps", "*.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	for _, path := range appPaths {
		appFile, err := os.Open(path)
		if err != nil {
			t.Fatal(err)
		}
		appDecoder := yaml.NewDecoder(appFile)
		for {
			var manifest argoManifest
			if err := appDecoder.Decode(&manifest); err == io.EOF {
				break
			} else if err != nil {
				appFile.Close()
				t.Fatal(err)
			}
			if manifest.Kind == "AppProject" && manifest.Metadata.Name == "default" {
				t.Errorf("%s defines AppProject default; it must live only in root-app.yaml", path)
			}
		}
		appFile.Close()
	}
}

func destinationAllowed(project argoManifest, server, namespace string) bool {
	for _, destination := range project.Spec.Destinations {
		if destination.Server == server && destination.Namespace == namespace {
			return true
		}
	}
	return false
}

func applicationRepoURLs(app argoManifest) []string {
	if app.Spec.Source.RepoURL != "" {
		return []string{app.Spec.Source.RepoURL}
	}
	urls := make([]string, 0, len(app.Spec.Sources))
	for _, source := range app.Spec.Sources {
		urls = append(urls, source.RepoURL)
	}
	return urls
}

func contains(values []string, value string) bool {
	for _, candidate := range values {
		if candidate == value {
			return true
		}
	}
	return false
}
