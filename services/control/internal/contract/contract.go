// Package contract validates the same documents consumed by the Rust endpoint.
//
//go:generate cp ../../../../protocol/v1/openapi.json ../../../../protocol/v1/signaling.schema.json ../../../../protocol/v1/errors.json .
package contract

import (
	"bytes"
	"embed"
	"encoding/json"
	"fmt"
	"strings"
	"unicode/utf8"

	jcs "github.com/cyberphone/json-canonicalization/go/src/webpki.org/jsoncanonicalizer"
	js "github.com/santhosh-tekuri/jsonschema/v6"
)

//go:embed *.json
var Documents embed.FS

type Object = map[string]any
type Param struct {
	Name     string
	In       string
	Required bool
	Schema   Object
}
type Operation struct {
	ID, Pattern, Input, Output string
	Status                     int
	Outputs                    map[int]string
	Auth, Idempotent           bool
	Params                     []Param
}
type Contracts struct {
	Schemas    map[string]*js.Schema
	Signal     *js.Schema
	Operations []Operation
	Errors     map[string]int
}

func load(name string, v any) error {
	b, e := Documents.ReadFile(name)
	if e != nil {
		return e
	}
	return json.Unmarshal(b, v)
}

func Load() (*Contracts, error) {
	var spec struct {
		Components struct{ Schemas map[string]Object }
		Paths      map[string]map[string]struct {
			OperationID string
			Security    []any
			Parameters  []Param
			RequestBody struct {
				Content map[string]struct{ Schema map[string]string }
			}
			Responses map[string]struct {
				Content map[string]struct{ Schema map[string]string }
			}
		}
	}
	if e := load("openapi.json", &spec); e != nil {
		return nil, e
	}
	var w Object
	if e := load("signaling.schema.json", &w); e != nil {
		return nil, e
	}
	c := js.NewCompiler()
	c.AssertFormat()
	const api = "urn:remotedesktop:rest"
	const wire = "urn:remotedesktop:signal"
	// References inside the component tree retain their OpenAPI JSON pointers.
	var raw Object
	if e := load("openapi.json", &raw); e != nil {
		return nil, e
	}
	if e := c.AddResource(api, raw); e != nil {
		return nil, e
	}
	if e := c.AddResource(wire, w); e != nil {
		return nil, e
	}
	out := &Contracts{Schemas: make(map[string]*js.Schema), Errors: make(map[string]int)}
	var e error
	out.Signal, e = c.Compile(wire)
	if e != nil {
		return nil, e
	}
	for n := range spec.Components.Schemas {
		out.Schemas[n], e = c.Compile(api + "#/components/schemas/" + n)
		if e != nil {
			return nil, e
		}
	}
	for path, methods := range spec.Paths {
		for method, op := range methods {
			item := Operation{ID: op.OperationID, Pattern: strings.ToUpper(method) + " /v1" + path, Auth: len(op.Security) > 0, Params: op.Parameters}
			item.Input = strings.TrimPrefix(op.RequestBody.Content["application/json"].Schema["$ref"], "#/components/schemas/")
			item.Outputs = map[int]string{}
			for code, response := range op.Responses {
				if code != "default" {
					var status int
					fmt.Sscan(code, &status)
					model := strings.TrimPrefix(response.Content["application/json"].Schema["$ref"], "#/components/schemas/")
					item.Outputs[status] = model
					if status >= 200 && status < 300 && (item.Status == 0 || status < item.Status) {
						item.Status = status
						item.Output = model
					}
				}
			}
			for _, p := range op.Parameters {
				if p.Name == "Idempotency-Key" {
					item.Idempotent = true
				}
			}
			out.Operations = append(out.Operations, item)
		}
	}
	var catalog struct {
		Codes map[string]struct {
			HTTPStatus int `json:"http_status"`
		}
	}
	if e = load("errors.json", &catalog); e != nil {
		return nil, e
	}
	for code, v := range catalog.Codes {
		out.Errors[code] = v.HTTPStatus
	}
	return out, nil
}

// Canonical rejects duplicate members, invalid Unicode and non-object roots.
func Canonical(b []byte) ([]byte, error) {
	if !utf8.Valid(b) || !json.Valid(b) {
		return nil, fmt.Errorf("invalid JSON")
	}
	b = bytes.TrimSpace(b)
	if len(b) == 0 || b[0] != '{' {
		return nil, fmt.Errorf("object required")
	}
	return jcs.Transform(b)
}
func Decode(b []byte) (Object, []byte, error) {
	c, e := Canonical(b)
	if e != nil {
		return nil, nil, e
	}
	var o Object
	d := json.NewDecoder(bytes.NewReader(c))
	d.UseNumber()
	e = d.Decode(&o)
	return o, c, e
}
func Bytes(v any) []byte {
	b, e := json.Marshal(v)
	if e != nil {
		panic(e)
	}
	b, e = Canonical(b)
	if e != nil {
		panic(e)
	}
	return b
}
