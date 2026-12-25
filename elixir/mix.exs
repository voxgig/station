# voxgig/station - Elixir port (hex package: voxgig_station).

# No declared dependency (design station.md 10): OTP provides the rest,
# :crypto for the proxy's proof among it. A generated SDK carries
# Voxgig.Struct, and Sekreto with its own `secrets` feature, and station
# calls both at run time. plugin's grammar, order and ladder are five
# modules the port carries, under its own names (lib/voxgig/station/plugin).

defmodule Voxgig.Station.MixProject do
  use Mix.Project

  def project do
    [
      app: :voxgig_station,
      version: "0.6.0",
      elixir: "~> 1.14",
      description: "voxgig/station - one control surface for outbound integrations (solo mode)",
      start_permanent: Mix.env() == :prod,
      # The suites compile sekreto's structs, and their Inspect, at run time.
      consolidate_protocols: Mix.env() != :test,
      deps: [],
      package: package()
    ]
  end

  def application, do: [extra_applications: [:crypto]]

  defp package do
    [
      licenses: ["MIT"],
      links: %{"Homepage" => "https://github.com/voxgig/station"}
    ]
  end
end
