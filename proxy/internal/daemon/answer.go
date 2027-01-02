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
	// pairRe finds a parameter of a form, a URL or a header, up to its value.
	pairRe = regexp.MustCompile(`([^\s"'<>?&#;=\\]+)=+["']?`)
	dateRe = regexp.MustCompile(`^\d{4}-\d\d-\d\d(?:[T ][-+:.\dZ]*)?$`)
)

const pairStops = " \t\r\n\"'<>&#;,}\\"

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
	return s.pairs(s.json(text))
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
		part, quoted := text[at[0]:at[1]], at[2] >= 0
		if quoted {
			part = text[at[2]:at[3]]
		}
		value := part
		if quoted && strings.Contains(part, `\`) {
			_ = jsjson.Unmarshal([]byte(`"`+part+`"`), &value)
		}
		switch {
		case at[6] >= 0:
			next = credentialNamed(value)
			if next == unnamed && heldNameRe.MatchString(value) {
				next = around[len(around)-1]
			}
			continue
		case quoted && s.blanks(value, next):
			put(at[2], at[3], redactedMarker)
		case value != part:
			if read := s.text(value); read != value {
				put(at[2], at[3], jsjson.Escape(read))
			}
		case quoted:
		case part == "{" || part == "[":
			around = append(around, min(next, likelyNamed))
		case part == "}" || part == "]":
			around = around[:max(len(around)-1, 1)]
		case next == named && s.blanks(part, named):
			put(at[0], at[1], `"`+redactedMarker+`"`)
		}
		next = around[len(around)-1]
	}
	return out.String() + text[kept:]
}

func (s *answerScan) pairs(text string) string {
	var out strings.Builder
	kept := 0
	for _, at := range pairRe.FindAllStringSubmatchIndex(text, -1) {
		by := credentialNamed(queryText(text[at[2]:at[3]]))
		if at[0] < kept || by == unnamed {
			continue
		}
		if value := until(text[at[1]:], pairStops); s.blanks(value, by) {
			out.WriteString(text[kept:at[1]] + redactedMarker)
			kept = at[1] + len(value)
		}
	}
	return out.String() + text[kept:]
}
