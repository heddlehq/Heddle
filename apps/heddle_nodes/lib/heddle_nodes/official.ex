defmodule HeddleNodes.Official do
  @moduledoc """
  The integrations Heddle maintains, all in heddlehq/integrations: the utilities that
  need a driver or a protocol other than HTTP. A service that speaks HTTP, like Slack
  or Google Sheets, is a community manifest.

    * Packages need a driver or code. They enter Heddle when it's built, see
      `HeddleNodes.Packages` and `HEDDLE_INTEGRATIONS` in `apps/heddle_nodes/mix.exs`.
    * Manifests are downloaded from the catalog when a workspace installs them, like a
      community integration. The one whose YAML has the hash pinned here is official:
      it shows no "Not verified" warning, and no other manifest can take its id.
  """

  @packages ~w(cassandra email ftp jido mongodb neo4j redis s3 sql)

  # Raise a pin to move every instance to a new version of an official manifest.
  # None today; tests pin one through `:official_manifests`.
  @manifests %{}

  @doc "The ids of the official packages."
  def packages, do: @packages

  @doc "The pinned official manifests, by id."
  def manifests, do: Application.get_env(:heddle_nodes, :official_manifests, @manifests)

  @doc "The ids no community integration can take."
  def ids, do: @packages ++ Map.keys(manifests())

  @doc "Whether `yaml` is the pinned version of the official manifest `id`."
  def manifest?(id, yaml) when is_binary(yaml) do
    case manifests()[id] do
      %{sha256: sha} -> sha == :crypto.hash(:sha256, yaml) |> Base.encode16(case: :lower)
      nil -> false
    end
  end

  def manifest?(_id, _yaml), do: false
end
