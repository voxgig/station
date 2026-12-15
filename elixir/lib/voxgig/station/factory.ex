# The factory table (station-declarative-config.md 6.2, factory.ts): one
# build of an SDK per api, process wide. Mix has no load by package name
# and no module-init hook, so Station.provide/3 is the whole bootstrap.

defmodule Voxgig.Station.Factory do
  alias Voxgig.Station.Adapter
  alias Voxgig.Station.Descriptor
  alias Voxgig.Station.Error

  @key {__MODULE__, :table}

  # `construct` is the generated module or any function of the options.
  # The same constructor and config again is a no-op; anything else for
  # the api is a conflict.
  def provide(api, config, construct) do
    if not (is_atom(construct) or is_function(construct, 1)) do
      raise ArgumentError,
            "a factory constructs with a module's new/1 or a function of the options"
    end

    # {resource, requester}: every caller sharing a requester holds it at once.
    :global.trans({@key, self()}, fn ->
      case table()[api] do
        nil ->
          # No per-instance features: the entry is shared by every instance.
          {descriptor, warnings} = Descriptor.normalize(plain(config), nil)

          entry = %{
            api: api,
            construct: construct,
            config: config,
            descriptor: descriptor,
            warnings: warnings
          }

          :persistent_term.put(@key, Map.put(table(), api, entry))
          entry

        %{construct: ^construct, config: ^config} = prior ->
          prior

        _ ->
          Error.fail(
            "station_factory_conflict",
            "two different factories registered for api \"" <>
              api <>
              "\"; a process has one build of an SDK, and picking between two " <>
              "silently is not a thing to do quietly"
          )
      end
    end)
  end

  def factory_for(api), do: table()[api]

  def provided, do: table() |> Map.keys() |> Enum.sort()

  def reset do
    :persistent_term.erase(@key)
    nil
  end

  def construct(%{construct: construct}, options) when is_function(construct, 1),
    do: construct.(options)

  def construct(%{construct: module}, options), do: module.new(options)

  defp table, do: :persistent_term.get(@key, %{})

  # An SDK's embedded config arrives as struct nodes or plain data.
  defp plain({tag, _} = node) when tag in [:vmap, :vlist], do: Adapter.plain(node)
  defp plain(config), do: config
end
