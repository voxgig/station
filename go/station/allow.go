// The allowlist station enforces itself (design §16).
//
// A port of typescript/src/allow.ts, which is canonical.
package station

import "strings"

// OpRef names an operation: Entity and Action are empty where it has none.
type OpRef struct {
	Entity string
	Name   string
	Action string
}

// AllowCheck is "ok", or the code of the list that refuses: the operation
// first, then the method. A nil op or an empty method is not checked.
func AllowCheck(policy any, op *OpRef, method string) string {
	rules, is := policy.(map[string]any)
	if !is {
		return "ok"
	}
	if list, listed := listItems(rules["op"]); nil != op && listed {
		admitted := entries(list)
		found := false
		for _, key := range OpKeys(*op) {
			if admitted[strings.ToUpper(key)] {
				found = true
				break
			}
		}
		if !found {
			return "station_op_allow"
		}
	}
	if list, listed := listItems(rules["method"]); "" != method && listed {
		if !entries(list)[strings.ToUpper(method)] {
			return "station_method_allow"
		}
	}
	return "ok"
}

// OpKeys are the keys an operation is admitted by, most specific first.
func OpKeys(op OpRef) []string {
	if "" == op.Entity && ("direct" == op.Name || "graphql" == op.Name) {
		return []string{op.Name}
	}
	keys := []string{}
	if "" != op.Entity {
		base := op.Entity + "." + op.Name
		if "" != op.Action {
			keys = append(keys, base+":"+op.Action)
		}
		keys = append(keys, base)
	}
	return append(keys, op.Name, "*")
}

func AllowRefusal(code string, plugin string, op *OpRef, method string) *Error {
	if "station_op_allow" == code {
		return fail(code, "operation \""+OpKeys(*op)[0]+
			"\" denied by the allow.op policy of plugin \""+plugin+"\"")
	}
	return fail(code, "method \""+strings.ToUpper(method)+
		"\" denied by the allow.method policy of plugin \""+plugin+"\"")
}

// nil where `op` is no list, which leaves nothing unchecked.
func unnamedOpRefusal(policy any, plugin string) *Error {
	if _, listed := listItems(asMap(policy)["op"]); !listed {
		return nil
	}
	return fail("station_op_allow", "every operation denied: the allow.op policy of plugin \""+
		plugin+"\" cannot be checked, since its SDK was generated before station 0.6.0 and "+
		"names no operation; generate the SDK again")
}

func entries(list []any) map[string]bool {
	out := map[string]bool{}
	for _, one := range list {
		if text, is := one.(string); is {
			if entry := strings.ToUpper(strings.TrimSpace(text)); "" != entry {
				out[entry] = true
			}
		}
	}
	return out
}
