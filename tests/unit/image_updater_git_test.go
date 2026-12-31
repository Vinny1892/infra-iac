//go:build unit

package unit

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
)

// Write-back git do Image Updater (t_2e5798aa). Decisao do Vinicius em 31/12
// ("commit direto, sem PR"), confirmada pelo Leo na colisao com o desenho
// argocd: commit direto no master do infra-iac pela deploy key dedicada
// (Lab-IAC/Argo Image Updater Deploy Key, id 175128888, escrita so neste repo;
// bypass do ruleset 29147634 so para o ator DeployKey).
const imageUpdaterGitSecret = "argocd-image-updater-git"

// A privada da deploy key chega so pelo ESO, do item exato do 1P, em formato
// OpenSSH, com verificacao de host key ligada. Nada em claro no git.
func TestImageUpdaterGitWriteBackCredentialFromVault(t *testing.T) {
	t.Parallel()
	path := filepath.Join(fortunaArgoDir(t), "manifests", "argocd-image-updater", "external-secret-git.yaml")
	docs := loadYAMLDocs(t, path)
	require.Len(t, docs, 1)
	es := docs[0]
	require.Equal(t, "ExternalSecret", es["kind"])
	require.Equal(t, imageUpdaterGitSecret, dig(es, "metadata", "name"))
	require.Equal(t, "argocd", dig(es, "metadata", "namespace"))
	require.Equal(t, "onepassword", dig(es, "spec", "secretStoreRef", "name"))
	require.Equal(t, "ClusterSecretStore", dig(es, "spec", "secretStoreRef", "kind"))
	require.Equal(t, imageUpdaterGitSecret, dig(es, "spec", "target", "name"))

	tmpl, _ := dig(es, "spec", "target", "template", "data", "sshPrivateKey").(string)
	require.Contains(t, tmpl, "{{ .sshPrivateKey", "a privada vem do cofre pelo template")
	require.Equal(t, "false", dig(es, "spec", "target", "template", "data", "insecure"),
		"host key do github.com tem de ser conferida (argocd-ssh-known-hosts-cm)")

	data, _ := dig(es, "spec", "data").([]any)
	require.Len(t, data, 1)
	require.Equal(t, "Argo Image Updater Deploy Key/private key?ssh-format=openssh", dig(data[0], "remoteRef", "key"),
		"item dedicado do write-back; PKCS#8 (padrao do 1P) nao carrega no ssh do Updater")
	require.Nil(t, dig(es, "spec", "dataFrom"), "nada de dataFrom: puxaria o item inteiro")

	raw, err := os.ReadFile(path)
	require.NoError(t, err)
	require.False(t, regexp.MustCompile(`BEGIN [A-Z ]*PRIVATE KEY|ssh-ed25519 AAAA`).Match(raw), "chave em claro no git")
}

// Commit identificavel: autor argocd-image-updater e mensagem padrao, que
// cita o app e a decisao. Sem isso o historico do master vira anonimo.
func TestImageUpdaterGitCommitIdentity(t *testing.T) {
	t.Parallel()
	cfg, _ := dig(imageUpdaterValues(t), "config").(map[string]any)
	require.NotNil(t, cfg)
	require.Equal(t, "argocd-image-updater", cfg["git.user"])
	email, _ := cfg["git.email"].(string)
	require.True(t, strings.HasPrefix(email, "argocd-image-updater@"), "git.email = %q", email)
	msg, _ := cfg["git.commit-message-template"].(string)
	for _, want := range []string{"{{ .AppName }}", "argocd-image-updater", ".OldTag", ".NewTag", "t_2e5798aa"} {
		require.Contains(t, msg, want, "mensagem padrao do commit")
	}
}
