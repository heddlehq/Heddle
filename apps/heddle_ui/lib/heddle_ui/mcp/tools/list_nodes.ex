defmodule HeddleUI.MCP.Tools.ListNodes do
  @moduledoc """
  Describes the node types available to build flows. A service missing here may be in
  the integrations catalog: look it up with search_integrations before using HTTP
  Request for it.
  """

  use Anubis.Server.Component,
    type: :tool,
    name: "list_nodes",
    annotations: %{readOnlyHint: true}

  alias HeddleAI.Agents.Shared
  alias HeddleUI.MCP.Tool

  schema do
  end

  @note """
  These are the nodes this instance has now. For a service that isn't here, like an
  ERP, CRM or bank, call search_integrations first: the catalog has hundreds of
  integrations, and install_integration adds one with its actions, triggers and
  credential. Use HTTP Request only when no integration covers what is needed.

  """

  @impl true
  def execute(_params, frame) do
    Tool.authorize(frame, "nodes:read", fn _scope ->
      Tool.reply_text(@note <> Shared.nodes_description(), frame)
    end)
  end
end
