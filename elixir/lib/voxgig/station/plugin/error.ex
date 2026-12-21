# VENDORED: voxgig/plugin (elixir/lib/voxgig_plugin/error.ex), renamed into Voxgig.Station.Plugin
# Source: https://github.com/voxgig/plugin, as the checkout vendor-check reads it
# License: MIT (c) voxgig - see repository LICENSE. Do not edit: run make vendor-refresh.
defmodule Voxgig.Station.Plugin.Error do
  @moduledoc """
  Every error carries a section 12 code. Ports compare by CODE and never by
  message: wording is a port's own business, and pinning the words would
  make every translation a corpus change. The FORMAT, however, is pinned -
  a parseable message is what makes a log searchable across twenty
  languages.
  """
  defexception [:code, :text, :details, :message]
end
