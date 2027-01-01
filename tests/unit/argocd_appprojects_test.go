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
		NamespaceResourceWhitelist []struct {
			Group string `yaml:"group"`
			Kind  string `yaml:"kind"`
		} `yaml:"namespaceResourceWhitelist"`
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
		"oci-networking":       {namespaces: []string{"external-dns", "metallb-system", "traefik"}, clusterKinds: []string{"/Namespace", "admissionregistration.k8s.io/ValidatingWebhookConfiguration", "apiextensions.k8s.io/CustomResourceDefinition", "networking.k8s.io/IngressClass", "rbac.authorization.k8s.io/ClusterRole", "rbac.authorization.k8s.io/ClusterRoleBinding"}},
		"oci-observability":    {namespaces: []string{"kube-system", "monitoring"}, clusterKinds: []string{"/Namespace", "admissionregistration.k8s.io/ValidatingWebhookConfiguration", "apiextensions.k8s.io/CustomResourceDefinition", "rbac.authorization.k8s.io/ClusterRole", "rbac.authorization.k8s.io/ClusterRoleBinding"}},
		"oci-storage":          {namespaces: []string{"longhorn-system"}, clusterKinds: []string{"/Namespace", "apiextensions.k8s.io/CustomResourceDefinition", "rbac.authorization.k8s.io/ClusterRole", "rbac.authorization.k8s.io/ClusterRoleBinding", "scheduling.k8s.io/PriorityClass", "storage.k8s.io/StorageClass"}},
		"oci-honeypot":         {namespaces: []string{"honeypot"}, clusterKinds: []string{"/Namespace", "admissionregistration.k8s.io/ValidatingAdmissionPolicy", "admissionregistration.k8s.io/ValidatingAdmissionPolicyBinding"}},
		"oci-workloads":        {namespaces: []string{"ai-memory", "bifrost", "fortuna", "mcp", "render", "teamspeak"}, clusterKinds: []string{"/Namespace"}},
		// Image Updater: a CRD e a VAP de escopo dos CRs (t_49987ae2, B1) no
		// cluster (createClusterRoles=false) e nada de cluster para os CRs.
		"oci-image-updater":        {namespaces: []string{"argocd"}, clusterKinds: []string{"admissionregistration.k8s.io/ValidatingAdmissionPolicy", "admissionregistration.k8s.io/ValidatingAdmissionPolicyBinding", "apiextensions.k8s.io/CustomResourceDefinition"}},
		"oci-image-updater-config": {namespaces: []string{"argocd"}},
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
	// 23: o app minecraft saiu no descomissionamento de 29/12/2026 (t_2dd743dc,
	// #130) e o render entrou (t_314abd2e). O AppProject oci-minecraft saiu no
	// PR seguinte (t_d1ddd9ed), depois que o finalizer da Application terminou
	// o cascade. 24: bifrost (ex-hermes-share,
	// t_4d7547d9; rename total em t_39fdbea1; bifrost.vinny.dev.br em t_df68fca2).
	// 26: argocd-image-updater + image-updater-config (t_615e2fd7).
	if len(applications) != 26 {
		t.Fatalf("expected 26 OCI Applications, got %d", len(applications))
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

// clusterScopedKinds lista os kinds sem namespace que aparecem (ou podem
// aparecer) em manifests locais. namespacedKinds idem para os com namespace.
// Kind fora das duas listas reprova o teste: quem adiciona um kind novo tem que
// classifica-lo aqui, e se ele for de cluster, liberar no AppProject.
var clusterScopedKinds = map[string]bool{
	"/Namespace":                                                    true,
	"/PersistentVolume":                                             true,
	"rbac.authorization.k8s.io/ClusterRole":                         true,
	"rbac.authorization.k8s.io/ClusterRoleBinding":                  true,
	"apiextensions.k8s.io/CustomResourceDefinition":                 true,
	"admissionregistration.k8s.io/MutatingWebhookConfiguration":     true,
	"admissionregistration.k8s.io/ValidatingWebhookConfiguration":   true,
	"admissionregistration.k8s.io/ValidatingAdmissionPolicy":        true,
	"admissionregistration.k8s.io/ValidatingAdmissionPolicyBinding": true,
	"cert-manager.io/ClusterIssuer":                                 true,
	"external-secrets.io/ClusterSecretStore":                        true,
	"external-secrets.io/ClusterExternalSecret":                     true,
	"networking.k8s.io/IngressClass":                                true,
	"scheduling.k8s.io/PriorityClass":                               true,
	"storage.k8s.io/StorageClass":                                   true,
}

var namespacedKinds = map[string]bool{
	"/ConfigMap":                         true,
	"/PersistentVolumeClaim":             true,
	"/Secret":                            true,
	"/Service":                           true,
	"/ServiceAccount":                    true,
	"apps/Deployment":                    true,
	"apps/StatefulSet":                   true,
	"apps/DaemonSet":                     true,
	"batch/CronJob":                      true,
	"batch/Job":                          true,
	"cert-manager.io/Certificate":        true,
	"cert-manager.io/Issuer":             true,
	"external-secrets.io/ExternalSecret": true,
	"external-secrets.io/SecretStore":    true,
	"argocd-image-updater.argoproj.io/ImageUpdater": true,
	"longhorn.io/BackupTarget":                      true,
	"longhorn.io/RecurringJob":                      true,
	"metallb.io/IPAddressPool":                      true,
	"metallb.io/L2Advertisement":                    true,
	"networking.k8s.io/Ingress":                     true,
	"networking.k8s.io/NetworkPolicy":               true,
	"operator.victoriametrics.com/VMPodScrape":      true,
	"operator.victoriametrics.com/VMRule":           true,
	"operator.victoriametrics.com/VMServiceScrape":  true,
	"rbac.authorization.k8s.io/Role":                true,
	"rbac.authorization.k8s.io/RoleBinding":         true,
	"traefik.io/IngressRoute":                       true,
	"traefik.io/IngressRouteTCP":                    true,
	"traefik.io/IngressRouteUDP":                    true,
	"traefik.io/Middleware":                         true,
}

type localResource struct {
	APIVersion string `yaml:"apiVersion"`
	Kind       string `yaml:"kind"`
	Metadata   struct {
		Name      string `yaml:"name"`
		Namespace string `yaml:"namespace"`
	} `yaml:"metadata"`
}

type localSourceApp struct {
	Metadata struct {
		Name string `yaml:"name"`
	} `yaml:"metadata"`
	Spec struct {
		Project string `yaml:"project"`
		Source  struct {
			RepoURL   string `yaml:"repoURL"`
			Path      string `yaml:"path"`
			Directory struct {
				Recurse bool `yaml:"recurse"`
			} `yaml:"directory"`
		} `yaml:"source"`
		Sources []struct {
			RepoURL string `yaml:"repoURL"`
			Path    string `yaml:"path"`
		} `yaml:"sources"`
		Destination struct {
			Server    string `yaml:"server"`
			Namespace string `yaml:"namespace"`
		} `yaml:"destination"`
	} `yaml:"spec"`
}

// O CI de #45/#46 passou verde e o sync quebrou com "is not permitted in
// project": este teste renderiza o que o ArgoCD veria em cada Application de
// path local e confere cada recurso contra o AppProject dela.
func TestOCIArgoCDLocalManifestsFitTheirProject(t *testing.T) {
	t.Parallel()

	projects, _ := loadOCIArgoManifests(t)
	_, filename, _, _ := runtime.Caller(0)
	repoRoot := filepath.Dir(filepath.Dir(filepath.Dir(filename)))
	appPaths, err := filepath.Glob(filepath.Join(repoRoot, "oci", "tenancy", "regulus", "us_ashburn_1", "applications", "k3s", "argocd", "apps", "*.yaml"))
	if err != nil {
		t.Fatal(err)
	}

	checked := 0
	for _, appPath := range appPaths {
		for _, app := range decodeLocalSourceApps(t, appPath) {
			type src struct{ repo, path string }
			srcs := []src{{app.Spec.Source.RepoURL, app.Spec.Source.Path}}
			for _, s := range app.Spec.Sources {
				srcs = append(srcs, src{s.RepoURL, s.Path})
			}
			for _, s := range srcs {
				if s.repo != "https://github.com/Vinny1892/infra-iac.git" || s.path == "" {
					continue
				}
				project, ok := projects[app.Spec.Project]
				if !ok {
					t.Errorf("Application %s references missing project %q", app.Metadata.Name, app.Spec.Project)
					continue
				}
				resources := loadLocalResources(t, filepath.Join(repoRoot, filepath.FromSlash(s.path)), app.Spec.Source.Directory.Recurse)
				if len(resources) == 0 && !allowedEmptyLocalPaths[s.path] {
					t.Errorf("Application %s path %s has no manifests", app.Metadata.Name, s.path)
				}
				for _, r := range resources {
					checked++
					gk := groupOf(r.APIVersion) + "/" + r.Kind
					where := app.Metadata.Name + " " + r.file + " " + gk + "/" + r.Metadata.Name
					switch {
					case clusterScopedKinds[gk]:
						if !clusterKindAllowed(project, gk) {
							t.Errorf("%s: cluster-scoped kind %s is not in clusterResourceWhitelist of project %s", where, gk, app.Spec.Project)
						}
					case namespacedKinds[gk]:
						ns := r.Metadata.Namespace
						if ns == "" {
							ns = app.Spec.Destination.Namespace
						}
						if !destinationAllowed(project, app.Spec.Destination.Server, ns) {
							t.Errorf("%s: namespace %q is not a destination of project %s", where, ns, app.Spec.Project)
						}
						if namespaceKindBlacklisted(project, gk) {
							t.Errorf("%s: kind %s is blacklisted in project %s", where, gk, app.Spec.Project)
						}
						if !namespaceKindWhitelisted(project, gk) {
							t.Errorf("%s: kind %s is not in namespaceResourceWhitelist of project %s", where, gk, app.Spec.Project)
						}
					default:
						t.Errorf("%s: kind %s is not classified; add it to clusterScopedKinds or namespacedKinds", where, gk)
					}
				}
			}
		}
	}
	if checked == 0 {
		t.Fatal("no local manifests were checked")
	}
}

type fileResource struct {
	localResource
	file string
}

func decodeLocalSourceApps(t *testing.T, path string) []localSourceApp {
	t.Helper()
	file, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	var apps []localSourceApp
	decoder := yaml.NewDecoder(file)
	for {
		var doc struct {
			Kind string `yaml:"kind"`
		}
		var node yaml.Node
		if err := decoder.Decode(&node); err == io.EOF {
			break
		} else if err != nil {
			t.Fatalf("decode %s: %v", path, err)
		}
		if err := node.Decode(&doc); err != nil {
			t.Fatalf("decode %s: %v", path, err)
		}
		if doc.Kind != "Application" {
			continue
		}
		var app localSourceApp
		if err := node.Decode(&app); err != nil {
			t.Fatalf("decode %s: %v", path, err)
		}
		apps = append(apps, app)
	}
	return apps
}

// loadLocalResources imita o directory source do ArgoCD: *.yaml/*.yml/*.json
// do diretorio, subdiretorios so com recurse.
func loadLocalResources(t *testing.T, dir string, recurse bool) []fileResource {
	t.Helper()
	var resources []fileResource
	err := filepath.WalkDir(dir, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			if path != dir && !recurse {
				return filepath.SkipDir
			}
			return nil
		}
		ext := filepath.Ext(path)
		if ext != ".yaml" && ext != ".yml" && ext != ".json" {
			return nil
		}
		file, err := os.Open(path)
		if err != nil {
			return err
		}
		defer file.Close()
		decoder := yaml.NewDecoder(file)
		for {
			var r localResource
			if err := decoder.Decode(&r); err == io.EOF {
				break
			} else if err != nil {
				t.Fatalf("decode %s: %v", path, err)
			}
			if r.Kind == "" {
				continue
			}
			// kustomization.yaml descreve o render, nao e recurso aplicado
			// (manifests/bifrost virou Kustomize no t_2e5798aa).
			if groupOf(r.APIVersion) == "kustomize.config.k8s.io" && r.Kind == "Kustomization" {
				continue
			}
			rel, _ := filepath.Rel(dir, path)
			resources = append(resources, fileResource{r, rel})
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return resources
}

func groupOf(apiVersion string) string {
	if i := strings.LastIndex(apiVersion, "/"); i >= 0 {
		return apiVersion[:i]
	}
	return ""
}

func clusterKindAllowed(project argoManifest, gk string) bool {
	i := strings.LastIndex(gk, "/")
	group, kind := gk[:i], gk[i+1:]
	for _, r := range project.Spec.ClusterResourceWhitelist {
		if (r.Group == "*" || r.Group == group) && (r.Kind == "*" || r.Kind == kind) {
			return true
		}
	}
	return false
}

func namespaceKindBlacklisted(project argoManifest, gk string) bool {
	for _, r := range project.Spec.NamespaceResourceBlacklist {
		if r.Group+"/"+r.Kind == gk {
			return true
		}
	}
	return false
}

func destinationAllowed(project argoManifest, server, namespace string) bool {
	for _, destination := range project.Spec.Destinations {
		if destination.Server == server && destination.Namespace == namespace {
			return true
		}
	}
	return false
}

// namespaceKindWhitelisted segue o ArgoCD: whitelist vazia libera todo kind
// com namespace; nao vazia, so os listados.
func namespaceKindWhitelisted(project argoManifest, gk string) bool {
	if len(project.Spec.NamespaceResourceWhitelist) == 0 {
		return true
	}
	i := strings.LastIndex(gk, "/")
	group, kind := gk[:i], gk[i+1:]
	for _, r := range project.Spec.NamespaceResourceWhitelist {
		if (r.Group == "*" || r.Group == group) && (r.Kind == "*" || r.Kind == kind) {
			return true
		}
	}
	return false
}

// allowedEmptyLocalPaths: diretorios que podem ficar sem manifest de proposito.
// image-updater-config nasce so com README; os CRs entram app a app (piloto
// bifrost em t_66fb19da). O ArgoCD sincroniza diretorio vazio como Synced.
var allowedEmptyLocalPaths = map[string]bool{
	"oci/tenancy/regulus/us_ashburn_1/applications/k3s/argocd/manifests/image-updater-config": true,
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
