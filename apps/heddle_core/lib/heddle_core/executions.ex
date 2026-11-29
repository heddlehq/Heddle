defmodule HeddleCore.Executions do
  @moduledoc """
  Boundary for persisted workflow executions.
  """

  import Ecto.Query, warn: false

  alias Heddle.Graph
  alias HeddleCore.Accounts.Scope
  alias HeddleCore.Accounts.User
  alias HeddleCore.Executions.Execution
  alias HeddleCore.Flows.Flow
  alias HeddleCore.Flows.Versions
  alias HeddleCore.PackageStore
  alias HeddleCore.Pagination
  alias HeddleCore.Repo
  alias HeddleCore.Workspaces

  @flow_execution_worker "HeddleWorker.FlowExecutionWorker"
  @response_channel :webhook_responses
  @response_timeout :timer.seconds(30)
  @await_timeout to_timeout(minute: 2)
  # How long a call waits for a run that hasn't reached its Wait yet.
  @call_timeout to_timeout(second: 5)
  @response_poll 250
  @public_id_retry_attempts 8
  @public_id_first_words ~w(blue bright calm clear crisp fresh green lean quiet rapid sharp steady swift)
  @public_id_middle_words ~w(axis beacon bridge circuit engine gate grid matrix orbit pulse signal vector)
  @public_id_last_words ~w(channel flow frame path relay route run stream trace vault wave)
  @public_id_suffix_alphabet ~c"23456789abcdefghjkmnpqrstuvwxyz"

  def list_executions do
    Repo.all(from e in Execution, order_by: [desc: e.inserted_at], preload: [:flow])
  end

  @doc "The runs of the flows in the workspace the caller works in, newest first."
  def list_executions(%Scope{workspace: %{id: workspace_id}} = scope) do
    if Workspaces.can?(scope, :view, workspace_id) do
      Repo.all(
        from e in Execution,
          join: f in assoc(e, :flow),
          where: f.workspace_id == ^workspace_id,
          order_by: [desc: e.inserted_at],
          preload: [flow: f]
      )
    else
      []
    end
  end

  def list_executions(%Scope{}), do: []

  @triggers ~w(manual api webhook schedule form poll hook error subflow section package)
  @periods %{"1h" => 3600, "24h" => 86_400, "7d" => 7 * 86_400, "30d" => 30 * 86_400}

  @doc "What starts runs, as `trigger/1` names it, for a filter to offer."
  def triggers, do: @triggers

  @doc "The periods `search/3` takes as `\"period\"`, shortest first."
  def periods, do: ~w(1h 24h 7d 30d)

  @doc """
  What started `execution`: the `"trigger"` of its input, like `"webhook"`, `"section"`
  for a run of one section, or `"manual"`.
  """
  def trigger(%Execution{input: %{"section_id" => _id}}), do: "section"

  def trigger(%Execution{input: input}) when is_map(input),
    do: input["trigger"] || input["source"] || "manual"

  def trigger(_execution), do: "manual"

  @summary_fields [
    :id,
    :public_id,
    :status,
    :flow_id,
    :triggered_by_id,
    :replay_of_id,
    :started_at,
    :finished_at,
    :inserted_at,
    :updated_at
  ]

  @doc """
  The runs of the caller's workspace that match `filters`, newest first, up to `limit`.
  Returns `{runs, more?}`, where `more?` says there are older ones past `limit`.

  It is for a list: each run has its status, times, flow (its name), the person who
  started it, and of its input only what `trigger/1` reads. Its logs and result are
  left out. Get a run whole with `get_execution_by_public_id/2`.

  `filters` is a map with string keys, all optional, and unknown values are ignored:

    * `"status"`: one of `Execution.statuses/0`.
    * `"flow"`: the id of a flow.
    * `"trigger"`: one of `triggers/0`, as `trigger/1` names what started a run.
    * `"by"`: the id of the person who started it.
    * `"period"`: one of `periods/0`, how far back it began.
    * `"q"`: part of its public id or of its flow's name.
  """
  def search(scope, filters \\ %{}, limit \\ 50)

  def search(%Scope{workspace: %{id: workspace_id}} = scope, filters, limit) do
    if Workspaces.can?(scope, :view, workspace_id) do
      runs =
        from(e in Execution,
          join: f in assoc(e, :flow),
          as: :flow,
          where: f.workspace_id == ^workspace_id,
          order_by: [desc: e.inserted_at, desc: e.id],
          limit: ^(limit + 1),
          select: struct(e, ^@summary_fields),
          # Only what `trigger/1` reads: an input can hold a whole request.
          select_merge: %{
            input:
              fragment(
                "jsonb_strip_nulls(jsonb_build_object('section_id', ?->'section_id', 'trigger', ?->'trigger', 'source', ?->'source'))",
                e.input,
                e.input,
                e.input
              )
          },
          preload: [
            flow: ^from(f in Flow, select: struct(f, [:id, :name, :workspace_id])),
            triggered_by: ^from(u in User, select: struct(u, [:id, :username, :email]))
          ]
        )
        |> filter(filters)
        |> Repo.all()

      {Enum.take(runs, limit), length(runs) > limit}
    else
      {[], false}
    end
  end

  def search(%Scope{}, _filters, _limit), do: {[], false}

  defp filter(query, filters) do
    Enum.reduce(filters, query, fn {key, value}, query -> filter(query, key, value) end)
  end

  defp filter(query, "status", status) when is_binary(status) do
    if status in Execution.statuses(), do: where(query, [e], e.status == ^status), else: query
  end

  defp filter(query, "flow", id), do: by_id(query, id, &where(&1, [e], e.flow_id == ^&2))

  defp filter(query, "by", id), do: by_id(query, id, &where(&1, [e], e.triggered_by_id == ^&2))

  defp filter(query, "trigger", trigger) when trigger in @triggers do
    where(
      query,
      [e],
      fragment(
        "CASE WHEN ?->>'section_id' IS NOT NULL THEN 'section' ELSE coalesce(?->>'trigger', ?->>'source', 'manual') END = ?",
        e.input,
        e.input,
        e.input,
        ^trigger
      )
    )
  end

  defp filter(query, "period", period) when is_map_key(@periods, period) do
    since = DateTime.add(DateTime.utc_now(), -Map.fetch!(@periods, period))
    where(query, [e], e.inserted_at >= ^since)
  end

  defp filter(query, "q", text) when is_binary(text) do
    case String.trim(text) do
      "" ->
        query

      text ->
        like = "%" <> String.replace(text, ~r/[\\%_]/, "\\\\\\0") <> "%"
        where(query, [e, flow: f], ilike(e.public_id, ^like) or ilike(f.name, ^like))
    end
  end

  defp filter(query, _key, _value), do: query

  defp by_id(query, id, where) do
    case Integer.parse(to_string(id)) do
      {id, ""} -> where.(query, id)
      _other -> query
    end
  end

  @doc "How the runs of the caller's workspace went, see `HeddleCore.Executions.Overview`."
  defdelegate overview(scope, opts \\ []), to: HeddleCore.Executions.Overview

  @doc "Gets a run the caller may see, by its public id, or nil."
  def get_execution_by_public_id(%Scope{} = scope, public_id) when is_binary(public_id) do
    Execution
    |> Repo.get_by(public_id: public_id)
    |> visible(scope)
  end

  def get_execution_by_public_id(_scope, _public_id), do: nil

  @doc "Gets a run the caller may see, by id, or nil."
  def get_execution(%Scope{} = scope, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Execution |> Repo.get(id) |> visible(scope)
      :error -> nil
    end
  end

  defp visible(nil, _scope), do: nil

  defp visible(%Execution{} = execution, scope) do
    execution = Repo.preload(execution, [:flow, :triggered_by, :flow_version, :replay_of])

    if Workspaces.can?(scope, :view, execution.flow.workspace_id), do: execution
  end

  def list_executions_for_flow(%Flow{id: flow_id}), do: list_executions_for_flow(flow_id)

  def list_executions_for_flow(flow_id) do
    Repo.all(
      from e in Execution,
        where: e.flow_id == ^flow_id,
        order_by: [desc: e.inserted_at],
        preload: [:flow]
    )
  end

  def list_executions_for_flow_page(flow_or_id, opts \\ %{})

  def list_executions_for_flow_page(%Flow{id: flow_id}, opts),
    do: list_executions_for_flow_page(flow_id, opts)

  def list_executions_for_flow_page(flow_id, opts) do
    opts
    |> Map.new()
    |> Map.put(:workflow_id, flow_id)
    |> list_executions_page()
  end

  def list_executions_page(opts \\ %{}) do
    Execution
    |> filter_by_workflow_id(opts)
    |> filter_by_status(opts)
    |> filter_by_inserted_after(opts)
    |> filter_by_inserted_before(opts)
    |> order_by([e], desc: e.inserted_at)
    |> preload([:flow])
    |> Pagination.paginate(Repo, opts)
  end

  @doc "The execution `id`, or nil, like one cancelled before it ran."
  def find_execution(id), do: Repo.get(Execution, id)

  def get_execution!(id) do
    Execution
    |> Repo.get!(id)
    |> Repo.preload(:flow)
  end

  def get_execution_by_public_id!(public_id) do
    Execution
    |> Repo.get_by!(public_id: public_id)
    |> Repo.preload(:flow)
  end

  def get_execution_by_flow_and_public_id(flow_id, public_id) do
    Execution
    |> Repo.get_by(flow_id: flow_id, public_id: public_id)
    |> Repo.preload(:flow)
  end

  def subscribe_to_execution(%Execution{id: execution_id}) do
    subscribe_to_execution(execution_id)
  end

  def subscribe_to_execution(execution_id) do
    Phoenix.PubSub.subscribe(HeddleCore.PubSub, execution_topic(execution_id))
  end

  @doc """
  Tells whoever follows `execution_id` that a step ended, with its log entry, so the
  editor can show a run as it goes. Subscribers receive
  `{:execution_step, execution_id, entry}`.
  """
  def broadcast_step(execution_id, entry) do
    Phoenix.PubSub.broadcast(
      HeddleCore.PubSub,
      execution_topic(execution_id),
      {:execution_step, execution_id, entry}
    )
  end

  def broadcast_execution_updated(%Execution{} = execution) do
    execution = Repo.preload(execution, :flow)

    Phoenix.PubSub.broadcast(
      HeddleCore.PubSub,
      execution_topic(execution.id),
      {:execution_updated, execution}
    )

    if execution.flow do
      Phoenix.PubSub.broadcast(
        HeddleCore.PubSub,
        workspace_topic(execution.flow.workspace_id),
        {:workspace_execution_updated, execution}
      )
    end

    :ok
  end

  @doc """
  Follows the runs of a workspace as they start and end. Subscribers receive
  `{:workspace_execution_updated, execution}`.
  """
  def subscribe_to_workspace(workspace_id) do
    Phoenix.PubSub.subscribe(HeddleCore.PubSub, workspace_topic(workspace_id))
  end

  defp workspace_topic(workspace_id), do: "executions:workspace:#{workspace_id}"

  def create_execution(attrs \\ %{}) do
    attrs =
      attrs
      |> Map.new()
      |> Map.put_new(:status, "queued")
      |> Map.put_new(:input, %{})
      |> Map.put_new(:logs, [])

    if public_id_present?(attrs) do
      insert_execution(attrs)
    else
      insert_with_public_id(attrs, @public_id_retry_attempts)
    end
  end

  @doc """
  Runs `flow` for the caller, who must be allowed to run it: operators and up.

  It runs the published version, as production does, unless `version: :draft`, which
  runs the draft as it is now: for the editor and the agent, which test what they
  change. See `HeddleCore.Flows.Versions`.
  """
  def run(%Scope{} = scope, %Flow{} = flow, input, opts \\ []) do
    with :ok <- Workspaces.authorize(scope, :run, flow.workspace_id) do
      start_execution(flow, input, Keyword.put_new(opts, :author_id, user_id(scope)))
    end
  end

  @doc """
  Like `run/4`, and waits for the run to finish, up to `:timeout`. See
  `start_and_await/3`.
  """
  def run_and_await(%Scope{} = scope, %Flow{} = flow, input, opts \\ []) do
    with :ok <- Workspaces.authorize(scope, :run, flow.workspace_id) do
      start_and_await(flow, input, Keyword.put_new(opts, :author_id, user_id(scope)))
    end
  end

  defp user_id(%Scope{user: %{id: id}}), do: id
  defp user_id(_scope), do: nil

  @doc """
  Creates an execution of `flow` with `input` and queues it, for what starts runs on
  its own: schedules and webhooks. A person runs a flow with `run/4`.

  It runs the published version, and returns `{:error, :not_published}` for a flow
  that has none, unless `version: :draft`, or `version: {:id, id}` for the version
  with that id.

  `author_id:` is the person who started it, and `replay_of:` the id of the run it
  runs again.

  `lane:` makes it run after the other runs of the flow's workspace with that lane, one
  at a time, see `admit/1`. `at:` starts it at that `DateTime`, not before.
  """
  def start_execution(%Flow{} = flow, input, opts \\ []) do
    attrs = %{
      flow_id: flow.id,
      flow_version_id: nil,
      triggered_by_id: opts[:author_id],
      replay_of_id: opts[:replay_of],
      input: input,
      lane: opts[:lane] && "#{flow.workspace_id}:#{opts[:lane]}"
    }

    with {:ok, version_id} <- version_id(flow, opts),
         {:ok, %Execution{} = execution} <-
           create_execution(%{attrs | flow_version_id: version_id}),
         {:ok, _job} <- enqueue_execution(execution, opts[:at]) do
      broadcast_execution_updated(%{execution | flow: flow})
      {:ok, execution}
    end
  end

  @doc """
  Claims the lane of `execution` as it is about to run, and marks it running.

  Returns `{:ok, execution}` to run it, or `:held` when another run of its lane is
  running or waiting, or was held before it: then it waits, and `release_lane/1` queues
  it again when the run before it ends. A run without a lane always runs.
  """
  def admit(%Execution{lane: nil} = execution), do: mark_running(execution)

  def admit(%Execution{lane: lane} = execution) do
    Repo.transaction(fn ->
      lock_lane(lane)

      if lane_busy?(execution) do
        execution |> Ecto.Changeset.change(lane_held: true) |> Repo.update!()
        :held
      else
        case mark_running(execution, %{lane_held: false}) do
          {:ok, running} -> running
          {:error, changeset} -> Repo.rollback(changeset)
        end
      end
    end)
    |> case do
      {:ok, :held} -> :held
      other -> other
    end
  end

  @doc """
  Queues the next run held in the lane of `execution`, which just ended. Called as a
  run succeeds or fails.
  """
  def release_lane(%Execution{lane: nil}), do: :ok

  def release_lane(%Execution{lane: lane}) do
    {:ok, _result} =
      Repo.transaction(fn ->
        lock_lane(lane)

        busy? =
          Repo.exists?(
            from e in Execution, where: e.lane == ^lane and e.status in ["running", "waiting"]
          )

        next =
          Repo.one(
            from e in Execution,
              where: e.lane == ^lane and e.status == "queued" and e.lane_held,
              order_by: e.lane_position,
              limit: 1
          )

        if next && not busy? do
          next = next |> Ecto.Changeset.change(lane_held: false) |> Repo.update!()
          {:ok, _job} = enqueue_execution(next)
        end
      end)

    :ok
  end

  @doc """
  Cancels a run of a flow of `workspace_id` that hasn't begun, by its `public_id`, like
  one queued for later. It leaves nothing, since it never ran. Returns `:ok`, or
  `{:error, :not_found}` for a run that isn't there, is of another workspace, or began.
  """
  def cancel_queued(workspace_id, public_id) when is_binary(public_id) do
    query =
      from e in Execution,
        join: f in assoc(e, :flow),
        where: e.public_id == ^public_id and f.workspace_id == ^workspace_id,
        where: e.status == "queued"

    case Repo.delete_all(query) do
      {1, _rows} -> :ok
      {0, _rows} -> {:error, :not_found}
    end
  end

  def cancel_queued(_workspace_id, _public_id), do: {:error, :not_found}

  defp lane_busy?(%Execution{id: id, lane: lane, lane_position: position}) do
    Repo.exists?(
      from e in Execution,
        where: e.lane == ^lane and e.id != ^id,
        where:
          e.status in ["running", "waiting"] or
            (e.status == "queued" and e.lane_held and e.lane_position < ^position)
    )
  end

  # Holds the lane until the transaction ends, so two runs can't claim it at once.
  defp lock_lane(lane), do: Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", [lane])

  @doc """
  The version a run of `flow` takes: `{:ok, id}` of the published one, or with
  `version: :draft` of the draft as it is now, see `Versions.freeze_draft/2`.
  """
  def version_id(%Flow{} = flow, opts \\ []) do
    case Keyword.get(opts, :version, :published) do
      :draft ->
        with {:ok, version} <- Versions.freeze_draft(flow, opts[:author_id]),
             do: {:ok, version.id}

      {:id, id} ->
        {:ok, id}

      :published ->
        case flow.published_version_id do
          nil -> {:error, :not_published}
          id -> {:ok, id}
        end
    end
  end

  @doc """
  Starts the error flow of the flow `execution` ran, if it has one, with what failed.

  The error flow begins at its Error Trigger, with `error` and `execution` in the
  context, see `HeddleNodes.Nodes.ErrorTrigger`. A run of an error flow never starts
  another, so two flows can't keep starting each other.

  Returns `{:ok, execution}` with the run it started, or `:none`.
  """
  def start_error_flow(%Execution{} = execution, error) do
    case Repo.preload(execution, [flow: :error_flow], force: true) do
      %Execution{input: %{"trigger" => "error"}} ->
        :none

      %Execution{flow: %Flow{error_flow: %Flow{} = error_flow} = flow} = execution ->
        start_execution(error_flow, error_input(execution, flow, error))

      _execution ->
        :none
    end
  end

  defp error_input(execution, flow, error) do
    node_id = error["node_id"]
    node = node_id && Graph.get(Graph.new(Versions.for_execution(flow, execution)), node_id)

    %{
      "trigger" => "error",
      "error" => %{
        "message" => error["message"],
        "node_id" => node_id,
        "node_label" => node && node.label,
        "node_type" => node && node.type
      },
      "execution" => %{
        "id" => execution.public_id,
        "flow_id" => flow.id,
        "flow_name" => flow.name,
        "url" => public_url() <> "/flows/#{flow.id}?execution=#{execution.public_id}"
      }
    }
  end

  @doc """
  The input that runs `execution` again as it was first run, from the editor.
  """
  def rerun_input(%Execution{input: input}), do: Map.put(input || %{}, "debug", true)

  @doc """
  The input that runs a flow again from the step of `execution` at `index` of its logs,
  with the context that step got. See `HeddleNodes.Runner.run/3`.

  Returns `{:ok, input}`, or `{:error, reason}` with `:not_found`, or `:incomplete`
  when the run kept only part of that context.
  """
  def replay_input(%Execution{logs: logs}, index) when is_integer(index) do
    case Enum.at(logs || [], index) do
      %{"node_id" => node_id, "data" => %{"input" => input} = data} when is_map(input) ->
        if data["truncated"] do
          {:error, :incomplete}
        else
          {:ok, Map.merge(input, %{"replay_from" => node_id, "debug" => true})}
        end

      %{"node_id" => _node_id} ->
        {:error, :incomplete}

      nil ->
        {:error, :not_found}
    end
  end

  @doc """
  Runs `execution` again for the caller, who must be allowed to run its flow, on the
  version of the flow it ran: with the input it got, or with `from:` the index of one of
  its steps, from that step with the context it got, see `replay_input/2`. Pinned data
  is taken only when the run it repeats took it.

  Returns `{:ok, execution}` with the new run, which keeps the one it repeats as
  `replay_of`, or `{:error, reason}`.
  """
  def replay(%Scope{} = scope, %Execution{} = execution, opts \\ []) do
    execution = Repo.preload(execution, :flow)

    with {:ok, input} <- replay_from(execution, opts[:from]) do
      run(scope, execution.flow, input,
        version: replay_version(execution),
        replay_of: execution.id
      )
    end
  end

  defp replay_from(execution, nil), do: {:ok, execution.input || %{}}

  defp replay_from(execution, index) do
    with {:ok, input} <- replay_input(execution, index) do
      if match?(%{"debug" => true}, execution.input),
        do: {:ok, input},
        else: {:ok, Map.delete(input, "debug")}
    end
  end

  defp replay_version(%Execution{flow_version_id: nil}), do: :published
  defp replay_version(%Execution{flow_version_id: id}), do: {:id, id}

  @doc """
  Builds the input of a run that behaves as if `request` had reached the Webhook node.

  `request` takes `"body"`, and optionally `"method"`, `"headers"` and `"query_params"`.
  """
  def webhook_input(request) do
    defaults = %{"method" => "POST", "headers" => %{}, "query_params" => %{}, "path" => "/test"}

    %{"trigger" => "webhook", "request" => Map.merge(defaults, request)}
  end

  @doc """
  Runs `flow` with `input` and waits for it to finish, up to `:timeout`. It takes the
  version `version_id/2` says.

  Returns `{:ok, execution}` whether the run succeeded, failed or is waiting at a Wait,
  and `{:error, :timeout}` if it takes longer than `timeout`.
  """
  def start_and_await(%Flow{} = flow, input, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @await_timeout)

    with {:ok, version_id} <- version_id(flow, opts),
         {:ok, %Execution{} = execution} <-
           create_execution(%{flow_id: flow.id, flow_version_id: version_id, input: input}) do
      :ok = subscribe_to_execution(execution)

      with {:ok, _job} <- enqueue_execution(execution) do
        await_finish(execution.id, timeout)
      end
    end
  end

  defp await_finish(id, timeout) do
    receive do
      {:execution_updated, %Execution{id: ^id, status: status} = execution}
      when status in ["waiting", "succeeded", "failed"] ->
        {:ok, execution}
    after
      timeout -> {:error, :timeout}
    end
  end

  @doc """
  Saves what a Respond to Webhook node answered, for the call waiting on it.

  The answer goes through the database because the call can be on another node, and
  a Postgres notification only carries 8 KB.
  """
  def put_response(%Execution{id: id}, response) when is_map(response) do
    {1, nil} =
      Repo.update_all(from(e in Execution, where: e.id == ^id), set: [response: response])

    with name when not is_nil(name) <- running_oban() do
      Oban.Notifier.notify(name, @response_channel, %{id: id})
    end

    :ok
  end

  @doc """
  Waits for a run to answer its webhook.

  Returns `{:ok, response}`, or `{:error, reason}` with `:failed`, `:no_response` when
  the run ended without answering, or `:timeout`. The notification only makes this
  quicker: it also reads the row every `:poll` ms, so a lost one costs nothing.

  It runs in a task because the connection's process outlives the request, and the
  notifications must not reach it.
  """
  def await_response(%Execution{id: id}, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @response_timeout)
    poll = Keyword.get(opts, :poll, @response_poll)

    fn ->
      if Oban.whereis(oban_name()), do: Oban.Notifier.listen(oban_name(), @response_channel)
      wait_for_response(id, System.monotonic_time(:millisecond) + timeout, poll)
    end
    |> Task.async()
    |> Task.await(:infinity)
  end

  defp wait_for_response(id, deadline, poll) do
    query = from e in Execution, where: e.id == ^id, select: {e.status, e.response}

    case Repo.one(query) do
      {_status, %{} = response} ->
        {:ok, response}

      {"failed", _response} ->
        {:error, :failed}

      {status, _response} when status in ["waiting", "succeeded"] ->
        {:error, :no_response}

      _still_going ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining <= 0 do
          {:error, :timeout}
        else
          receive do
            {:notification, @response_channel, %{"id" => ^id}} -> :ok
          after
            min(poll, remaining) -> :ok
          end

          wait_for_response(id, deadline, poll)
        end
    end
  end

  # The UI and the worker each run their own Oban, under different names.
  defp running_oban, do: Enum.find([oban_name(), Oban], &Oban.whereis/1)

  def enqueue_execution(%Execution{} = execution, at \\ nil) do
    options =
      [queue: :executions, worker: @flow_execution_worker, max_attempts: 3] ++
        if(at, do: [scheduled_at: at], else: [])

    %{execution_id: execution.id}
    |> Oban.Job.new(options)
    |> then(&Oban.insert(running_oban() || oban_name(), &1))
  end

  @doc """
  The address that resumes `execution` when a Wait waits for a call. A flow reads it
  as `{{resume_url}}`.
  """
  def resume_url(%Execution{resume_token: token}) when is_binary(token) do
    public_url() <> "/api/resume/" <> token
  end

  def resume_url(_execution), do: nil

  defp public_url do
    :heddle_core
    |> Application.get_env(:public_url, "http://localhost:4000")
    |> String.trim_trailing("/")
  end

  @doc """
  Saves a run a Wait paused, and schedules what ends the wait.

  `paused` is what `HeddleNodes.Runner` returned. A wait for a time gets a job at that
  time. A wait for a call is ended by `resume_by_call/3`, or by a job at its time
  limit when it has one. Each pause gets its own id, so a job left from an earlier one
  can't resume a later one.

  Returns `{:ok, execution}`, or `{:error, :unsaveable}` when the run holds a value
  that can't be stored.
  """
  def pause(%Execution{} = execution, %{"wait" => wait} = paused) do
    wait_id = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    paused = Map.put(paused, "wait_id", wait_id)

    changes = [
      status: "waiting",
      paused: paused,
      logs: get_in(paused, ["context", "logs"]) || execution.logs
    ]

    with {:ok, _json} <- encode(paused),
         {:ok, %{execution: execution}} <-
           Ecto.Multi.new()
           |> Ecto.Multi.update(:execution, Ecto.Changeset.change(execution, changes))
           |> schedule_resume(execution, wait_id, wait)
           |> Repo.transaction() do
      {:ok, execution}
    end
  end

  defp encode(paused) do
    case Jason.encode(paused) do
      {:ok, json} -> {:ok, json}
      {:error, _reason} -> {:error, :unsaveable}
    end
  end

  defp schedule_resume(multi, execution, wait_id, %{"resume_at" => at} = wait)
       when is_binary(at) do
    {:ok, at, _offset} = DateTime.from_iso8601(at)
    by = if wait["call"], do: "timeout", else: "time"

    Oban.insert(
      running_oban() || oban_name(),
      multi,
      :resume,
      resume_job(execution, wait_id, by, %{}, scheduled_at: at)
    )
  end

  defp schedule_resume(multi, _execution, _wait_id, _wait), do: multi

  # Unique, so a second call to the same address doesn't resume the run twice.
  defp resume_job(execution, wait_id, by, args, opts \\ []) do
    %{execution_id: execution.id, wait_id: wait_id, by: by}
    |> Map.merge(args)
    |> Oban.Job.new(
      [
        queue: :executions,
        worker: @flow_execution_worker,
        max_attempts: 3,
        unique: [keys: [:execution_id, :wait_id, :by], period: :infinity]
      ] ++ opts
    )
  end

  @doc """
  Resumes the run whose address has `token`, where a Wait waits for a call, with
  `request` as the result of that Wait.

  A run that hasn't reached its Wait yet is given up to `:timeout` ms to get there,
  because a flow often sends the address just before it waits.

  Returns `{:ok, execution}`, or `{:error, reason}` with `:not_found`,
  `:already_resumed`, `:not_waiting` or `:finished`.
  """
  def resume_by_call(token, request, opts \\ []) when is_binary(token) do
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, @call_timeout)

    case Repo.get_by(Execution, resume_token: token) do
      nil -> {:error, :not_found}
      execution -> call(execution, request, deadline, Keyword.get(opts, :poll, @response_poll))
    end
  end

  @doc """
  Resumes the run `execution_id` of a flow of `workspace_id`, which a package's node
  paused with `key`, with `value` as its `result`, for `Bobbin.Host.resume_run/4`. A
  run still running is waited for a moment, as for `resume_by_call/3`.
  """
  def resume_run(workspace_id, execution_id, key, value, opts \\ []) do
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, @call_timeout)
    poll = Keyword.get(opts, :poll, @response_poll)

    query =
      from e in Execution,
        join: f in assoc(e, :flow),
        where: e.id == ^execution_id and f.workspace_id == ^workspace_id

    with {:ok, _uuid} <- Ecto.UUID.cast(execution_id),
         %Execution{} = execution <- Repo.one(query),
         {:ok, _execution} <- call(execution, value, deadline, poll, key) do
      :ok
    else
      :error -> {:error, :not_found}
      nil -> {:error, :not_found}
      {:error, :finished} -> {:error, :not_waiting}
      {:error, :already_resumed} -> {:error, :not_waiting}
      {:error, reason} -> {:error, reason}
    end
  end

  # A wait with a key, a package's, is ended only by a call with that key, and a Wait,
  # with none, only by a call without one.
  defp call(execution, request, deadline, poll, key \\ nil) do
    case execution do
      %Execution{status: "waiting", paused: %{"wait" => %{"call" => true} = wait}}
      when not is_map_key(wait, "key") and not is_nil(key) ->
        {:error, :not_waiting}

      %Execution{status: "waiting", paused: %{"wait" => %{"call" => true, "key" => wait_key}}}
      when wait_key != key ->
        {:error, :not_waiting}

      %Execution{status: "waiting", paused: %{"wait_id" => id, "wait" => %{"call" => true}}} ->
        job = resume_job(execution, id, "call", %{request: request})

        case Oban.insert(running_oban() || oban_name(), job) do
          {:ok, %Oban.Job{conflict?: true}} -> {:error, :already_resumed}
          {:ok, _job} -> {:ok, execution}
          {:error, reason} -> {:error, reason}
        end

      %Execution{status: status} when status in ["queued", "running"] ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(poll)
          call(Repo.reload!(execution), request, deadline, poll, key)
        else
          {:error, :not_waiting}
        end

      %Execution{status: "waiting"} ->
        {:error, :not_waiting}

      %Execution{} ->
        {:error, :finished}
    end
  end

  @doc """
  The runs of the caller's workspace that wait at an Approval, oldest first.
  """
  def list_approvals(%Scope{workspace: %{id: workspace_id}} = scope) do
    if Workspaces.can?(scope, :view, workspace_id) do
      Repo.all(
        from e in Execution,
          join: f in assoc(e, :flow),
          where: f.workspace_id == ^workspace_id,
          where: e.status == "waiting",
          where: fragment("? -> 'wait' \\? 'approval'", e.paused),
          order_by: [asc: e.updated_at],
          preload: [flow: f]
      )
    else
      []
    end
  end

  def list_approvals(%Scope{}), do: []

  @doc """
  Approves or rejects a run that waits at an Approval, for a person who may run its
  flow. `decision` is `"approved"` or `"rejected"`, and `comment` may be blank.

  Returns `{:ok, execution}`, or `{:error, reason}` with `:not_found`, `:forbidden`,
  `:already_resumed` or `:not_waiting`.
  """
  def decide(%Scope{} = scope, execution_id, decision, comment \\ nil)
      when decision in ["approved", "rejected"] do
    with %Execution{} = execution <- get_execution(scope, execution_id) || {:error, :not_found},
         :ok <- Workspaces.authorize(scope, :run, execution.flow.workspace_id) do
      case execution do
        %Execution{status: "waiting", paused: %{"wait_id" => id, "wait" => %{"approval" => _}}} ->
          request = %{
            "decision" => decision,
            "by" => scope.user.email,
            "comment" => blank_to_nil(comment)
          }

          case Oban.insert(
                 running_oban() || oban_name(),
                 resume_job(execution, id, "call", %{request: request})
               ) do
            {:ok, %Oban.Job{conflict?: true}} -> {:error, :already_resumed}
            {:ok, _job} -> {:ok, execution}
            {:error, reason} -> {:error, reason}
          end

        _other ->
          {:error, :not_waiting}
      end
    end
  end

  defp blank_to_nil(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      text -> text
    end
  end

  defp blank_to_nil(_text), do: nil

  @doc """
  Takes a paused run for the job `job_id`, which ends the wait `wait_id`.

  Only one job takes it: the others, like a time limit that came after the call, find
  it gone. The job that took it can take it again on a retry.

  Returns `{:ok, execution}` or `:error`.
  """
  def claim_resume(execution_id, wait_id, job_id) do
    job_id = to_string(job_id)

    query =
      from e in Execution,
        where: e.id == ^execution_id,
        where: fragment("?->>'wait_id' = ?", e.paused, ^wait_id),
        where:
          e.status == "waiting" or
            (e.status == "running" and fragment("?->>'resumed_by' = ?", e.paused, ^job_id)),
        select: e,
        update: [
          set: [
            status: "running",
            paused: fragment("jsonb_set(?, '{resumed_by}', to_jsonb(?::text))", e.paused, ^job_id)
          ]
        ]

    case Repo.update_all(query, []) do
      {1, [execution]} -> {:ok, execution}
      {0, _none} -> :error
    end
  end

  @doc """
  Saves a flow's graph and enqueues a manual execution for it.

  Orchestrates the three steps the editor's "run" button performs — persist the
  graph, create the execution record, enqueue the Oban job — so the LiveView
  doesn't have to nest them.

  Returns `{:ok, %{flow: flow, execution: execution}}` on success.

  On failure returns `{:error, stage, context}`, where `stage` is one of
  `:save`, `:create` or `:enqueue`, and `context` is a map carrying the
  `:reason` plus any partial results already produced (`:flow` once the graph
  is saved, `:execution` once the record is created) so the caller can still
  reflect them in the UI.
  """
  def save_and_run(scope, %Flow{} = flow, data, input \\ %{"trigger" => "manual"}) do
    with :ok <- authorize_run(scope, flow),
         {:ok, saved_flow} <- save_flow(scope, flow, data),
         {:ok, execution} <- create_run(saved_flow, input, user_id(scope)),
         {:ok, _job} <- enqueue_run(saved_flow, execution) do
      broadcast_execution_updated(%{execution | flow: saved_flow})
      {:ok, %{flow: saved_flow, execution: execution}}
    end
  end

  defp authorize_run(scope, flow) do
    case Workspaces.authorize(scope, :run, flow.workspace_id) do
      :ok -> :ok
      {:error, reason} -> {:error, :save, %{reason: reason}}
    end
  end

  defp save_flow(scope, flow, data) do
    case HeddleCore.Flows.update_flow(scope, flow, data) do
      {:ok, saved_flow} -> {:ok, saved_flow}
      {:error, reason} -> {:error, :save, %{reason: reason}}
    end
  end

  # It runs the draft just saved.
  defp create_run(saved_flow, input, author_id) do
    with {:ok, version_id} <- version_id(saved_flow, version: :draft, author_id: author_id),
         {:ok, execution} <-
           create_execution(%{
             flow_id: saved_flow.id,
             flow_version_id: version_id,
             triggered_by_id: author_id,
             input: input
           }) do
      {:ok, execution}
    else
      {:error, reason} -> {:error, :create, %{reason: reason, flow: saved_flow}}
    end
  end

  defp enqueue_run(saved_flow, execution) do
    case enqueue_execution(execution) do
      {:ok, job} ->
        {:ok, job}

      {:error, reason} ->
        {:error, :enqueue, %{reason: reason, flow: saved_flow, execution: execution}}
    end
  end

  defp oban_name do
    Application.get_env(:heddle_core, :oban_name, HeddleCore.Oban)
  end

  def update_execution(%Execution{} = execution, attrs) do
    execution
    |> Execution.changeset(attrs)
    |> Repo.update()
  end

  def change_execution(%Execution{} = execution, attrs \\ %{}) do
    Execution.changeset(execution, attrs)
  end

  def mark_running(%Execution{} = execution, attrs \\ %{}) do
    execution
    |> Execution.changeset(
      attrs
      |> Map.new()
      |> Map.merge(%{
        status: "running",
        started_at: timestamp()
      })
    )
    |> Repo.update()
  end

  @doc """
  Ends `execution` as succeeded with `result`, and keeps what its nodes changed in
  `HeddleCore.PackageStore` with it, in the same transaction.
  """
  def mark_succeeded(%Execution{} = execution, result, attrs \\ %{}) do
    Repo.transaction(fn ->
      PackageStore.commit(execution.id)

      case update_succeeded(execution, result, attrs) do
        {:ok, execution} -> execution
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
    |> tap(&release_after/1)
  end

  defp release_after({:ok, %Execution{} = execution}), do: release_lane(execution)
  defp release_after(_error), do: :ok

  defp update_succeeded(execution, result, attrs) do
    execution
    |> Execution.changeset(
      attrs
      |> Map.new()
      |> Map.merge(%{
        status: "succeeded",
        result: normalize_map(result),
        error: nil,
        finished_at: timestamp()
      })
    )
    |> Ecto.Changeset.put_change(:paused, nil)
    |> Repo.update()
  end

  @doc """
  Ends `execution` as failed with `error`. What its nodes changed in
  `HeddleCore.PackageStore` is dropped.
  """
  def mark_failed(%Execution{} = execution, error, attrs \\ %{}) do
    PackageStore.discard(execution.id)

    execution
    |> Execution.changeset(
      attrs
      |> Map.new()
      |> Map.merge(%{
        status: "failed",
        error: normalize_error(error),
        finished_at: timestamp()
      })
    )
    |> Ecto.Changeset.put_change(:paused, nil)
    |> Repo.update()
    |> tap(&release_after/1)
  end

  def append_log(%Execution{} = execution, log_entry) when is_map(log_entry) do
    update_execution(execution, %{logs: execution.logs ++ [log_entry]})
  end

  def append_log(%Execution{} = execution, log_entry) do
    append_log(execution, %{"message" => to_string(log_entry)})
  end

  # The words alone give only 1,716 ids, so the suffix is always there. Without
  # it, every run past that number fails several inserts before one goes through.
  def generate_public_id do
    [
      random_word(@public_id_first_words),
      random_word(@public_id_middle_words),
      random_word(@public_id_last_words),
      random_suffix()
    ]
    |> Enum.join("-")
  end

  defp insert_with_public_id(attrs, attempts_remaining) do
    attrs = Map.put(attrs, :public_id, generate_public_id())

    case insert_execution(attrs) do
      {:error, changeset} ->
        if public_id_collision?(changeset) && attempts_remaining > 1,
          do: insert_with_public_id(attrs, attempts_remaining - 1),
          else: {:error, changeset}

      result ->
        result
    end
  end

  defp public_id_present?(attrs) do
    public_id = Map.get(attrs, :public_id) || Map.get(attrs, "public_id")
    is_binary(public_id) && public_id != ""
  end

  defp insert_execution(attrs) do
    %Execution{resume_token: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)}
    |> Execution.changeset(attrs)
    |> Repo.insert()
  end

  defp public_id_collision?(%Ecto.Changeset{errors: errors}) do
    Enum.any?(errors, fn
      {:public_id, {_message, opts}} -> opts[:constraint] == :unique
      _error -> false
    end)
  end

  defp random_word(words) do
    Enum.at(words, :rand.uniform(length(words)) - 1)
  end

  defp random_suffix do
    1..4
    |> Enum.map(fn _index ->
      <<Enum.at(@public_id_suffix_alphabet, :rand.uniform(length(@public_id_suffix_alphabet)) - 1)>>
    end)
    |> Enum.join()
  end

  defp timestamp do
    DateTime.utc_now(:second)
  end

  defp execution_topic(execution_id), do: "executions:#{execution_id}"

  defp filter_by_workflow_id(query, opts) do
    case Map.get(opts, :workflow_id) || Map.get(opts, "workflow_id") do
      nil ->
        query

      workflow_id when is_integer(workflow_id) ->
        where(query, [e], e.flow_id == ^workflow_id)

      workflow_id when is_binary(workflow_id) ->
        case Integer.parse(workflow_id) do
          {id, ""} -> where(query, [e], e.flow_id == ^id)
          _ -> query
        end

      _ ->
        query
    end
  end

  defp filter_by_status(query, opts) do
    case Map.get(opts, :status) || Map.get(opts, "status") do
      status when is_binary(status) ->
        if status in Execution.statuses() do
          where(query, [e], e.status == ^status)
        else
          query
        end

      _ ->
        query
    end
  end

  defp filter_by_inserted_after(query, opts) do
    case parse_datetime(Map.get(opts, :inserted_after) || Map.get(opts, "inserted_after")) do
      {:ok, datetime} -> where(query, [e], e.inserted_at >= ^datetime)
      :error -> query
    end
  end

  defp filter_by_inserted_before(query, opts) do
    case parse_datetime(Map.get(opts, :inserted_before) || Map.get(opts, "inserted_before")) do
      {:ok, datetime} -> where(query, [e], e.inserted_at <= ^datetime)
      :error -> query
    end
  end

  defp parse_datetime(nil), do: :error

  defp parse_datetime(%DateTime{} = datetime), do: {:ok, datetime}

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, datetime}
      _ -> :error
    end
  end

  defp parse_datetime(_value), do: :error

  defp normalize_map(%{} = value), do: value
  defp normalize_map(value), do: %{"result" => value}

  defp normalize_error(%{} = error), do: error
  defp normalize_error(error) when is_binary(error), do: %{"message" => error}
  defp normalize_error(error), do: %{"message" => inspect(error)}
end
