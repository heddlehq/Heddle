defmodule HeddleNodes.ManifestsTest do
  use ExUnit.Case, async: false

  alias HeddleNodes.{Community, Manifests, Nodes, Packages}

  @chat """
  id: chat
  name: Chat
  version: 1.0.0
  category: communication
  base_url: https://api.chat.test/
  credential:
    label: Chat
    fields:
      - {name: token, label: Token, secret: true, required: true}
    auth: {type: bearer, token: "{{credential.token}}"}
  actions:
    - {name: Ping, request: {method: GET, path: ping}}
  triggers:
    - name: New Message
      fields:
        - {name: channel, label: Channel, required: true}
      request: {method: GET, path: history, query: {channel: "{{fields.channel}}"}}
      output: {path: messages}
      poll: {every: 1, id: ts}
  """

  defmodule Vault do
    def fetch(7, "bot", "chat"), do: {:ok, %{"token" => "secret"}}
    def fetch(_ws, name, _kind), do: {:error, "no #{name}"}
  end

  defmodule Installed do
    def list_community do
      manifest = HeddleNodes.ManifestsTest.chat()
      sha = :crypto.hash(:sha256, manifest) |> Base.encode16(case: :lower)
      [%{integration: "chat", sha256: sha, manifest: manifest}]
    end
  end

  def chat, do: @chat

  setup do
    previous = Application.get_env(:heddle_nodes, :credentials_client)
    community = Application.get_env(:heddle_nodes, :community_client)
    Application.put_env(:heddle_nodes, :credentials_client, Vault)
    Application.put_env(:heddle_nodes, :community_client, Installed)
    Community.refresh()

    on_exit(fn ->
      Application.put_env(:heddle_nodes, :credentials_client, previous)
      restore(:community_client, community)
      Community.reset()
    end)
  end

  defp restore(key, nil), do: Application.delete_env(:heddle_nodes, key)
  defp restore(key, value), do: Application.put_env(:heddle_nodes, key, value)

  test "finds the nodes of the packages Heddle was built with" do
    names = Enum.map(Packages.definitions(), & &1.name)

    assert "Email: Send Email" in names
    assert "SQL: Run Query" in names

    assert Nodes.get_node_module("SQL: Run Query") == HeddleIntegrations.Nodes.Sql.RunQuery

    assert %{category: :email, outputs: ["success", "error"]} =
             Nodes.get_node("Email: Send Email")
  end

  test "declares the credential kinds of the manifests" do
    kinds = Map.new(Manifests.all_credential_kinds(), &{&1.id, &1})

    assert %{label: "Chat", fields: [%{name: "token", secret: true}]} = kinds["chat"]
  end

  test "a trigger polls with the credential of the flow's workspace" do
    assert %{manifest: manifest} =
             Enum.find(Manifests.poll_triggers(), &(&1.type == "Chat: New Message"))

    Req.Test.stub(HeddleNodes.Nodes.HttpRequest, fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer secret"]
      Req.Test.json(conn, %{"messages" => [%{"ts" => "1", "text" => "a"}]})
    end)

    context = %{"workspace_id" => 7, "credential" => "bot", "channel" => "C1"}

    assert {:ok, [{"1", %{"text" => "a"}}]} = Manifests.poll(manifest, "New Message", context)
  end
end
