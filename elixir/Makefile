.PHONY: build test install-check clean inspect

build:
	mix compile

# The second run leaves sekreto out, as an SDK without `secrets` does.
test:
	mix test
	STATION_SEKRETO=off mix test

install-check:
	python3 ../tools/elixir-install-check.py

clean:
	rm -rf _build

inspect:
	@elixir --version
