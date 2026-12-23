.PHONY: build test install install-check clean inspect sync-shape

# voxgig/sekreto (secrets, station design 10), voxgig/struct (the
# config-shape validator, design 4 and 9) and voxgig/plugin (the ref
# grammar, the feature order, the option ladder) are the three RUNTIME
# dependencies, and voxgig/omni is the conformance runner. sekreto's core
# takes plugin too, and its build holds the one copy both compile against.
# They may sit anywhere: find them the way this port already found omni,
# and build them if they have not been built.
SEKRETO := $(shell \
  for d in "$$SEKRETO_HOME" ../../sekreto ../../../sekreto /workspace/sekreto /home/user/sekreto; do \
    if [ -n "$$d" ] && [ -f "$$d/spec/sekreto.json" ]; then \
      (cd "$$d" && pwd); break; \
    fi; \
  done)

STRUCT := $(shell \
  for d in "$$STRUCT_HOME" ../../struct ../../../struct /workspace/struct /home/user/struct; do \
    if [ -n "$$d" ] && [ -f "$$d/java/src/Struct.java" ]; then \
      (cd "$$d" && pwd); break; \
    fi; \
  done)

PLUGIN := $(shell \
  for d in "$$PLUGIN_HOME" ../../plugin ../../../plugin /workspace/plugin /home/user/plugin; do \
    if [ -n "$$d" ] && [ -f "$$d/java/src/voxgig/plugin/Plugin.java" ]; then \
      (cd "$$d" && pwd); break; \
    fi; \
  done)

OMNI := $(shell \
  for d in "$$OMNI_HOME" ../../omni ../../../omni /workspace/omni /home/user/omni; do \
    if [ -n "$$d" ] && [ -f "$$d/spec/fib.json" ]; then \
      (cd "$$d" && pwd); break; \
    fi; \
  done)

# struct's own build is Maven; this port needs the one class file and
# nothing else, so it compiles the single source directly - no network, no
# local repository, and the same javac the rest of this port uses.
build:
	@test -n "$(SEKRETO)" || { echo "station: voxgig/sekreto not found - set SEKRETO_HOME" >&2; exit 1; }
	@test -n "$(STRUCT)" || { echo "station: voxgig/struct not found - set STRUCT_HOME" >&2; exit 1; }
	$(MAKE) -C $(SEKRETO)/java build
	mkdir -p build/struct
	javac -d build/struct $(STRUCT)/java/src/Struct.java
	mkdir -p build/classes
	javac -cp build/struct:$(SEKRETO)/java/build/classes -d build/classes src/com/voxgig/station/*.java
	cp src/com/voxgig/station/config-shape.json build/classes/com/voxgig/station/

# The attach suites sit in the library's package, for what it keeps
# package-private. The daemon suite skips, naming why, without proxy/'s
# build (STATION_PROXY_BIN, or ../proxy/voxgig-station).
TESTCP = build/classes:build/test:build/struct:$(SEKRETO)/java/build/classes:$(OMNI)/java/build

# Java changes letter case by the machine's language, and in Turkish the
# capital of `i` is not `I`.
TURKISH = -Duser.language=tr -Duser.country=TR

test: build
	@test -n "$(OMNI)" || { echo "station: voxgig/omni not found - set OMNI_HOME" >&2; exit 1; }
	$(MAKE) -C $(OMNI)/java build
	mkdir -p build/test
	javac -cp build/classes:build/struct:$(SEKRETO)/java/build/classes:$(OMNI)/java/build -d build/test test/StationTest.java test/com/voxgig/station/*.java
	cp -r test/resources/. build/test/
	java -cp $(TESTCP) StationTest
	java $(TURKISH) -cp $(TESTCP) StationTest
	java -cp $(TESTCP) com.voxgig.station.AttachTest
	java $(TURKISH) -cp $(TESTCP) com.voxgig.station.AttachTest
	java -cp $(TESTCP) com.voxgig.station.BytesTest
	java -cp $(TESTCP) com.voxgig.station.AttachDaemonTest

# Into the local Maven repository, for an SDK whose pom names
# com.voxgig:station: struct by its own pom, plugin and sekreto by the
# stand-ins in deps/, as neither has a build file of its own, then this port.
MVN ?= mvn
install:
	@test -n "$(SEKRETO)" || { echo "station: voxgig/sekreto not found - set SEKRETO_HOME" >&2; exit 1; }
	@test -n "$(PLUGIN)" || { echo "station: voxgig/plugin not found - set PLUGIN_HOME" >&2; exit 1; }
	@test -n "$(STRUCT)" || { echo "station: voxgig/struct not found - set STRUCT_HOME" >&2; exit 1; }
	$(MVN) -B -ntp -f $(STRUCT)/java/pom.xml install -Dmaven.test.skip=true -Dcheckstyle.skip=true -Dspotbugs.skip=true
	$(MVN) -B -ntp -f deps/plugin/pom.xml install -Dplugin.home=$(PLUGIN)
	$(MVN) -B -ntp -f deps/sekreto/pom.xml install -Dsekreto.home=$(SEKRETO)
	$(MVN) -B -ntp -f pom.xml install

install-check:
	python3 ../tools/java-install-check.py

# The shape artifact is DATA (design 4.3), and spec/config-shape.json is the
# copy every port reads. A jar ships compiled and cannot see spec/ at run
# time, while validateConfig runs at open() - so this port carries a MIRROR
# on the classpath. Re-run this after editing the spec; StationTest's
# `shape: the mirror has not drifted` case fails on drift.
sync-shape:
	cp ../spec/config-shape.json src/com/voxgig/station/config-shape.json

clean:
	rm -rf build

inspect:
	@javac -version 2>&1 | tail -1
	@echo "sekreto: $(SEKRETO)"
	@echo "struct:  $(STRUCT)"
	@echo "plugin:  $(PLUGIN)"
	@echo "omni:    $(OMNI)"
