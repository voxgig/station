.PHONY: build build-clean test beside-sdk clean inspect vendor vendor-struct vendor-plugin sync-shape

# voxgig/struct (validates station.json, design 4), voxgig/plugin (the ref
# grammar, the feature order and the option ladder) and voxgig/omni (tests
# only) are checkouts that may sit anywhere, linked under vendor/ so that
# Package.swift names fixed paths. voxgig/sekreto is a copy the port
# carries (Sources/vendor/VENDORED.md); only the tests want a checkout.
STRUCT := $(shell \
  for d in "$$STRUCT_HOME" ../../struct ../../../struct /workspace/struct /home/user/struct; do \
    if [ -n "$$d" ] && [ -f "$$d/swift/Package.swift" ]; then \
      (cd "$$d" && pwd); break; \
    fi; \
  done)

PLUGIN := $(shell \
  for d in "$$PLUGIN_HOME" ../../plugin ../../../plugin /workspace/plugin /home/user/plugin; do \
    if [ -n "$$d" ] && [ -f "$$d/swift/src/Config.swift" ]; then \
      (cd "$$d" && pwd); break; \
    fi; \
  done)

SEKRETO := $(shell \
  for d in "$$SEKRETO_HOME" ../../sekreto ../../../sekreto /workspace/sekreto /home/user/sekreto; do \
    if [ -n "$$d" ] && [ -f "$$d/swift/src/Sekreto.swift" ]; then \
      (cd "$$d" && pwd); break; \
    fi; \
  done)

OMNI := $(shell \
  for d in "$$OMNI_HOME" ../../omni ../../../omni /workspace/omni /home/user/omni; do \
    if [ -n "$$d" ] && [ -f "$$d/spec/fib.json" ]; then \
      (cd "$$d" && pwd); break; \
    fi; \
  done)

SHAPE_SWIFT := Sources/VoxgigStation/ConfigShape.swift

vendor-struct:
	@if [ -z "$(STRUCT)" ]; then \
	  echo "station: voxgig/struct checkout not found - set STRUCT_HOME."; \
	  echo "  struct validates station.json at open() (design 4), so the"; \
	  echo "  library does not build without it."; \
	  echo "  git clone https://github.com/voxgig/struct ../../struct"; \
	  exit 1; \
	fi
	mkdir -p vendor
	ln -sfn $(STRUCT)/swift vendor/struct

vendor-plugin:
	@if [ -z "$(PLUGIN)" ]; then \
	  echo "station: voxgig/plugin checkout not found - set PLUGIN_HOME."; \
	  echo "  plugin holds the ref grammar, the feature order and the option"; \
	  echo "  ladder (design 3.3, 6.1, 8.4), so the library does not build"; \
	  echo "  without it."; \
	  echo "  git clone https://github.com/voxgig/plugin ../../plugin"; \
	  exit 1; \
	fi
	mkdir -p vendor
	ln -sfn $(PLUGIN)/swift vendor/plugin

vendor: vendor-struct vendor-plugin
	@test -n "$(OMNI)" || { echo "station: voxgig/omni not found - set OMNI_HOME" >&2; exit 1; }
	ln -sfn $(OMNI)/swift vendor/omni

build: vendor
	swift build

# The library alone, with no omni link, so Package.swift declares no omni
# (register 4.13). A stale Package.resolved, or a manifest SwiftPM cached
# while the link existed, would bring omni back into resolution. The
# struct and plugin links stay: the library needs both.
build-clean: vendor-struct vendor-plugin
	rm -rf vendor/omni Package.resolved
	swift build --manifest-cache none

test: vendor
	swift test
	$(MAKE) beside-sdk

# A generated SDK with `secrets` builds `VoxgigPlugin`, `Sekreto` and
# `SekretoPlugins` targets of its own, which the port's copies must not be
# named as.
beside-sdk: vendor-struct vendor-plugin
	@test -n "$(SEKRETO)" || { echo "station: voxgig/sekreto not found - set SEKRETO_HOME" >&2; exit 1; }
	@./Tests/beside-sdk.sh $(CURDIR)/.build $(CURDIR) $(PLUGIN) $(SEKRETO)

# The config shape is compiled in as a raw string literal, which carries
# every character but a backslash or a triple quote verbatim.
sync-shape:
	@if grep -q -e '\\' -e '"""' ../spec/config-shape.json; then \
	  echo "station: spec/config-shape.json holds a backslash or a triple quote, which $(SHAPE_SWIFT) cannot carry" >&2; \
	  exit 1; \
	fi
	{ echo '// Generated from spec/config-shape.json by `make sync-shape`. Do not edit.'; \
	  echo ''; \
	  echo 'let configShapeText = #"""'; \
	  cat ../spec/config-shape.json; \
	  echo '"""#'; } > $(SHAPE_SWIFT)

clean:
	rm -rf .build vendor

inspect:
	@swift --version | head -1
	@echo "struct: $(STRUCT)"
	@echo "plugin: $(PLUGIN)"
	@echo "sekreto: $(SEKRETO)"
	@echo "omni: $(OMNI)"
