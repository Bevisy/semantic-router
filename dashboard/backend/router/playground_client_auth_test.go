package router

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/vllm-project/semantic-router/dashboard/backend/auth"
	"github.com/vllm-project/semantic-router/dashboard/backend/config"
	"github.com/vllm-project/semantic-router/src/semantic-router/pkg/publicmodels"
)

func TestPlaygroundProtectsServerHeldClientKeys(t *testing.T) {
	const expectedKey = "playground-first-key-fixture"
	const otherKey = "playground-other-key-fixture"
	t.Setenv("VLLM_SR_GATEWAY", "extproc")
	t.Setenv("VLLM_SR_PORT_OFFSET", "0")
	t.Setenv(playgroundKeyEnvs, "PLAYGROUND_FAST_NEXT, PLAYGROUND_OTHER")
	t.Setenv("PLAYGROUND_FAST_CURRENT", "not-provisioned-for-playground")
	t.Setenv("PLAYGROUND_FAST_NEXT", expectedKey)
	t.Setenv("PLAYGROUND_OTHER", otherKey)

	type receivedRequest struct{ model, authorization, browserCookie, skip string }
	requests := make(chan receivedRequest, 1)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/v1/models" {
			switch r.Header.Get("Authorization") {
			case "Bearer " + expectedKey:
				_, _ = fmt.Fprint(w, `{"data":[{"id":"public","routing":{"api":"chat","selectable":true}},{"id":"fast-alias","routing":{"api":"chat","selectable":true}},{"id":"other","routing":{"api":"chat","selectable":true}},{"id":"missing","routing":{"api":"chat","selectable":true}},{"id":"native","routing":{"api":"systemone","selectable":true}}]}`)
			case "Bearer " + otherKey:
				_, _ = fmt.Fprint(w, `{"data":[{"id":"other","routing":{"api":"chat","selectable":true}}]}`)
			default:
				t.Error("catalog reached the gateway without an expected client key")
				w.WriteHeader(http.StatusUnauthorized)
			}
			return
		}
		if r.URL.Path != "/v1/chat/completions" {
			t.Errorf("unexpected upstream path %q", r.URL.Path)
		}
		var body struct{ Model string }
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Errorf("decode chat body: %v", err)
		}
		credential := r.Header.Get("Authorization")
		requests <- receivedRequest{body.Model, credential, r.Header.Get("Cookie"), r.Header.Get("x-vsr-skip-processing")}
		if body.Model == "fast-alias" && credential != "Bearer "+expectedKey {
			w.Header().Set("Set-Cookie", "vsr_session=upstream; Path=/")
			w.Header().Set("WWW-Authenticate", credential)
			http.Error(w, credential, http.StatusUnauthorized)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	t.Cleanup(upstream.Close)

	dir := t.TempDir()
	configPath := filepath.Join(dir, "runtime.yaml")
	document := fmt.Sprintf(`version: v0.5
listeners: [{port: %d}]
entrypoints:
  - model_names: [fast, fast-alias]
    client_auth: {type: bearer_api_key, api_key_envs: [PLAYGROUND_FAST_CURRENT, PLAYGROUND_FAST_NEXT]}
  - model_names: [other]
    client_auth: {type: bearer_api_key, api_key_envs: [PLAYGROUND_OTHER]}
  - model_names: [missing]
    client_auth: {type: bearer_api_key, api_key_envs: [PLAYGROUND_FAST_CURRENT]}
  - api: systemone
    model_names: [native, public]
    client_auth: {type: bearer_api_key, api_key_envs: [PLAYGROUND_OTHER]}
  - model_names: [public]
`, upstream.Listener.Addr().(*net.TCPAddr).Port)
	if err := os.WriteFile(configPath, []byte(document), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg := &config.Config{EnvoyURL: upstream.URL, RouterAPIURL: upstream.URL, AbsConfigPath: configPath}
	proxy := setupPlaygroundProxy(t, cfg)
	admin, reader, restrictedAdmin, request := proxy.admin, proxy.reader, proxy.restrictedAdmin, proxy.request

	for _, tc := range []struct {
		name, token, body string
		status            int
		forwarded         *receivedRequest
	}{
		{"no Dashboard session", "", `{"model":"fast-alias"}`, http.StatusUnauthorized, nil},
		{"non-admin with permission", reader, `{"model":"fast-alias"}`, http.StatusForbidden, nil},
		{"admin without permission", restrictedAdmin, `{"model":"fast-alias"}`, http.StatusForbidden, nil},
		{"key outside Dashboard provisioning", admin, `{"model":"missing"}`, http.StatusServiceUnavailable, nil},
		{"ambiguous model", admin, `{"model":"fast-alias","Model":"public"}`, http.StatusBadRequest, nil},
		{"protected alias", admin, `{"model":"fast-alias"}`, http.StatusNoContent, &receivedRequest{model: "fast-alias", authorization: "Bearer " + expectedKey}},
		{"another protected entrypoint", admin, `{"model":"other"}`, http.StatusNoContent, &receivedRequest{model: "other", authorization: "Bearer " + otherKey}},
		{"public alias", reader, `{"model":"public"}`, http.StatusNoContent, &receivedRequest{model: "public"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			response := request(http.MethodPost, playgroundChatPath, tc.token, tc.body)
			if response.Code != tc.status || response.Header().Get(playgroundErrorHeader) != "" {
				t.Fatalf("status = %d, want %d. Response: %s", response.Code, tc.status, response.Body)
			}
			select {
			case got := <-requests:
				if tc.forwarded == nil || got != *tc.forwarded {
					t.Fatalf("unexpected upstream request: %+v", got)
				}
			default:
				if tc.forwarded != nil {
					t.Fatal("no upstream request")
				}
			}
		})
	}

	for _, token := range []string{admin, reader, restrictedAdmin} {
		response := request(http.MethodGet, playgroundModelsPath, token, "")
		var list publicmodels.OpenAIModelList
		if err := json.Unmarshal(response.Body.Bytes(), &list); err != nil || response.Code != http.StatusOK || response.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("protected model list failed: %d %s", response.Code, response.Body)
		}
		if token == admin {
			if len(list.Data) != 2 || !strings.Contains(response.Body.String(), `"id":"fast-alias"`) || !strings.Contains(response.Body.String(), `"id":"other"`) {
				t.Fatalf("admin received unexpected models: %s", response.Body)
			}
		} else if len(list.Data) != 0 {
			t.Fatalf("a caller without both grants saw protected models: %s", response.Body)
		}
	}

	const wrongKey = "playground-wrong-key-fixture"
	t.Setenv("PLAYGROUND_FAST_NEXT", wrongKey)
	response := request(http.MethodPost, playgroundChatPath, admin, `{"model":"fast-alias"}`)
	select {
	case got := <-requests:
		if got.authorization != "Bearer "+wrongKey {
			t.Fatal("Router did not receive the configured replacement key")
		}
	default:
		t.Fatal("no upstream request")
	}
	if response.Code != http.StatusUnauthorized || response.Header().Get(playgroundErrorHeader) != playgroundUpstreamUnauthorized ||
		response.Header().Get("Set-Cookie") != "" || response.Header().Get("WWW-Authenticate") != "" || strings.Contains(response.Body.String(), wrongKey) {
		t.Fatalf("Router 401 was not distinguished and sanitized: %d %s", response.Code, response.Body)
	}
	response = request(http.MethodPost, playgroundChatPath, admin, `{"model":"public"}`)
	if response.Code != http.StatusNoContent {
		t.Fatal("Router denial invalidated the Dashboard session")
	}
}

type playgroundProxyFixture struct {
	admin, reader, restrictedAdmin string
	request                        func(method, path, token, body string) *httptest.ResponseRecorder
}

func setupPlaygroundProxy(t *testing.T, cfg *config.Config) playgroundProxyFixture {
	t.Helper()
	dbPath := filepath.Join(t.TempDir(), "auth.db")
	store, err := auth.NewStore(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	svc := auth.NewService(store, "playground-test-jwt-signing", 1)
	password := "playground-test-password"
	hash, err := svc.HashPassword(password)
	if err != nil {
		t.Fatal(err)
	}
	db, err := sql.Open("sqlite3", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	newSession := func(name, role string, override *bool) string {
		t.Helper()
		email := name + "@example.invalid"
		user, err := store.CreateUser(t.Context(), email, name, hash, role, "active")
		if err != nil {
			t.Fatal(err)
		}
		if override != nil {
			if _, overrideErr := db.Exec(`INSERT INTO user_permissions(user_id, permission_key, allowed) VALUES (?, ?, ?)`, user.ID, auth.PermPlaygroundProtected, *override); overrideErr != nil {
				t.Fatal(overrideErr)
			}
		}
		token, _, err := svc.Login(t.Context(), email, password)
		if err != nil {
			t.Fatal(err)
		}
		return token
	}
	admin := newSession("admin", auth.RoleAdmin, nil)
	allowed, denied := true, false
	reader := newSession("reader", auth.RoleRead, &allowed)
	restrictedAdmin := newSession("restricted", auth.RoleAdmin, &denied)
	mux := auth.NewPolicyMux()
	registerProxyRoutes(mux, cfg, nil, nil, routerProxyCredentialProvider{token: "management-only-token"})
	mux.Seal()
	handler := auth.AuthenticateRequest(svc, mux)(mux)
	request := func(method, path, token, body string) *httptest.ResponseRecorder {
		t.Helper()
		req := httptest.NewRequest(method, path, strings.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Cookie", "vsr_session=browser-fixture")
		if token != "" {
			req.Header.Set("Authorization", "Bearer "+token)
		}
		if body == `{"model":"fast-alias"}` {
			req.Header.Set("x-vsr-skip-processing", "true")
		}
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, req)
		return response
	}
	return playgroundProxyFixture{admin: admin, reader: reader, restrictedAdmin: restrictedAdmin, request: request}
}

func TestPlaygroundDesktopGateway(t *testing.T) {
	const fixtureKey = "desktop-listener-fixture"
	t.Setenv("DASHBOARD_DESKTOP_MODE", "true")
	t.Setenv("VLLM_SR_GATEWAY", "standalone")
	t.Setenv("VLLM_SR_PORT_OFFSET", "0")
	t.Setenv(playgroundKeyEnvs, "VSR_DESKTOP_GATEWAY_KEY")
	t.Setenv("VSR_DESKTOP_GATEWAY_KEY", fixtureKey)

	unexpected := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		t.Error("request reached a different listener")
		w.WriteHeader(http.StatusNoContent)
	}))
	defer unexpected.Close()
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Cookie") != "" || r.Header.Get("x-vsr-skip-processing") != "" {
			t.Error("browser credentials or bypass headers reached the gateway")
		}
		if r.Header.Get("Authorization") == "" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		if r.Header.Get("Authorization") != "Bearer "+fixtureKey {
			t.Error("gateway received an unexpected credential")
		}
		switch r.URL.Path {
		case "/v1/models":
			_, _ = fmt.Fprint(w, `{"data":[{"id":"fast-alias","routing":{"api":"chat","selectable":true}},{"id":"other","routing":{"api":"chat","selectable":true}}]}`)
		case "/v1/chat/completions":
			var body struct{ Model string }
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Error("invalid upstream request")
			}
			if body.Model == "redirect" {
				w.Header().Set("Location", unexpected.URL)
				http.Error(w, fixtureKey, http.StatusTemporaryRedirect)
				return
			}
			w.WriteHeader(http.StatusNoContent)
		default:
			t.Error("request reached an unexpected path")
		}
	}))
	defer upstream.Close()

	cfg := &config.Config{EnvoyURL: upstream.URL, RouterAPIURL: upstream.URL, AbsConfigPath: filepath.Join(t.TempDir(), "runtime.yaml"), ReadonlyMode: true}
	writeConfig := func(gateway *httptest.Server) {
		t.Helper()
		document := fmt.Sprintf(`version: v0.5
listeners: [{address: 127.0.0.1, port: %d, api_keys: ["${VSR_DESKTOP_GATEWAY_KEY}"]}]
entrypoints:
  - model_names: [fast-alias]
  - api: chat
    model_names: [second, redirect]
  - api: systemone
    model_names: [native]
`, gateway.Listener.Addr().(*net.TCPAddr).Port)
		if err := os.WriteFile(cfg.AbsConfigPath, []byte(document), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	writeConfig(upstream)
	proxy := setupPlaygroundProxy(t, cfg)
	checkChat := func(token, model string, status int) {
		t.Helper()
		response := proxy.request(http.MethodPost, playgroundChatPath, token, `{"model":"`+model+`"}`)
		if response.Code != status || response.Header().Get("Location") != "" ||
			strings.Contains(response.Body.String(), fixtureKey) || strings.Contains(fmt.Sprint(response.Header()), fixtureKey) {
			t.Fatalf("chat %q returned %d, want %d and no redirect or credential", model, response.Code, status)
		}
	}
	checkChat("", "fast-alias", http.StatusUnauthorized)
	checkChat(proxy.reader, "fast-alias", http.StatusForbidden)
	checkChat(proxy.restrictedAdmin, "fast-alias", http.StatusForbidden)
	checkChat(proxy.admin, "fast-alias", http.StatusNoContent)
	checkChat(proxy.admin, "second", http.StatusNoContent)
	checkChat(proxy.admin, "redirect", http.StatusBadGateway)
	checkChat(proxy.admin, "native", http.StatusForbidden)
	checkChat(proxy.admin, "unknown", http.StatusForbidden)

	for _, token := range []string{proxy.admin, proxy.reader} {
		response := proxy.request(http.MethodGet, playgroundModelsPath, token, "")
		var catalog publicmodels.OpenAIModelList
		if response.Code != http.StatusOK || json.Unmarshal(response.Body.Bytes(), &catalog) != nil || strings.Contains(response.Body.String(), fixtureKey) {
			t.Fatal("unexpected protected model response")
		}
		if token == proxy.admin && (len(catalog.Data) != 1 || catalog.Data[0].ID != "fast-alias") || token == proxy.reader && len(catalog.Data) != 0 {
			t.Fatal("protected catalog did not filter aliases or permissions")
		}
	}

	t.Setenv(playgroundKeyEnvs, "UNRELATED_KEY")
	checkChat(proxy.admin, "fast-alias", http.StatusServiceUnavailable)
	t.Setenv(playgroundKeyEnvs, "VSR_DESKTOP_GATEWAY_KEY")
	writeConfig(unexpected)
	checkChat(proxy.admin, "fast-alias", http.StatusBadGateway)
	if response := proxy.request(http.MethodGet, playgroundModelsPath, proxy.admin, ""); response.Code != http.StatusBadGateway {
		t.Fatal("protected catalog accepted a changed port")
	}
	writeConfig(upstream)
	t.Setenv("DASHBOARD_DESKTOP_MODE", "")
	checkChat(proxy.admin, "second", http.StatusUnauthorized)
}

func TestPlaygroundDesktopRejectsUnexpectedConfiguration(t *testing.T) {
	t.Setenv("DASHBOARD_DESKTOP_MODE", "true")
	t.Setenv("VLLM_SR_GATEWAY", "standalone")
	t.Setenv("VLLM_SR_PORT_OFFSET", "0")
	const endpoint = "http://127.0.0.1:8899"
	const document = `listeners: [{address: 127.0.0.1, port: 8899, api_keys: ["${VSR_DESKTOP_GATEWAY_KEY}"]}]
entrypoints:
  - model_names: [fast]
`
	cfg := &config.Config{EnvoyURL: endpoint, ReadonlyMode: true, AbsConfigPath: filepath.Join(t.TempDir(), "runtime.yaml")}
	check := func(target, data string) {
		t.Helper()
		cfg.EnvoyURL = target
		if err := os.WriteFile(cfg.AbsConfigPath, []byte(data), 0o600); err != nil {
			t.Fatal(err)
		}
		if target, policies, err := readPlaygroundGateway(cfg); err == nil || target != nil || policies != nil {
			t.Fatal("accepted unexpected desktop configuration")
		}
	}
	for _, target := range []string{
		"", "http://:8899", "http://localhost:8899", "http://example.invalid:8899", "http://127.0.0.1", "https://127.0.0.1:8899",
		"http://user@127.0.0.1:8899", endpoint + "/", endpoint + "/v1", endpoint + "?next=1", endpoint + "#fragment",
	} {
		check(target, document)
	}
	for _, change := range [][2]string{
		{"address: 127.0.0.1, ", ""},
		{"127.0.0.1", "0.0.0.0"},
		{"127.0.0.1", "example.invalid"},
		{"port: 8899", "port: 8899, tls: {}"},
		{"port: 8899", "port: 8899, api_key_files: [local]"},
		{"VSR_DESKTOP_GATEWAY_KEY", "OTHER_KEY"},
		{"api_keys: [", "api_keys: [other, "},
		{"listeners: [", "listeners: [{port: 8898}, "},
		{"model_names: [fast]", "model_names: [fast]\n    client_auth: {type: bearer_api_key, api_key_envs: [OTHER_KEY]}"},
		{"model_names: [fast]", "model_names: []"},
	} {
		check(endpoint, strings.Replace(document, change[0], change[1], 1))
	}
	t.Setenv("VLLM_SR_PORT_OFFSET", "1")
	check(endpoint, document)
	t.Setenv("VLLM_SR_PORT_OFFSET", "0")
	t.Setenv("VLLM_SR_GATEWAY", "extproc")
	check(endpoint, document)
	t.Setenv("VLLM_SR_GATEWAY", "standalone")
	cfg.ReadonlyMode = false
	check(endpoint, document)
}
