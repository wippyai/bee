package registry

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/santhosh-tekuri/jsonschema/v6"

	"github.com/wippyai/bee/tools/internal/pyjson"
)

const draft7 = "http://json-schema.org/draft-07/schema#"

// plain converts ordered values into the values a schema validator reads.
func plain(value any) any {
	switch v := value.(type) {
	case *pyjson.Object:
		out := map[string]any{}
		for _, key := range v.Keys() {
			member, _ := v.Get(key)
			out[key] = plain(member)
		}
		return out
	case []any:
		out := make([]any, len(v))
		for i, item := range v {
			out[i] = plain(item)
		}
		return out
	case float64:
		return json.Number(pyjson.Dump(v, pyjson.Format{}))
	}
	return value
}

func compile(t *testing.T, resource string, definition any) *jsonschema.Schema {
	t.Helper()
	compiler := jsonschema.NewCompiler()
	compiler.DefaultDraft(jsonschema.Draft7)
	if definition != nil {
		if err := compiler.AddResource(resource, plain(definition)); err != nil {
			t.Fatal(err)
		}
	}
	schema, err := compiler.Compile(resource)
	if err != nil {
		t.Fatal(err)
	}
	return schema
}

// wellFormed checks a schema against the Draft 7 metaschema.
func wellFormed(t *testing.T, name string, definition any) {
	t.Helper()
	if err := compile(t, draft7, nil).Validate(plain(definition)); err != nil {
		t.Error(name, err)
	}
}

func TestEveryMethodHasValidArgumentAndResultSchemas(t *testing.T) {
	methods := 0
	for identity, entry := range byID(t, Sources...) {
		if entry.Kind != "contract.definition" {
			continue
		}
		for _, item := range List(entry.Data, "methods") {
			method := item.(*pyjson.Object)
			methods++
			for _, direction := range []string{"input_schemas", "output_schemas"} {
				name := identity + " " + Text(method, "name") + " " + direction
				schemas := List(method, direction)
				if len(schemas) == 0 {
					t.Error("no schema:", name)
				}
				for _, schema := range schemas {
					declared := schema.(*pyjson.Object)
					if format := Text(declared, "format"); format != "application/schema+json" {
						t.Error(name, format)
					}
					definition, present := declared.Get("definition")
					if !present {
						t.Fatal("no definition:", name)
					}
					wellFormed(t, name, definition)
				}
			}
		}
	}
	if methods == 0 {
		t.Fatal("no contract methods are declared")
	}
}

func TestUniqueCanonicalDefaultsAndExplicitCompetitors(t *testing.T) {
	entries, err := Entries(root, Sources...)
	if err != nil {
		t.Fatal(err)
	}
	defaults := map[string]string{}
	for _, entry := range entries {
		if entry.Kind != "contract.binding" {
			continue
		}
		for _, item := range List(entry.Data, "contracts") {
			binding := item.(*pyjson.Object)
			contract := Text(binding, "contract")
			value, _ := binding.Get("default")
			isDefault := value == true
			switch {
			case strings.HasPrefix(contract, "bee.drivers:") || strings.HasPrefix(contract, "bee.placement:"):
				if isDefault {
					t.Error(entry.ID, "defaults", contract)
				}
			case strings.HasPrefix(contract, "bee."):
				if !isDefault {
					t.Error(entry.ID, "is not the default of", contract)
				}
			}
			if isDefault {
				if other, taken := defaults[contract]; taken {
					t.Error(contract, "defaults to both", other, "and", entry.ID)
				}
				defaults[contract] = entry.ID
			}
		}
	}
}

func TestWireShapesKeepStructuredFaultsAndDriverReturnPositions(t *testing.T) {
	entries := byID(t, Sources...)
	schema := func(contract, method, direction string, position int) *jsonschema.Schema {
		for _, item := range List(entries[contract].Data, "methods") {
			declared := item.(*pyjson.Object)
			if Text(declared, "name") == method {
				definition, _ := List(declared, direction)[position].(*pyjson.Object).Get("definition")
				return compile(t, "schema.json", definition)
			}
		}
		t.Fatal(contract, method)
		return nil
	}
	valid := func(s *jsonschema.Schema, instance any) {
		t.Helper()
		if err := s.Validate(instance); err != nil {
			t.Error(instance, err)
		}
	}
	invalid := func(s *jsonschema.Schema, instance any) {
		t.Helper()
		if s.Validate(instance) == nil {
			t.Error("accepted", instance)
		}
	}
	output := schema("bee.threads:authority", "create", "output_schemas", 0)
	valid(output, map[string]any{"ok": false, "error": map[string]any{"code": "DENIED", "message": "No authority"}})
	invalid(output, map[string]any{"ok": false, "error": "No authority"})
	request := schema("bee.threads:carrier", "claim", "input_schemas", 0)
	valid(request, map[string]any{"thread_id": "thread", "attempt_id": "attempt", "idempotency_key": "key"})
	invalid(request, map[string]any{"thread_id": "thread", "attempt_id": map[string]any{}, "idempotency_key": "key"})
	valid(schema("bee.drivers:locate_facet", "locate", "output_schemas", 0), nil)
	valid(schema("bee.drivers:locate_facet", "locate", "output_schemas", 1), "probe failed")
}

func TestTraitToolsResolveWithSchemasAndHostScopes(t *testing.T) {
	entries := byID(t, Sources...)
	tools := 0
	for _, namespace := range []string{"bee.gov.traits", "bee.hub.traits", "bee.docs.traits"} {
		for identity, entry := range entries {
			meta := Object(entry.Data, "meta")
			if !strings.HasPrefix(identity, namespace+":") || Text(meta, "type") != "tool" {
				continue
			}
			tools++
			for _, field := range []string{"input_schema", "output_schema"} {
				definition, err := pyjson.Decode([]byte(Text(meta, field)))
				if err != nil {
					t.Fatal(identity, field, err)
				}
				wellFormed(t, identity+" "+field, definition)
			}
			scopes := List(Object(meta, "mcp"), "required_scopes")
			if len(scopes) == 0 {
				t.Fatal("no scope:", identity)
			}
			for _, scope := range scopes {
				kind := entries[scope.(string)].Kind
				if kind != "security.policy" && kind != "security.policy.expr" {
					t.Error(identity, scope, kind)
				}
			}
			policy, _ := entries[scopes[0].(string)].Data.Get("policy")
			if !strings.Contains(pyjson.Dump(policy, pyjson.Format{Unicode: true}), identity) {
				t.Error("the scope does not name", identity)
			}
		}
	}
	if tools == 0 {
		t.Fatal("no trait tools are declared")
	}
	for _, ref := range []string{"bee.gov:overlay_call", "bee.hub.binding:call", "bee.docs.binding:call"} {
		entry, known := entries[ref]
		if !known {
			t.Fatal("absent:", ref)
		}
		if Text(Object(entry.Data, "meta"), "type") == "tool" {
			t.Error(ref, "is a tool")
		}
	}
}
