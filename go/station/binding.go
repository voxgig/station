package station

type TransportFunc func(opctx any, fullurl string, fetchdef map[string]any) (any, error)

// OpInfo is what the adapter extracts from the SDK's op context for the
// hook bridge - entity and op in the descriptor's lowercase spelling,
// and the result outcome ('ok' | 'err' | 'unknown').
type OpInfo struct {
	Entity  string
	Op      string
	Outcome string
}

type BindSpec struct {
	Client       any
	Config       map[string]any
	SDKOptions   map[string]any
	FeatureOpts  map[string]any
	FeatureNames []string
	Mode         func() string
	Fetch        TransportFunc
	SetFetch     func(TransportFunc)
	Streams      func(opctx any) bool
	// OpOf names the operation an SDK context runs; without it an
	// `allow.op` list refuses every request (§16).
	OpOf func(opctx any) *OpRef
}

type FeatureBinding struct {
	Name string
	st   *Station
	opOf func(opctx any) *OpRef
}

// Bind writes nothing into the SDK's options: it reads them once (§3.6).
func Bind(spec *BindSpec) *FeatureBinding {
	if nil == spec {
		return nil
	}

	st, _ := spec.FeatureOpts["station"].(*Station)
	pending, _ := spec.FeatureOpts["station"].(*construction)
	if nil != pending {
		st = pending.st
	}
	if nil == st {
		st = Current()
	}
	if nil == st {
		return nil
	}

	if nil != st.boundEntry(spec.Client) {
		return nil
	}

	// Position guard (design §3.3): the wrap must sit immediately
	// outside the base transport - inside retry/cache/ratelimit - or
	// its http events stop being wire truth. Position in the client's
	// feature list IS init order, so verify it and fail loudly.
	names := spec.FeatureNames
	self, testAt := -1, -1
	for i, name := range names {
		if "station" == name && 0 > self {
			self = i
		}
		if "test" == name && 0 > testAt {
			testAt = i
		}
	}
	expected := 0
	if 0 <= testAt {
		expected = testAt + 1
	}
	if self != expected {
		panic(fail("station_wrap_order",
			"station must init immediately after the base transport; "+
				"feature order is ["+joinNames(names)+"]"))
	}

	entry := st.register(spec.Client, spec.Config, spec.SDKOptions, spec.FeatureOpts, pending)
	name := entry.Name

	inner := spec.Fetch
	mode := spec.Mode
	if nil == mode {
		mode = func() string { return "live" }
	}
	spec.SetFetch(func(opctx any, fullurl string, fetchdef map[string]any) (any, error) {
		return st.transport(entry, mode, inner, spec.Streams, spec.OpOf, opctx, fullurl, fetchdef)
	})

	return &FeatureBinding{Name: name, st: st, opOf: spec.OpOf}
}

// PrePoint's error is the generated feature's to hand to the SDK (§16).
func (binding *FeatureBinding) PrePoint(opctx any) error {
	binding.st.opStart(opctx)
	return binding.st.refused(binding.Name, binding.opOf, opctx)
}

func (binding *FeatureBinding) PreDone(opctx any, info OpInfo) {
	binding.st.opEvent(binding.Name, opctx, info, info.Outcome)
}

func (binding *FeatureBinding) PreUnexpected(opctx any, info OpInfo) {
	binding.st.opEvent(binding.Name, opctx, info, "unexpected")
}

func joinNames(names []string) string {
	out := ""
	for i, name := range names {
		if 0 < i {
			out += ", "
		}
		out += name
	}
	return out
}
