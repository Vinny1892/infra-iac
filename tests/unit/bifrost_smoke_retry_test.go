//go:build unit

package unit

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestBifrostSyncDoesNotRetryFailedPostSync(t *testing.T) {
	t.Parallel()
	app := findResource(t, loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "apps", "bifrost.yaml")), "Application", "bifrost")
	// Absent is NOT equivalent to zero: Argo CD v3.6.6 defaults auto-sync to 5.
	want := map[string]any{"limit": 0}
	if got := dig(app, "spec", "syncPolicy", "retry"); !reflect.DeepEqual(got, want) {
		t.Errorf("Bifrost must explicitly disable full-operation retries: got %v, want %v", got, want)
	}
	for _, key := range []string{"prune", "selfHeal"} {
		if dig(app, "spec", "syncPolicy", "automated", key) != true {
			t.Errorf("Bifrost must keep automated.%s enabled", key)
		}
	}
}

func TestBifrostSmokeLoginBudget(t *testing.T) {
	const login = "POST /api/login_user123"
	const health = "GET /healthz"
	preflight := []string{health, "GET /.well-known/passkey-endpoints", "GET /login", "GET /assets/client.js", "GET /assets/client.wasm"}
	throughLogin := append(append([]string{}, preflight...), login)
	endToEnd := append(append([]string{}, throughLogin...), "POST /api/upload/chunked", "PUT /api/upload/chunked/fixture/0", "PUT /api/upload/chunked/fixture/1", "POST /api/upload/chunked/fixture/complete", "GET /f/fixture")
	script := filepath.Join(fortunaArgoDir(t), "manifests", "bifrost", "smoke", "smoke.py")
	for _, tc := range []struct {
		name       string
		failAt     string
		status     int
		wantOutput string
		wantCalls  []string
	}{
		{"200_full_smoke", "", 200, "ok  download sha256", endToEnd},
		{"401_no_login_retry", login, 401, "FAIL login -> 401", throughLogin},
		{"429_retry_after_ignored", login, 429, "FAIL login -> 429", throughLogin},
		{"503_transient_before_auth", health, 503, "FAIL /healthz -> 503", []string{health}},
		{"503_transient_at_auth", login, 503, "FAIL login -> 503", throughLogin},
		{"307_no_post_replay", login, 307, "FAIL login -> 307", throughLogin},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var mu sync.Mutex
			var calls []string
			var file bytes.Buffer
			injected := false
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				mu.Lock()
				defer mu.Unlock()
				key := r.Method + " " + r.URL.Path
				calls = append(calls, key)
				// The transient fault would clear on a second request; there must not be one.
				if key == tc.failAt && (tc.status != 503 || !injected) {
					injected = true
					if tc.status == 307 {
						w.Header().Set("Location", "/unexpected-replay")
					}
					w.Header().Set("Retry-After", "0")
					w.WriteHeader(tc.status)
					return
				}
				switch key {
				case health:
					fmt.Fprint(w, "ok")
				case "GET /.well-known/passkey-endpoints":
					fmt.Fprintf(w, `{"enroll":"http://%s/enroll"}`, r.Host)
				case "GET /login":
					fmt.Fprint(w, `<script src="/assets/client.js"></script>`)
				case "GET /assets/client.js":
					fmt.Fprint(w, "client.wasm")
				case "GET /assets/client.wasm":
					fmt.Fprint(w, "/api/login_user123")
				case login:
					http.SetCookie(w, &http.Cookie{Name: "bifrost_session", Value: "fixture", Path: "/"})
					fmt.Fprint(w, `{"step":"Session"}`)
				case "POST /api/upload/chunked", "PUT /api/upload/chunked/fixture/0", "PUT /api/upload/chunked/fixture/1", "POST /api/upload/chunked/fixture/complete", "GET /f/fixture":
					if cookie, err := r.Cookie("bifrost_session"); err != nil || cookie.Value != "fixture" {
						w.WriteHeader(http.StatusUnauthorized)
						return
					}
					switch key {
					case "POST /api/upload/chunked":
						fmt.Fprint(w, `{"upload_id":"fixture","chunk_size":524288}`)
					case "POST /api/upload/chunked/fixture/complete":
						fmt.Fprint(w, `{"file_id":"fixture"}`)
					case "GET /f/fixture":
						w.Write(file.Bytes())
					default:
						if _, err := io.Copy(&file, r.Body); err != nil {
							w.WriteHeader(http.StatusBadRequest)
						}
					}
				default:
					w.WriteHeader(http.StatusNotFound)
				}
			}))
			defer server.Close()

			ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			defer cancel()
			cmd := exec.CommandContext(ctx, "python3", "-I", script)
			// Replace the environment: never inherit a production URL, secret or proxy.
			cmd.Env = []string{"SMOKE_BASE_URL=" + server.URL, "SMOKE_EMAIL=fixture@example.invalid", "SMOKE_PASSWORD=fixture", "SMOKE_UPLOAD_MB=1"}
			raw, err := cmd.CombinedOutput()
			output := string(raw)
			if tc.failAt == "" {
				if err != nil || !strings.Contains(output, "SMOKE OK") {
					t.Fatalf("full smoke should succeed: %v\n%s", err, output)
				}
			} else if exit, ok := err.(*exec.ExitError); !ok || exit.ExitCode() != 1 || strings.Contains(output, "SMOKE OK") {
				t.Fatalf("failed smoke must exit 1: %v\n%s", err, output)
			}
			if !strings.Contains(output, tc.wantOutput) {
				t.Errorf("missing %q in output:\n%s", tc.wantOutput, output)
			}
			mu.Lock()
			defer mu.Unlock()
			if !reflect.DeepEqual(calls, tc.wantCalls) {
				t.Errorf("requests = %v, want %v", calls, tc.wantCalls)
			}
		})
	}
}
