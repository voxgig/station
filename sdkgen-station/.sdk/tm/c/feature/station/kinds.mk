# Read by the SDK's Makefile through `-include $(wildcard feature/*/kinds.mk)`.
# The SDK compiles sekreto and the voxgig/plugin host only for its own
# `secrets` feature, whose generated kinds.mk names them. Where it does,
# station resolves secrets through that copy; elsewhere it reads the
# environment (VENDORED.md).
ifeq (2,$(words $(wildcard feature/secrets/kinds.mk feature/secrets/sekreto/sekreto.h)))
INC += -DVXSTN_SDK_SEKRETO
endif
