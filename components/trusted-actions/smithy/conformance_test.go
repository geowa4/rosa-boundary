// Package smithy_test asserts that the Smithy model in this directory
// describes the same API as the hand-written OpenAPI contract in ../openapi
// (the source of the generated server interface and of the types used by the
// rta client), and the same routes as the generated chi server.
//
// The Smithy side is read from openapi/TrustedActions.openapi.json, the
// committed output of `make smithy-build`. Both documents are fully
// dereferenced and reduced to their wire contract before comparison; see
// normalize for exactly what is and is not compared.
package smithy_test

import (
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"testing"

	"github.com/go-chi/chi/v5"
	"gopkg.in/yaml.v3"

	"github.com/openshift-online/rosa-trusted-actions/internal/openapi"
)

const (
	handWrittenSpec = "../openapi/openapi.yaml"
	smithySpec      = "openapi/TrustedActions.openapi.json"
)

func TestSmithySpecMatchesOpenAPIContract(t *testing.T) {
	want := normalize(t, load(t, handWrittenSpec))
	got := normalize(t, load(t, smithySpec))

	var diffs []string
	diff("", want, got, &diffs)
	if len(diffs) > 0 {
		t.Fatalf("Smithy-generated spec (%s) differs from the OpenAPI contract (%s) in %d place(s):\n  %s\n"+
			"Update smithy/model and run `make smithy-build`, or update the OpenAPI contract.",
			smithySpec, handWrittenSpec, len(diffs), strings.Join(diffs, "\n  "))
	}
	if n := len(want["operations"].(map[string]any)); n == 0 {
		t.Fatal("no operations compared; the comparison is vacuous")
	}
}

func TestSmithySpecMatchesServerRoutes(t *testing.T) {
	spec := normalize(t, load(t, smithySpec))
	want := make([]string, 0)
	for key := range spec["operations"].(map[string]any) {
		want = append(want, key)
	}
	sort.Strings(want)

	router := chi.NewRouter()
	openapi.HandlerWithOptions(openapi.Unimplemented{}, openapi.ChiServerOptions{BaseRouter: router})
	got := make([]string, 0)
	err := chi.Walk(router, func(method, route string, _ http.Handler, _ ...func(http.Handler) http.Handler) error {
		got = append(got, method+" "+route)
		return nil
	})
	if err != nil {
		t.Fatalf("walking generated router: %v", err)
	}
	sort.Strings(got)

	if !reflect.DeepEqual(want, got) {
		t.Fatalf("Smithy operations do not match generated server routes\n smithy: %v\n server: %v", want, got)
	}
}

// load reads a YAML or JSON OpenAPI document and inlines every $ref, both
// in-document pointers and references to other files.
func load(t *testing.T, path string) map[string]any {
	t.Helper()
	root := readFile(t, path)
	doc, ok := deref(t, root, root, filepath.Dir(path), 0).(map[string]any)
	if !ok {
		t.Fatalf("%s: document is not an object", path)
	}
	return doc
}

func readFile(t *testing.T, path string) any {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("reading spec: %v", err)
	}
	var out any
	if err := yaml.Unmarshal(data, &out); err != nil {
		t.Fatalf("parsing %s: %v", path, err)
	}
	return out
}

func deref(t *testing.T, node, root any, dir string, depth int) any {
	t.Helper()
	if depth > 50 {
		t.Fatal("reference depth exceeded; cyclic $ref?")
	}
	switch n := node.(type) {
	case map[string]any:
		if ref, ok := n["$ref"].(string); ok {
			if pointer, found := strings.CutPrefix(ref, "#/"); found {
				target := root
				for _, part := range strings.Split(pointer, "/") {
					part = strings.NewReplacer("~1", "/", "~0", "~").Replace(part)
					obj, ok := target.(map[string]any)
					if !ok || obj[part] == nil {
						t.Fatalf("unresolvable reference %q", ref)
					}
					target = obj[part]
				}
				return deref(t, target, root, dir, depth+1)
			}
			file := filepath.Join(dir, ref)
			sub := readFile(t, file)
			return deref(t, sub, sub, filepath.Dir(file), depth+1)
		}
		out := make(map[string]any, len(n))
		for k, v := range n {
			out[k] = deref(t, v, root, dir, depth+1)
		}
		return out
	case []any:
		out := make([]any, len(n))
		for i, v := range n {
			out[i] = deref(t, v, root, dir, depth+1)
		}
		return out
	default:
		return node
	}
}

// normalize reduces a dereferenced OpenAPI document to its wire contract:
//
//   - info title and version
//   - every operation, keyed "METHOD /path", with its operationId, tags,
//     effective security requirements, parameters, request body and responses
//   - the full JSON schema of every parameter, request and response body
//
// Deliberately not compared, because they do not change what goes over the
// wire: descriptions, summaries, examples, the servers block, component and
// security scheme names, top-level tag descriptions, the case of the first
// letter of operationId (Smithy shape names are UpperCamelCase; oapi-codegen
// upper-cases it either way) and the case of the HTTP auth scheme name.
func normalize(t *testing.T, doc map[string]any) map[string]any {
	t.Helper()
	info, _ := doc["info"].(map[string]any)
	schemes := map[string]any{}
	if components, ok := doc["components"].(map[string]any); ok {
		schemes, _ = components["securitySchemes"].(map[string]any)
	}

	operations := map[string]any{}
	paths, _ := doc["paths"].(map[string]any)
	for path, item := range paths {
		for method, raw := range item.(map[string]any) {
			op := raw.(map[string]any)
			security, ok := op["security"]
			if !ok {
				security = doc["security"]
			}

			params := map[string]any{}
			if list, ok := op["parameters"].([]any); ok {
				for _, p := range list {
					param := p.(map[string]any)
					required, _ := param["required"].(bool)
					params[fmt.Sprintf("%v:%v", param["in"], param["name"])] = map[string]any{
						"required": required,
						"schema":   schema(param["schema"]),
					}
				}
			}

			var body any
			if rb, ok := op["requestBody"].(map[string]any); ok {
				required, _ := rb["required"].(bool)
				body = map[string]any{"required": required, "content": content(rb["content"])}
			}

			responses := map[string]any{}
			for status, r := range op["responses"].(map[string]any) {
				responses[status] = content(r.(map[string]any)["content"])
			}

			id, _ := op["operationId"].(string)
			if id != "" {
				id = strings.ToLower(id[:1]) + id[1:]
			}
			operations[strings.ToUpper(method)+" "+path] = map[string]any{
				"operationId": id,
				"tags":        op["tags"],
				"security":    resolveSecurity(t, security, schemes),
				"parameters":  params,
				"requestBody": body,
				"responses":   responses,
			}
		}
	}

	return map[string]any{
		"title":      info["title"],
		"version":    info["version"],
		"operations": operations,
	}
}

func resolveSecurity(t *testing.T, security any, schemes map[string]any) any {
	t.Helper()
	list, _ := security.([]any)
	out := make([]any, 0, len(list))
	for _, requirement := range list {
		for name, scopes := range requirement.(map[string]any) {
			def, ok := schemes[name].(map[string]any)
			if !ok {
				t.Fatalf("security requirement references unknown scheme %q", name)
			}
			scheme, _ := def["scheme"].(string)
			out = append(out, map[string]any{
				"type":         def["type"],
				"scheme":       strings.ToLower(scheme),
				"bearerFormat": def["bearerFormat"],
				"scopes":       scopes,
			})
		}
	}
	return out
}

func content(node any) any {
	media, _ := node.(map[string]any)
	out := make(map[string]any, len(media))
	for mediaType, m := range media {
		out[mediaType] = schema(m.(map[string]any)["schema"])
	}
	return out
}

// schema canonicalises a JSON schema: allOf is merged into one object schema,
// documentation keywords are dropped, `required` is sorted, and an
// unconstrained additionalProperties (the JSON Schema default) is removed.
func schema(node any) any {
	in, ok := node.(map[string]any)
	if !ok {
		return node
	}
	out := map[string]any{}
	properties := map[string]any{}
	required := map[string]bool{}

	var merge func(s map[string]any)
	merge = func(s map[string]any) {
		for key, value := range s {
			switch key {
			case "description", "example", "examples", "title":
			case "allOf":
				for _, part := range value.([]any) {
					merge(part.(map[string]any))
				}
			case "properties":
				for name, prop := range value.(map[string]any) {
					properties[name] = schema(prop)
				}
			case "required":
				for _, name := range value.([]any) {
					required[name.(string)] = true
				}
			case "items":
				out[key] = schema(value)
			case "additionalProperties":
				if value == true {
					continue
				}
				if m, ok := value.(map[string]any); ok && len(m) == 0 {
					continue
				}
				out[key] = schema(value)
			default:
				out[key] = value
			}
		}
	}
	merge(in)

	if len(properties) > 0 {
		out["properties"] = properties
	}
	if len(required) > 0 {
		names := make([]any, 0, len(required))
		for name := range required {
			names = append(names, name)
		}
		sort.Slice(names, func(i, j int) bool { return names[i].(string) < names[j].(string) })
		out["required"] = names
	}
	return out
}

func diff(path string, want, got any, out *[]string) {
	wantMap, wantIsMap := want.(map[string]any)
	gotMap, gotIsMap := got.(map[string]any)
	if wantIsMap && gotIsMap {
		keys := map[string]bool{}
		for k := range wantMap {
			keys[k] = true
		}
		for k := range gotMap {
			keys[k] = true
		}
		sorted := make([]string, 0, len(keys))
		for k := range keys {
			sorted = append(sorted, k)
		}
		sort.Strings(sorted)
		for _, k := range sorted {
			w, inWant := wantMap[k]
			g, inGot := gotMap[k]
			switch {
			case !inWant:
				*out = append(*out, fmt.Sprintf("%s/%s: only in Smithy spec: %v", path, k, g))
			case !inGot:
				*out = append(*out, fmt.Sprintf("%s/%s: only in OpenAPI contract: %v", path, k, w))
			default:
				diff(path+"/"+k, w, g, out)
			}
		}
		return
	}
	if !reflect.DeepEqual(want, got) {
		*out = append(*out, fmt.Sprintf("%s: OpenAPI contract has %v, Smithy spec has %v", path, want, got))
	}
}
