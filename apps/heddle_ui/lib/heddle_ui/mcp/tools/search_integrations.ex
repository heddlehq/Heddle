defmodule HeddleUI.MCP.Tools.SearchIntegrations do
  @moduledoc """
  Finds the integrations of a service, like Bling, Stripe or ServiceNow: the ones the
  workspace has and the ones in the integrations catalog it can install. Call it
  before building a step with HTTP Request, since an integration already holds the
  service's actions, credential and triggers.
  """

  use Anubis.Server.Component,
    type: :tool,
    name: "search_integrations",
    annotations: %{readOnlyHint: true}

  alias HeddleUI.Integrations.Catalog
  alias HeddleUI.MCP.Tool

  schema do
    field :query, :string,
      required: true,
      description: "The service's name or what it does, like bling, invoice or crm"
  end

  @max 20

  @impl true
  def execute(%{query: query}, frame) do
    Tool.authorize(frame, "nodes:read", fn scope ->
      Tool.reply(%{integrations: search(scope, query)}, frame)
    end)
  end

  @doc false
  def search(scope, query) do
    installed = HeddleUI.Integrations.installed_ids(scope)
    terms = query |> String.downcase() |> String.split(~r/\s+/, trim: true)

    instance =
      for i <- HeddleNodes.Integrations.all() do
        %{
          id: i.id,
          name: i.title,
          description: nil,
          installed: MapSet.member?(installed, i.id),
          nodes: Enum.map(i.nodes, & &1.name)
        }
      end

    known = MapSet.new(instance, & &1.id)

    catalog =
      for {id, entry} <- Catalog.all(), not MapSet.member?(known, id) do
        %{
          id: id,
          name: entry["name"] || id,
          description: entry["description"],
          installed: false,
          actions: entry["actions"] || [],
          triggers: entry["triggers"] || []
        }
      end

    (instance ++ catalog)
    |> Enum.filter(&matches?(&1, terms))
    |> Enum.sort_by(&{not &1.installed, String.downcase(&1.name)})
    |> Enum.take(@max)
  end

  defp matches?(_integration, []), do: true

  defp matches?(integration, terms) do
    text =
      [integration.id, integration.name, integration.description]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")
      |> String.downcase()

    Enum.all?(terms, &String.contains?(text, &1))
  end
end
