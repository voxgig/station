# station - Lua port. Framework-free tests (the omni lua harness
# pattern); every suite needs a voxgig/struct checkout (STRUCT_HOME, or
# a sibling), which validates station.json, and the conformance suite a
# voxgig/omni checkout too (OMNI_HOME, or a sibling). The attach suites
# need luasocket, as the link does, and skip, saying so, without it; the
# daemon suite skips too without the daemon (make -C ../proxy build).

LUA ?= lua5.4

.PHONY: build test clean inspect

build:

test:
	$(LUA) test/station.lua
	$(LUA) test/declarative.lua
	$(LUA) test/conform.lua
	LUA=$(LUA) $(LUA) test/attach.lua
	LUA=$(LUA) $(LUA) test/attach_daemon.lua

clean:

inspect:
	@$(LUA) -v
