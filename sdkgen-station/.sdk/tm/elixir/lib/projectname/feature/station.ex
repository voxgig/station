# ProjectName SDK station feature
#
# Binds this SDK to a voxgig/station control surface: registration,
# wire-truth http events, and credential placement at the transport. Thin by
# design - all logic it calls lives in the station library (station
# design §2, which the application installs beside the SDK);
# Voxgig.Station.Adapter.feature_binding resolves the station from
# the feature options or the ambient instance, verifies wrap position,
# registers, and wraps the transport. No station open -> nil binding,
# and the feature is an inert no-op (station design §3.1).
#
# Every closure is installed HERE, in new/0, never later: an
# extend-supplied instance (the adopt path) passes through the generated
# make_options' deep clone, and a closure installed after cloning would
# be invisible to the copy the client's features list holds. Each
# closure captures THIS original node, so shared state (_binding) still
# flows to the clone's dispatch.

defmodule ProjectName.Feature.Station do
  alias Voxgig.Struct, as: S
  alias ProjectName.Feature, as: F

  def new do
    f = F.base("station")
    F.install(f, "init", fn ctx, opts -> init(f, ctx, opts) end)

    Enum.each(["PrePoint", "PreDone", "PreUnexpected"], fn hook ->
      F.install(f, hook, fn ctx -> run_hook(f, hook, ctx) end)
    end)

    f
  end

  def init(f, ctx, options) do
    F.init_common(f, ctx, options)
    S.setprop(f, "_binding", apply(adapter(), :feature_binding, [ctx, options]))
    nil
  end

  # Hook bridge (station design §3 item 3): operation semantics
  # correlated with the HTTP events via the per-op id on the SDK's own
  # ctx. An allowlist refusal at PrePoint becomes this SDK's own error at
  # ctx.out.point, which ends the operation before its request (station
  # design §16).
  defp run_hook(f, name, ctx) do
    binding = S.getprop(f, "_binding")
    refused = if binding != nil, do: apply(adapter(), :hook, [binding, name, ctx])
    out = if is_exception(refused), do: S.getprop(ctx, "out")

    if S.ismap(out) do
      S.setprop(out, "point", ProjectName.Context.make_error(ctx, refused.code, Exception.message(refused)))
    end

    nil
  end

  # Named at run time, so the SDK compiles without station installed.
  defp adapter, do: Module.concat(["Voxgig", "Station", "Adapter"])
end
