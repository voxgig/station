# station - C++ port. Header-only; zero-dependency tests (the omni cpp
# harness pattern); the conformance suite needs a sibling voxgig/omni
# checkout (or OMNI_HOME), the library itself a sibling voxgig/struct
# checkout (or STRUCT_HOME), and the suites' second build the sibling
# voxgig/sekreto and voxgig/plugin checkouts (SEKRETO_HOME, PLUGIN_HOME).

CXX ?= g++
CXXFLAGS ?= -std=c++17 -Wall -Wextra -Werror -O2

# voxgig/omni is a sibling checkout, not a published package.
OMNI := $(shell \
  for d in "$$OMNI_HOME" ../../omni ../../../omni /workspace/omni /home/user/omni; do \
    if [ -n "$$d" ] && [ -f "$$d/spec/fib.json" ]; then \
      (cd "$$d" && pwd); break; \
    fi; \
  done)

# voxgig/struct backs validate_config (design station.md 4, 9). Unlike
# omni it is a RUNTIME dependency - validation runs at open(), not only
# under test - and C++ has no registry, so it is VENDORED: a generated
# C++ SDK already carries it beside this library's own feature/station/.
# In THIS checkout it is a sibling, found the way every port finds its
# siblings: $STRUCT_HOME, then a sibling directory, then two fixed
# fallbacks.
STRUCT := $(shell \
  for d in "$$STRUCT_HOME" ../../struct ../../../struct /workspace/struct /home/user/struct; do \
    if [ -n "$$d" ] && [ -f "$$d/cpp/src/voxgig_struct.hpp" ]; then \
      (cd "$$d" && pwd); break; \
    fi; \
  done)

# struct is included with -isystem, not -I: it is a vendored dependency
# compiled as its own project ships it, and -Werror over somebody
# else's warnings is a build that breaks on their next release. (The C
# port's Makefile records the same rule in the other direction.)
STRUCT_INC = -isystem $(STRUCT)/cpp/src

# A generated SDK with the `secrets` feature compiles sekreto's and
# plugin's C++ ports, and the library resolves through that copy. The
# suites are built twice: env-only, and against these checkouts.
SEKRETO := $(shell \
  for d in "$$SEKRETO_HOME" ../../sekreto ../../../sekreto /workspace/sekreto /home/user/sekreto; do \
    if [ -n "$$d" ] && [ -f "$$d/cpp/src/Sekreto.hpp" ]; then \
      (cd "$$d" && pwd); break; \
    fi; \
  done)
PLUGIN := $(shell \
  for d in "$$PLUGIN_HOME" ../../plugin ../../../plugin /workspace/plugin /home/user/plugin; do \
    if [ -n "$$d" ] && [ -f "$$d/cpp/src/host.hpp" ]; then \
      (cd "$$d" && pwd); break; \
    fi; \
  done)

# plugin's directory comes before struct's: sekreto's headers name
# plugin's value.hpp by its bare name, and struct has one too.
SEKRETO_INC = -DVXSTN_SEKRETO -isystem $(PLUGIN)/cpp/src -isystem $(SEKRETO)/cpp/src \
  -isystem $(SEKRETO)/cpp/plugins

# Their sources build with their own flags, as struct's headers are
# included without -Werror.
DEPFLAGS = -std=c++17 -O2
DEP_OBJ = $(patsubst $(SEKRETO)/cpp/src/%.cpp,build/dep/sekreto/%.o,$(wildcard $(SEKRETO)/cpp/src/*.cpp)) \
  build/dep/sekreto/Minivault.o \
  $(patsubst $(PLUGIN)/cpp/src/%.cpp,build/dep/plugin/%.o,$(wildcard $(PLUGIN)/cpp/src/*.cpp))
DEP_LIBS = -lcrypto

.PHONY: build test clean inspect struct-check sekreto-check payload-check sync-shape

# Fail with the reason rather than a page of "voxgig_struct.hpp: No such
# file or directory".
struct-check:
	@if [ -z "$(STRUCT)" ]; then \
	  echo "station: voxgig/struct checkout not found - set STRUCT_HOME."; \
	  echo "  struct validates the config grammar at open() (design 4);"; \
	  echo "  a generated SDK vendors it, this checkout borrows a sibling."; \
	  echo "  git clone https://github.com/voxgig/struct ../../struct"; \
	  exit 1; \
	fi

sekreto-check:
	@if [ -z "$(SEKRETO)" ] || [ -z "$(PLUGIN)" ]; then \
	  echo "station: voxgig/sekreto or voxgig/plugin checkout not found -"; \
	  echo "  set SEKRETO_HOME and PLUGIN_HOME. A generated SDK with secrets"; \
	  echo "  compiles their C++ ports, and the suites run against them too."; \
	  exit 1; \
	fi

build/dep/sekreto/%.o: $(SEKRETO)/cpp/src/%.cpp
	@mkdir -p $(dir $@)
	$(CXX) $(DEPFLAGS) -I$(SEKRETO)/cpp/src -I$(PLUGIN)/cpp/src -c -o $@ $<

build/dep/sekreto/Minivault.o: $(SEKRETO)/cpp/plugins/Minivault.cpp
	@mkdir -p $(dir $@)
	$(CXX) $(DEPFLAGS) -I$(SEKRETO)/cpp/plugins -I$(SEKRETO)/cpp/src -I$(PLUGIN)/cpp/src -c -o $@ $<

build/dep/plugin/%.o: $(PLUGIN)/cpp/src/%.cpp
	@mkdir -p $(dir $@)
	$(CXX) $(DEPFLAGS) -I$(PLUGIN)/cpp/src -c -o $@ $<

build: struct-check sekreto-check $(DEP_OBJ)
	mkdir -p build
	$(CXX) $(CXXFLAGS) $(STRUCT_INC) -o build/unit test/unit.cpp
	$(CXX) $(CXXFLAGS) $(SEKRETO_INC) $(STRUCT_INC) -o build/unit-sekreto test/unit.cpp \
	  $(DEP_OBJ) $(DEP_LIBS)
	@if [ -z "$(OMNI)" ]; then \
	  echo "station: voxgig/omni not found - set OMNI_HOME"; exit 1; \
	fi
	$(CXX) $(CXXFLAGS) $(STRUCT_INC) -I$(OMNI)/cpp/src -o build/conform test/conform.cpp
	$(CXX) $(CXXFLAGS) $(SEKRETO_INC) $(STRUCT_INC) -I$(OMNI)/cpp/src -o build/conform-sekreto \
	  test/conform.cpp $(DEP_OBJ) $(DEP_LIBS)

payload-check: struct-check sekreto-check
	@CXX="$(CXX)" ./test/payload.sh build ../sdkgen-station/.sdk/tm/cpp/feature/station \
	  $(STRUCT) $(SEKRETO) $(PLUGIN)

test: build payload-check
	./build/unit
	./build/conform
	./build/unit-sekreto
	./build/conform-sekreto

# The shape artifact is DATA (design 4.3) and spec/config-shape.json is
# the copy every port reads; this library is vendored into a compiled
# SDK that cannot see spec/ at run time, so the header carries a MIRROR
# of it. Re-run after editing the spec - test/unit.cpp's shape check
# fails on drift.
sync-shape:
	python3 tools/sync-shape.py

clean:
	rm -rf build

inspect:
	@$(CXX) --version | head -1
	@echo "omni:    $(OMNI)"
	@echo "struct:  $(STRUCT)"
	@echo "sekreto: $(SEKRETO)"
	@echo "plugin:  $(PLUGIN)"
