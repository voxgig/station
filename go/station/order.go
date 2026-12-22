package station

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"strconv"
)

// Order carries the key order of one JSON node, and of every node below
// it. Every method is nil-safe, so a caller can walk a path that does
// not exist without checking at each step.
type Order struct {
	keys  []string
	kids  map[string]*Order
	items []*Order
}

// Keys returns the map keys in declaration order, or nil.
func (order *Order) Keys() []string {
	if nil == order {
		return nil
	}
	return order.keys
}

// Child returns the order of a map's value, or nil.
func (order *Order) Child(key string) *Order {
	if nil == order || nil == order.kids {
		return nil
	}
	return order.kids[key]
}

// Item returns the order of a list's element, or nil.
func (order *Order) Item(index int) *Order {
	if nil == order || 0 > index || index >= len(order.items) {
		return nil
	}
	return order.items[index]
}

// At walks a path of map keys, returning nil at the first missing step.
func (order *Order) At(path ...string) *Order {
	at := order
	for _, key := range path {
		at = at.Child(key)
	}
	return at
}

func ParseOrdered(text []byte) (any, *Order, error) {
	dec := json.NewDecoder(bytes.NewReader(text))
	dec.UseNumber()
	value, order, err := parseordered(dec)
	if nil != err {
		return nil, nil, err
	}
	// Trailing content is malformed JSON, and encoding/json's own
	// Unmarshal rejects it - so this must too, or a truncated file
	// would load as its first value.
	if _, err := dec.Token(); io.EOF != err {
		return nil, nil, errmalformed
	}
	return value, order, nil
}

func parseordered(dec *json.Decoder) (any, *Order, error) {
	token, err := dec.Token()
	if nil != err {
		return nil, nil, err
	}
	// A number past a double's range is infinity, as JSON.parse reads it.
	if num, is := token.(json.Number); is {
		value, err := strconv.ParseFloat(string(num), 64)
		if nil != err && !errors.Is(err, strconv.ErrRange) {
			return nil, nil, err
		}
		return value, nil, nil
	}

	delim, isdelim := token.(json.Delim)
	if !isdelim {
		return token, nil, nil
	}

	switch delim {
	case '{':
		node := map[string]any{}
		order := &Order{keys: []string{}, kids: map[string]*Order{}}
		for dec.More() {
			keytoken, err := dec.Token()
			if nil != err {
				return nil, nil, err
			}
			key, is := keytoken.(string)
			if !is {
				return nil, nil, errmalformed
			}
			value, kidorder, err := parseordered(dec)
			if nil != err {
				return nil, nil, err
			}
			if _, has := node[key]; !has {
				order.keys = append(order.keys, key)
			}
			node[key] = value
			order.kids[key] = kidorder
		}
		if _, err := dec.Token(); nil != err {
			return nil, nil, err
		}
		return node, order, nil

	case '[':
		node := []any{}
		order := &Order{items: []*Order{}}
		for dec.More() {
			value, itemorder, err := parseordered(dec)
			if nil != err {
				return nil, nil, err
			}
			node = append(node, value)
			order.items = append(order.items, itemorder)
		}
		if _, err := dec.Token(); nil != err {
			return nil, nil, err
		}
		return node, order, nil
	}

	return nil, nil, errmalformed
}

var errmalformed = errors.New("unexpected JSON structure")
