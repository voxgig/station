.PHONY: build build-clean test clean inspect sync-shape vendor install-check

# omni is a sibling checkout that only the suite in corpus/ takes. Cargo path
# dependencies cannot read $OMNI_HOME, so `vendor` links it where
# corpus/Cargo.toml looks.
OMNI := $(shell \
  for d in "$$OMNI_HOME" ../../omni ../../../omni /workspace/omni /home/user/omni; do \
    if [ -n "$$d" ] && [ -f "$$d/spec/fib.json" ]; then \
      (cd "$$d" && pwd); break; \
    fi; \
  done)

vendor:
	@test -n "$(OMNI)" || { echo "station: voxgig/omni not found - set OMNI_HOME" >&2; exit 1; }
	mkdir -p vendor
	ln -sfn $(OMNI)/rust vendor/omni

build:
	cargo build --release

# Every target of the library, its unit tests included, builds with no omni.
build-clean:
	cargo build --all-targets

test: vendor
	cargo test
	cd corpus && cargo test

install-check:
	python3 ../tools/rust-install-check.py

# The shape artifact is DATA (design §4.3), and spec/config-shape.json is
# the copy every port reads. This crate is published and compiled: it
# cannot see spec/ at run time, and validateConfig runs at open() rather
# than only under test - so src/config-shape.json is a MIRROR, embedded
# with include_str!. Re-run this after editing the spec;
# tests/unit.rs::config_shape_mirror_matches_the_spec fails on drift.
sync-shape:
	cp ../spec/config-shape.json src/config-shape.json

clean:
	cargo clean
	cd corpus && cargo clean
	rm -rf vendor

inspect:
	@cargo --version
	@echo "omni: $(OMNI)"
