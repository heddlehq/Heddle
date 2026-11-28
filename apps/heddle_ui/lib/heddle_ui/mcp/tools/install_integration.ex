defmodule HeddleUI.MCP.Tools.InstallIntegration do
  @moduledoc """
  Installs an integration found with search_integrations in the workspace, so its
  nodes can go in flows. Returns the names of its nodes, which are the node types to
  use. The person still connects the credential in the editor.
  """

  use Anubis.Server.Component,
    type: :tool,
    name: "install_integration"

  alias HeddleUI.Integrations.Catalog
  alias HeddleUI.MCP.Tool

  schema do
    field :id, :string,
      required: true,
      description: "The integration's id, from search_integrations"
  end

  @impl true
  def execute(%{id: id}, frame) do
    Tool.authorize(frame, "flows:write", fn scope ->
      case install(scope, id) do
        :ok ->
          Tool.reply(%{installed: id, nodes: HeddleNodes.Integrations.node_names(id)}, frame)

        {:error, :not_found} ->
          Tool.error("There is no integration #{id}. Look it up with search_integrations.", frame)

        {:error, :forbidden} ->
          Tool.error(
            "Only an admin of this workspace can install #{id}, from the Integrations page.",
            frame
          )

        {:error, :invalid_manifest} ->
          Tool.error("The catalog's #{id} can't be installed: its manifest is invalid.", frame)

        {:error, reason} ->
          Tool.error("Could not install #{id}: #{inspect(reason)}", frame)
      end
    end)
  end

  defp install(scope, id) do
    cond do
      HeddleNodes.Integrations.get(id) -> HeddleUI.Integrations.install(scope, id)
      Catalog.get(id) -> HeddleUI.Integrations.install_community(scope, id)
      true -> {:error, :not_found}
    end
  end
end
