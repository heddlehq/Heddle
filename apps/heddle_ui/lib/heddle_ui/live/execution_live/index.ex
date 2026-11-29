defmodule HeddleUI.ExecutionLive.Index do
  @moduledoc """
  The runs of the workspace: a list to filter by status, flow, what started them, who
  did and when, and for the run picked, what it got, what it ended with and each of
  its steps, with a way to run it again, whole or from one step.

  The filters live in the address, so a filtered list can be shared. The list follows
  the runs as they start and end, see `HeddleCore.Executions.subscribe_to_workspace/1`.
  """
  use HeddleUI, :live_view

  alias Heddle.Graph
  alias HeddleCore.Executions
  alias HeddleCore.Executions.Execution
  alias HeddleCore.Flows
  alias HeddleCore.Workspaces
  alias HeddleUI.Components.Dashboard
  alias HeddleUI.Components.ExecutionStatus
  alias HeddleUI.Components.ResultFile
  alias HeddleUI.Components.RunTrigger
  alias HeddleUI.Components.UsageLabel

  import HeddleUI.Components.ExecutionStatus, only: [status_badge: 1, status_dot: 1]

  on_mount {HeddleUI.UserAuth, {:require_workspace, :view}}

  @filter_keys ~w(q status flow trigger by period)
  @page 50
  @tick to_timeout(second: 30)
  # Runs that start and end close together refresh the list once.
  @refresh_after 400

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope
    workspace = scope.workspace

    if connected?(socket) do
      Executions.subscribe_to_workspace(workspace.id)
      Process.send_after(self(), :tick, @tick)
    end

    {:ok,
     assign(socket,
       page_title: gettext("Executions"),
       now: DateTime.utc_now(),
       limit: @page,
       refresh: nil,
       open_step: nil,
       can_run: Workspaces.can?(scope, :run, workspace.id),
       flow_options: flow_options(scope),
       member_options: member_options(scope, workspace)
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    filters = Map.take(params, @filter_keys) |> Map.reject(fn {_key, value} -> value == "" end)

    socket =
      socket
      |> assign(filters: filters)
      |> load_list()
      |> apply_action(socket.assigns.live_action, params)

    {:noreply, socket}
  end

  defp apply_action(socket, :show, %{"public_id" => public_id}) do
    execution =
      Executions.get_execution_by_public_id(socket.assigns.current_scope, public_id) ||
        raise Ecto.NoResultsError, queryable: Execution

    open_step =
      case socket.assigns[:selected_execution] do
        %{id: id} when id == execution.id -> socket.assigns.open_step
        _other -> default_step(execution)
      end

    assign(socket,
      page_title: execution.public_id,
      selected_execution: execution,
      open_step: open_step
    )
  end

  defp apply_action(socket, :index, _params) do
    assign(socket, page_title: gettext("Executions"), selected_execution: nil, open_step: nil)
  end

  defp load_list(socket) do
    %{current_scope: scope, filters: filters, limit: limit} = socket.assigns
    {executions, more?} = Executions.search(scope, filters, limit)
    assign(socket, executions: executions, more?: more?)
  end

  # A failed run opens at the step that failed.
  defp default_step(%Execution{status: "failed", logs: logs}) when is_list(logs) do
    Enum.find_index(logs, &match?(%{"status" => "error"}, &1))
  end

  defp default_step(_execution), do: nil

  @impl true
  def handle_event("filter", params, socket) do
    filters =
      params
      |> Map.take(@filter_keys)
      |> Map.reject(fn {_key, value} -> value in [nil, ""] end)

    {:noreply,
     socket
     |> assign(limit: @page)
     |> push_patch(to: run_path(socket.assigns.selected_execution, filters))}
  end

  def handle_event("clear_filters", _params, socket) do
    {:noreply,
     socket
     |> assign(limit: @page)
     |> push_patch(to: run_path(socket.assigns.selected_execution, %{}))}
  end

  def handle_event("load_more", _params, socket) do
    {:noreply, socket |> assign(limit: socket.assigns.limit + @page) |> load_list()}
  end

  def handle_event("toggle_step", %{"index" => index}, socket) do
    index = parse_index(index)
    open = if socket.assigns.open_step == index, do: nil, else: index
    {:noreply, assign(socket, open_step: open)}
  end

  # A step that isn't one: nothing runs, rather than the whole run.
  def handle_event("replay", %{"index" => index} = params, socket)
      when not is_integer(index) and index != nil do
    case parse_index(index) do
      nil -> {:noreply, socket}
      from -> replay(socket, Map.put(params, "index", from))
    end
  end

  def handle_event("replay", params, socket), do: replay(socket, params)

  defp replay(socket, params) do
    %{current_scope: scope, selected_execution: execution} = socket.assigns
    from = params["index"]

    case Executions.replay(scope, execution, from: from) do
      {:ok, run} ->
        {:noreply,
         socket
         |> put_flash(:info, gettext("Running again as %{id}.", id: run.public_id))
         # The new run is queued: a filter by status would hide it.
         |> push_patch(to: run_path(run, Map.delete(socket.assigns.filters, "status")))}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, replay_error(reason))}
    end
  end

  @impl true
  def handle_info({:workspace_execution_updated, execution}, socket) do
    socket =
      if socket.assigns.refresh,
        do: socket,
        else: assign(socket, refresh: Process.send_after(self(), :refresh, @refresh_after))

    socket =
      case socket.assigns.selected_execution do
        %{id: id} when id == execution.id ->
          fresh =
            Executions.get_execution_by_public_id(
              socket.assigns.current_scope,
              execution.public_id
            )

          if fresh, do: assign(socket, selected_execution: fresh), else: socket

        _other ->
          socket
      end

    {:noreply, socket}
  end

  def handle_info(:refresh, socket) do
    {:noreply, socket |> assign(refresh: nil, now: DateTime.utc_now()) |> load_list()}
  end

  def handle_info(:tick, socket) do
    Process.send_after(self(), :tick, @tick)
    {:noreply, assign(socket, now: DateTime.utc_now())}
  end

  defp parse_index(text) when is_binary(text) do
    case Integer.parse(text) do
      {index, ""} when index >= 0 -> index
      _other -> nil
    end
  end

  defp parse_index(_text), do: nil

  defp replay_error(:forbidden), do: gettext("Your role in this workspace can't run flows.")

  defp replay_error(:not_published),
    do: gettext("This flow has no published version to run.")

  defp replay_error(:incomplete),
    do: gettext("Only part of what this step got was kept, so it can't run again from here.")

  defp replay_error(_reason), do: gettext("The run couldn't start again.")

  defp run_path(nil, filters), do: ~p"/executions?#{filters}"
  defp run_path(%{public_id: id}, filters), do: ~p"/executions/#{id}?#{filters}"

  defp flow_options(scope) do
    scope
    |> Flows.list_flows()
    |> Enum.sort_by(&String.downcase(&1.name || ""))
    |> Enum.map(&{&1.name, &1.id})
  end

  defp member_options(scope, workspace) do
    for member <- Workspaces.list_members(scope, workspace),
        do: {person(member.user), member.user.id}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="flex h-full min-h-0 flex-1 flex-col overflow-hidden bg-gray-50 dark:bg-slate-950">
      <header class="shrink-0 border-b border-gray-200 bg-white px-6 pb-4 pt-5 dark:border-slate-800 dark:bg-slate-900 md:px-8">
        <div class="flex flex-col gap-4 md:flex-row md:items-end md:justify-between">
          <div>
            <h1 class="text-2xl font-bold text-gray-900 dark:text-white">
              {gettext("Executions")}
            </h1>
            <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
              {gettext(
                "Every run of the flows in this workspace: who or what started it, when, and how it went."
              )}
            </p>
          </div>
          <.link
            navigate={~p"/flows"}
            class="inline-flex h-9 items-center justify-center gap-2 rounded-lg border border-gray-200 bg-white px-3.5 text-sm font-semibold text-gray-700 shadow-sm transition hover:bg-gray-50 dark:border-slate-700 dark:bg-slate-900 dark:text-gray-200 dark:hover:bg-slate-800"
          >
            <.icon name="hero-squares-2x2" class="size-4" />
            {gettext("Flows")}
          </.link>
        </div>

        <.filters
          filters={@filters}
          flow_options={@flow_options}
          member_options={@member_options}
        />
      </header>

      <div class="grid min-h-0 flex-1 grid-cols-1 overflow-hidden lg:grid-cols-[minmax(22rem,26rem)_1fr]">
        <section class="flex min-h-0 flex-col overflow-hidden border-b border-gray-200 bg-white dark:border-slate-800 dark:bg-slate-900 lg:border-b-0 lg:border-r">
          <div class="flex shrink-0 items-center justify-between border-b border-gray-200 px-4 py-2.5 dark:border-slate-800">
            <h2 class="text-xs font-semibold uppercase tracking-wide text-gray-500 dark:text-gray-400">
              {if @filters == %{}, do: gettext("Latest runs"), else: gettext("Matching runs")}
            </h2>
            <span id="executions-count" class="text-xs tabular-nums text-gray-500 dark:text-gray-400">
              {if @more?, do: "#{length(@executions)}+", else: length(@executions)}
            </span>
          </div>

          <div id="executions-list" class="min-h-0 flex-1 overflow-y-auto">
            <%= cond do %>
              <% @executions == [] and @filters != %{} -> %>
                <div id="executions-no-match" class="p-8 text-center">
                  <.icon name="hero-funnel" class="mx-auto size-6 text-gray-300 dark:text-slate-600" />
                  <p class="mt-2 text-sm text-gray-500 dark:text-gray-400">
                    {gettext("No run matches these filters.")}
                  </p>
                  <button
                    type="button"
                    phx-click="clear_filters"
                    class="mt-3 text-sm font-semibold text-primary hover:underline"
                  >
                    {gettext("Clear filters")}
                  </button>
                </div>
              <% @executions == [] -> %>
                <div
                  id="executions-empty"
                  class="p-8 text-center text-sm text-gray-500 dark:text-gray-400"
                >
                  {gettext("No executions recorded yet.")}
                </div>
              <% true -> %>
                <ul role="list" class="divide-y divide-gray-100 dark:divide-slate-800">
                  <li :for={execution <- @executions}>
                    <.row
                      execution={execution}
                      selected={@selected_execution && @selected_execution.id == execution.id}
                      filters={@filters}
                      now={@now}
                    />
                  </li>
                </ul>
                <div :if={@more?} class="p-3">
                  <button
                    id="executions-load-more"
                    type="button"
                    phx-click="load_more"
                    class="w-full rounded-lg border border-gray-200 py-2 text-xs font-semibold text-gray-600 transition hover:bg-gray-50 dark:border-slate-700 dark:text-gray-300 dark:hover:bg-slate-800"
                  >
                    {gettext("Show older runs")}
                  </button>
                </div>
            <% end %>
          </div>
        </section>

        <section id="execution-detail" class="min-h-0 flex-1 overflow-y-auto p-6 md:p-8">
          <%= if @selected_execution do %>
            <.detail
              execution={@selected_execution}
              open_step={@open_step}
              can_run={@can_run}
              now={@now}
            />
          <% else %>
            <div class="flex h-full min-h-[20rem] flex-col items-center justify-center rounded-2xl border border-dashed border-gray-300 p-8 text-center dark:border-slate-800">
              <.icon name="hero-queue-list" class="size-8 text-gray-300 dark:text-slate-600" />
              <p class="mt-3 text-sm text-gray-500 dark:text-gray-400">
                {gettext("Pick a run to see what it got, each of its steps and how it ended.")}
              </p>
            </div>
          <% end %>
        </section>
      </div>
    </div>
    """
  end

  # ── Filters ─────────────────────────────────────────────────────────────────

  attr :filters, :map, required: true
  attr :flow_options, :list, required: true
  attr :member_options, :list, required: true

  defp filters(assigns) do
    assigns =
      assign(assigns,
        statuses: [
          {"", gettext("All")} | Enum.map(Execution.statuses(), &{&1, ExecutionStatus.label(&1)})
        ],
        trigger_options: Enum.map(Executions.triggers(), &{RunTrigger.label(&1), &1}),
        period_options: Enum.map(Executions.periods(), &{period_label(&1), &1})
      )

    ~H"""
    <form
      id="execution-filters"
      phx-change="filter"
      phx-submit="filter"
      class="mt-4 flex flex-col gap-3"
    >
      <div class="flex flex-col gap-3 xl:flex-row xl:items-center">
        <label class="relative min-w-0 flex-1 xl:max-w-sm">
          <span class="sr-only">{gettext("Search")}</span>
          <.icon
            name="hero-magnifying-glass"
            class="pointer-events-none absolute left-3 top-1/2 size-4 -translate-y-1/2 text-gray-400 dark:text-slate-500"
          />
          <input
            id="execution-filter-q"
            type="search"
            name="q"
            value={@filters["q"]}
            placeholder={gettext("Search by run id or flow")}
            autocomplete="off"
            phx-debounce="300"
            class="h-9 w-full rounded-lg border border-gray-200 bg-white pl-9 pr-3 text-sm text-gray-900 shadow-sm outline-none transition placeholder:text-gray-400 focus:border-primary focus:ring-2 focus:ring-primary/20 dark:border-slate-700 dark:bg-slate-900 dark:text-slate-100 dark:placeholder:text-slate-500"
          />
        </label>

        <fieldset
          id="execution-filter-status"
          class="inline-flex shrink-0 overflow-x-auto rounded-lg border border-gray-200 bg-gray-50 p-0.5 dark:border-slate-700 dark:bg-slate-950"
        >
          <legend class="sr-only">{gettext("Status")}</legend>
          <label
            :for={{value, label} <- @statuses}
            class={[
              "relative inline-flex h-8 cursor-pointer items-center gap-1.5 whitespace-nowrap rounded-md px-2.5 text-xs font-semibold transition",
              if((@filters["status"] || "") == value,
                do: "bg-white text-gray-900 shadow-sm dark:bg-slate-800 dark:text-white",
                else: "text-gray-500 hover:text-gray-900 dark:text-gray-400 dark:hover:text-white"
              )
            ]}
          >
            <input
              type="radio"
              name="status"
              value={value}
              checked={(@filters["status"] || "") == value}
              class="sr-only"
            />
            <.status_dot :if={value != ""} status={value} />
            {label}
          </label>
        </fieldset>
      </div>

      <div class="flex flex-wrap items-center gap-2">
        <.filter_select
          id="execution-filter-flow"
          name="flow"
          icon="hero-squares-2x2-micro"
          prompt={gettext("All flows")}
          options={@flow_options}
          value={@filters["flow"]}
        />
        <.filter_select
          id="execution-filter-trigger"
          name="trigger"
          icon="hero-bolt-micro"
          prompt={gettext("Any trigger")}
          options={@trigger_options}
          value={@filters["trigger"]}
        />
        <.filter_select
          id="execution-filter-by"
          name="by"
          icon="hero-user-micro"
          prompt={gettext("Anyone")}
          options={@member_options}
          value={@filters["by"]}
        />
        <.filter_select
          id="execution-filter-period"
          name="period"
          icon="hero-calendar-micro"
          prompt={gettext("Any time")}
          options={@period_options}
          value={@filters["period"]}
        />
        <button
          :if={@filters != %{}}
          id="execution-filters-clear"
          type="button"
          phx-click="clear_filters"
          class="inline-flex h-8 items-center gap-1 rounded-lg px-2.5 text-xs font-semibold text-gray-500 transition hover:bg-gray-100 hover:text-gray-900 dark:text-gray-400 dark:hover:bg-slate-800 dark:hover:text-white"
        >
          <.icon name="hero-x-mark-micro" class="size-3.5" />
          {gettext("Clear filters")}
        </button>
      </div>
    </form>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :icon, :string, required: true
  attr :prompt, :string, required: true
  attr :options, :list, required: true
  attr :value, :any, default: nil

  defp filter_select(assigns) do
    ~H"""
    <label class="relative inline-flex">
      <span class="sr-only">{@prompt}</span>
      <.icon
        name={@icon}
        class={[
          "pointer-events-none absolute left-2.5 top-1/2 size-3.5 -translate-y-1/2",
          if(@value, do: "text-primary", else: "text-gray-400 dark:text-slate-500")
        ]}
      />
      <select
        id={@id}
        name={@name}
        class={[
          "h-8 max-w-[14rem] appearance-none truncate rounded-lg border bg-white pl-8 pr-7 text-xs font-medium shadow-sm outline-none transition focus:border-primary focus:ring-2 focus:ring-primary/20 dark:bg-slate-900",
          if(@value,
            do: "border-primary/40 text-gray-900 dark:text-white",
            else: "border-gray-200 text-gray-600 dark:border-slate-700 dark:text-gray-300"
          )
        ]}
      >
        <option value="">{@prompt}</option>
        {Phoenix.HTML.Form.options_for_select(@options, @value)}
      </select>
      <.icon
        name="hero-chevron-down-micro"
        class="pointer-events-none absolute right-2 top-1/2 size-3.5 -translate-y-1/2 text-gray-400"
      />
    </label>
    """
  end

  defp period_label("1h"), do: gettext("Last hour")
  defp period_label("24h"), do: gettext("Last 24 hours")
  defp period_label("7d"), do: gettext("Last 7 days")
  defp period_label("30d"), do: gettext("Last 30 days")

  # ── List ────────────────────────────────────────────────────────────────────

  attr :execution, :map, required: true
  attr :selected, :boolean, default: false
  attr :filters, :map, required: true
  attr :now, :any, required: true

  defp row(assigns) do
    ~H"""
    <.link
      id={"execution-row-#{@execution.public_id}"}
      patch={run_path(@execution, @filters)}
      aria-current={@selected && "page"}
      class={[
        "group flex gap-3 border-l-2 py-3 pl-3.5 pr-4 transition",
        if(@selected,
          do: "border-primary bg-primary/5",
          else: "border-transparent hover:bg-gray-50 dark:hover:bg-slate-800/60"
        )
      ]}
    >
      <.status_dot status={@execution.status} class="mt-1.5" />
      <div class="min-w-0 flex-1">
        <div class="flex items-baseline justify-between gap-3">
          <p class="truncate text-sm font-medium text-gray-900 dark:text-white">
            {flow_name(@execution)}
          </p>
          <time
            datetime={DateTime.to_iso8601(@execution.inserted_at)}
            title={format_datetime(@execution.inserted_at)}
            class="shrink-0 text-xs text-gray-500 dark:text-gray-400"
          >
            {Dashboard.ago(@execution.inserted_at, @now)}
          </time>
        </div>
        <p class="mt-0.5 truncate font-mono text-[11px] text-gray-500 dark:text-gray-400">
          {@execution.public_id}
        </p>
        <div class="mt-1.5 flex flex-wrap items-center gap-x-2 gap-y-1 text-[11px] text-gray-500 dark:text-gray-400">
          <RunTrigger.chip trigger={Executions.trigger(@execution)} />
          <span :if={@execution.triggered_by} class="inline-flex items-center gap-1">
            <.avatar user={@execution.triggered_by} />
            <span class="max-w-[8rem] truncate">{person(@execution.triggered_by)}</span>
          </span>
          <span
            :if={@execution.replay_of_id}
            class="inline-flex items-center gap-0.5"
            title={gettext("Run again")}
          >
            <.icon name="hero-arrow-uturn-left-micro" class="size-3" />
            {gettext("Replay")}
          </span>
          <span class="ml-auto tabular-nums">{run_duration(@execution, @now)}</span>
        </div>
      </div>
    </.link>
    """
  end

  attr :user, :map, required: true
  attr :class, :any, default: "size-4 text-[9px]"

  defp avatar(assigns) do
    ~H"""
    <span
      aria-hidden="true"
      class={[
        "inline-flex shrink-0 items-center justify-center rounded-full bg-primary/15 font-bold uppercase text-primary",
        @class
      ]}
    >
      {String.first(person(@user))}
    </span>
    """
  end

  # ── Detail ──────────────────────────────────────────────────────────────────

  attr :execution, :map, required: true
  attr :open_step, :any, required: true
  attr :can_run, :boolean, required: true
  attr :now, :any, required: true

  defp detail(assigns) do
    assigns =
      assign(assigns,
        trigger: Executions.trigger(assigns.execution),
        usage: HeddleNodes.Usage.total(assigns.execution.logs),
        steps: build_steps(assigns.execution.logs)
      )

    ~H"""
    <div class="mx-auto max-w-6xl space-y-6">
      <div class="flex flex-col gap-4 md:flex-row md:items-start md:justify-between">
        <div class="min-w-0">
          <div class="flex flex-wrap items-center gap-3">
            <h2 class="truncate text-xl font-bold text-gray-900 dark:text-white">
              <%= if @execution.flow do %>
                <.link navigate={~p"/flows/#{@execution.flow.id}"} class="hover:text-primary">
                  {@execution.flow.name}
                </.link>
              <% else %>
                <span class="italic">{gettext("Deleted flow")}</span>
              <% end %>
            </h2>
            <.status_badge status={@execution.status} />
          </div>
          <p class="mt-1 flex items-center gap-1.5 font-mono text-sm text-gray-500 dark:text-gray-400">
            <span id="execution-public-id" class="select-all">{@execution.public_id}</span>
          </p>
        </div>

        <div class="flex shrink-0 flex-wrap gap-2">
          <button
            :if={@can_run and @execution.flow}
            id="replay-execution"
            type="button"
            phx-click="replay"
            data-confirm={
              gettext("Run this flow again with the same input, on the version this run took?")
            }
            class="inline-flex h-9 items-center gap-1.5 rounded-lg bg-primary px-3.5 text-sm font-semibold text-primary-content shadow-sm transition hover:opacity-90"
          >
            <.icon name="hero-arrow-path" class="size-4" />
            {gettext("Run again")}
          </button>
          <.link
            :if={@execution.flow}
            id="inspect-execution"
            navigate={~p"/flows/#{@execution.flow.id}?execution=#{@execution.public_id}"}
            class="inline-flex h-9 items-center gap-1.5 rounded-lg border border-gray-200 bg-white px-3.5 text-sm font-semibold text-gray-700 shadow-sm transition hover:bg-gray-50 dark:border-slate-700 dark:bg-slate-900 dark:text-gray-200 dark:hover:bg-slate-800"
          >
            <.icon name="hero-magnifying-glass" class="size-4" />
            {gettext("Inspect in the editor")}
          </.link>
        </div>
      </div>

      <dl
        id="execution-facts"
        class="grid grid-cols-2 gap-px overflow-hidden rounded-xl border border-gray-200 bg-gray-200 sm:grid-cols-3 dark:border-slate-800 dark:bg-slate-800"
      >
        <.fact label={gettext("Trigger")} id="execution-trigger">
          <RunTrigger.chip trigger={@trigger} />
        </.fact>
        <.fact label={gettext("Run by")} id="execution-run-by">
          <%= if @execution.triggered_by do %>
            <span class="inline-flex min-w-0 items-center gap-1.5">
              <.avatar user={@execution.triggered_by} class="size-5 text-[10px]" />
              <span class="truncate">{person(@execution.triggered_by)}</span>
            </span>
          <% else %>
            <span class="text-gray-500 dark:text-gray-400">{RunTrigger.label(@trigger)}</span>
          <% end %>
        </.fact>
        <.fact label={gettext("Started")} id="execution-started">
          <.local_time id="execution-started-at" at={@execution.started_at} />
          <span class="block text-[11px] font-normal text-gray-500 dark:text-gray-400">
            {gettext("queued %{ago}", ago: Dashboard.ago(@execution.inserted_at, @now))}
          </span>
        </.fact>
        <.fact label={gettext("Finished")} id="execution-finished">
          <.local_time id="execution-finished-at" at={@execution.finished_at} />
        </.fact>
        <.fact label={gettext("Duration")} id="execution-duration">
          <span class="tabular-nums">{run_duration(@execution, @now)}</span>
          <span class="block text-[11px] font-normal text-gray-500 dark:text-gray-400">
            {ngettext("1 step", "%{count} steps", length(@steps))}
          </span>
        </.fact>
        <.fact label={gettext("Version")} id="execution-version">
          <%= if @execution.flow_version do %>
            {version_label(@execution.flow_version)}
          <% else %>
            <span class="text-gray-500 dark:text-gray-400">—</span>
          <% end %>
        </.fact>
      </dl>

      <div
        :if={@execution.replay_of || @usage}
        class="flex flex-wrap gap-x-6 gap-y-2 text-xs text-gray-500 dark:text-gray-400"
      >
        <p :if={@execution.replay_of} id="execution-replay-of" class="inline-flex items-center gap-1">
          <.icon name="hero-arrow-uturn-left-micro" class="size-3.5" />
          {gettext("Runs again")}
          <.link
            patch={~p"/executions/#{@execution.replay_of.public_id}"}
            class="font-mono font-medium text-primary hover:underline"
          >
            {@execution.replay_of.public_id}
          </.link>
        </p>
        <p :if={@usage} id="execution-usage" class="inline-flex items-center gap-1">
          <.icon name="hero-sparkles-micro" class="size-3.5" />
          <span title={UsageLabel.detail(@usage)}>{UsageLabel.detail(@usage)}</span>
        </p>
      </div>

      <.run_error :if={@execution.error} execution={@execution} />

      <.waiting execution={@execution} />

      <.steps
        steps={@steps}
        execution={@execution}
        open_step={@open_step}
        can_run={@can_run and !!@execution.flow}
      />

      <div class="grid grid-cols-1 gap-6 xl:grid-cols-2">
        <.panel id="execution-input-panel" title={gettext("Input")} icon="hero-arrow-down-tray">
          <.json_view
            id={"execution-input-#{@execution.public_id}"}
            value={@execution.input || %{}}
            empty={gettext("This run got no input.")}
          />
        </.panel>

        <.panel id="execution-result-panel" title={gettext("Result")} icon="hero-arrow-up-tray">
          <div
            :if={ResultFile.find(@execution.result)}
            class="border-b border-gray-200 p-4 dark:border-slate-800"
          >
            <ResultFile.result_file id="execution-file" value={@execution.result} />
          </div>
          <.json_view
            id={"execution-result-#{@execution.public_id}-#{@execution.status}"}
            value={ResultFile.shorten(@execution.result || %{})}
            empty={
              if(@execution.status in ~w(queued running waiting),
                do: gettext("The run hasn't ended yet."),
                else: gettext("This run ended with nothing in its context.")
              )
            }
          />
        </.panel>
      </div>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :id, :string, required: true
  slot :inner_block, required: true

  defp fact(assigns) do
    ~H"""
    <div id={@id} class="min-w-0 bg-white px-4 py-3 dark:bg-slate-900">
      <dt class="text-[11px] font-semibold uppercase tracking-wide text-gray-500 dark:text-gray-400">
        {@label}
      </dt>
      <dd class="mt-1 truncate text-sm font-medium text-gray-900 dark:text-white">
        {render_slot(@inner_block)}
      </dd>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :at, :any, required: true

  attr :style, :string,
    default: "datetime",
    doc: ~s("datetime", or "time" for the time alone, to the millisecond)

  defp local_time(%{at: nil} = assigns), do: ~H"<span>—</span>"

  defp local_time(assigns) do
    ~H"""
    <time
      id={@id}
      phx-hook="LocalTime"
      data-style={@style}
      datetime={DateTime.to_iso8601(@at)}
      title={format_datetime(@at)}
    >
      {if @style == "time", do: format_time(@at), else: format_datetime(@at)}
    </time>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :icon, :string, required: true
  slot :actions
  slot :inner_block, required: true

  defp panel(assigns) do
    ~H"""
    <section
      id={@id}
      class="flex min-w-0 flex-col overflow-hidden rounded-xl border border-gray-200 bg-white shadow-sm dark:border-slate-800 dark:bg-slate-900"
    >
      <header class="flex items-center justify-between gap-3 border-b border-gray-200 px-4 py-2.5 dark:border-slate-800">
        <h3 class="inline-flex items-center gap-1.5 text-sm font-semibold text-gray-900 dark:text-white">
          <.icon name={@icon} class="size-4 text-gray-400" />
          {@title}
        </h3>
        {render_slot(@actions)}
      </header>
      <div class="flex max-h-[28rem] min-h-0 flex-col">
        {render_slot(@inner_block)}
      </div>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :value, :any, required: true
  attr :empty, :string, required: true

  # The value drawn with colors, folded past two levels, with a filter and a copy
  # button, by the `json-tree` element (`assets/js/json-tree.js`).
  defp json_view(assigns) do
    ~H"""
    <%= if @value in [%{}, [], nil] do %>
      <p class="px-4 py-6 text-sm text-gray-500 dark:text-gray-400">{@empty}</p>
    <% else %>
      <json-tree
        id={@id}
        phx-update="ignore"
        class="block min-h-0 flex-1 overflow-auto"
        data-value={Jason.encode!(@value)}
        data-labels={
          Jason.encode!(%{
            search: gettext("Filter keys and values"),
            copy: gettext("Copy JSON"),
            copied: gettext("Copied"),
            copy_path: gettext("Copy as {{placeholder}}"),
            expand: gettext("Expand all"),
            collapse: gettext("Collapse all"),
            no_match: gettext("Nothing matches."),
            items: gettext("items"),
            keys: gettext("keys")
          })
        }
      >
      </json-tree>
    <% end %>
    """
  end

  attr :execution, :map, required: true

  defp run_error(assigns) do
    error = assigns.execution.error
    message = if is_map(error), do: error["message"], else: nil
    details = if is_map(error), do: Map.drop(error, ["message", "node_id"]), else: error

    assigns =
      assign(assigns,
        message: message || inspect(error),
        details: details,
        node: is_map(error) && error["node_id"] && node_label(assigns.execution, error["node_id"])
      )

    ~H"""
    <section
      id="execution-error"
      class="overflow-hidden rounded-xl border border-red-200 bg-red-50 dark:border-red-900/60 dark:bg-red-950/40"
    >
      <div class="flex gap-3 p-4">
        <.icon
          name="hero-exclamation-circle"
          class="mt-0.5 size-5 shrink-0 text-red-600 dark:text-red-400"
        />
        <div class="min-w-0 flex-1">
          <h3 class="text-sm font-semibold text-red-900 dark:text-red-200">
            <%= if @node do %>
              {gettext("Failed at %{node}", node: @node)}
            <% else %>
              {gettext("The run failed")}
            <% end %>
          </h3>
          <pre class="mt-1.5 overflow-x-auto whitespace-pre-wrap break-words font-mono text-xs text-red-800 dark:text-red-300">{@message}</pre>
        </div>
      </div>
      <div
        :if={@details not in [nil, %{}]}
        class="border-t border-red-200 bg-white dark:border-red-900/60 dark:bg-slate-900"
      >
        <.json_view id={"execution-error-#{@execution.public_id}"} value={@details} empty="" />
      </div>
    </section>
    """
  end

  # ── Steps ───────────────────────────────────────────────────────────────────

  attr :steps, :list, required: true
  attr :execution, :map, required: true
  attr :open_step, :any, required: true
  attr :can_run, :boolean, required: true

  defp steps(assigns) do
    ~H"""
    <section
      id="execution-steps"
      class="overflow-hidden rounded-xl border border-gray-200 bg-white shadow-sm dark:border-slate-800 dark:bg-slate-900"
    >
      <header class="flex items-center justify-between gap-3 border-b border-gray-200 px-4 py-2.5 dark:border-slate-800">
        <h3 class="inline-flex items-center gap-1.5 text-sm font-semibold text-gray-900 dark:text-white">
          <.icon name="hero-list-bullet" class="size-4 text-gray-400" />
          {gettext("Steps")}
        </h3>
        <span :if={@steps != []} class="text-xs text-gray-500 dark:text-gray-400">
          {gettext("Click a step to see what it got and what it changed.")}
        </span>
      </header>

      <%= if @steps == [] do %>
        <p id="execution-steps-empty" class="px-4 py-6 text-sm text-gray-500 dark:text-gray-400">
          <%= if @execution.status in ~w(queued running) do %>
            {gettext("The steps show here as the run goes.")}
          <% else %>
            {gettext("This run kept no steps.")}
          <% end %>
        </p>
      <% else %>
        <ol role="list" class="divide-y divide-gray-100 dark:divide-slate-800">
          <li :for={step <- @steps} id={"execution-step-#{step.index}"}>
            <button
              type="button"
              phx-click="toggle_step"
              phx-value-index={step.index}
              aria-expanded={to_string(@open_step == step.index)}
              class={[
                "grid w-full grid-cols-[1.5rem_minmax(0,1fr)_minmax(6rem,14rem)_4.5rem] items-center gap-3 px-4 py-2.5 text-left transition",
                if(@open_step == step.index,
                  do: "bg-gray-50 dark:bg-slate-800/60",
                  else: "hover:bg-gray-50 dark:hover:bg-slate-800/40"
                )
              ]}
            >
              <span class={[
                "inline-flex size-5 items-center justify-center rounded-full",
                step_tone(step.status)
              ]}>
                <.icon name={step_icon(step.status)} class="size-3" />
              </span>
              <span class="min-w-0">
                <span class="block truncate text-sm font-medium text-gray-900 dark:text-white">
                  {step.label}
                </span>
                <span class="mt-0.5 flex flex-wrap items-center gap-x-2 text-[11px] text-gray-500 dark:text-gray-400">
                  <span :if={step.label != step.type}>{step.type}</span>
                  <span :if={step.output not in [nil, "", "default"]} class="font-mono">
                    → {step.output}
                  </span>
                  <span :if={step.attempts} class="text-amber-700 dark:text-amber-300">
                    {gettext("%{count} tries", count: step.attempts)}
                  </span>
                  <span :if={step.pinned} class="text-primary">{gettext("pinned")}</span>
                </span>
              </span>
              <span
                class="relative h-1.5 rounded-full bg-gray-100 dark:bg-slate-800"
                aria-hidden="true"
              >
                <span
                  :if={step.bar}
                  class={["absolute inset-y-0 rounded-full", bar_tone(step.status)]}
                  style={"left: #{elem(step.bar, 0)}%; width: #{elem(step.bar, 1)}%"}
                />
              </span>
              <span class="text-right text-xs tabular-nums text-gray-500 dark:text-gray-400">
                {step_duration(step.duration_ms)}
              </span>
            </button>

            <div
              :if={@open_step == step.index}
              id={"execution-step-#{step.index}-detail"}
              class="border-t border-gray-100 bg-gray-50/60 px-4 pb-4 pt-3 dark:border-slate-800 dark:bg-slate-950/40"
            >
              <p
                :if={step.error}
                class="mb-3 rounded-lg border border-red-200 bg-red-50 px-3 py-2 font-mono text-xs text-red-800 dark:border-red-900/60 dark:bg-red-950/40 dark:text-red-300"
              >
                {step.error}
              </p>
              <div class="mb-3 flex flex-wrap items-center justify-between gap-2 text-[11px] text-gray-500 dark:text-gray-400">
                <span>
                  <span class="font-mono">{step.node_id}</span>
                  <span :if={step.started}>
                    · {gettext("began")}
                    <.local_time
                      id={"execution-step-#{step.index}-began"}
                      at={step.started}
                      style="time"
                    />
                  </span>
                </span>
                <button
                  :if={@can_run and step.replayable}
                  id={"replay-step-#{step.index}"}
                  type="button"
                  phx-click="replay"
                  phx-value-index={step.index}
                  data-confirm={
                    gettext("Run the flow again from this step, with the context it got?")
                  }
                  class="inline-flex h-7 items-center gap-1 rounded-md border border-gray-200 bg-white px-2.5 text-xs font-semibold text-gray-700 shadow-sm transition hover:border-primary hover:text-primary dark:border-slate-700 dark:bg-slate-900 dark:text-gray-200"
                >
                  <.icon name="hero-play-micro" class="size-3.5" />
                  {gettext("Run again from here")}
                </button>
              </div>
              <%= if step.data["omitted"] == true or step.data == %{} do %>
                <p class="text-sm text-gray-500 dark:text-gray-400">
                  {gettext("This run took too many steps to keep the data of this one.")}
                </p>
              <% else %>
                <p
                  :if={step.data["truncated"]}
                  class="mb-3 inline-flex items-center gap-1.5 text-xs text-amber-800 dark:text-amber-200"
                >
                  <.icon name="hero-scissors" class="size-3.5" />
                  {gettext("Long values were cut to keep the run small.")}
                </p>
                <div class="grid grid-cols-1 gap-3 xl:grid-cols-2">
                  <.panel
                    id={"execution-step-#{step.index}-input"}
                    title={gettext("What it got")}
                    icon="hero-arrow-down-tray"
                  >
                    <.json_view
                      id={"step-#{@execution.public_id}-#{step.index}-input"}
                      value={step.data["input"]}
                      empty={gettext("This step got an empty context.")}
                    />
                  </.panel>
                  <.panel
                    id={"execution-step-#{step.index}-output"}
                    title={gettext("What it changed")}
                    icon="hero-arrow-up-tray"
                  >
                    <p
                      :if={step.data["removed"]}
                      class="border-b border-gray-200 px-4 py-1.5 text-xs text-gray-500 dark:border-slate-800 dark:text-gray-400"
                    >
                      {gettext("Removed: %{keys}", keys: Enum.join(step.data["removed"], ", "))}
                    </p>
                    <.json_view
                      id={"step-#{@execution.public_id}-#{step.index}-output"}
                      value={step.data["output"]}
                      empty={gettext("This step changed nothing in the context.")}
                    />
                  </.panel>
                </div>
              <% end %>
            </div>
          </li>
        </ol>
      <% end %>
    </section>
    """
  end

  # The steps of a run, each with where its bar sits on the run's timeline, in percent.
  defp build_steps(logs) when is_list(logs) do
    steps =
      logs
      |> Enum.with_index()
      |> Enum.filter(fn {log, _index} -> is_map(log) end)
      |> Enum.map(fn {log, index} -> step(log, index) end)

    starts = for %{started: %DateTime{} = at} <- steps, do: at
    first = Enum.min(starts, DateTime, fn -> nil end)

    span =
      steps
      |> Enum.map(fn step -> offset(step, first) + (step.duration_ms || 0) end)
      |> Enum.max(fn -> 0 end)

    Enum.map(steps, &Map.put(&1, :bar, bar(&1, first, span)))
  end

  defp build_steps(_logs), do: []

  defp step(log, index) do
    type = log["node_type"] || "—"
    data = if is_map(log["data"]), do: log["data"], else: %{}

    %{
      index: index,
      node_id: log["node_id"],
      type: type,
      label: log["label"] || log["node_label"] || type,
      status: log["status"],
      output: log["output"],
      attempts: log["attempts"],
      pinned: log["pinned"] == true,
      error: log["error"],
      duration_ms: number(log["duration_ms"]),
      started_at: log["started_at"],
      started: parse_datetime(log["started_at"]),
      data: data,
      replayable: is_map(data["input"]) and data["truncated"] != true
    }
  end

  defp offset(%{started: %DateTime{} = at}, %DateTime{} = first),
    do: DateTime.diff(at, first, :microsecond) / 1000

  defp offset(_step, _first), do: 0

  defp bar(%{duration_ms: nil}, _first, _span), do: nil
  defp bar(_step, _first, span) when span <= 0, do: {0, 100}

  defp bar(step, first, span) do
    left = offset(step, first) / span * 100
    width = max(step.duration_ms / span * 100, 1.5)
    {Float.round(min(left, 100 - width), 2), Float.round(width, 2)}
  end

  defp number(value) when is_number(value), do: value
  defp number(_value), do: nil

  defp step_icon("success"), do: "hero-check-micro"
  defp step_icon("error"), do: "hero-x-mark-micro"
  defp step_icon("skipped"), do: "hero-minus-micro"
  defp step_icon(_other), do: "hero-ellipsis-horizontal-micro"

  defp step_tone("success"),
    do: "bg-emerald-100 text-emerald-700 dark:bg-emerald-950/60 dark:text-emerald-300"

  defp step_tone("error"), do: "bg-red-100 text-red-700 dark:bg-red-950/60 dark:text-red-300"
  defp step_tone(_other), do: "bg-gray-100 text-gray-500 dark:bg-slate-800 dark:text-gray-400"

  defp bar_tone("success"), do: "bg-emerald-500/70"
  defp bar_tone("error"), do: "bg-red-500/80"
  defp bar_tone(_other), do: "bg-gray-400/60"

  defp step_duration(nil), do: "—"
  defp step_duration(ms) when ms < 1, do: "<1 ms"
  defp step_duration(ms) when ms < 1000, do: "#{round(ms)} ms"
  defp step_duration(ms), do: Dashboard.format_duration(ms / 1000)

  # ── Waiting ─────────────────────────────────────────────────────────────────

  attr :execution, :map, required: true

  # Where a run a Wait paused stands, and what makes it go on.
  defp waiting(%{execution: %{status: "waiting", paused: %{"wait" => wait}}} = assigns) do
    assigns =
      assign(assigns,
        node: node_label(assigns.execution, wait["node_id"]) || gettext("a Wait"),
        resume_at: parse_datetime(wait["resume_at"]),
        call?: wait["call"] == true,
        resume_url: Executions.resume_url(assigns.execution)
      )

    ~H"""
    <div
      id="execution-waiting"
      class="rounded-xl border border-violet-200 bg-violet-50 p-5 dark:border-violet-900/60 dark:bg-violet-950/40"
    >
      <div class="flex items-center gap-2">
        <.icon name="hero-pause-circle" class="h-5 w-5 text-violet-700 dark:text-violet-300" />
        <h3 class="text-sm font-semibold text-violet-900 dark:text-violet-200">
          {gettext("Waiting at %{node}", node: @node)}
        </h3>
      </div>
      <p class="mt-2 text-sm text-violet-900 dark:text-violet-200">
        <%= cond do %>
          <% @call? && @resume_at -> %>
            {gettext(
              "It goes on when its address is called, or through timeout at %{time}.",
              time: format_datetime(@resume_at)
            )}
          <% @call? -> %>
            {gettext("It goes on when its address is called.")}
          <% true -> %>
            {gettext("It goes on at %{time}.", time: format_datetime(@resume_at))}
        <% end %>
      </p>
      <%= if @call? && @resume_url do %>
        <p
          id="execution-resume-url"
          class="mt-3 select-all break-all rounded-lg bg-white px-3 py-2 font-mono text-xs text-gray-800 dark:bg-slate-900 dark:text-gray-200"
        >
          {@resume_url}
        </p>
      <% end %>
    </div>
    """
  end

  defp waiting(assigns), do: ~H""

  # ── Helpers ─────────────────────────────────────────────────────────────────

  defp node_label(%{flow: %HeddleCore.Flows.Flow{} = flow}, node_id) when not is_nil(node_id) do
    case Graph.get(Graph.new(flow), to_string(node_id)) do
      %{label: label} when is_binary(label) and label != "" -> label
      %{type: type} when is_binary(type) -> type
      _other -> nil
    end
  end

  defp node_label(_execution, _node_id), do: nil

  defp flow_name(%{flow: %{name: name}}), do: name
  defp flow_name(_execution), do: gettext("Deleted flow")

  defp person(%{username: name}) when is_binary(name) and name != "", do: name
  defp person(%{email: email}) when is_binary(email), do: email |> String.split("@") |> hd()
  defp person(_user), do: "?"

  defp version_label(%{kind: "publish", number: number}),
    do: gettext("v%{number} · published", number: number)

  defp version_label(%{number: number}), do: gettext("v%{number} · draft", number: number)

  defp run_duration(
         %{started_at: %DateTime{} = started, finished_at: %DateTime{} = finished},
         _now
       ),
       do: Dashboard.format_duration(DateTime.diff(finished, started))

  defp run_duration(%{status: "running", started_at: %DateTime{} = started}, now),
    do: Dashboard.format_duration(max(DateTime.diff(now, started), 0)) <> "…"

  defp run_duration(%{status: status}, _now) when status in ~w(queued running waiting), do: "…"
  defp run_duration(_execution, _now), do: "—"

  defp parse_datetime(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _invalid -> nil
    end
  end

  defp parse_datetime(_text), do: nil

  defp format_time(%DateTime{} = at) do
    millis = at.microsecond |> elem(0) |> div(1000) |> Integer.to_string()
    Calendar.strftime(at, "%H:%M:%S") <> "." <> String.pad_leading(millis, 3, "0")
  end

  defp format_datetime(nil), do: "—"

  defp format_datetime(%DateTime{} = dt) do
    Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S UTC")
  end
end
