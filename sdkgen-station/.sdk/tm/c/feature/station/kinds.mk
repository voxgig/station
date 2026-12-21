# Read by the SDK's Makefile through `-include $(wildcard feature/*/kinds.mk)`.
# The SDK compiles sekreto and the voxgig/plugin host only for its own
# `secrets` feature, whose generated kinds.mk names them. Where it does,
# station resolves secrets through that copy; elsewhere it reads the
# environment (VENDORED.md).
ifeq (2,$(words $(wildcard feature/secrets/kinds.mk feature/secrets/sekreto/sekreto.h)))
INC += -DVXSTN_SDK_SEKRETO
endif

# Station's ref grammar, feature order and option ladder are voxgig/plugin's,
# in five files of its C host. Where the SDK's `secrets` build compiles the
# host, they are in it. Elsewhere station compiles the five: out of the SDK's
# own copy while its tree carries one, as that copy's headers come first on
# the include path, else out of the copy beside this file.
VXSTN_PLUGIN := value.c types.c ref.c order.c config.c
ifeq (,$(wildcard feature/secrets/plugin/ref.c))
FEATURE_SRCS += $(addprefix feature/station/plugin/,$(VXSTN_PLUGIN))
else ifeq (,$(wildcard feature/secrets/kinds.mk))
FEATURE_SRCS += $(addprefix feature/secrets/plugin/,$(VXSTN_PLUGIN))
endif
