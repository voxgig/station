# Read by the SDK's Makefile through `-include $(wildcard feature/*/kinds.mk)`.
# Station's ref grammar, feature order and option ladder are voxgig/plugin's,
# in five sources of its C++ port. Where the SDK's `secrets` build compiles
# plugin, they are in it, and the header calls that copy. Elsewhere station
# has the SDK compile the five beside this file, which the header then
# reads. The test is the header's own (VENDORED.md).
ifneq (2,$(words $(wildcard feature/secrets/kinds.mk feature/secrets/sekreto/Sekreto.hpp)))
FEATURE_SRCS += $(addprefix feature/station/plugin/,value.cpp types.cpp ref.cpp order.cpp config.cpp)
endif
