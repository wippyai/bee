package pyjson

import "testing"

const source = `{"b":[1,2.50,1e3,true,null,"é\u007f<&>\ud83d\ude00\t"],"a":{},"c":[],"b2":"x","a":{"z":1,"y":2}}`

func TestDumpMatchesTheCommittedLayouts(t *testing.T) {
	value, err := Decode([]byte(source))
	if err != nil {
		t.Fatal(err)
	}
	for format, want := range map[Format]string{
		{}:                              `{"b": [1, 2.5, 1000.0, true, null, "\u00e9\u007f<&>\ud83d\ude00\t"], "a": {"z": 1, "y": 2}, "c": [], "b2": "x"}`,
		{SortKeys: true, Unicode: true}: `{"a": {"y": 2, "z": 1}, "b": [1, 2.5, 1000.0, true, null, "é` + "\x7f" + `<&>😀\t"], "b2": "x", "c": []}`,
	} {
		if got := Dump(value, format); got != want {
			t.Errorf("%+v:\n%s\n%s", format, got, want)
		}
	}
	want := "{\n  \"k\": [\n    1,\n    {}\n  ]\n}"
	if got := Dump(O("k", []any{1, O()}), Format{Indent: 2}); got != want {
		t.Errorf("%q", got)
	}
}

func TestEqualIgnoresMemberOrder(t *testing.T) {
	if !Equal(O("a", 1, "b", "2"), O("b", "2", "a", 1)) || Equal(O("a", 1), O("a", 2)) || Equal(O("a", 1), O()) {
		t.Error("equality")
	}
	if _, err := Decode([]byte("{} x")); err == nil {
		t.Error("extra data decodes")
	}
}
