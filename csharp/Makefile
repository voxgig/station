.PHONY: build test pack install-check clean inspect

export DOTNET_CLI_TELEMETRY_OPTOUT = 1
export DOTNET_NOLOGO = 1

# voxgig/sekreto (station design 10) and voxgig/omni (the conformance
# runner) are sibling checkouts, not published artifacts, and they may sit
# anywhere. Find them and point the project references at them.
SEKRETO := $(shell \
  for d in "$$SEKRETO_HOME" ../../sekreto ../../../sekreto /workspace/sekreto /home/user/sekreto; do \
    if [ -n "$$d" ] && [ -f "$$d/spec/sekreto.json" ]; then \
      (cd "$$d" && pwd); break; \
    fi; \
  done)

OMNI := $(shell \
  for d in "$$OMNI_HOME" ../../omni ../../../omni /workspace/omni /home/user/omni; do \
    if [ -n "$$d" ] && [ -f "$$d/spec/fib.json" ]; then \
      (cd "$$d" && pwd); break; \
    fi; \
  done)

# voxgig/plugin, found the same way: the library takes its ref grammar,
# feature order and option ladder, and sekreto's provider kinds sit on it
# too (sekreto 43eb579), so sekreto's own csproj takes a PluginPath and
# errors without one. The one path is handed to msbuild, which gives it
# to station's project and to the sekreto projects that one references.
PLUGIN := $(shell \
  for d in "$$PLUGIN_HOME" ../../plugin ../../../plugin /workspace/plugin /home/user/plugin; do \
    if [ -n "$$d" ] && [ -f "$$d/csharp/src/VoxgigPlugin.csproj" ]; then \
      (cd "$$d" && pwd); break; \
    fi; \
  done)

# voxgig/struct checks station.json against the config shape when it
# opens. NuGet's Voxgig.Struct, 0.1.0, predates the $NOF validator the
# shape uses, so it is a checkout as well, found the same way.
STRUCT := $(shell \
  for d in "$$STRUCT_HOME" ../../struct ../../../struct /workspace/struct /home/user/struct; do \
    if [ -n "$$d" ] && [ -f "$$d/csharp/VoxgigStruct.csproj" ]; then \
      (cd "$$d" && pwd); break; \
    fi; \
  done)

# The four paths every dotnet invocation here carries: sekreto's core,
# its plugins assembly (SekretoPlugins.All(), the chain a station.json
# may name), the plugin library those two and station sit on, and struct.
DEPPATHS = -p:SekretoPath=$(SEKRETO)/csharp/src/Sekreto.csproj \
  -p:SekretoPluginsPath=$(SEKRETO)/csharp/plugins/SekretoPlugins.csproj \
  -p:PluginPath=$(PLUGIN)/csharp/src/VoxgigPlugin.csproj \
  -p:StructPath=$(STRUCT)/csharp/VoxgigStruct.csproj

NEED_DEPS = \
  test -n "$(SEKRETO)" || { echo "station: voxgig/sekreto not found - set SEKRETO_HOME" >&2; exit 1; }; \
  test -n "$(PLUGIN)" || { echo "station: voxgig/plugin not found - set PLUGIN_HOME" >&2; exit 1; }; \
  test -n "$(STRUCT)" || { echo "station: voxgig/struct not found - set STRUCT_HOME" >&2; exit 1; }

# The library references nothing but the BCL, sekreto, struct and plugin.
# Only the conformance suite needs omni.
build:
	@$(NEED_DEPS)
	dotnet build src -c Release -v q --nologo $(DEPPATHS)

test:
	@$(NEED_DEPS)
	@test -n "$(OMNI)" || { echo "station: voxgig/omni not found - set OMNI_HOME" >&2; exit 1; }
	dotnet build test -v q --nologo $(DEPPATHS) -p:OmniPath=$(OMNI)/csharp/src/Omni.csproj
	./test/bin/Debug/net8.0/stationtest

# One package, Voxgig.Station, carrying sekreto's, plugin's and struct's
# assemblies, into a local feed an application's nuget.config names.
FEED ?= feed

pack:
	@$(NEED_DEPS)
	dotnet pack src -c Release -v q --nologo -o $(FEED) $(DEPPATHS)

install-check:
	python3 ../tools/csharp-install-check.py

clean:
	rm -rf src/bin src/obj test/bin test/obj feed

inspect:
	@dotnet --version
	@echo "sekreto: $(SEKRETO)"
	@echo "omni: $(OMNI)"
	@echo "plugin: $(PLUGIN)"
	@echo "struct: $(STRUCT)"
