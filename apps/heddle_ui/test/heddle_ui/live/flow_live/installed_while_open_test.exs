defmodule HeddleUI.FlowLive.InstalledWhileOpenTest do
  # Installs a community integration, which the instance keeps for every workspace.
  use HeddleUI.ConnCase, async: false

  import Phoenix.ChannelTest, except: [connect: 2, connect: 3]
  import Phoenix.LiveViewTest
  import HeddleCore.AccountsFixtures
  import HeddleCore.FlowsFixtures

  alias HeddleCore.Flows.Session
  alias HeddleUI.Integrations.Catalog

  @endpoint HeddleUI.Endpoint

  @manifest """
  id: widgets
  name: Widgets
  version: 1.0.0
  icon: hero-cube
  base_url: https://api.widgets.test/
  credential:
    fields: [{name: api_key, label: API key, secret: true}]
    auth: {type: bearer, token: "{{credential.api_key}}"}
  actions:
    - name: List Widgets
      request: {method: GET, path: widgets}
  """

  setup %{conn: conn} do
    HeddleNodes.Community.reset()
    Catalog.put(%{})

    user = user_fixture()
    workspace = workspace_fixture(user)
    flow = flow_fixture(%{user: user, workspace: workspace})

    on_exit(fn ->
      HeddleNodes.Community.reset()
      Catalog.clear()

      case Session.whereis(flow.id) do
        nil -> :ok
        pid -> Horde.DynamicSupervisor.terminate_child(Session.supervisor(), pid)
      end
    end)

    %{conn: log_in_user(conn, user), user: user, flow: flow}
  end

  test "the sidebar shows an integration's nodes once it is installed elsewhere", context do
    {:ok, lv, _html} = live(context.conn, ~p"/flows/#{context.flow.id}")
    refute has_element?(lv, ~s([data-node-name="Widgets: List Widgets"]))

    {:ok, _manifest} = HeddleUI.Integrations.create(user_scope_fixture(context.user), @manifest)

    assert has_element?(lv, ~s([data-node-name="Widgets: List Widgets"]))
  end

  test "the canvas gets the definitions of an integration installed while it is open",
       context do
    {:ok, socket} =
      Phoenix.ChannelTest.connect(HeddleUI.FlowSocket, %{
        "token" => HeddleUI.FlowSocket.token(context.user)
      })

    {:ok, reply, _socket} = subscribe_and_join(socket, "canvas:#{context.flow.id}", %{})
    refute Map.has_key?(reply.definitions, "Widgets: List Widgets")

    {:ok, _manifest} = HeddleUI.Integrations.create(user_scope_fixture(context.user), @manifest)

    assert_push "definitions", %{definitions: %{"Widgets: List Widgets" => definition}}
    assert definition.name == "Widgets: List Widgets"
  end

  test "an install that fails tells no one", context do
    {:ok, socket} =
      Phoenix.ChannelTest.connect(HeddleUI.FlowSocket, %{
        "token" => HeddleUI.FlowSocket.token(context.user)
      })

    {:ok, _reply, _socket} = subscribe_and_join(socket, "canvas:#{context.flow.id}", %{})

    assert {:error, :not_found} =
             HeddleUI.Integrations.install(user_scope_fixture(context.user), "nothing")

    refute_push "definitions", _payload
  end
end
