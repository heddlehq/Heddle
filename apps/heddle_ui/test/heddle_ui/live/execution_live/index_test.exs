defmodule HeddleUI.ExecutionLive.IndexTest do
  use HeddleUI.ConnCase, async: true

  import Phoenix.LiveViewTest
  import HeddleCore.AccountsFixtures
  import HeddleCore.FlowsFixtures

  alias HeddleCore.Executions

  setup %{conn: conn} do
    admin = system_admin_fixture()
    Process.put(:heddle_owner, admin)
    %{conn: log_in_user(conn, admin), user: admin}
  end

  describe "mount" do
    test "requires authentication" do
      conn = Phoenix.ConnTest.build_conn()

      assert {:error, redirect} = live(conn, ~p"/executions")
      assert {:redirect, %{to: path}} = redirect
      assert path == ~p"/users/log-in"
    end

    test "redirects non-admin to root" do
      user = user_fixture()

      conn =
        Phoenix.ConnTest.build_conn()
        |> Phoenix.ConnTest.init_test_session(%{})
        |> log_in_user(user)

      assert {:error, {:redirect, %{to: path}}} = live(conn, ~p"/executions")
      assert path == ~p"/"
    end
  end

  describe "a run that produced a file" do
    test "shows the image instead of its base64", %{conn: conn} do
      content = Base.encode64(<<0x89, "PNG", 1, 2, 3>>) <> String.duplicate("A", 4000)
      file = %{"content" => content, "encoding" => "base64", "type" => "image/png"}
      execution = execution_fixture(%{result: %{"result" => file}})

      {:ok, lv, _html} = live(conn, ~p"/executions/#{execution.public_id}")

      assert has_element?(lv, "#execution-file img[src^='data:image/png;base64,']")
      refute lv |> element("#execution-result-panel json-tree") |> render() =~ content
    end
  end

  describe "a run that waits" do
    defp paused(execution, wait) do
      paused = %{"wait" => wait, "context" => %{"logs" => []}, "frames" => []}
      {:ok, execution} = Executions.pause(execution, paused)
      execution
    end

    test "says where it waits and gives the address that resumes it", %{conn: conn} do
      flow =
        flow_fixture(%{
          nodes: [%{"id" => "w", "type" => "Wait", "label" => "Approval", "controls" => %{}}],
          connections: []
        })

      execution =
        %{flow: flow}
        |> execution_fixture()
        |> paused(%{"node_id" => "w", "call" => true})

      {:ok, lv, _html} = live(conn, ~p"/executions/#{execution.public_id}")

      assert has_element?(lv, "#execution-waiting", "Approval")
      assert has_element?(lv, "#execution-resume-url", execution.resume_token)
    end

    test "keeps the address out of a wait for a time", %{conn: conn} do
      at = DateTime.utc_now() |> DateTime.add(600) |> DateTime.to_iso8601()
      execution = paused(execution_fixture(), %{"node_id" => "w", "resume_at" => at})

      {:ok, lv, _html} = live(conn, ~p"/executions/#{execution.public_id}")

      assert has_element?(lv, "#execution-waiting")
      refute has_element?(lv, "#execution-resume-url")
    end
  end

  describe "index" do
    test "lists executions with status and flow name", %{conn: conn} do
      flow = flow_fixture(%{name: "Billing Flow"})
      execution = execution_fixture(%{flow: flow})

      {:ok, lv, html} = live(conn, ~p"/executions")

      assert html =~ "Executions"
      assert html =~ "Billing Flow"
      assert html =~ execution.public_id
      assert has_element?(lv, "#execution-row-#{execution.public_id}")
    end

    test "shows an empty state", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/executions")

      assert has_element?(lv, "#executions-empty")
    end
  end

  describe "show" do
    test "shows execution details", %{conn: conn} do
      flow = flow_fixture(%{name: "Report Flow"})
      execution = execution_fixture(%{flow: flow, input: %{"trigger" => "manual"}})
      {:ok, execution} = Executions.mark_running(execution)

      {:ok, execution} =
        Executions.mark_succeeded(execution, %{"ok" => true}, %{
          logs: [%{"node_id" => "1", "status" => "success"}]
        })

      {:ok, lv, html} = live(conn, ~p"/executions/#{execution.public_id}")

      assert html =~ "Report Flow"
      assert html =~ execution.public_id
      assert html =~ "succeeded"
      assert has_element?(lv, "#execution-trigger", "Manual")
      assert has_element?(lv, "#execution-step-0")
      assert has_element?(lv, "#execution-detail")
      assert has_element?(lv, "a[href=\"/flows/#{flow.id}\"]", "Report Flow")

      assert has_element?(
               lv,
               "#inspect-execution[href=\"/flows/#{flow.id}?execution=#{execution.public_id}\"]"
             )
    end

    test "says what the model calls of a run cost, and nothing when there were none", %{
      conn: conn
    } do
      usage = %{"calls" => 3, "input_tokens" => 1200, "output_tokens" => 300, "cost" => 0.0042}

      execution = execution_fixture()
      {:ok, execution} = Executions.mark_running(execution)

      {:ok, execution} =
        Executions.mark_succeeded(execution, %{}, %{
          logs: [%{"node_id" => "a", "usage" => usage}, %{"node_id" => "b"}]
        })

      {:ok, lv, _html} = live(conn, ~p"/executions/#{execution.public_id}")

      assert lv |> element("#execution-usage") |> render() =~
               "3 model calls · 1.2k tokens in · 300 tokens out · $0.0042"

      plain = execution_fixture()
      {:ok, lv, _html} = live(conn, ~p"/executions/#{plain.public_id}")
      refute has_element?(lv, "#execution-usage")
    end
  end

  describe "filters" do
    test "narrow the list and stay in the address", %{conn: conn} do
      billing = flow_fixture(%{name: "Billing Flow"})
      report = flow_fixture(%{name: "Report Flow"})
      ok = execution_fixture(%{flow: billing})

      {:ok, failed} =
        Executions.mark_failed(execution_fixture(%{flow: report}), %{"message" => "x"})

      {:ok, lv, _html} = live(conn, ~p"/executions")
      assert has_element?(lv, "#execution-row-#{ok.public_id}")

      lv |> form("#execution-filters", %{"status" => "failed"}) |> render_change()
      assert_patch(lv, ~p"/executions?status=failed")

      assert has_element?(lv, "#execution-row-#{failed.public_id}")
      refute has_element?(lv, "#execution-row-#{ok.public_id}")

      lv |> element("#execution-filters-clear") |> render_click()
      assert_patch(lv, ~p"/executions")
      assert has_element?(lv, "#execution-row-#{ok.public_id}")
    end

    test "search by flow name, and say when nothing matches", %{conn: conn} do
      execution = execution_fixture(%{flow: flow_fixture(%{name: "Billing Flow"})})

      {:ok, lv, _html} = live(conn, ~p"/executions?q=bill")
      assert has_element?(lv, "#execution-row-#{execution.public_id}")

      {:ok, lv, _html} = live(conn, ~p"/executions?q=nothing-like-it")
      assert has_element?(lv, "#executions-no-match")
    end

    test "keep themselves when a run is picked", %{conn: conn} do
      execution = execution_fixture()

      {:ok, lv, _html} = live(conn, ~p"/executions?status=queued")

      assert has_element?(
               lv,
               "#execution-row-#{execution.public_id}[href=\"/executions/#{execution.public_id}?status=queued\"]"
             )
    end
  end

  describe "who and when" do
    test "shows who started a run", %{conn: conn, user: user} do
      execution = execution_fixture(%{triggered_by_id: user.id, input: %{"trigger" => "api"}})

      {:ok, lv, _html} = live(conn, ~p"/executions/#{execution.public_id}")

      assert has_element?(lv, "#execution-run-by", user.username)
      assert has_element?(lv, "#execution-trigger", "API")
      assert has_element?(lv, "#execution-row-#{execution.public_id}", user.username)
    end

    test "shows when it started and finished, in the reader's time zone", %{conn: conn} do
      {:ok, execution} = Executions.mark_running(execution_fixture())
      {:ok, execution} = Executions.mark_succeeded(execution, %{})

      {:ok, lv, _html} = live(conn, ~p"/executions/#{execution.public_id}")

      assert has_element?(lv, "#execution-started-at[phx-hook=LocalTime][datetime]")
      assert has_element?(lv, "#execution-finished-at[phx-hook=LocalTime][datetime]")
    end

    test "follows a run as it ends", %{conn: conn} do
      execution = execution_fixture()
      {:ok, lv, _html} = live(conn, ~p"/executions/#{execution.public_id}")
      assert has_element?(lv, "#execution-detail", "Queued")

      {:ok, execution} = Executions.mark_running(execution)
      {:ok, execution} = Executions.mark_failed(execution, %{"message" => "It broke"})
      Executions.broadcast_execution_updated(execution)

      assert render(lv) =~ "It broke"
    end
  end

  describe "steps" do
    defp failed_run do
      logs = [
        %{
          "node_id" => "a",
          "node_type" => "Start",
          "status" => "success",
          "duration_ms" => 1.2,
          "started_at" => "2026-11-28T10:00:00.000000Z",
          "data" => %{"input" => %{}, "output" => %{"name" => "Ana"}}
        },
        %{
          "node_id" => "b",
          "node_type" => "HTTP Request",
          "label" => "Call the API",
          "status" => "error",
          "error" => "timeout",
          "duration_ms" => 300.0,
          "started_at" => "2026-11-28T10:00:00.002000Z",
          "data" => %{"input" => %{"name" => "Ana"}, "output" => %{}}
        }
      ]

      {:ok, execution} = Executions.mark_running(execution_fixture())

      {:ok, execution} =
        Executions.mark_failed(execution, %{"message" => "timeout", "node_id" => "b"}, %{
          logs: logs
        })

      execution
    end

    test "open at the step that failed, with what it got", %{conn: conn} do
      execution = failed_run()

      {:ok, lv, _html} = live(conn, ~p"/executions/#{execution.public_id}")

      assert has_element?(lv, "#execution-step-1", "Call the API")
      assert has_element?(lv, "#execution-step-1-detail", "timeout")
      assert has_element?(lv, "#execution-step-1-input json-tree[data-value*=Ana]")
      refute has_element?(lv, "#execution-step-0-detail")

      lv |> element("#execution-step-0 button[phx-click=toggle_step]") |> render_click()
      assert has_element?(lv, "#execution-step-0-detail")
      refute has_element?(lv, "#execution-step-1-detail")
    end

    test "run again from one of them", %{conn: conn} do
      execution = failed_run()

      {:ok, lv, _html} = live(conn, ~p"/executions/#{execution.public_id}")
      lv |> element("#replay-step-1") |> render_click()

      [replay] =
        Enum.filter(
          Executions.list_executions_for_flow(execution.flow_id),
          &(&1.replay_of_id == execution.id)
        )

      assert replay.input == %{"name" => "Ana", "replay_from" => "b"}
      assert_patch(lv, ~p"/executions/#{replay.public_id}")
      assert has_element?(lv, "#execution-replay-of", execution.public_id)
    end
  end

  describe "run again" do
    test "runs nothing for a step that isn't one", %{conn: conn} do
      execution = execution_fixture()

      {:ok, lv, _html} = live(conn, ~p"/executions/#{execution.public_id}")
      render_click(lv, "replay", %{"index" => "nope"})
      render_click(lv, "toggle_step", %{"index" => "nope"})

      assert Enum.all?(
               Executions.list_executions_for_flow(execution.flow_id),
               &is_nil(&1.replay_of_id)
             )
    end

    test "runs it with the same input, and opens the new run past a filter by status", %{
      conn: conn,
      user: user
    } do
      execution = execution_fixture(%{input: %{"trigger" => "webhook", "x" => 1}})

      {:ok, lv, _html} = live(conn, ~p"/executions/#{execution.public_id}?status=queued")
      lv |> element("#replay-execution") |> render_click()

      [replay] =
        Enum.filter(
          Executions.list_executions_for_flow(execution.flow_id),
          &(&1.replay_of_id == execution.id)
        )

      assert replay.input == execution.input
      assert replay.triggered_by_id == user.id
      assert_patch(lv, ~p"/executions/#{replay.public_id}")
    end

    test "is not offered to whoever can't run flows", %{conn: conn} do
      viewer = HeddleCore.AccountsFixtures.user_fixture()
      flow = flow_fixture()
      execution = execution_fixture(%{flow: flow})
      workspace = HeddleCore.Repo.get!(HeddleCore.Workspaces.Workspace, flow.workspace_id)
      member_fixture(workspace, viewer, "viewer")

      conn = conn |> recycle() |> log_in_user(viewer)
      {:ok, lv, _html} = live(conn, ~p"/executions/#{execution.public_id}")

      refute has_element?(lv, "#replay-execution")
    end
  end
end
