package jsjson

import (
	"encoding/json"
	"math"
	"reflect"
	"strings"
	"testing"
)

func TestMarshalWritesWhatStringifyWrites(t *testing.T) {
	for _, c := range []struct {
		value any
		want  string
	}{
		{"a<b>&c/d", `"a<b>&c/d"`},
		{"\u2028 \u2029 \u007f \u00e9 \U0001f600", "\"\u2028 \u2029 \u007f \u00e9 \U0001f600\""},
		{"\"\\\b\f\n\r\t\x01", `"\"\\\b\f\n\r\t\u0001"`},
		{`\u2028 \\u2029 \ufffd`, `"\\u2028 \\\\u2029 \\ufffd"`},
		{"cut \xc3 off", "\"cut \ufffd off\""},
		{map[string]any{"<k>": []any{1.5, 1e21, 1e-7, true, nil}}, `{"<k>":[1.5,1e+21,1e-7,true,null]}`},
		{json.RawMessage(`{"b":1.0,"a":"<"}`), `{"b":1.0,"a":"<"}`},
	} {
		got, err := Marshal(c.value)
		if err != nil || string(got) != c.want {
			t.Errorf("Marshal(%q) = %s (%v), want %s", c.value, got, err, c.want)
		}
	}
	got, err := MarshalIndent(map[string]any{"a": []any{}, "b": map[string]any{"c": "&"}})
	if want := "{\n  \"a\": [],\n  \"b\": {\n    \"c\": \"&\"\n  }\n}"; err != nil || string(got) != want {
		t.Errorf("MarshalIndent = %s (%v), want %s", got, err, want)
	}
	if _, err := Marshal(math.NaN()); err == nil {
		t.Error("a number that is not finite has no JSON here")
	}
}

func TestNumberIsStringOfTheDouble(t *testing.T) {
	for n, want := range map[float64]string{
		0: "0", math.Copysign(0, -1): "0", 1: "1", -1.5: "-1.5", 1234567: "1234567",
		4500000001: "4500000001", 1e20: "100000000000000000000", 1e21: "1e+21",
		0.000001: "0.000001", 0.0000001: "1e-7", 9007199254740993: "9007199254740992",
		math.Inf(1): "Infinity", math.Inf(-1): "-Infinity",
	} {
		if got := Number(n); got != want {
			t.Errorf("Number(%v) = %s, want %s", n, got, want)
		}
	}
}

func TestStringIsStringOfTheValue(t *testing.T) {
	for text, want := range map[string]string{
		`"a"`: "a", `null`: "null", `true`: "true", `1e21`: "1e+21",
		`[1,null,"a",[2,[]],{}]`: "1,,a,2,,[object Object]", `{"a":1}`: "[object Object]",
	} {
		var value any
		if err := Unmarshal([]byte(text), &value); err != nil {
			t.Fatal(err)
		}
		if got := String(value); got != want {
			t.Errorf("String(%s) = %q, want %q", text, got, want)
		}
	}
}

func TestEscapeIsTheTextBetweenTheQuotes(t *testing.T) {
	if got, want := Escape("k\"1\\2&<\n"), `k\"1\\2&<\n`; got != want {
		t.Errorf("Escape = %s, want %s", got, want)
	}
}

func TestRewriteChangesEachScalar(t *testing.T) {
	change := strings.NewReplacer("ab", `<"`, "12", "no", "true", "yes").Replace
	for text, want := range map[string]string{
		` {"\u0061b" : ["x\/ab", 12, -1.50, true, null, "", {}, []], "b":"\/\ud800"} `: `` +
			` {"<\"" : ["x/<\"", "no", -1.50, "yes", null, "", {}, []], "b":"\/\ud800"} `,
		`12`:       `"no"`,
		`"a\"ab]"`: `"a\"<\"]"`,
	} {
		if got := string(Rewrite([]byte(text), change)); got != want {
			t.Errorf("Rewrite(%s) = %s, want %s", text, got, want)
		}
	}
}

type part struct {
	Name string  `json:"name,omitempty"`
	Size *int    `json:"size"`
	Part *part   `json:"part"`
	Many []*part `json:"many"`
	own  int
}

func TestUnmarshalTakesAMemberByItsExactName(t *testing.T) {
	var got part
	err := Unmarshal([]byte(` {"name":"a","NAME":"b","part":{"name":"x","size":1},"Size":3,"own":4,"":5,
		"many":[{"Name":"c"},null,{"name":"d"}],"part":{"size":2}} `), &got)
	if err != nil {
		t.Fatal(err)
	}
	two := 2
	want := part{Name: "a", Part: &part{Size: &two}, Many: []*part{{}, nil, {Name: "d"}}}
	if !reflect.DeepEqual(got, want) {
		text, _ := json.Marshal(got)
		t.Errorf("got %s: want name a, the last part alone, and nothing from NAME, Name or Size", text)
	}
}

func TestUnmarshalReadsAnInterfaceAsJSONParseDoes(t *testing.T) {
	var got map[string]any
	if err := Unmarshal([]byte(`{"a":[1e400,-1e400,1.0,9007199254740993],"b":{"c":null,"c":"\ud83d\ude00"}}`), &got); err != nil {
		t.Fatal(err)
	}
	want := map[string]any{
		"a": []any{math.Inf(1), math.Inf(-1), 1.0, float64(9007199254740992)},
		"b": map[string]any{"c": "\U0001f600"},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("got %v, want %v", got, want)
	}
	var one any = "kept"
	if err := Unmarshal([]byte(`null`), &one); err != nil || one != nil {
		t.Errorf("null read as %v (%v)", one, err)
	}
}

func TestUnmarshalReadsAWholeNumberHoweverItIsWritten(t *testing.T) {
	for text, want := range map[string]int{`1.0`: 1, `12e2`: 1200, `-0.0`: 0, `9007199254740991`: 1<<53 - 1} {
		var got part
		if err := Unmarshal([]byte(`{"size":`+text+`}`), &got); err != nil || *got.Size != want {
			t.Errorf("%s: read as %v (%v), want %d", text, got.Size, err, want)
		}
	}
	for _, text := range []string{`1.5`, `1e300`, `-1e400`, `"1"`, `true`} {
		var got part
		if err := Unmarshal([]byte(`{"size":`+text+`}`), &got); err == nil || *got.Size != 0 {
			t.Errorf("%s: read as %v (%v), want it refused and nothing set", text, *got.Size, err)
		}
	}
}

func TestUnmarshalGoesOnPastWhatDoesNotFit(t *testing.T) {
	var got part
	err := Unmarshal([]byte(`{"size":[1,{"name":"in"}],"part":7,"many":[{"part":[]},{"name":{"size":1}},3,{"name":"d"}],"name":"a"}`), &got)
	if err == nil || !strings.HasPrefix(err.Error(), "size: ") {
		t.Errorf("error %v, want the first, which is size's", err)
	}
	if len(got.Many) != 4 || got.Many[3].Name != "d" || got.Name != "a" {
		text, _ := json.Marshal(got)
		t.Errorf("got %s, want what follows to be read", text)
	}
}

func TestUnmarshalNamesTheMemberItCannotRead(t *testing.T) {
	for text, want := range map[string]string{
		`{"part":{"size":"x"}}`:    "part: size: ",
		`{"many":[{},{"name":1}]}`: "many: 1: name: ",
		`{"size":1.5}`:             "size: json: cannot unmarshal number 1.5",
		`{"size":1e300}`:           "size: json: cannot unmarshal number 1e+300",
		`[1]`:                      "array",
		`{"name":"a"} {}`:          "after top-level value",
		`{"name":01}`:              "invalid character",
	} {
		if err := Unmarshal([]byte(text), &part{}); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%s: error %v, want one that says %q", text, err, want)
		}
	}
}

func TestUnmarshalStrictRefusesAMemberWithNoField(t *testing.T) {
	for _, text := range []string{`{"size":1,"colour":2}`, `{"Name":"a"}`, `{"many":[{"own":1}]}`} {
		if err := UnmarshalStrict([]byte(text), &part{}); err == nil || !strings.Contains(err.Error(), "unknown field") {
			t.Errorf("%s: error %v, want an unknown field", text, err)
		}
	}
	if err := UnmarshalStrict([]byte(`{"name":"a","size":1,"part":null}`), &part{}); err != nil {
		t.Error(err)
	}
}
