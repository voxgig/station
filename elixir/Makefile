.PHONY: build test install-check clean inspect

build:
	mix compile

test:
	mix test

install-check:
	python3 ../tools/elixir-install-check.py

clean:
	rm -rf _build

inspect:
	@elixir --version
