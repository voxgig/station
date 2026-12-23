# station - Lua port. Framework-free tests (the omni lua harness
# pattern); every suite needs a voxgig/struct checkout (STRUCT_HOME, or
# a sibling), which validates station.json, and voxgig/sekreto and
# voxgig/plugin checkouts (SEKRETO_HOME and PLUGIN_HOME, or siblings),
# whose sekreto the broker resolves through; the conformance suite needs
# a voxgig/omni checkout too (OMNI_HOME, or a sibling). The unit,
# construct, declarative and plugin suites run again with
# STATION_SEKRETO=off, env-only. The mini vault cases build sekreto's
# vault module, and skip, saying so, without the lua5.4 headers and
# libcrypto. The attach suites need luasocket, as the link does, and
# skip, saying so, without it; the daemon suite skips too without the
# daemon (make -C ../proxy build).

LUA ?= lua5.4

.PHONY: build test clean inspect

build:

test:
	$(LUA) test/station.lua
	$(LUA) test/construct.lua
	$(LUA) test/declarative.lua
	$(LUA) test/plugin.lua
	STATION_SEKRETO=off $(LUA) test/station.lua
	STATION_SEKRETO=off $(LUA) test/construct.lua
	STATION_SEKRETO=off $(LUA) test/declarative.lua
	STATION_SEKRETO=off $(LUA) test/plugin.lua
	$(LUA) test/conform.lua
	LUA=$(LUA) $(LUA) test/attach.lua
	LUA=$(LUA) $(LUA) test/attach_daemon.lua

clean:

inspect:
	@$(LUA) -v
