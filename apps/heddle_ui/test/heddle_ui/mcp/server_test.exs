defmodule HeddleUI.MCP.ServerTest do
  use HeddleUI.ConnCase, async: false

  import HeddleCore.AccountsFixtures

  alias HeddleCore.Accounts.Scope
  alias HeddleCore.Executions
  alias HeddleCore.Flows
  alias HeddleUI.AgentChat

  @all_scopes ~w(workflows:read workflows:write nodes:read executions:read executions:write)

  setup %{conn: conn} do
    user = system_admin_fixture()
    %{conn: conn, user: user, scope: Scope.for_user(user)}
  end

  defp token(user, scopes \\ @all_scopes) do
    {:ok, %{token: token}} =
      HeddleCore.AccountsFixtures.create_api_key(user, %{name: "mcp", scopes: scopes})

    token
  end

  defp rpc(conn, token, session, method, params, id \\ 1) do
    conn =
      conn
      |> recycle()
      |> put_req_header("authorization", "Bearer #{token}")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")

    conn = if session, do: put_req_header(conn, "mcp-session-id", session), else: conn

    body = %{jsonrpc: "2.0", method: method, params: params}
    body = if id, do: Map.put(body, :id, id), else: body

    post(conn, "/mcp", Jason.encode!(body))
  end

  defp open_session(conn, token) do
    response =
      rpc(conn, token, nil, "initialize", %{
        protocolVersion: "2025-06-18",
        capabilities: %{},
        clientInfo: %{name: "test", version: "1"}
      })

    [session] = get_resp_header(response, "mcp-session-id")
    rpc(conn, token, session, "notifications/initialized", %{}, nil)
    session
  end

  defp call(conn, token, tool, arguments \\ %{}) do
    session = open_session(conn, token)
    response = rpc(conn, token, session, "tools/call", %{name: tool, arguments: arguments}, 2)
    decode(response)["result"]
  end

  defp decode(response) do
    case Jason.decode(response.resp_body) do
      {:ok, body} ->
        body

      _sse ->
        response.resp_body
        |> String.split("\n")
        |> Enum.find_value(fn
          "data: " <> json when json != "" -> Jason.decode!(json)
          _line -> nil
        end)
    end
  end

  defp payload(%{"content" => [%{"text" => text} | _]}), do: Jason.decode!(text)
  defp text(%{"content" => [%{"text" => text} | _]}), do: text

  describe "roles" do
    test "a viewer reads flows, and can't change or run them", %{conn: conn} do
      admin = user_fixture()
      workspace = workspace_fixture(admin)
      flow = HeddleCore.FlowsFixtures.flow_fixture(%{user: admin, workspace: workspace})
      viewer = user_fixture()
      member_fixture(workspace, viewer, "viewer")
      token = token(viewer)

      assert %{"flows" => [%{"id" => id}]} = payload(call(conn, token, "list_flows"))
      assert id == flow.id

      for {tool, args} <- [
            {"update_flow", %{flow_id: to_string(flow.id), name: "x"}},
            {"run_flow", %{flow_id: to_string(flow.id)}},
            {"create_flow", %{name: "x", nodes: []}}
          ] do
        result = call(conn, token, tool, args)
        assert result["isError"], tool
        assert text(result) =~ "role", tool
      end

      assert Flows.get_flow!(flow.id).name == flow.name
      assert Executions.list_executions_for_flow(flow) == []
    end
  end

  describe "authentication" do
    test "rejects a request without an API key", %{conn: conn} do
      conn = conn |> put_req_header("content-type", "application/json") |> post("/mcp", "{}")

      assert conn.status == 401
    end
  end

  describe "tools/list" do
    test "exposes the flow tools and no way to delete", %{conn: conn, user: user} do
      token = token(user)
      session = open_session(conn, token)

      names =
        conn
        |> rpc(token, session, "tools/list", %{}, 2)
        |> decode()
        |> get_in(["result", "tools"])
        |> Enum.map(& &1["name"])

      assert "update_flow" in names
      assert "run_flow" in names
      assert "chat" in names
      assert "list_versions" in names
      assert "publish_flow" in names
      assert "restore_version" in names
      assert "list_spool_tables" in names
      refute Enum.any?(names, &(&1 =~ "delete"))
    end
  end

  describe "reading" do
    test "lists the Spool tables of the key's workspace, with their columns", %{
      conn: conn,
      user: user,
      scope: scope
    } do
      {:ok, _table} =
        HeddleCore.Spool.create_table(scope, %{
          "name" => "leads",
          "columns" => [%{"name" => "email"}, %{"name" => "score", "type" => "number"}]
        })

      {:ok, _other} = HeddleCore.Spool.create_table(user_scope_fixture(), %{"name" => "theirs"})

      assert %{"tables" => [table]} = payload(call(conn, token(user), "list_spool_tables"))

      assert table == %{
               "name" => "leads",
               "rows" => 0,
               "columns" => [
                 %{"name" => "email", "type" => "text"},
                 %{"name" => "score", "type" => "number"}
               ]
             }
    end

    test "lists only the flows of the key's workspace", %{conn: conn, user: user, scope: scope} do
      {:ok, flow} = Flows.create_flow(scope, %{name: "Mine", nodes: [], connections: []})

      other = user_scope_fixture()
      {:ok, _other} = Flows.create_flow(other, %{name: "Theirs", nodes: [], connections: []})

      result = call(conn, token(user), "list_flows")

      assert [%{"id" => id, "name" => "Mine"}] = payload(result)["flows"]
      assert id == flow.id
    end

    test "doesn't reveal the flow of another workspace", %{conn: conn, user: user} do
      other = user_scope_fixture()
      {:ok, flow} = Flows.create_flow(other, %{name: "Theirs", nodes: [], connections: []})

      result = call(conn, token(user), "get_flow", %{flow_id: to_string(flow.id)})

      assert result["isError"]
      assert text(result) =~ "not found"
    end

    test "describes the available nodes", %{conn: conn, user: user} do
      assert text(call(conn, token(user), "list_nodes")) =~ "Logger"
    end
  end

  describe "integrations" do
    @acme """
    id: acme
    name: Acme
    version: 1.0.0
    base_url: https://api.acme.test/
    credential:
      fields: [{name: api_key, label: API key, secret: true}]
      auth: {type: bearer, token: "{{credential.api_key}}"}
    actions:
      - name: Create Invoice
        fields: [{name: title, label: Title}]
        request: {method: POST, path: invoices, body: {title: "{{fields.title}}"}}
    """

    setup do
      HeddleNodes.Community.reset()

      HeddleUI.Integrations.Catalog.put(%{
        "acme" => %{
          "id" => "acme",
          "name" => "Acme",
          "version" => "1.0.0",
          "description" => "Invoices in Acme ERP",
          "actions" => ["Create Invoice"],
          "manifest" => @acme
        }
      })

      on_exit(fn ->
        HeddleNodes.Community.reset()
        HeddleUI.Integrations.Catalog.clear()
      end)
    end

    test "list_nodes points to the catalog", %{conn: conn, user: user} do
      assert text(call(conn, token(user), "list_nodes")) =~ "search_integrations"
    end

    test "finds a catalog integration and installs it", %{conn: conn, user: user} do
      token = token(user, @all_scopes ++ ["flows:write"])

      assert %{"integrations" => [%{"id" => "acme", "installed" => false}]} =
               payload(call(conn, token, "search_integrations", %{query: "acme erp"}))

      assert %{"integrations" => []} =
               payload(call(conn, token, "search_integrations", %{query: "nothing like it"}))

      assert %{"installed" => "acme", "nodes" => ["Acme: Create Invoice"]} =
               payload(call(conn, token, "install_integration", %{id: "acme"}))

      assert %{"integrations" => [%{"id" => "acme", "installed" => true}]} =
               payload(call(conn, token, "search_integrations", %{query: "acme"}))
    end

    test "an unknown integration isn't installed", %{conn: conn, user: user} do
      result =
        call(conn, token(user, @all_scopes ++ ["flows:write"]), "install_integration", %{
          id: "nope"
        })

      assert result["isError"]
      assert text(result) =~ "search_integrations"
    end
  end

  describe "scopes" do
    test "are enforced per tool", %{conn: conn, user: user} do
      result = call(conn, token(user, ["workflows:read"]), "list_nodes")

      assert result["isError"]
      assert text(result) =~ "nodes:read"
    end
  end

  describe "writing" do
    @logger %{
      "id" => "1",
      "type" => "Logger",
      "label" => "Log",
      "controls" => %{},
      "position" => %{"x" => 0, "y" => 0}
    }

    test "creates a flow owned by the caller", %{conn: conn, user: user, scope: scope} do
      result = call(conn, token(user), "create_flow", %{name: "Agent", nodes: [@logger]})

      assert %{"id" => id, "name" => "Agent"} = payload(result)
      assert Flows.get_flow(scope, id)
    end

    test "returns the validator's message", %{conn: conn, user: user} do
      node = %{"id" => "1", "type" => "No Such Node"}

      result = call(conn, token(user), "create_flow", %{name: "Bad", nodes: [node]})

      assert result["isError"]
      assert text(result) =~ "nodes:"
    end

    test "keeps node positions on update", %{conn: conn, user: user, scope: scope} do
      {:ok, flow} = Flows.create_flow(scope, %{name: "Flow", nodes: [], connections: []})
      node = Map.put(@logger, "position", %{"x" => 777, "y" => 55})

      result =
        call(conn, token(user), "update_flow", %{flow_id: to_string(flow.id), nodes: [node]})

      assert %{"nodes" => [%{"position" => %{"x" => 777, "y" => 55}}]} = payload(result)
    end

    test "only changes what was sent", %{conn: conn, user: user, scope: scope} do
      {:ok, flow} = Flows.create_flow(scope, %{name: "Flow", nodes: [@logger], connections: []})

      call(conn, token(user), "update_flow", %{flow_id: to_string(flow.id), name: "Renamed"})

      assert %{name: "Renamed", nodes: [_node]} = Flows.get_flow(scope, flow.id)
    end
  end

  describe "run_flow with an agent key" do
    setup %{user: user, scope: scope} do
      {:ok, flow} = Flows.create_flow(scope, %{name: "Flow", nodes: [], connections: []})

      {:ok, %{api_key: api_key, token: token}} =
        HeddleCore.AccountsFixtures.create_agent_key(user)

      %{flow: flow, api_key: api_key, token: token}
    end

    # The tool blocks until someone decides, so the call needs its own process.
    defp run_async(conn, token, flow) do
      session = open_session(conn, token)
      arguments = %{flow_id: to_string(flow.id)}

      Task.async(fn ->
        conn
        |> rpc(token, session, "tools/call", %{name: "run_flow", arguments: arguments}, 2)
        |> decode()
        |> Map.fetch!("result")
      end)
    end

    test "runs once the person approves", context do
      %{conn: conn, token: token, flow: flow, api_key: api_key} = context
      Registry.register(AgentChat.registry(), api_key.id, nil)

      task = run_async(conn, token, flow)

      assert_receive {:agent_run_confirmation, %{ref: ref, reply_to: pid, flow_name: "Flow"}},
                     2_000

      assert Executions.list_executions_for_flow(flow) == []

      send(pid, {:agent_run_decision, ref, true})

      assert %{"id" => _public_id} = payload(Task.await(task))
      assert [_execution] = Executions.list_executions_for_flow(flow)
    end

    test "doesn't run if the person refuses", context do
      %{conn: conn, token: token, flow: flow, api_key: api_key} = context
      Registry.register(AgentChat.registry(), api_key.id, nil)

      task = run_async(conn, token, flow)

      assert_receive {:agent_run_confirmation, %{ref: ref, reply_to: pid}}, 2_000
      send(pid, {:agent_run_decision, ref, false})

      result = Task.await(task)

      assert result["isError"]
      assert text(result) =~ "refused"
      assert Executions.list_executions_for_flow(flow) == []
    end

    test "doesn't run with nobody to ask", %{conn: conn, token: token, flow: flow} do
      result = call(conn, token, "run_flow", %{flow_id: to_string(flow.id)})

      assert result["isError"]
      assert text(result) =~ "Nobody"
      assert Executions.list_executions_for_flow(flow) == []
    end

    test "doesn't run if the person leaves", context do
      %{conn: conn, token: token, flow: flow, api_key: api_key} = context
      test = self()

      owner =
        spawn(fn ->
          Registry.register(AgentChat.registry(), api_key.id, nil)
          send(test, :registered)

          receive do
            {:agent_run_confirmation, _confirmation} -> exit(:left)
          end
        end)

      assert_receive :registered

      result = conn |> run_async(token, flow) |> Task.await()

      refute Process.alive?(owner)
      assert result["isError"]
      assert Executions.list_executions_for_flow(flow) == []
    end
  end

  describe "versions" do
    test "lists the versions and publishes the draft", %{conn: conn, user: user, scope: scope} do
      {:ok, flow} = Flows.create_flow(scope, %{name: "Flow", nodes: [], connections: []})
      token = token(user)

      assert %{"versions" => []} =
               payload(call(conn, token, "list_versions", %{flow_id: to_string(flow.id)}))

      result = call(conn, token, "publish_flow", %{flow_id: to_string(flow.id), note: "First"})

      assert %{"number" => 1, "live" => true, "note" => "First"} = payload(result)

      assert %{"versions" => [%{"number" => 1, "live" => true}]} =
               payload(call(conn, token, "list_versions", %{flow_id: to_string(flow.id)}))
    end

    test "an agent key publishes only once the person approves", %{
      conn: conn,
      user: user,
      scope: scope
    } do
      {:ok, flow} = Flows.create_flow(scope, %{name: "Flow", nodes: [], connections: []})
      {:ok, %{api_key: api_key, token: token}} = create_agent_key(user)
      Registry.register(AgentChat.registry(), api_key.id, nil)
      session = open_session(conn, token)

      task =
        Task.async(fn ->
          conn
          |> rpc(
            token,
            session,
            "tools/call",
            %{name: "publish_flow", arguments: %{flow_id: to_string(flow.id)}},
            2
          )
          |> decode()
          |> Map.fetch!("result")
        end)

      assert_receive {:agent_run_confirmation, %{ref: ref, reply_to: pid, action: "publish"}},
                     2_000

      assert Flows.get_flow!(flow.id).published_version_id == nil

      send(pid, {:agent_run_decision, ref, false})

      result = Task.await(task)
      assert result["isError"]
      assert text(result) =~ "refused to publish"
      assert Flows.get_flow!(flow.id).published_version_id == nil
    end

    test "restores a version into the draft", %{conn: conn, user: user, scope: scope} do
      {:ok, flow} = Flows.create_flow(scope, %{name: "Flow", nodes: [@logger], connections: []})
      {:ok, version} = HeddleCore.Flows.Versions.publish(scope, flow)
      {:ok, _flow} = Flows.update_flow(scope, flow, %{nodes: []})

      result =
        call(conn, token(user), "restore_version", %{
          flow_id: to_string(flow.id),
          version_id: to_string(version.id)
        })

      assert %{"nodes" => [_node]} = payload(result)
      assert [_node] = Flows.get_flow!(flow.id).nodes
    end
  end

  describe "run_flow" do
    test "queues an execution", %{conn: conn, user: user, scope: scope} do
      {:ok, flow} = Flows.create_flow(scope, %{name: "Flow", nodes: [], connections: []})

      result = call(conn, token(user), "run_flow", %{flow_id: to_string(flow.id)})

      assert %{"id" => public_id} = payload(result)
      assert Executions.get_execution_by_flow_and_public_id(flow.id, public_id)
    end

    test "runs only a section when given one", %{conn: conn, user: user, scope: scope} do
      {:ok, flow} = Flows.create_flow(scope, %{name: "Flow", nodes: [], connections: []})

      call(conn, token(user), "run_flow", %{flow_id: to_string(flow.id), section_id: "billing"})

      assert [%{input: %{"trigger" => "mcp", "section_id" => "billing"}}] =
               Executions.list_executions_for_flow(flow)
    end

    test "needs the executions:write scope", %{conn: conn, user: user, scope: scope} do
      {:ok, flow} = Flows.create_flow(scope, %{name: "Flow", nodes: [], connections: []})

      result =
        call(conn, token(user, ["workflows:read"]), "run_flow", %{flow_id: to_string(flow.id)})

      assert result["isError"]
      assert Executions.list_executions_for_flow(flow) == []
    end
  end

  describe "the layout of a flow" do
    @placed %{
      "id" => "a",
      "type" => "Start",
      "label" => "Start",
      "controls" => %{},
      "position" => %{"x" => -7, "y" => 9}
    }

    test "survives an update that doesn't send positions", %{conn: conn, user: user, scope: scope} do
      {:ok, flow} = Flows.create_flow(scope, %{name: "Layout", nodes: [@placed], connections: []})

      call(conn, token(user), "update_flow", %{
        flow_id: to_string(flow.id),
        nodes: [
          %{id: "a", type: "Start", controls: %{}},
          %{id: "b", type: "Output", controls: %{}}
        ]
      })

      assert [%{"position" => %{"x" => -7, "y" => 9}}, node] = Flows.get_flow!(flow.id).nodes
      # A new node is placed once, so every canvas draws it in the same place.
      assert %{"x" => x, "y" => y} = node["position"]
      assert is_number(x) and is_number(y)
    end
  end
end
