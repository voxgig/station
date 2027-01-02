package daemon

import (
	"net/http"
	"regexp"
	"strings"

	"github.com/voxgig/station/proxy/internal/jsjson"
)

var (
	// credentialNameRe is how a credential's name ends, with an s for several.
	credentialNameRe = regexp.MustCompile(`(?i)(?:assertion|authorization|bearer|credential|jwt|` +
		`pass(?:code|phrase|wd|word)|secret|token|(?:access|api|auth|private|secret|signing)[-_ ]?key)(s)?\]?$`)
	// placeNameRe is how the name of a place in a list ends.
	placeNameRe = regexp.MustCompile(`(?i)(?:after|before|continu(?:ation|e)|cursor|delta|next|offset|` +
		`pag(?:e|ing|ination)|prev(?:ious)?|resum(?:e|ption)|scroll|skip|start|sync)[-_ ]?token$`)
	// heldNameRe names the credential in an object that is named for it.
	heldNameRe = regexp.MustCompile(`(?i)^(?:access|key|plain(?:text)?|raw|refresh|value)$`)

	// jsonPartRe splits JSON, also cut short, into strings, of which a colon
	// makes one a name, brackets and bare values.
	jsonPartRe = regexp.MustCompile(`(?s)"((?:[^"\\]|\\.)*)("(\s*:)?)?|[{}\[\]]|[^\s"{}\[\]:,]+`)
	escapeRe   = regexp.MustCompile(`(?:\\u[0-9a-fA-F]{4})+|\\["\\/bfnrt]`)
	dateRe     = regexp.MustCompile(`^\d{4}-\d\d-\d\d(?:[T ][-+:.\dZ]*)?$`)

	// pairRe finds a parameter of a form, a URL or a header, up to its value.
	pairRe = regexp.MustCompile(`([^\s"'<>?&#;=\\,(){}]+)=+`)
	// aloneRe is a form or a URL with no text around it.
	aloneRe = regexp.MustCompile(`^[^\s"'<>?&#;=,(){}]*(?:[?#]|=[^\s"<>?&#]*[?&#])[^\s"<>]*\s*$`)
	// closedRe is the quote that ends what is around an empty value.
	closedRe = regexp.MustCompile(`^["'](?:[\s,:;)}\]<>]|/>|$)`)
	// quotedRe is a value in quotes, also cut short; endRe is what may follow it.
	quotedRe = regexp.MustCompile(`(?s)^(?:"((?:[^"\\]|\\.|"")*)(?:"|\\?$)|'((?:[^'\\]|\\.|'')*)(?:'|\\?$))`)
	endRe    = regexp.MustCompile(`^(?:[.!?]*(?:\s|$)|/?>|["'<,:;)}\]&#|])`)
	// heldRe is what a value holds in place of a credential.
	heldRe = regexp.MustCompile(placeholderRe.String() + "|" + regexp.QuoteMeta(redactedMarker))
	// nextRe is a further parameter that has a value.
	nextRe = regexp.MustCompile(`[&,;][({\['"]*[\w.%\[\]-]+=["']?[^\s"'<>&#;=\\,)}\]]`)
)

// naming is what a name says of its value.
type naming int

const (
	unnamed     naming = iota
	likelyNamed        // a credential if it reads as a key
	named              // a credential whatever it reads as
)

func credentialNamed(name string) naming {
	m := credentialNameRe.FindStringSubmatchIndex(name)
	switch {
	case m == nil || placeNameRe.MatchString(name):
		return unnamed
	case m[2] >= 0:
		return likelyNamed
	}
	return named
}

// answerScan blanks the credentials that an answer names, and keeps what to
// scrub of them from the rest of the capture.
type answerScan struct{ secrets []string }

func (s *answerScan) blanks(value string, by naming) bool {
	switch value {
	case "", "null", "true", "false", redactedMarker:
		return false
	}
	if by == unnamed || placeholderRe.MatchString(value) || by == likelyNamed &&
		(len(guesses(value)) == 0 || strings.ContainsAny(value, " \t\r\n") || dateRe.MatchString(value)) {
		return false
	}
	s.secrets = append(s.secrets, headerSecrets("", value, nil)...)
	return true
}

func (s *answerScan) headers(headers http.Header) http.Header {
	shown := make(http.Header, len(headers))
	for name, values := range headers {
		for _, value := range values {
			if s.blanks(value, credentialNamed(name)) {
				value = redactedMarker
			}
			shown[name] = append(shown[name], s.text(value))
		}
	}
	return shown
}

func (s *answerScan) text(text string) string {
	return s.json(s.pairs(text))
}

func (s *answerScan) json(text string) string {
	var out strings.Builder
	kept := 0
	put := func(from int, to int, with string) {
		out.WriteString(text[kept:from] + with)
		kept = to
	}
	around, next := []naming{unnamed}, unnamed
	for _, at := range jsonPartRe.FindAllStringSubmatchIndex(text, -1) {
		part, quoted, names := text[at[0]:at[1]], at[2] >= 0, at[6] >= 0
		if quoted {
			part = text[at[2]:at[3]]
		}
		value := part
		if quoted {
			value = unescaped(part)
		}
		switch {
		case quoted && !names && s.blanks(value, next):
			put(at[2], at[3], redactedMarker)
		case quoted && (value != part || strings.Contains(part, "=")):
			read := s.text(value)
			if read == value {
				break
			}
			if value != part {
				read = jsjson.Escape(read)
			}
			put(at[2], at[3], read)
		case quoted:
		case part == "{" || part == "[":
			around = append(around, min(next, likelyNamed))
		case part == "}" || part == "]":
			around = around[:max(len(around)-1, 1)]
		case next == named && s.blanks(part, named):
			put(at[0], at[1], `"`+redactedMarker+`"`)
		}
		next = around[len(around)-1]
		if names && !heldNameRe.MatchString(value) {
			next = credentialNamed(value)
		}
	}
	return out.String() + text[kept:]
}

// unescaped is what a JSON string holds, with what is no escape as it is.
func unescaped(part string) string {
	if !strings.Contains(part, `\`) {
		return part
	}
	return escapeRe.ReplaceAllStringFunc(part, func(escape string) string {
		_ = jsjson.Unmarshal([]byte(`"`+escape+`"`), &escape)
		return escape
	})
}

// pairs reads the parameters outside JSON strings, as json has each string read
// on its own.
func (s *answerScan) pairs(text string) string {
	var out strings.Builder
	kept, done, read, inString := 0, 0, 0, false
	alone, query := aloneRe.MatchString(text), queryEnd(text)
	hold, next := ahead(heldRe, text), ahead(nextRe, text)
	for _, at := range pairRe.FindAllStringSubmatchIndex(text, -1) {
		from := at[1]
		held, end := hold(from)
		rest := text[from:end]
		inString, read = endsInString(text[read:from], inString), from
		linked := at[0] > 0 && strings.IndexByte("?&#", text[at[0]-1]) >= 0
		whole := alone && (linked || at[0] == 0)
		if at[0] < done || inString && !strings.HasPrefix(rest, `"`) ||
			!whole && (inString || linked) && closedRe.MatchString(rest) {
			continue
		}
		by := credentialNamed(queryText(text[at[2]:at[3]]))
		if by == unnamed {
			continue
		}
		to := from
		if !whole {
			from, to = valueAt(text[:end], from, linked, next)
		} else if to += len(until(rest, "&\r\n")); from <= query {
			to = min(to, query)
		}
		value := text[from:to]
		if from > at[1] && rest[0] == '"' {
			value = unescaped(value)
		}
		if to > held {
			done = to
		} else if s.blanks(value, by) {
			inner := until(strings.TrimLeft(value, `"'`), valueMarks)
			s.secrets = append(s.secrets, guesses(inner, strings.TrimRight(inner, ".!?"))...)
			out.WriteString(text[kept:from] + redactedMarker)
			done, kept = to, to
		}
	}
	return out.String() + text[kept:]
}

// queryEnd is where the query of a URL ends. A form ends where its text does.
func queryEnd(text string) int {
	if at := strings.IndexAny(text, "?="); at >= 0 && text[at] == '?' {
		return len(until(text, "#"))
	}
	return len(text)
}

// ahead gives the first match from a place on, which each call moves ahead.
func ahead(re *regexp.Regexp, text string) func(from int) (start int, end int) {
	all := re.FindAllStringIndex(text, -1)
	return func(from int) (int, int) {
		for len(all) > 0 && all[0][0] < from {
			all = all[1:]
		}
		if len(all) == 0 {
			return len(text), len(text)
		}
		return all[0][0], all[0][1]
	}
}

const valueMarks = "\"'<>&#\\,;)}]"

// valueAt is where the value from at on is: within its quotes, or up to the next
// parameter or the end of its word, less the marks there.
func valueAt(text string, at int, linked bool, next func(int) (int, int)) (from int, to int) {
	to = at
	if quoted := quotedRe.FindStringSubmatchIndex(text[at:]); quoted != nil {
		if to += quoted[1]; endRe.MatchString(text[to:]) {
			return at + 1, at + max(quoted[3], quoted[5])
		}
	}
	stops, further := " \t\r\n<>&#", len(text)
	if !linked {
		stops = " \t\r\n<>"
		further, _ = next(to)
	}
	to += len(until(text[to:min(further, len(text))], stops))
	return at, at + len(strings.TrimRight(text[at:to], valueMarks))
}

// endsInString is whether text that starts in a JSON string or not ends in one.
func endsInString(text string, inString bool) bool {
	for at := 0; at < len(text); at++ {
		switch {
		case text[at] == '"':
			inString = !inString
		case text[at] == '\\' && inString:
			at++
		}
	}
	return inString
}
