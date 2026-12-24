package daemon

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"

	"github.com/voxgig/sekreto/go/plugins"
	"github.com/voxgig/sekreto/go/sekreto"
	"github.com/voxgig/station/proxy/internal/jsjson"
)

type broker struct {
	mu    sync.Mutex
	sek   *sekreto.Sekreto
	cache map[string]string
	held  []string
}

// newBroker builds the broker over sekreto's declarative ProviderSpec
// form - the profile's providers array, a memory store's values as text
// (§5.2: station neither extends nor validates the grammar; sekreto's
// own error is the one the operator sees).
func newBroker(providers []any) (*broker, error) {
	if providers == nil {
		providers = []any{map[string]any{"kind": "env"}}
	}
	chain := make([]any, len(providers))
	for i, provider := range providers {
		chain[i] = textValues(provider)
	}
	text, err := json.Marshal(chain)
	if err != nil {
		return nil, fmt.Errorf("station: invalid provider chain: %w", err)
	}
	var specs []*sekreto.ProviderSpec
	if err := jsjson.Unmarshal(text, &specs); err != nil {
		return nil, fmt.Errorf("station: invalid provider chain: %w", err)
	}
	sek, err := sekreto.New(&sekreto.Options{
		Plugins:   plugins.All(),
		Providers: specs,
	})
	if err != nil {
		return nil, fmt.Errorf("station: %s", err.Error())
	}
	return &broker{
		sek:   sek,
		cache: map[string]string{},
	}, nil
}

// textValues writes a memory store's values as text, the one thing
// sekreto's store takes. A null is a value the store does not have.
func textValues(provider any) any {
	held, is := asMap(provider)["values"].(map[string]any)
	if !is {
		return provider
	}
	texts := map[string]string{}
	for key, value := range held {
		if value != nil {
			texts[key] = jsjson.String(value)
		}
	}
	out := map[string]any{}
	for key, value := range asMap(provider) {
		out[key] = value
	}
	out["values"] = texts
	return out
}

type resolveErr struct {
	code    string
	message string
}

func (e *resolveErr) Error() string { return e.code + ": " + e.message }

func (b *broker) value(ref string, name string) (string, *resolveErr) {
	b.mu.Lock()
	defer b.mu.Unlock()

	if cached, has := b.cache[name]; has {
		return cached, nil
	}

	found, err := b.sek.Get(name)
	if err != nil {
		var sekerr *sekreto.SekretoError
		if errors.As(err, &sekerr) && strings.Contains(sekerr.Message, "unknown secret") {
			return "", &resolveErr{code: CodeSecretNoValue,
				message: "no store had \"" + name + "\" for instance \"" + ref + "\""}
		}
		return "", &resolveErr{code: CodeSecretError, message: err.Error()}
	}

	b.cache[name] = found
	b.held = append(b.held, found)
	return found, nil
}

// credential is the value the proxy places for an instance (§5.3): where
// its kind is basic, the Base64 of the first, a colon and the second, which
// no store having reads as empty; otherwise the first alone.
func (b *broker) credential(ref string, names []string, kind string) (string, *resolveErr) {
	first, rerr := b.value(ref, names[0])
	if rerr != nil || kind != "basic" {
		return first, rerr
	}
	second := ""
	if len(names) > 1 {
		second, rerr = b.value(ref, names[1])
		if rerr != nil && rerr.code != CodeSecretNoValue {
			return "", rerr
		}
	}
	composite := base64.StdEncoding.EncodeToString([]byte(first + ":" + second))
	b.mu.Lock()
	defer b.mu.Unlock()
	for _, held := range b.held {
		if held == composite {
			return composite, nil
		}
	}
	b.held = append(b.held, composite)
	return composite, nil
}

// scrub replaces every value this broker ever held, then sekreto's Redact
// catches what it resolved that station never saw (§7, §15). In the other
// order, Redact could split a held value.
func (b *broker) scrub(text string) string { return b.scrubber()(text) }

func (b *broker) scrubber() func(string) string {
	forms := formsOf(b.heldValues())
	return func(text string) string {
		out, _ := forms.redact(text)
		return b.sek.Redact(out)
	}
}

func (b *broker) heldValues() []string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return append([]string(nil), b.held...)
}

func (b *broker) chainSources() []string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.sek.Sources()
}

// storeFor reports which store answers for a name - sekreto's
// Stores()/HasIn, never Get: station_secrets reports placement, not
// values (§7). Empty store with nil error is a miss everywhere; an
// error is §5.2's "store could not answer", surfaced verbatim.
func (b *broker) storeFor(name string) (string, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	for _, store := range b.sek.Stores() {
		has, err := b.sek.HasIn(store, name)
		if err != nil {
			return "", err
		}
		if has {
			return store, nil
		}
	}
	return "", nil
}

const redactedMarker = "[redacted]"
