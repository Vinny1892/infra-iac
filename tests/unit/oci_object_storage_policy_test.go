//go:build unit

package unit

// Guardas de IAM da migracao S3 -> OCI Object Storage.
//
// Estes testes leem as policies direto dos terragrunt.hcl de oci/** — a mesma
// fonte que o dono aplica — e falham se alguma statement der ao Leo (instance
// principal do mercurio) poder de bucket, retention ou de apagar versao, se
// algum outro principal de instancia (o node do k3s) ganhar acesso a objeto,
// ou se uma segunda chave estatica aparecer no repo.

import (
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"testing"

	"github.com/gruntwork-io/terratest/modules/terraform"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

const (
	leoDynamicGroup     = "leo-mercurio"
	objectStorageUnit   = "oci/tenancy/regulus/us_ashburn_1/identity/object-storage/terragrunt.hcl"
	ownerApplyScript    = "scripts/oci-apply-iam-object-storage.sh"
	bucketTfstate       = "lab-tfstate"
	bucketLonghorn      = "lab-longhorn-backup"
	bucketMercurio      = "lab-mercurio-backup"
	longhornBackupGroup = "lab-longhorn-backup"
)

// Interpolacoes usadas nas statements, resolvidas para os valores reais. Uma
// interpolacao nova que nao esteja aqui faz o teste falhar de proposito: e
// melhor ensinar o teste do que deixar uma statement sem verificacao.
var statementInterpolations = map[string]string{
	"$${local.leo}": "dynamic-group " + leoDynamicGroup,
	"$${oci_identity_dynamic_group.leo.name}":     leoDynamicGroup,
	"$${local.bucket_tfstate}":                    bucketTfstate,
	"$${local.bucket_longhorn}":                   bucketLonghorn,
	"$${local.bucket_mercurio}":                   bucketMercurio,
	"$${oci_identity_group.longhorn_backup.name}": longhornBackupGroup,
}

// Permissoes que so o dono pode ter: mudar/apagar bucket, mexer em retention,
// apagar versao (destroi o historico), PAR (link publico), mudar tier.
var ownerOnlyPermissions = []string{
	"BUCKET_UPDATE", "BUCKET_DELETE", "BUCKET_CREATE",
	"RETENTION_RULE_MANAGE", "RETENTION_RULE_LOCK",
	"OBJECT_VERSION_DELETE", "PAR_MANAGE", "OBJECT_UPDATE_TIER", "OBJECT_RESTORE",
}

type policyStatement struct {
	file     string
	raw      string
	subjType string // dynamic-group | group | service | any-user
	subject  string
	verb     string
	resource string
	scope    string
	where    string
}

var (
	statementLiteral = regexp.MustCompile(`"((?:Allow|Deny|Endorse|Admit|Define) [^"]+)"`)
	statementGrammar = regexp.MustCompile(`^Allow (dynamic-group|group|service|any-user)\s*(\S*) to (inspect|read|use|manage) (\S+) in (tenancy|compartment \S+)(?: where (.+))?$`)
	permissionCond   = regexp.MustCompile(`request\.permission\s*=\s*'([A-Z_]+)'`)
	bucketCond       = regexp.MustCompile(`target\.bucket\.name\s*=\s*'([^']+)'`)
)

func repoRoot(t *testing.T) string {
	t.Helper()
	_, filename, _, _ := runtime.Caller(0)
	return filepath.Dir(filepath.Dir(filepath.Dir(filename)))
}

func ociTerragruntFiles(t *testing.T) []string {
	t.Helper()
	root := repoRoot(t)
	var files []string
	err := filepath.WalkDir(filepath.Join(root, "oci"), func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() && (d.Name() == ".terragrunt-cache" || d.Name() == ".terraform") {
			return filepath.SkipDir
		}
		if !d.IsDir() && d.Name() == "terragrunt.hcl" {
			files = append(files, path)
		}
		return nil
	})
	require.NoError(t, err)
	require.NotEmpty(t, files)
	return files
}

func loadOCIStatements(t *testing.T) []policyStatement {
	t.Helper()
	root := repoRoot(t)
	var out []policyStatement
	for _, file := range ociTerragruntFiles(t) {
		body, err := os.ReadFile(file)
		require.NoError(t, err)
		rel, _ := filepath.Rel(root, file)
		for _, m := range statementLiteral.FindAllStringSubmatch(string(body), -1) {
			raw := m[1]
			for from, to := range statementInterpolations {
				raw = strings.ReplaceAll(raw, from, to)
			}
			require.NotContains(t, raw, "${", "%s: interpolacao sem mapeamento no teste: %q", rel, m[1])

			p := statementGrammar.FindStringSubmatch(raw)
			require.NotNil(t, p, "%s: statement fora da gramatica conhecida (Deny/Endorse exigem revisao): %q", rel, raw)
			out = append(out, policyStatement{
				file: rel, raw: raw, subjType: p[1], subject: p[2],
				verb: p[3], resource: p[4], scope: p[5], where: p[6],
			})
		}
	}
	require.NotEmpty(t, out)
	return out
}

func permissionsOf(s policyStatement) []string {
	var perms []string
	for _, m := range permissionCond.FindAllStringSubmatch(s.where, -1) {
		perms = append(perms, m[1])
	}
	return perms
}

func bucketsOf(s policyStatement) []string {
	var buckets []string
	for _, m := range bucketCond.FindAllStringSubmatch(s.where, -1) {
		buckets = append(buckets, m[1])
	}
	return buckets
}

func isObjectStorageResource(resource string) bool {
	switch resource {
	case "objects", "buckets", "object-family", "objectstorage-namespaces", "all-resources":
		return true
	}
	return false
}

// O Leo nunca recebe poder sobre bucket, retention, versao ou IAM; toda
// escrita em objeto e por bucket e com lista fechada de permissoes.
func TestOCILeoHasNoBucketRetentionOrVersionDeletePower(t *testing.T) {
	t.Parallel()

	var leoObjectGrants int
	for _, s := range loadOCIStatements(t) {
		if s.subjType != "dynamic-group" || s.subject != leoDynamicGroup {
			continue
		}
		for _, perm := range ownerOnlyPermissions {
			assert.NotContains(t, s.raw, perm, "%s: Leo recebe permissao exclusiva do dono: %q", s.file, s.raw)
		}
		assert.NotContains(t, strings.ToLower(s.raw), "retention", "%s: Leo nao mexe em retention: %q", s.file, s.raw)

		if !isObjectStorageResource(s.resource) {
			continue
		}
		switch s.resource {
		case "buckets", "objectstorage-namespaces":
			assert.Contains(t, []string{"inspect", "read"}, s.verb,
				"%s: Leo so pode inspecionar/ler buckets (nada de manage/use buckets): %q", s.file, s.raw)
		case "object-family", "all-resources":
			assert.Contains(t, []string{"inspect", "read"}, s.verb,
				"%s: %s com verbo de escrita daria BUCKET_*/OBJECT_VERSION_DELETE ao Leo: %q", s.file, s.resource, s.raw)
		case "objects":
			if s.verb == "inspect" || s.verb == "read" {
				continue
			}
			leoObjectGrants++
			// `manage objects` sem lista fechada inclui OBJECT_VERSION_DELETE.
			perms := permissionsOf(s)
			require.NotEmpty(t, perms, "%s: '%s objects' do Leo sem request.permission explicito: %q", s.file, s.verb, s.raw)
			buckets := bucketsOf(s)
			require.Len(t, buckets, 1, "%s: escrita do Leo precisa de exatamente um bucket: %q", s.file, s.raw)
			assert.True(t, strings.HasPrefix(strings.TrimSpace(s.where), "all {"),
				"%s: bucket e permissoes precisam estar num 'all {...}' (um 'any' liberaria qualquer bucket): %q", s.file, s.raw)
			for _, perm := range perms {
				assert.Contains(t, []string{"OBJECT_INSPECT", "OBJECT_READ", "OBJECT_CREATE", "OBJECT_OVERWRITE", "OBJECT_DELETE"}, perm,
					"%s: permissao fora da lista do Leo: %q", s.file, s.raw)
			}
			if buckets[0] == bucketMercurio || buckets[0] == bucketLonghorn {
				// Backup do mercurio e append-only; no Longhorn o Leo so copia e restaura.
				assert.NotContains(t, perms, "OBJECT_OVERWRITE", "%s: Leo nao sobrescreve em %s: %q", s.file, buckets[0], s.raw)
				assert.NotContains(t, perms, "OBJECT_DELETE", "%s: Leo nao apaga em %s: %q", s.file, buckets[0], s.raw)
			}
		}
	}
	assert.Equal(t, 3, leoObjectGrants, "esperado exatamente 3 grants de escrita do Leo (tfstate, mercurio, longhorn)")
}

// O principal de instancia do node do k3s (vm-regulus/danebola) nao recebe
// nada: qualquer pod alcanca o IMDS. O unico dynamic group com statement e o
// do Leo, e ele casa a instancia do mercurio por OCID, nunca o compartment.
func TestOCINoNodePrincipalObjectStorageAccess(t *testing.T) {
	t.Parallel()

	for _, s := range loadOCIStatements(t) {
		assert.NotEqual(t, "any-user", s.subjType, "%s: any-user proibido: %q", s.file, s.raw)
		if s.subjType == "dynamic-group" {
			assert.Equal(t, leoDynamicGroup, s.subject,
				"%s: dynamic group inesperado (principal de node?) — so o Leo tem statement: %q", s.file, s.raw)
		}
		if s.subjType == "service" {
			assert.Equal(t, "objectstorage-us-ashburn-1", s.subject, "%s: principal de servico inesperado: %q", s.file, s.raw)
		}
		if s.subjType == "group" && isObjectStorageResource(s.resource) {
			assert.Equal(t, longhornBackupGroup, s.subject, "%s: grupo inesperado com acesso a Object Storage: %q", s.file, s.raw)
			assert.Equal(t, []string{bucketLonghorn}, bucketsOf(s), "%s: grupo do Longhorn fora do proprio bucket: %q", s.file, s.raw)
			for _, perm := range ownerOnlyPermissions {
				assert.NotContains(t, s.raw, perm, "%s: grupo do Longhorn com permissao do dono: %q", s.file, s.raw)
			}
			if s.verb == "manage" || s.verb == "use" {
				assert.Equal(t, "objects", s.resource, "%s: grupo do Longhorn so escreve objetos: %q", s.file, s.raw)
				require.NotEmpty(t, permissionsOf(s), "%s: manage objects sem lista fechada: %q", s.file, s.raw)
			}
		}
	}

	matchingRule := regexp.MustCompile(`matching_rule\s*=\s*"([^"]+)"`)
	var rules int
	for _, file := range ociTerragruntFiles(t) {
		body, err := os.ReadFile(file)
		require.NoError(t, err)
		for _, m := range matchingRule.FindAllStringSubmatch(string(body), -1) {
			rules++
			assert.Contains(t, m[1], "instance.id", "%s: dynamic group deve casar uma instancia por OCID: %q", file, m[1])
			assert.NotContains(t, m[1], "compartment", "%s: dynamic group por compartment pegaria os nodes do k3s: %q", file, m[1])
		}
	}
	assert.Equal(t, 1, rules, "esperado um unico dynamic group no lab (leo-mercurio)")
}

// Uma unica chave estatica no lab: a Customer Secret Key do Longhorn, criada
// pelo script do dono, nunca pelo Terraform (o state e legivel pelo Leo).
func TestOCIStaticKeyCount(t *testing.T) {
	t.Parallel()
	root := repoRoot(t)

	forbiddenResources := regexp.MustCompile(`resource\s+"(oci_identity_customer_secret_key|oci_identity_api_key|oci_identity_auth_token|oci_identity_smtp_credential|oci_identity_db_credential)"`)
	for _, file := range ociTerragruntFiles(t) {
		body, err := os.ReadFile(file)
		require.NoError(t, err)
		assert.Empty(t, forbiddenResources.FindAllString(string(body), -1),
			"%s: credencial estatica em Terraform vai para o state", file)
	}

	script, err := os.ReadFile(filepath.Join(root, ownerApplyScript))
	require.NoError(t, err)
	assert.Equal(t, 1, strings.Count(string(script), "iam customer-secret-key create"),
		"o script do dono cria exatamente uma Customer Secret Key")
	assert.NotRegexp(t, regexp.MustCompile(`(?m)^\s*set\s+-[a-z]*x`), string(script), "set -x vazaria o segredo no log")
	assert.NotContains(t, string(script), "--reveal\n", "o script nao imprime campos revelados")

	var legacyCreators []string
	err = filepath.WalkDir(root, func(path string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if d.IsDir() && (d.Name() == ".git" || d.Name() == ".terragrunt-cache" || d.Name() == ".terraform") {
			return filepath.SkipDir
		}
		if d.IsDir() || filepath.Ext(path) != ".sh" {
			return nil
		}
		body, readErr := os.ReadFile(path)
		if readErr != nil {
			return readErr
		}
		if strings.Contains(string(body), "iam create-access-key") {
			rel, _ := filepath.Rel(root, path)
			legacyCreators = append(legacyCreators, rel)
		}
		return nil
	})
	require.NoError(t, err)
	assert.Empty(t, legacyCreators, "nenhum bootstrap pode recriar chave AWS legada: %v", legacyCreators)

	unit, err := os.ReadFile(filepath.Join(root, objectStorageUnit))
	require.NoError(t, err)
	assert.Contains(t, string(unit), `can_use_customer_secret_keys = true`)
	for _, capability := range []string{"can_use_api_keys", "can_use_auth_tokens", "can_use_console_password", "can_use_smtp_credentials"} {
		assert.Regexp(t, regexp.MustCompile(capability+`\s*=\s*false`), string(unit), "usuario longhorn-backup nao pode ter %s", capability)
	}
}

// --plan-only e estritamente read-only mesmo quando a unit ja convergiu. O
// bug original retornava de apply_unit e seguia para a criacao da CSK.
func TestOCIPlanOnlyNeverWrites(t *testing.T) {
	t.Parallel()
	root := repoRoot(t)
	marker := filepath.Join(t.TempDir(), "write-called")
	cmd := exec.Command("bash", "-c", `
set -euo pipefail
export OCI_OBJECT_STORAGE_SCRIPT_LIB_ONLY=1
source "$1"
PLAN_ONLY=1
precheck() { :; }
apply_unit() { :; }
ensure_customer_secret_key() { touch "$2"; }
verify_deployment() { touch "$2"; }
main
test ! -e "$2"
`, "bash", filepath.Join(root, ownerApplyScript), marker)
	out, err := cmd.CombinedOutput()
	require.NoError(t, err, "--plan-only chamou caminho de escrita: %s", out)
}

func TestOCILifecycleIsLeastPrivilegeAndUsesSupportedServicePolicy(t *testing.T) {
	t.Parallel()
	body, err := os.ReadFile(filepath.Join(repoRoot(t), objectStorageUnit))
	require.NoError(t, err)
	unit := string(body)

	servicePolicy := regexp.MustCompile(`(?m)^\s*"Allow service objectstorage-us-ashburn-1 to manage object-family.*$`).FindString(unit)
	require.NotEmpty(t, servicePolicy, "policy do servico de lifecycle ausente")
	assert.NotContains(t, servicePolicy, "target.bucket.name",
		"filtro de bucket nao e suportado de forma confiavel na policy do servico")
	// Forma documentada pela OCI (usinglifecyclepolicies.htm, Service
	// Permissions): um unico `where any {...}` com a lista fechada de seis
	// permissoes, nada alem disso.
	assert.Regexp(t, regexp.MustCompile(`to manage object-family in tenancy where any \{[^{}]+\}",?$`), strings.TrimSpace(servicePolicy),
		"policy do servico deve usar so o filtro documentado request.permission")
	var perms []string
	for _, m := range permissionCond.FindAllStringSubmatch(servicePolicy, -1) {
		perms = append(perms, m[1])
	}
	assert.ElementsMatch(t, []string{"BUCKET_INSPECT", "BUCKET_READ", "OBJECT_INSPECT", "OBJECT_UPDATE_TIER", "OBJECT_DELETE", "OBJECT_VERSION_DELETE"}, perms,
		"policy do servico precisa exatamente da lista minima documentada")
}

func TestOCILonghornLifecycleExpiresOnlyPreviousVersionsAndAbortsMultipart(t *testing.T) {
	t.Parallel()
	body, err := os.ReadFile(filepath.Join(repoRoot(t), objectStorageUnit))
	require.NoError(t, err)
	unit := string(body)

	block := regexp.MustCompile(`(?s)resource "oci_objectstorage_object_lifecycle_policy" "longhorn" \{(.*?)\n    \}`).FindStringSubmatch(unit)
	require.Len(t, block, 2, "lifecycle do bucket Longhorn ausente")
	assert.Contains(t, block[1], `name        = "previous-versions-14d"`)
	assert.Regexp(t, regexp.MustCompile(`(?s)target\s*=\s*"previous-object-versions".*?time_amount\s*=\s*14`), block[1])
	assert.Contains(t, block[1], `name        = "abort-multipart-2d"`)
	assert.Regexp(t, regexp.MustCompile(`(?s)target\s*=\s*"multipart-uploads".*?time_amount\s*=\s*2`), block[1])
	assert.NotRegexp(t, regexp.MustCompile(`target\s*=\s*"objects"`), block[1],
		"lifecycle do Longhorn nao pode apagar a versao atual")
}

func TestOCIPrecheckChecksLegacyAWSKeyBeforeOCIWrite(t *testing.T) {
	t.Parallel()
	script, err := os.ReadFile(filepath.Join(repoRoot(t), ownerApplyScript))
	require.NoError(t, err)
	s := string(script)

	precheckBody := regexp.MustCompile(`(?s)precheck\(\) \{(.*?)\n\}`).FindStringSubmatch(s)
	require.Len(t, precheckBody, 2, "funcao precheck nao encontrada")
	assert.Contains(t, precheckBody[1], "precheck_legacy_aws_key_kept",
		"precheck deve conferir a chave AWS legada antes do apply OCI")

	mainBody := regexp.MustCompile(`(?s)main\(\) \{(.*?)\n\}`).FindStringSubmatch(s)
	require.Len(t, mainBody, 2, "funcao main nao encontrada")
	assert.Less(t, strings.Index(mainBody[1], "precheck"), strings.Index(mainBody[1], "apply_unit"),
		"precheck precisa ocorrer antes de qualquer write OCI")
}

// A chave AWS legada alimenta o Longhorn e o backup do ai-memory ate o card D
// (t_0ebc3c63). O apply do dono nunca pode revoga-la nem arquivar o item.
func TestOCIApplyNeverRetiresLegacyAWSKey(t *testing.T) {
	t.Parallel()
	script, err := os.ReadFile(filepath.Join(repoRoot(t), ownerApplyScript))
	require.NoError(t, err)
	s := string(script)
	for _, forbidden := range []string{"delete-access-key", "update-access-key", "op item delete", "op item edit", "--archive"} {
		assert.NotContains(t, s, forbidden, "apply do dono nao pode chamar %q", forbidden)
	}
	assert.NotContains(t, s, "retire_legacy_aws_key", "revogacao da chave legada pertence ao card D")
	assert.Contains(t, s, "1 AWS legado", "resumo deve declarar a coexistencia 1 OCI + 1 AWS legado")
	assert.NotContains(t, s, "0 AWS legado")
}

// Executa uma funcao da chave legada com `aws` e `op` falsos que registram cada
// chamada. Devolve a saida combinada, o erro e o log de chamadas.
func runLegacyKeyCheck(t *testing.T, fn, listOut string, listRC int, opRC int) (string, error, string) {
	t.Helper()
	calls := filepath.Join(t.TempDir(), "calls")
	cmd := exec.Command("bash", "-c", `
set -euo pipefail
export OCI_OBJECT_STORAGE_SCRIPT_LIB_ONLY=1
source "$1"
CALLS="$2" LIST_OUT="$3" LIST_RC="$4" OP_RC="$5"
aws() {
  echo "AWS $*" >>"$CALLS"
  case "$*" in
    *"iam list-access-keys"*) printf '%s' "$LIST_OUT"; return "$LIST_RC" ;;
    *) return 99 ;;
  esac
}
op() { echo "OP $*" >>"$CALLS"; return "$OP_RC"; }
oci_cli() { echo "OCI_WRITE $*" >>"$CALLS"; return 99; }
"$6"
`, "bash", filepath.Join(repoRoot(t), ownerApplyScript), calls,
		listOut, strconv.Itoa(listRC), strconv.Itoa(opRC), fn)
	out, err := cmd.CombinedOutput()
	log, _ := os.ReadFile(calls)
	return string(out), err, string(log)
}

func assertNoLegacyWrites(t *testing.T, calls string) {
	t.Helper()
	assert.NotContains(t, calls, "delete-access-key")
	assert.NotContains(t, calls, "update-access-key")
	assert.NotContains(t, calls, "OP item delete")
	assert.NotContains(t, calls, "OP item edit")
	assert.NotContains(t, calls, "OCI_WRITE")
}

func TestOCILegacyAWSKeyKeptPassesWithOneActiveKey(t *testing.T) {
	t.Parallel()
	for _, fn := range []string{"precheck_legacy_aws_key_kept", "verify_legacy_aws_key_kept"} {
		t.Run(fn, func(t *testing.T) {
			t.Parallel()
			out, err, calls := runLegacyKeyCheck(t, fn, "AKIALEGACYKEY0000001", 0, 0)
			require.NoError(t, err, "uma chave legada ativa deve passar: %s", out)
			assert.Contains(t, calls, "iam list-access-keys")
			assert.NotContains(t, out, "AKIALEGACYKEY0000001", "nao imprime access key id")
			assertNoLegacyWrites(t, calls)
		})
	}
}

func TestOCILegacyAWSKeyKeptFailsClosed(t *testing.T) {
	t.Parallel()
	cases := map[string]struct {
		listOut string
		listRC  int
		opRC    int
	}{
		"list-denied": {"An error occurred (AccessDenied) when calling the ListAccessKeys operation", 254, 0},
		"no-key":      {"None", 0, 0},
		"two-keys":    {"AKIALEGACYKEY0000001\tAKIALEGACYKEY0000002", 0, 0},
	}
	for _, fn := range []string{"precheck_legacy_aws_key_kept", "verify_legacy_aws_key_kept"} {
		for name, c := range cases {
			fn, name, c := fn, name, c
			t.Run(fn+"/"+name, func(t *testing.T) {
				t.Parallel()
				out, err, calls := runLegacyKeyCheck(t, fn, c.listOut, c.listRC, c.opRC)
				require.Error(t, err, "%s precisa abortar: %s", name, out)
				assertNoLegacyWrites(t, calls)
			})
		}
	}
	out, err, calls := runLegacyKeyCheck(t, "verify_legacy_aws_key_kept", "AKIALEGACYKEY0000001", 0, 1)
	require.Error(t, err, "item legado ausente no 1Password precisa abortar: %s", out)
	assertNoLegacyWrites(t, calls)
}

// Executa apply_unit com `tg` falso: o plan acusa mudanca (rc=2) ate o apply
// rodar; o `show -json` segue o modo pedido. Devolve saida, erro e se o apply
// foi chamado. plan_with_guard roda em `|| rc=$?` (errexit desligado), entao
// qualquer falha da guarda precisa matar o script explicitamente.
func runPlanGuard(t *testing.T, showMode string) (string, error, bool) {
	t.Helper()
	applied := filepath.Join(t.TempDir(), "applied")
	cmd := exec.Command("bash", "-c", `
set -euo pipefail
export OCI_OBJECT_STORAGE_SCRIPT_LIB_ONLY=1
source "$1"
APPLIED="$2" SHOW_MODE="$3"
PLAN_ONLY=0 ASSUME_YES=1 MAX_APPLY_ATTEMPTS=1
sleep() { :; }
creates="$(printf '%s\n' "$EXPECTED_CREATES" | jq -R . | jq -sc '{resource_changes: map({address: ., change: {actions: ["create"]}})}')"
partial="$(printf '%s\n' "$EXPECTED_CREATES" | head -13 | jq -R . | jq -sc '{resource_changes: map({address: ., change: {actions: ["create"]}})}')"
stranger='{"resource_changes":[{"address":"oci_objectstorage_bucket.a","change":{"actions":["create"]}}]}'
replace='{"resource_changes":[{"address":"oci_objectstorage_bucket.tfstate","change":{"actions":["delete","create"]}}]}'
tg() {
  case "$2" in
    plan) [[ -e "$APPLIED" ]] && return 0; return 2 ;;
    show)
      case "$SHOW_MODE" in
        creates) printf '%s\n' "$creates" ;;
        partial) printf '%s\n' "$partial" ;;
        stranger) printf '%s\n' "$stranger" ;;
        fail) return 1 ;;
        garbage-replace) printf 'INFO terragrunt: lendo config\n%s\n' "$replace" ;;
        garbage-creates) printf 'INFO terragrunt: lendo config\n%s\n' "$creates" ;;
        no-changes-key) printf '%s\n' '{"format_version":"1.2"}' ;;
      esac ;;
    apply) touch "$APPLIED" ;;
    *) return 99 ;;
  esac
}
apply_unit
`, "bash", filepath.Join(repoRoot(t), ownerApplyScript), applied, showMode)
	out, err := cmd.CombinedOutput()
	_, statErr := os.Stat(applied)
	return string(out), err, statErr == nil
}

func TestOCIPlanGuardAppliesOnlyCreates(t *testing.T) {
	t.Parallel()
	out, err, applied := runPlanGuard(t, "creates")
	require.NoError(t, err, "plan so com creates deve aplicar: %s", out)
	assert.True(t, applied, "controle positivo: o stub de apply precisa ser alcancavel")
}

func TestOCIPlanGuardFailsClosed(t *testing.T) {
	t.Parallel()
	for _, mode := range []string{"fail", "garbage-replace", "garbage-creates", "no-changes-key", "partial", "stranger"} {
		t.Run(mode, func(t *testing.T) {
			t.Parallel()
			out, err, applied := runPlanGuard(t, mode)
			require.Error(t, err, "guarda indisponivel (%s) precisa abortar: %s", mode, out)
			assert.False(t, applied, "apply nao pode rodar sem guarda (%s): %s", mode, out)
			assert.Contains(t, out, "nada foi aplicado")
		})
	}
}

func TestOCIVerifyDeploymentFailsClosedWhenAWSListFails(t *testing.T) {
	t.Parallel()
	marker := filepath.Join(t.TempDir(), "s3-verified")
	cmd := exec.Command("bash", "-c", `
set -euo pipefail
export OCI_OBJECT_STORAGE_SCRIPT_LIB_ONLY=1
source "$1"
MARKER="$2"
aws() {
  case "$*" in
    *"iam list-access-keys"*) printf '%s' "An error occurred (AccessDenied) when calling the ListAccessKeys operation"; return 254 ;;
    *) return 99 ;;
  esac
}
tg() { echo x; }
plan_with_guard() { return 0; }
verify_bucket() { :; }
verify_lifecycle_names() { :; }
active_oci_csk_count() { echo 1; }
oci_cli() {
  case "$*" in
    *"retention-rule list"*lab-mercurio-backup*) printf '%s' '{"data":{"items":[{"display-name":"append-only-7d","duration":{"time-amount":7,"time-unit":"DAYS"}}]}}' ;;
    *"retention-rule list"*) printf '%s' '{"data":{"items":[]}}' ;;
    *"object-lifecycle-policy get"*) printf '%s' '{"data":{"items":[]}}' ;;
    *"iam user get"*) printf '%s' '{"data":{"name":"longhorn-backup","capabilities":{"can-use-api-keys":false,"can-use-auth-tokens":false,"can-use-console-password":false,"can-use-customer-secret-keys":true,"can-use-smtp-credentials":false}}}' ;;
    *) return 1 ;;
  esac
}
verify_item_and_s3() { touch "$MARKER"; }
verify_deployment
`, "bash", filepath.Join(repoRoot(t), ownerApplyScript), marker)
	out, err := cmd.CombinedOutput()
	require.Error(t, err, "falha ao listar chaves AWS nao pode virar '0 AWS legado': %s", out)
	assert.NotContains(t, string(out), "0 AWS legado")
	assert.Contains(t, string(out), "nao foi possivel verificar a chave AWS legada")
	_, statErr := os.Stat(marker)
	assert.True(t, os.IsNotExist(statErr), "verificacao seguiu adiante apos falha da AWS: %s", out)
}

func TestOCILonghornCopyIsValidatedSinglePart(t *testing.T) {
	t.Parallel()
	root := repoRoot(t)
	unit, err := os.ReadFile(filepath.Join(root, objectStorageUnit))
	require.NoError(t, err)
	docs, err := os.ReadFile(filepath.Join(root, "docs/OCI-APPLY-IAM-OBJECT-STORAGE.md"))
	require.NoError(t, err)

	longhornGrant := regexp.MustCompile(`(?m)^\s*"Allow \$\$\{local\.leo\} to manage objects.*bucket_longhorn.*$`).FindString(string(unit))
	require.NotEmpty(t, longhornGrant)
	assert.NotContains(t, longhornGrant, "OBJECT_OVERWRITE", "Leo nao recebe OVERWRITE permanente no Longhorn")
	assert.Contains(t, string(docs), "--oos-upload-cutoff 5Gi", "cutover deve forcar PUT unico no inventario validado")
	assert.Contains(t, string(docs), "5368709120", "preflight deve recusar objeto maior que o limite single-part de 5 GiB do rclone")
}

func TestOCIFinalVerificationIsFailClosed(t *testing.T) {
	t.Parallel()
	script, err := os.ReadFile(filepath.Join(repoRoot(t), ownerApplyScript))
	require.NoError(t, err)
	s := string(script)
	assert.Contains(t, s, "verify_deployment()")
	assert.NotContains(t, s, `|| echo "bucket`, "mismatch de bucket nao pode virar resumo verde")
	assert.Contains(t, s, "s3api put-object", "verificacao precisa exercitar a credencial S3-compat")
	assert.Contains(t, s, "AWS_REGION", "todos os campos do item 1Password devem ser validados")
}

func TestOCICutoverValidatesCSKBeforeFinalVerification(t *testing.T) {
	t.Parallel()
	script, err := os.ReadFile(filepath.Join(repoRoot(t), ownerApplyScript))
	require.NoError(t, err)
	s := string(script)

	mainBody := regexp.MustCompile(`(?s)main\(\) \{(.*?)\n\}`).FindStringSubmatch(s)
	require.Len(t, mainBody, 2, "funcao main nao encontrada")
	createAt := strings.Index(mainBody[1], "ensure_customer_secret_key")
	probeAt := strings.Index(mainBody[1], "verify_item_and_s3")
	verifyAt := strings.Index(mainBody[1], "verify_deployment")
	require.NotEqual(t, -1, createAt)
	require.NotEqual(t, -1, probeAt)
	require.NotEqual(t, -1, verifyAt)
	assert.Less(t, createAt, probeAt, "CSK deve ser criada antes do teste funcional")
	assert.Less(t, probeAt, verifyAt, "verificacao final depois do teste S3-compat")

	verifyBody := regexp.MustCompile(`(?s)verify_deployment\(\) \{(.*?)\n\}`).FindStringSubmatch(s)
	require.Len(t, verifyBody, 2, "funcao verify_deployment nao encontrada")
	assert.Contains(t, verifyBody[1], "verify_legacy_aws_key_kept",
		"verificacao final exige a chave AWS legada ainda ativa (coexistencia)")
}

func TestOCIS3ProbeCleansAllVersions(t *testing.T) {
	t.Parallel()
	script, err := os.ReadFile(filepath.Join(repoRoot(t), ownerApplyScript))
	require.NoError(t, err)
	s := string(script)

	assert.Contains(t, s, "cleanup_s3_probe_versions()", "probe precisa de cleanup dedicado")
	assert.Contains(t, s, "list-object-versions", "cleanup precisa enumerar versoes e delete markers")
	assert.Contains(t, s, `--version-id "$version_id"`, "cleanup precisa apagar cada versao explicitamente")
	assert.Contains(t, s, "cleanup_on_exit", "cleanup precisa rodar tambem quando HEAD/PUT/GET/DELETE falhar")
	assert.Contains(t, s, "ACTIVE_PROBE", "probe ativo precisa ficar registrado para o trap de EXIT")
}

// Comportamento: se o teste S3-compat falhar no meio, o trap de EXIT ainda
// apaga a versao e o delete marker do objeto de verificacao, por version-id.
// "array" e a forma real do OCI CLI 3.x ({"data":[...]} com versoes,
// {"prefixes":[]} sem); "items" e a forma paginada antiga.
func TestOCIS3ProbeFailureStillDeletesVersions(t *testing.T) {
	t.Parallel()
	for _, shape := range []string{"array", "items"} {
		shape := shape
		t.Run(shape, func(t *testing.T) {
			t.Parallel()
			out, deleted, err := runS3Probe(t, shape, "head-object", 0)
			require.Error(t, err, "falha no HEAD do objeto precisa abortar: %s", out)
			body, readErr := os.ReadFile(deleted)
			require.NoError(t, readErr, "trap nao apagou nenhuma versao: %s", out)
			assert.Equal(t, "v-data\nv-marker\n", string(body), "trap precisa apagar versao e delete marker")
			assert.NotContains(t, out, "Falha ao limpar", "cleanup precisa reconhecer a lista vazia depois de apagar")
		})
	}
}

// Comportamento: CSK recem-criada responde 403 por alguns minutos. O HEAD do
// bucket repete ate propagar; esgotadas as tentativas, aborta sem PUT.
func TestOCIS3ProbeWaitsForCSKPropagation(t *testing.T) {
	t.Parallel()

	out, _, err := runS3Probe(t, "array", "", 2)
	require.NoError(t, err, "CSK que propaga na 3a tentativa precisa passar: %s", out)
	assert.Contains(t, out, "propagacao do IAM, tentativa 2/3")

	out, _, err = runS3Probe(t, "array", "", 3)
	require.Error(t, err, "CSK que nunca propaga precisa abortar: %s", out)
	assert.Contains(t, out, "CSK S3-compat nao consegue ler o bucket")
	assert.NotContains(t, out, "PUT_CALLED", "sem acesso de leitura nao pode haver PUT")
}

func TestOCIS3ProbeBodyIsRegularFile(t *testing.T) {
	t.Parallel()
	script, err := os.ReadFile(filepath.Join(repoRoot(t), ownerApplyScript))
	require.NoError(t, err)
	assert.NotContains(t, string(script), "--body /dev/null", `aws CLI recusa /dev/null: "Blob values must be a path to a file"`)

	out, _, err := runS3Probe(t, "array", "", 0)
	require.NoError(t, err, "probe completo precisa passar: %s", out)
	assert.Contains(t, out, "PUT_CALLED body=regular")
}

// runS3Probe executa verify_item_and_s3 com aws/oci_cli simulados. failOp faz
// essa operacao s3api falhar; headFailures faz o head-bucket responder 403 as
// N primeiras vezes (de 3 tentativas, sem sleep).
func runS3Probe(t *testing.T, shape, failOp string, headFailures int) (string, string, error) {
	t.Helper()
	dir := t.TempDir()
	deleted := filepath.Join(dir, "deleted")
	cmd := exec.Command("bash", "-c", `
set -euo pipefail
export OCI_OBJECT_STORAGE_SCRIPT_LIB_ONLY=1 S3_PROPAGATION_ATTEMPTS=3 S3_PROPAGATION_SLEEP=0
source "$1"
DELETED="$2"; SHAPE="$3"; FAIL_OP="$4"; HEAD_FAILURES="$5"; HEADS="$6/heads"; CALLS="$6/calls"
item_json() { printf '%s' '{"fields":[{"label":"username","value":"k1"},{"label":"password","value":"s"},{"label":"AWS_ENDPOINTS","value":"https://ns.compat.objectstorage.us-ashburn-1.oraclecloud.com"},{"label":"VIRTUAL_HOSTED_STYLE","value":"false"},{"label":"AWS_REGION","value":"us-ashburn-1"}]}'; }
item_field_count() { echo 5; }
aws() {
  if [[ -n "$FAIL_OP" && "$*" == *"$FAIL_OP"* ]]; then return 1; fi
  case "$*" in
    *head-bucket*)
      echo x >>"$HEADS"
      [[ "$(wc -l <"$HEADS")" -gt "$HEAD_FAILURES" ]] ;;
    *put-object*)
      local arg prev="" kind=missing
      for arg in "$@"; do
        if [[ "$prev" == "--body" ]]; then [[ -f "$arg" ]] && kind=regular || kind=special; fi
        prev="$arg"
      done
      echo "PUT_CALLED body=$kind" >>"$CALLS"
      [[ "$kind" == regular ]] ;;
    *) return 0 ;;
  esac
}
oci_cli() {
  case "$*" in
    *"customer-secret-key list"*) printf '%s' '{"data":[{"id":"k1","lifecycle-state":"ACTIVE"}]}' ;;
    *list-object-versions*)
      if [[ -s "$DELETED" ]]; then
        [[ "$SHAPE" == array ]] && printf '%s' '{"prefixes":[]}' || printf '%s' '{"data":{"items":[]}}'
      elif [[ "$SHAPE" == array ]]; then
        jq -n --arg p "$ACTIVE_PROBE" '{data:[{name:$p,"version-id":"v-data"},{name:$p,"version-id":"v-marker","is-delete-marker":true}]}'
      else
        jq -n --arg p "$ACTIVE_PROBE" '{data:{items:[{name:$p,"version-id":"v-data"},{name:$p,"version-id":"v-marker","is-delete-marker":true}]}}'
      fi ;;
    *"object delete"*)
      local arg prev=""
      for arg in "$@"; do
        [[ "$prev" == "--version-id" ]] && echo "$arg" >>"$DELETED"
        prev="$arg"
      done ;;
    *) return 1 ;;
  esac
}
verify_item_and_s3 user https://ns.compat.objectstorage.us-ashburn-1.oraclecloud.com ns
`, "bash", filepath.Join(repoRoot(t), ownerApplyScript), deleted, shape, failOp, fmt.Sprint(headFailures), dir)
	out, err := cmd.CombinedOutput()
	calls, _ := os.ReadFile(filepath.Join(dir, "calls"))
	return string(out) + string(calls), deleted, err
}

// Protecao dos buckets: versioning onde ha overwrite/delete, retention sem
// lock no append-only, prevent_destroy em todos, nada publico.
func TestOCILabBucketsProtection(t *testing.T) {
	t.Parallel()

	body, err := os.ReadFile(filepath.Join(repoRoot(t), objectStorageUnit))
	require.NoError(t, err)
	unit := string(body)

	bucketBlock := regexp.MustCompile(`(?s)resource "oci_objectstorage_bucket" "(\w+)" \{(.*?)\n    \}\n`)
	blocks := map[string]string{}
	for _, m := range bucketBlock.FindAllStringSubmatch(unit, -1) {
		blocks[m[1]] = m[2]
	}
	require.Len(t, blocks, 3, "esperado tres buckets")

	for name, block := range blocks {
		assert.Contains(t, block, `access_type           = "NoPublicAccess"`, "bucket %s publico", name)
		assert.Contains(t, block, "prevent_destroy = true", "bucket %s sem prevent_destroy", name)
		assert.NotContains(t, block, "time_rule_locked", "retention lock e irreversivel e prende custo (%s)", name)
	}
	assert.Contains(t, blocks["tfstate"], `versioning            = "Enabled"`)
	assert.Contains(t, blocks["longhorn"], `versioning            = "Enabled"`)
	assert.NotContains(t, blocks["longhorn"], "retention_rules", "doc do Longhorn proibe retention no backupstore")
	assert.Contains(t, blocks["mercurio"], "retention_rules")
	assert.Contains(t, unit, "depends_on = [terraform_data.lifecycle_policy_propagation]",
		"lifecycle precisa esperar a policy de servico propagar")
}

// terraform validate do codigo gerado pela unit (o mesmo que o dono aplica).
func TestOCIObjectStorageUnitValidate(t *testing.T) {
	t.Parallel()

	body, err := os.ReadFile(filepath.Join(repoRoot(t), objectStorageUnit))
	require.NoError(t, err)

	generated := regexp.MustCompile(`(?s)contents\s*=\s*<<-EOF\n(.*?)\n\s*EOF\n`).FindStringSubmatch(string(body))
	require.NotNil(t, generated, "bloco generate \"main\" nao encontrado")

	var lines []string
	for _, line := range strings.Split(generated[1], "\n") {
		lines = append(lines, strings.TrimPrefix(line, "    "))
	}
	mainTF := strings.ReplaceAll(strings.Join(lines, "\n"), "$${", "${")

	dir := t.TempDir()
	require.NoError(t, os.WriteFile(filepath.Join(dir, "main.tf"), []byte(mainTF), 0o600))
	require.NoError(t, os.WriteFile(filepath.Join(dir, "provider.tf"), []byte(`terraform {
  required_providers {
    oci = {
      source  = "oracle/oci"
      version = "~> 6.0"
    }
  }
}
`), 0o600))

	opts := terraform.WithDefaultRetryableErrors(t, &terraform.Options{TerraformDir: dir, NoColor: true})
	terraform.Init(t, opts)
	terraform.Validate(t, opts)
}
