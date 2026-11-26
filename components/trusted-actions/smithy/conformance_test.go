// Package smithy_test checks that the OpenAPI document generated from the
// Smithy model in this directory (../openapi/openapi.json, written by
// `make smithy-build`) and the Go server generated from that document
// (internal/openapi, written by `make generate`) describe the same routes.
//
// A failure means one of the two committed, generated files is stale: run
// `make generate-all`.
package smithy_test

import (
	"encoding/json"
	"net/http"
	"os"
	"reflect"
	"sort"
	"strings"
	"testing"

	"github.com/go-chi/chi/v5"

	"github.com/openshift-online/rosa-trusted-actions/internal/openapi"
)

const generatedSpec = "../openapi/openapi.json"

func TestGeneratedSpecMatchesServerRoutes(t *testing.T) {
	data, err := os.ReadFile(generatedSpec)
	if err != nil {
		t.Fatalf("reading generated spec: %v", err)
	}
	var spec struct {
		Paths map[string]map[string]struct {
			OperationID string `json:"operationId"`
		} `json:"paths"`
	}
	if err := json.Unmarshal(data, &spec); err != nil {
		t.Fatalf("parsing %s: %v", generatedSpec, err)
	}

	want := make([]string, 0)
	for path, item := range spec.Paths {
		for method, op := range item {
			if op.OperationID == "" {
				t.Errorf("%s %s has no operationId", strings.ToUpper(method), path)
			}
			want = append(want, strings.ToUpper(method)+" "+path)
		}
	}
	sort.Strings(want)
	if len(want) == 0 {
		t.Fatalf("%s declares no operations", generatedSpec)
	}

	router := chi.NewRouter()
	openapi.HandlerWithOptions(openapi.Unimplemented{}, openapi.ChiServerOptions{BaseRouter: router})
	got := make([]string, 0)
	err = chi.Walk(router, func(method, route string, _ http.Handler, _ ...func(http.Handler) http.Handler) error {
		got = append(got, method+" "+route)
		return nil
	})
	if err != nil {
		t.Fatalf("walking generated router: %v", err)
	}
	sort.Strings(got)

	if !reflect.DeepEqual(want, got) {
		t.Fatalf("generated spec and generated server disagree; run `make generate-all`\n   spec: %v\n server: %v", want, got)
	}
}
