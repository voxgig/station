// The application the fixture suite builds against a generated SDK: the
// first argument names a scenario, the second the API's base, and the run
// prints what it saw as one line of JSON.
package main

import (
	"encoding/json"
	"fmt"
	"os"
	"reflect"

	taskpad "github.com/voxgig-sdk/taskpad-sdk/go"
	"github.com/voxgig/station/go/station"
)

func main() {
	out := map[string]any{"before": station.Provided()}
	run(os.Args[1], os.Args[2], os.Args[3:], out)
	line, err := json.Marshal(out)
	if nil != err {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	fmt.Println(string(line))
}

func run(scenario, base string, args []string, out map[string]any) {
	if "byname" == scenario || "bypackage" == scenario || "refused" == scenario {
		block := map[string]any{"base": base}
		if "bypackage" == scenario {
			block["package"] = "github.com/voxgig-sdk/taskpad-sdk/go"
		}
		if "refused" == scenario {
			block["policy"] = map[string]any{"allow": map[string]any{"op": []any{"load"}}}
		}
		st, err := station.New(&station.Options{Config: map[string]any{
			"station": 1,
			"profiles": map[string]any{"default": map[string]any{
				"sdk": map[string]any{"taskpad": block}}},
		}})
		if nil != err {
			out["err"] = err.Error()
			return
		}
		defer st.Close()
		client, err := st.SDK("taskpad")
		out["after"] = station.Provided()
		if nil != err {
			out["err"] = err.Error()
			report(st, nil, out)
			return
		}
		pad := client.(*taskpad.TaskpadSDK)
		list(pad, out)
		report(st, pad, out)
		return
	}

	st, err := station.New(&station.Options{NoConfig: true})
	if nil != err {
		out["err"] = err.Error()
		return
	}
	defer st.Close()

	extra := map[string]any{"base": base}
	switch scenario {
	case "hoist":
		extra["apikey"] = args[0]
	case "mock":
		extra["feature"] = map[string]any{"test": map[string]any{
			"active": true,
			"entity": map[string]any{"todo": map[string]any{
				"t9": map[string]any{"id": "t9", "title": "mock"}}},
		}}
	case "failedop":
		extra["feature"] = map[string]any{"test": map[string]any{
			"active": true, "entity": map[string]any{"todo": map[string]any{}},
		}}
	case "listsecret":
		extra["feature"] = map[string]any{"station": map[string]any{
			"secret": []any{"a.b", "c.d"},
		}}
	}

	// A named instance is constructed with the placeholder; an unnamed one
	// holds no credential, and the transport places it (station.md §3.6).
	options := st.Options(extra)
	if "named" == scenario {
		options = st.OptionsFor("taskpad", extra)
	}
	pad, err := taskpad.NewTaskpadSDK(options)
	if nil != err {
		out["err"] = err.Error()
		report(st, nil, out)
		return
	}

	switch scenario {
	case "prepare", "named":
		out["apikey"] = optionsOf(pad)["apikey"]
		fetchdef, err := pad.Prepare(map[string]any{"path": "/api/todo", "method": "GET"})
		if nil != err {
			out["err"] = err.Error()
			break
		}
		out["headers"] = fmt.Sprintf("%v", fetchdef["headers"])
		out["fetchdef"] = fmt.Sprintf("%#v", fetchdef)
		list(pad, out)
	case "mock", "failedop":
		id := "nope"
		if "mock" == scenario {
			id = "t9"
		}
		got, err := pad.Todo(nil).Load(map[string]any{"id": id}, nil)
		if nil != err {
			out["err"] = err.Error()
			break
		}
		data, _ := got.(interface{ Data(...any) any }).Data().(map[string]any)
		out["title"] = data["title"]
	case "tap":
		seen := []string{}
		unsub := st.Tap(func(ev station.Event) { seen = append(seen, ev.Kind) })
		list(pad, out)
		unsub()
		out["seen"] = seen
	case "listsecret":
		list(pad, out)
		out["secretname"] = st.Plugins()[0].Secretname
	case "descriptor":
		d, err := st.DescriptorOf("taskpad")
		if nil != err {
			out["err"] = err.Error()
			break
		}
		out["descriptor"] = d
		canonical, err := st.CanonicalDescriptor("taskpad")
		if nil != err {
			out["err"] = err.Error()
			break
		}
		out["canonical"] = canonical
	default:
		list(pad, out)
	}
	report(st, pad, out)
}

func list(pad *taskpad.TaskpadSDK, out map[string]any) {
	got, err := pad.Todo(nil).List(nil, nil)
	if nil != err {
		out["err"] = err.Error()
		return
	}
	if v := reflect.ValueOf(got); reflect.Slice == v.Kind() {
		out["count"] = v.Len()
	}
}

// The options accessor is Options in newer SDKs, and OptionsMap in older ones.
func optionsOf(pad any) map[string]any {
	switch sdk := pad.(type) {
	case interface{ Options() map[string]any }:
		return sdk.Options()
	case interface{ OptionsMap() map[string]any }:
		return sdk.OptionsMap()
	}
	return nil
}

// The options are printed each way fmt prints a map, so the suite can look
// for the credential in all of them.
func report(st *station.Station, pad *taskpad.TaskpadSDK, out map[string]any) {
	out["events"] = st.Events()
	out["status"] = st.Status()
	out["plugins"] = len(st.Plugins())
	if nil != pad {
		opts := optionsOf(pad)
		out["options"] = []string{
			fmt.Sprintf("%v", opts), fmt.Sprintf("%+v", opts), fmt.Sprintf("%#v", opts)}
		if _, has := out["apikey"]; !has {
			out["apikey"] = opts["apikey"]
		}
	}
}
