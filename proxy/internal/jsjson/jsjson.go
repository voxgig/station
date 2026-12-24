// Package jsjson reads and writes JSON as JavaScript does where
// encoding/json does otherwise.
package jsjson

import (
	"bytes"
	"encoding/json"
	"fmt"
	"math"
	"reflect"
	"strconv"
	"strings"
	"sync"
)

// What encoding/json escapes and JSON.stringify writes as it is, the last
// for a byte that is not UTF-8. An escaped backslash is passed over.
var unescape = strings.NewReplacer(`\\`, `\\`, `\u2028`, "\u2028", `\u2029`, "\u2029", `\ufffd`, "\ufffd")

// Marshal writes v as JSON.stringify(v) does, but refuses a number that is
// not finite, and keeps the sign of -0.
func Marshal(v any) ([]byte, error) { return marshal(v, "") }

// MarshalIndent writes v as JSON.stringify(v, null, 2) does.
func MarshalIndent(v any) ([]byte, error) { return marshal(v, "  ") }

func marshal(v any, indent string) ([]byte, error) {
	var out bytes.Buffer
	enc := json.NewEncoder(&out)
	enc.SetEscapeHTML(false)
	enc.SetIndent("", indent)
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	return []byte(unescape.Replace(strings.TrimSuffix(out.String(), "\n"))), nil
}

// Escape is text as a JSON string holds it, between the quotes.
func Escape(text string) string {
	quoted, _ := Marshal(text)
	return string(quoted[1 : len(quoted)-1])
}

// Rewrite is text, which is JSON, with each name, string and other scalar
// as change gives it back. What changes is written as a string.
func Rewrite(text []byte, change func(string) string) []byte {
	var out bytes.Buffer
	for r := (reader{text: text}); r.at < len(text); {
		if c := text[r.at]; strings.IndexByte(" \t\r\n:,[]{}", c) >= 0 {
			out.WriteByte(c)
			r.at++
			continue
		}
		scalar := r.value()
		old := string(scalar)
		_ = json.Unmarshal(scalar, &old)
		if changed := change(old); changed != old {
			scalar = []byte(`"` + Escape(changed) + `"`)
		}
		out.Write(scalar)
	}
	return out.Bytes()
}

// Number writes a double as String(n) does.
func Number(n float64) string {
	switch {
	case n == 0:
		return "0"
	case math.IsInf(n, 1):
		return "Infinity"
	case math.IsInf(n, -1):
		return "-Infinity"
	}
	text, _ := json.Marshal(n)
	return string(text)
}

// String writes a value of Unmarshal's as String(value) does.
func String(value any) string {
	switch v := value.(type) {
	case nil:
		return "null"
	case string:
		return v
	case bool:
		return strconv.FormatBool(v)
	case float64:
		return Number(v)
	case []any:
		texts := make([]string, len(v))
		for i, one := range v {
			if one != nil {
				texts[i] = String(one)
			}
		}
		return strings.Join(texts, ",")
	}
	return "[object Object]"
}

// Unmarshal is json.Unmarshal into a new value, but a struct takes a member
// by the exact name its tag gives, and of a repeated one the last alone,
// where encoding/json takes URL for url and merges objects of one name.
// In an interface, a number past a double's range is infinity.
func Unmarshal(text []byte, v any) error { return unmarshal(text, v, false) }

// UnmarshalStrict also refuses a member the struct has no field for.
func UnmarshalStrict(text []byte, v any) error { return unmarshal(text, v, true) }

func unmarshal(text []byte, v any, strict bool) error {
	if !json.Valid(text) {
		return json.Unmarshal(text, new(any))
	}
	r := reader{text: text, strict: strict}
	return r.read(reflect.ValueOf(v).Elem())
}

// reader passes over text, which is JSON.
type reader struct {
	text   []byte
	at     int
	strict bool
}

// read reads the next value into v. As encoding/json does, it goes on past
// what does not fit, and its error is the first of them.
func (r *reader) read(v reflect.Value) error {
	v.SetZero()
	next := r.next()
	switch kind := v.Kind(); {
	case next == 'n' || plain(v.Type()):
	case kind == reflect.Pointer:
		v.Set(reflect.New(v.Type().Elem()))
		return r.read(v.Elem())
	case kind == reflect.Interface:
		v.Set(reflect.ValueOf(tree(r.value())))
		return nil
	case v.CanInt():
		var n float64
		if err := json.Unmarshal(r.value(), &n); err != nil {
			return err
		}
		if whole := int64(n); float64(whole) == n && !v.OverflowInt(whole) {
			v.SetInt(whole)
			return nil
		}
		return &json.UnmarshalTypeError{Value: "number " + Number(n), Type: v.Type()}
	case next == '[' && kind == reflect.Slice:
		v.Set(reflect.MakeSlice(v.Type(), 0, 0))
		return r.members(v)
	case next == '{' && kind == reflect.Map:
		v.Set(reflect.MakeMap(v.Type()))
		return r.members(v)
	case next == '{' && kind == reflect.Struct:
		return r.members(v)
	}
	return json.Unmarshal(r.value(), v.Addr().Interface())
}

func (r *reader) members(v reflect.Value) error {
	var first error
	r.at++
	for i := 0; ; i++ {
		if next := r.next(); next == ']' || next == '}' {
			r.at++
			return first
		}
		name := strconv.Itoa(i)
		if v.Kind() != reflect.Slice {
			_ = json.Unmarshal(r.value(), &name)
		}
		if err := r.member(v, name); first == nil {
			first = err
		}
	}
}

func (r *reader) member(v reflect.Value, name string) error {
	var item reflect.Value
	if v.Kind() == reflect.Struct {
		at, known := fieldsOf(v.Type())[name]
		if !known {
			r.next()
			r.value()
			if r.strict {
				return fmt.Errorf("unknown field %q", name)
			}
			return nil
		}
		item = v.Field(at)
	} else {
		item = reflect.New(v.Type().Elem()).Elem()
	}
	err := r.read(item)
	switch v.Kind() {
	case reflect.Map:
		v.SetMapIndex(reflect.ValueOf(name), item)
	case reflect.Slice:
		v.Set(reflect.Append(v, item))
	}
	if err != nil {
		return fmt.Errorf("%s: %w", name, err)
	}
	return nil
}

// next is the byte the next value or closing bracket starts with.
func (r *reader) next() byte {
	for strings.IndexByte(" \t\r\n:,", r.text[r.at]) >= 0 {
		r.at++
	}
	return r.text[r.at]
}

// value passes over the value that starts here, and gives its text.
func (r *reader) value() []byte {
	start, depth := r.at, 0
	for ; r.at < len(r.text); r.at++ {
		switch c := r.text[r.at]; {
		case c == '"':
			for r.at++; r.text[r.at] != '"'; r.at++ {
				if r.text[r.at] == '\\' {
					r.at++
				}
			}
		case c == '{' || c == '[':
			depth++
		case depth == 0 && strings.IndexByte(" \t\r\n,]}", c) >= 0:
			return r.text[start:r.at]
		case c == '}' || c == ']':
			depth--
		default:
			continue
		}
		if depth == 0 {
			r.at++
			return r.text[start:r.at]
		}
	}
	return r.text[start:]
}

var unmarshaler = reflect.TypeOf((*json.Unmarshaler)(nil)).Elem()

// plain says whether encoding/json reads all of t as JavaScript does.
func plain(t reflect.Type) bool {
	switch {
	case reflect.PointerTo(t).Implements(unmarshaler):
		return true
	case t.Kind() == reflect.Map, t.Kind() == reflect.Pointer, t.Kind() == reflect.Slice:
		return plain(t.Elem())
	}
	return t.Kind() == reflect.Bool || t.Kind() == reflect.String
}

var fields sync.Map

func fieldsOf(t reflect.Type) map[string]int {
	if known, ok := fields.Load(t); ok {
		return known.(map[string]int)
	}
	byName := map[string]int{}
	for i := 0; i < t.NumField(); i++ {
		name, _, _ := strings.Cut(t.Field(i).Tag.Get("json"), ",")
		if name != "" && name != "-" {
			byName[name] = i
		}
	}
	fields.Store(t, byName)
	return byName
}

func tree(text []byte) any {
	var value any
	if json.Unmarshal(text, &value) == nil {
		return value
	}
	dec := json.NewDecoder(bytes.NewReader(text))
	dec.UseNumber()
	_ = dec.Decode(&value)
	return doubles(value)
}

func doubles(value any) any {
	switch value := value.(type) {
	case json.Number:
		n, _ := strconv.ParseFloat(string(value), 64)
		return n
	case []any:
		for i, item := range value {
			value[i] = doubles(item)
		}
	case map[string]any:
		for name, item := range value {
			value[name] = doubles(item)
		}
	}
	return value
}
