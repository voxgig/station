package station

import (
	"strings"

	plugin "github.com/voxgig/plugin/go/plugin"
)

const nameRule = "a name starts with a letter or `@` and uses " +
	"`[a-zA-Z0-9.~_-/]`, max 1024"

const tagRule = "a tag uses `[a-zA-Z0-9.~_-]`, max 1024"

// CheckInstanceName reports whether a ref's name half is well formed.
func CheckInstanceName(name string) bool {
	return plugin.CheckName(name)
}

// CheckInstanceTag reports whether a tag, the empty one included, is well formed.
func CheckInstanceTag(tag string) bool {
	return plugin.CheckTag(tag)
}

// CheckRef validates a ref against the joint grammar and returns its
// CANONICAL spelling: a trailing `$` (empty tag) is never kept, so
// `stripe$` and `stripe` are one registry key rather than two.
func CheckRef(ref string) (string, error) {
	name, tag, tagged := cutref(ref)
	if !CheckInstanceName(name) {
		return "", fail("station_instance_api",
			"invalid instance name \""+name+"\" in ref \""+ref+"\": "+
				nameRule+" (§6.1)")
	}
	if !CheckInstanceTag(tag) {
		return "", fail("station_instance_api",
			"invalid instance tag \""+tag+"\" in ref \""+ref+"\": "+
				tagRule+" (§6.1)")
	}
	if !tagged || "" == tag {
		return name, nil
	}
	return ref, nil
}

func cutref(ref string) (name string, tag string, tagged bool) {
	for i := 0; i < len(ref); i++ {
		if '$' == ref[i] {
			return ref[:i], ref[i+1:], true
		}
	}
	return ref, "", false
}

func checkapi(api string, ref string) error {
	if RefApi(ref) != api {
		return fail("station_instance_api",
			"instance \""+ref+"\" names api \""+RefApi(ref)+"\", but the SDK "+
				"passed is api \""+api+"\"; `as` is a tag, not a free name (§6.1)")
	}
	return nil
}

func InstanceRef(api string, fopts map[string]any) (string, error) {
	if explicit := textopt(fopts, "instance"); "" != explicit {
		if err := checkapi(api, explicit); nil != err {
			return "", err
		}
		return CheckRef(explicit)
	}

	as := textopt(fopts, "as")

	// The bare fallback is the SLUG - a name, never a ref: a `$` in it
	// is an invalid name, not an implicit tag.
	if "" == as {
		if !CheckInstanceName(api) {
			return "", fail("station_instance_api",
				"invalid instance name \""+api+"\": "+nameRule+" (§6.1)")
		}
		return api, nil
	}

	if _, _, tagged := cutref(as); !tagged {
		return CheckRef(api + "$" + as)
	}
	if err := checkapi(api, as); nil != err {
		return "", err
	}
	return CheckRef(as)
}

// namedRef is the ref a caller names before construction: an explicit
// instance, or an `as` that is a full ref. A bare tag needs the SDK's
// api, and an invalid name is left for registration to refuse.
func namedRef(fopts map[string]any) string {
	name := textopt(fopts, "instance")
	if "" == name {
		if as := textopt(fopts, "as"); strings.Contains(as, "$") {
			name = as
		}
	}
	if "" == name {
		return ""
	}
	ref, err := CheckRef(name)
	if nil != err {
		return ""
	}
	return ref
}

func textopt(opts map[string]any, key string) string {
	text, _ := opts[key].(string)
	return text
}
