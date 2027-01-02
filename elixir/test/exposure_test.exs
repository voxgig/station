# RUN: make test
# RUN-SOME: mix test test/exposure_test.exs
#
# A port of the activation-entry half of typescript/test/exposure.test.ts,
# which is canonical: what connect() and the inverted binding hand the SDK
# (design station.md 3.6).
# The options are Voxgig.Struct nodes; test_helper.exs loads them.

defmodule Voxgig.Station.ExposureTest do
  use Voxgig.Station.TestCase, async: false
  @compile {:no_warn_undefined, Voxgig.Struct}

  alias Voxgig.Station
  alias Voxgig.Station.Adapter

  @secret "exposure-key-101"

  setup_all do
    Voxgig.Station.TestStruct.load()
  end

  setup do
    Station.reset()
    :ok
  end

  defp entry(options),
    do: Voxgig.Struct.getprop(Voxgig.Struct.getprop(options, "feature"), "station")

  defmodule CaptureSDK do
    def new(options) do
      send(self(), {:captured, options})
      :client
    end
  end

  test "connect: the SDK's options hold no caller key" do
    st = Station.new(%{"config" => nil, "proxy" => "off"})
    Station.connect(st, CaptureSDK, %{"apikey" => @secret})
    assert_received {:captured, options}

    assert nil == Voxgig.Struct.getprop(options, "apikey"), "construction takes the key out"
    refute inspect(Adapter.plain(options)) =~ @secret
    [adapter] = Adapter.plain(Voxgig.Struct.getprop(options, "extend"))
    refute inspect(adapter) =~ @secret
  end

  test "inverted binding: the options hold no caller key" do
    st = Station.new(%{"config" => nil, "proxy" => "off"})
    options = Station.options(st, %{"apikey" => @secret})

    assert nil == Voxgig.Struct.getprop(options, "apikey")
    refute inspect(Adapter.plain(options)) =~ @secret
    assert is_function(Voxgig.Struct.getprop(entry(options), "station"), 1)
  end
end
