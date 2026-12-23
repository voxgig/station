package daemon

import "strings"

// The allowlist (§16, the `allow` corpus section), from the proxy-side
// profile: a port of typescript/src/allow.ts, which is canonical.

// opRef names an operation; Entity and Action are "" where it has none.
type opRef struct {
	Entity string
	Name   string
	Action string
}

const allowOK = "ok"

// allowCheck is allowOK, or the code of the list that refuses: the
// operation first, then the method. A nil op or an empty method is not checked.
func allowCheck(policy any, op *opRef, method string) string {
	rules, is := policy.(map[string]any)
	if !is {
		return allowOK
	}
	if list, listed := rules["op"].([]any); op != nil && listed {
		admitted := allowEntries(list)
		found := false
		for _, key := range opKeys(*op) {
			if admitted[strings.ToUpper(key)] {
				found = true
				break
			}
		}
		if !found {
			return CodeOpAllow
		}
	}
	if list, listed := rules["method"].([]any); method != "" && listed {
		if !allowEntries(list)[strings.ToUpper(method)] {
			return CodeMethodAllow
		}
	}
	return allowOK
}

// opKeys are the keys an operation is admitted by, most specific first.
// Raw access is admitted by its own name alone.
func opKeys(op opRef) []string {
	if op.Entity == "" && (op.Name == "direct" || op.Name == "graphql") {
		return []string{op.Name}
	}
	keys := []string{}
	if op.Entity != "" {
		base := op.Entity + "." + op.Name
		if op.Action != "" {
			keys = append(keys, base+":"+op.Action)
		}
		keys = append(keys, base)
	}
	return append(keys, op.Name, "*")
}

// allowRefusal is the message of a refusal, in the library's words.
func allowRefusal(code string, ref string, op *opRef, method string) string {
	if code == CodeOpAllow {
		return "operation \"" + opKeys(*op)[0] + "\" denied by the allow.op policy of plugin \"" + ref + "\""
	}
	return "method \"" + strings.ToUpper(method) + "\" denied by the allow.method policy of plugin \"" + ref + "\""
}

func allowEntries(list []any) map[string]bool {
	out := map[string]bool{}
	for _, one := range list {
		if text, is := one.(string); is {
			if entry := strings.ToUpper(strings.TrimSpace(text)); entry != "" {
				out[entry] = true
			}
		}
	}
	return out
}
