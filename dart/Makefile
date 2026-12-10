.PHONY: build test deps install-check clean inspect

# voxgig/struct validates station.json at open() (design 4). The pubspec
# takes it by git, as an application does; this suite takes a checkout
# (STRUCT_HOME, or a sibling) through pubspec_overrides.yaml, as the other
# ports take the checkout CI makes. The conformance half imports the
# sibling voxgig/omni checkout's Dart runner by relative path (../../omni).
STRUCT := $(shell \
  for d in "$$STRUCT_HOME" ../../struct ../../../struct /workspace/struct /home/user/struct; do \
    if [ -n "$$d" ] && [ -f "$$d/dart/pubspec.yaml" ]; then \
      (cd "$$d" && pwd); break; \
    fi; \
  done)

deps:
	@if [ -z "$(STRUCT)" ]; then \
	  echo "station: voxgig/struct checkout not found - set STRUCT_HOME."; \
	  echo "  struct validates station.json at open() (design 4), so the"; \
	  echo "  library does not build without it."; \
	  echo "  git clone https://github.com/voxgig/struct ../../struct"; \
	  exit 1; \
	fi
	printf 'dependency_overrides:\n  voxgig_struct:\n    path: %s/dart\n' "$(STRUCT)" \
	  > pubspec_overrides.yaml
	dart pub get

build: deps
	dart analyze

# The env-hit broker/injection cases read these; run without them the
# cases skip with a notice (Dart cannot set process env vars in-process).
test: deps
	STATIONTEST_ONE_APIKEY=v-one \
	STATIONTEST_FIRST_APIKEY=hit \
	GNARLY_PETS_APIKEY=gnarly-key-101 \
	dart run test/run.dart

install-check:
	python3 ../tools/dart-install-check.py

clean:
	rm -rf build .dart_tool pubspec_overrides.yaml pubspec.lock

inspect:
	@dart --version
	@echo "struct: $(STRUCT)"
