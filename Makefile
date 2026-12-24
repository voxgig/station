# station - per-language build/test drivers.
# Layout follows the sibling multi-port libraries (sekreto, omni):
# per-language directories, spec/ at the root, sdkgen-station/ holding
# the sdkgen feature package.
#
# test runs the ports whose toolchains are commonly present; each port
# also has its own Makefile or test script (see <lang>/README.md).

RUNNABLE = typescript javascript go python ruby php perl java rust c cpp csharp swift dart elixir lua

test: $(addprefix test-,$(RUNNABLE))

test-typescript:
	cd typescript && npm test

test-javascript:
	cd javascript && npm test

test-go:
	cd go && $(MAKE) test

test-python:
	cd python && $(MAKE) test

test-ruby:
	cd ruby && $(MAKE) test

test-php:
	cd php && $(MAKE) test

test-perl:
	cd perl && $(MAKE) test

test-java:
	cd java && $(MAKE) test

# via the port Makefile: the suite in rust/corpus names omni by a path that
# `vendor` links to the omni checkout. A bare `cargo test` there cannot
# resolve it.
test-rust:
	cd rust && $(MAKE) test

test-c:
	cd c && $(MAKE) test

test-cpp:
	cd cpp && $(MAKE) test

# Toolchain-gated ports (run where the toolchain exists):
test-csharp:
	cd csharp && $(MAKE) test

# via the port Makefile, for the same reason as rust: `test` depends on
# `vendor`, which links vendor/omni. swift/vendor is not tracked.
test-swift:
	cd swift && $(MAKE) test

test-dart:
	cd dart && $(MAKE) test

test-elixir:
	cd elixir && $(MAKE) test

test-lua:
	cd lua && $(MAKE) test

build-typescript:
	cd typescript && npm run build

# C4a/C4b (plugin/doc/plan/contracts.md): plugin's `ref`/`config` and
# `lifecycle`/`order` corpus sections, run against station's OWN
# implementation from a sibling voxgig/plugin checkout (or $PLUGIN_HOME).
# STATION_REQUIRE_C4 makes a missing checkout a failure rather than a
# skip - this target exists to run that lane deliberately.
test-c4:
	cd typescript && STATION_REQUIRE_C4=1 npm run test-some --pattern=c4-plugin

# spec/config-shape.json is the artifact every port reads. The
# typescript, javascript, python, ruby, php, csharp, dart and elixir
# packages ship no spec/, and validateConfig runs at open(), not just
# under test, so each carries a copy of its own: a module mirror in the
# npm ports, the file itself as package data in python, ruby and php,
# as an embedded resource in csharp and as a file elixir reads at
# compile time, and its text in a constant in dart. Each port's suite
# fails on drift.
sync-shape:
	python3 tools/sync-shape.py

# The four vendored payloads (c, cpp, lua, perl): ports that ship the
# station library INSIDE a generated SDK because there is nothing to
# name it as - no CPAN distribution, no LuaRocks rock, no c/cpp
# registry at all. Each payload's VENDORED.md states the contract; this
# is what enforces it.
#
# vendor-check is the guard, and it runs in CI. Without it the payloads
# drift silently: they had, by 7000 lines, because nothing compared
# them to canonical. The file list is GLOBBED from the canonical port,
# so a new canonical file that never reached a payload is drift too -
# which a hand-written manifest would not have noticed. Globbing sees
# what canonical HAS, so the payloads are reconciled the other way as
# well: a copy whose canonical source was deleted or renamed is an
# orphan, and c's SDK Makefile would otherwise keep compiling it.
#
# Both need a voxgig/sekreto checkout (the perl payload carries
# sekreto's modules as well, and c/vendor/sekreto and the dart and swift
# ports' copies, dart/lib/src/vendor/sekreto and
# swift/Sources/vendor/sekreto, are read out of it at the commits
# tools/vendor.py pins) and a voxgig/plugin checkout (the perl payload
# carries plugin's modules, which sekreto loads first, and the dart
# port carries plugin's Dart library beside its sekreto); the tool
# finds sibling ones itself, or set SEKRETO_HOME and PLUGIN_HOME.
vendor-refresh:
	python3 tools/vendor.py --write

vendor-check:
	python3 tools/vendor.py --check


# Every port declares one version, the one in VERSION, and a release ships
# them all at it. version-set rewrites every declaration in one diff.
version-check:
	python3 tools/version.py --check
	python3 tools/version_selftest.py

version-set:
	@test -n "$(V)" || { echo "usage: make version-set V=<x.y.z>" >&2; exit 1; }
	python3 tools/version.py --set $(V)

# What a release dispatched now would do for each port; needs the network.
release-plan: version-check
	python3 tools/release_plan.py

release-plan-test:
	python3 tools/release_plan_test.py

.PHONY: test build-typescript sync-shape vendor-refresh vendor-check version-check version-set release-plan release-plan-test test-c4 $(addprefix test-,$(RUNNABLE)) test-csharp test-swift test-dart test-elixir test-lua

# What a release would add to, or remove from, the published package.
# Needs the network, so it runs at release time rather than on every PR.
# A removal fails unless STATION_ALLOW_REMOVALS=1 says it is deliberate.
.PHONY: omni-isolation
omni-isolation:
	@echo "======== omni is declared by no shipped library (register 4.13) ========"
	python3 tools/omni_isolation.py
	@echo "-------- and the guard itself, mutation-tested --------"
	python3 tools/omni_isolation_selftest.py

# The python port installed as a consumer installs it: the committed tree
# into a fresh venv, used with no checkout in reach. It installs the commit
# HEAD names, so commit first, and it needs the network.
.PHONY: python-install-check
python-install-check:
	python3 tools/python-install-check.py

# The ruby port installed as an application's Bundler installs it: the gem
# built from the committed tree, and the tree from git, each used with no
# checkout in reach. It installs the commit HEAD names, so commit first, and
# it needs the network.
.PHONY: ruby-install-check
ruby-install-check:
	python3 tools/ruby-install-check.py

# The php port installed as an application's Composer installs it: the
# committed tree from an archive, and php/ alone by a path repository, each
# used with no checkout in reach. It installs the commit HEAD names, so
# commit first, and it needs the network.
.PHONY: php-install-check
php-install-check:
	python3 tools/php-install-check.py

# The java port installed as an application's Maven takes it: the README's
# install block, with the committed tree in station's place, into a fresh
# local repository, then used with no checkout in reach. It installs the
# commit HEAD names, so commit first, and it needs the network.
.PHONY: java-install-check
java-install-check:
	python3 tools/java-install-check.py

# The rust port taken as an application's Cargo takes it: the README's
# manifest, with the committed tree in station's place, built with a fresh
# CARGO_HOME, then used with no checkout in reach. It builds the commit HEAD
# names, so commit first, and it needs the network.
.PHONY: rust-install-check
rust-install-check:
	python3 tools/rust-install-check.py

# The csharp port taken as an application's NuGet takes it: the README's
# block packs the committed tree into a local feed, then an application with
# the README's nuget.config restores it and runs with no checkout in reach.
# It packs the commit HEAD names, so commit first, and it needs the network.
.PHONY: csharp-install-check
csharp-install-check:
	python3 tools/csharp-install-check.py

# The elixir port taken as an application's Mix takes it: the README's entry,
# with the committed tree in station's place, resolved with a fresh MIX_HOME
# alone and beside a stand-in SDK, then used with no checkout in reach. It
# resolves the commit HEAD names, so commit first, and it needs the network.
.PHONY: elixir-install-check
elixir-install-check:
	python3 tools/elixir-install-check.py

# The dart port taken as an application's pub takes it: the README's two git
# entries, with the committed tree in station's place, resolved with a fresh
# PUB_CACHE and no package server, alone and beside a stand-in SDK, then used
# with no checkout in reach. It resolves the commit HEAD names, so commit
# first; it needs GitHub, for struct at its pinned commit, but no package
# server.
.PHONY: dart-install-check
dart-install-check:
	python3 tools/dart-install-check.py

.PHONY: pack-diff
pack-diff:
	@tools/pack_diff.sh $(PORTS)

# The SDKs the integration suites run against, generated from test/api/ with
# this checkout's sdkgen-station, never committed. fixtures-test runs those
# suites against them, and STATION_REQUIRE_SDKS turns a missing SDK from a
# skip into a failure.
SDKS ?= $(CURDIR)/test/sdk

.PHONY: fixtures fixtures-test e2e-test
fixtures:
	tools/fixtures.sh $(SDKS)

TS_FIXTURE_SUITES = dist/test/quickstart.test.js dist/test/generated.test.js dist/test/pets.test.js dist/test/retrofit.test.js

fixtures-test: export STATION_TEST_SDKS = $(SDKS)
fixtures-test: export STATION_REQUIRE_SDKS = 1
fixtures-test:
	cd typescript && npx tsc && node --test --test-concurrency=1 $(TS_FIXTURE_SUITES)
	cd javascript && node --test --test-concurrency=1 test/quickstart.test.js test/pets.test.js test/retrofit.test.js
	cd ruby && ruby test/quickstart_test.rb && ruby test/retrofit_test.rb
	cd php && php test/quickstart.php && php test/retrofit.php
	cd perl && prove -Ilib -It t/quickstart.t t/retrofit.t
	cd python && PYTHONPATH=.:tests python3 -m unittest -v test_quickstart test_retrofit
	$(MAKE) -C go fixtures-test

# The later generations of sdkgen, for the typescript suites, each in a
# directory of its own under $(SDKS): 4.80.1, and 5.0.0 through
# create-sdkgen 0.40.0, the first scaffold made for it. SDKGEN_HOME names
# an sdkgen checkout's package root (`ts/`), linked into the projects in
# place of 5.0.0 and never committed. `make fixtures` stays the
# generation create-sdkgen 0.35.0 takes, 4.60.
SDKGEN_4.80 = CREATE_SDKGEN=0.38.5 SDKGEN=4.80.1
SDKGEN_5.0 = CREATE_SDKGEN=0.40.0 $(if $(SDKGEN_HOME),SDKGEN_HOME=$(SDKGEN_HOME),SDKGEN=5.0.0)

.PHONY: fixtures-4.80 fixtures-5.0 fixtures-test-4.80 fixtures-test-5.0
fixtures-4.80 fixtures-5.0: fixtures-%:
	$(SDKGEN_$*) FIXTURE_PORTS=typescript tools/fixtures.sh $(SDKS)/sdkgen-$*

fixtures-test-4.80 fixtures-test-5.0: fixtures-test-%:
	cd typescript && npx tsc && STATION_TEST_SDKS=$(SDKS)/sdkgen-$* STATION_REQUIRE_SDKS=1 node --test --test-concurrency=1 $(TS_FIXTURE_SUITES)

# Phase 1's exit for typescript (station.md §17): the §11 quickstarts and the
# §12 agent transcript, run against the generated SDKs and the daemon built
# here, which STATION_REQUIRE_E2E makes the suite fail without.
e2e-test: export STATION_TEST_SDKS = $(SDKS)
e2e-test: export STATION_REQUIRE_E2E = 1
e2e-test: export STATION_PROXY_BIN ?= $(CURDIR)/proxy/voxgig-station
e2e-test:
	$(MAKE) -C proxy build
	cd typescript && npx tsc && node --test --test-concurrency=1 dist/test/e2e.test.js

# The traffic demonstration: traffic generates its SDK, with sdkgen-validpack's
# seed library and mock, into $(SDKS)/traffic-sdk, and links station-view and
# station-mcp to this checkout. traffic-test drives tools/traffic.js over MCP
# and reads the calls back from the view.
.PHONY: traffic traffic-test
traffic:
	tools/traffic.sh $(SDKS)

traffic-test: export STATION_TRAFFIC_SDK = $(SDKS)/traffic-sdk
traffic-test:
	node --test --test-concurrency=1 tools/traffic.test.js

.PHONY: comments comments-test hooks
comments:
	node tools/comment-gate.cjs

comments-test:
	node --test tools/comment-gate.test.cjs

hooks:
	git config core.hooksPath .githooks

test: comments
test: version-check
