# voxgig/station - Elixir port (hex package: voxgig_station).

# Zero dependencies (design station.md 10, the modem principle): OTP
# provides everything, :crypto for the proxy's proof among it. No Elixir
# sekreto port exists, so solo secrets are env-only (station.md 2.2), and
# Voxgig.Struct is resolved at run time inside a generated SDK.

defmodule Voxgig.Station.MixProject do
  use Mix.Project

  def project do
    [
      app: :voxgig_station,
      version: "0.5.0",
      elixir: "~> 1.14",
      description: "voxgig/station - one control surface for outbound integrations (solo mode)",
      start_permanent: Mix.env() == :prod,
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
