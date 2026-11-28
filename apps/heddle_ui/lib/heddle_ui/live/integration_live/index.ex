defmodule HeddleUI.IntegrationLive.Index do
  @moduledoc """
  The integrations a workspace can install. Only installed ones show in the node
  sidebar of the editor, see `HeddleUI.Integrations`.

  The page is a store: categories on the side, filters and sorting on top, and a card
  per integration. The cards come in pages of 24 as the list scrolls (a stream), so
  a catalog of hundreds keeps the page light. The filters live in the URL, and an
  integration's details open beside the list (`?id=`).
  """

  use HeddleUI, :live_view

  on_mount {HeddleUI.UserAuth, {:require_workspace, :view}}

  import HeddleUI.Components.Modals.CreateIntegrationModal

  alias HeddleCore.Accounts.Scope
  alias HeddleCore.Workspaces
  alias HeddleUI.Integrations
  alias HeddleUI.Integrations.Catalog

  @page 24
  @community_color "bg-violet-500/15 text-violet-700 dark:text-violet-300"
  @filters ~w(all installed official community updates)
  @sorts ~w(relevance az actions)

  # The store's category of the official integrations whose node category is the
  # service itself.
  @official_categories %{
    google_sheets: "productivity",
    s3: "files",
    slack: "messaging",
    ftp: "files"
  }

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, gettext("Integrations"))
     |> assign(:can_edit, Workspaces.can?(socket.assigns.current_scope, :edit))
     |> assign(:can_manage, Workspaces.can?(socket.assigns.current_scope, :manage))
     |> assign(:system_admin, Scope.system_admin?(socket.assigns.current_scope))
     |> assign(query: "", filter: "all", category: "all", sort: "relevance", selected: nil)
     |> assign(:listing, nil)
     |> assign(:create, nil)
     |> stream_configure(:cards, dom_id: &"integration-#{&1.id}")
     |> stream(:cards, [])
     |> load()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket =
      assign(socket,
        query: params["q"] || "",
        filter: if(params["filter"] in @filters, do: params["filter"], else: "all"),
        category: params["category"] || "all",
        sort: if(params["sort"] in @sorts, do: params["sort"], else: "relevance")
      )

    {:noreply, socket |> relist() |> assign(:selected, params["id"])}
  end

  @impl true
  def handle_event("search", %{"query" => query}, socket),
    do: {:noreply, patch(socket, %{"q" => query}, replace: true)}

  def handle_event("filter", %{"filter" => filter}, socket) when filter in @filters,
    do: {:noreply, patch(socket, %{"filter" => filter})}

  def handle_event("category", %{"category" => category}, socket),
    do: {:noreply, patch(socket, %{"category" => category})}

  def handle_event("sort", %{"sort" => sort}, socket) when sort in @sorts,
    do: {:noreply, patch(socket, %{"sort" => sort})}

  def handle_event("clear", _params, socket),
    do:
      {:noreply,
       patch(socket, %{"q" => "", "filter" => "all", "category" => "all", "sort" => "relevance"})}

  def handle_event("show", %{"id" => id}, socket),
    do: {:noreply, patch(socket, %{"id" => id})}

  def handle_event("close", _params, socket),
    do: {:noreply, patch(socket, %{"id" => nil})}

  def handle_event("load_more", _params, socket) do
    %{shown: shown, loaded: loaded} = socket.assigns

    if loaded < length(shown) do
      next = shown |> Enum.drop(loaded) |> Enum.take(@page)

      {:noreply, socket |> stream(:cards, next) |> assign(:loaded, loaded + length(next))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("open_create", _params, socket) do
    if socket.assigns.can_manage do
      {:noreply, assign_create(socket, template())}
    else
      {:noreply, put_flash(socket, :error, forbidden_message())}
    end
  end

  def handle_event("close_create", _params, socket) do
    {:noreply, assign(socket, :create, nil)}
  end

  def handle_event("check_manifest", %{"integration" => %{"manifest" => yaml}}, socket) do
    {:noreply, assign_create(socket, yaml)}
  end

  def handle_event("create_integration", %{"integration" => %{"manifest" => yaml}}, socket) do
    case Integrations.create(socket.assigns.current_scope, yaml) do
      {:ok, manifest} ->
        {:noreply,
         socket
         |> assign(:create, nil)
         |> load()
         |> assign(:listing, nil)
         |> relist()
         |> put_flash(:info, gettext("%{name} created and installed.", name: manifest.name))}

      {:error, :forbidden} ->
        {:noreply, put_flash(socket, :error, forbidden_message())}

      {:error, problems} when is_list(problems) ->
        {:noreply, assign_create(socket, yaml, {:error, problems})}

      _error ->
        {:noreply, put_flash(socket, :error, gettext("This integration couldn't be created."))}
    end
  end

  def handle_event("install", %{"id" => id}, socket) do
    case Integrations.install(socket.assigns.current_scope, id) do
      :ok ->
        {:noreply,
         socket
         |> changed(id)
         |> put_flash(:info, gettext("%{name} installed.", name: title(id)))}

      _error ->
        {:noreply, put_flash(socket, :error, forbidden_message())}
    end
  end

  def handle_event("install_community", %{"id" => id}, socket) do
    case Integrations.install_community(socket.assigns.current_scope, id) do
      :ok ->
        {:noreply,
         socket |> changed(id) |> put_flash(:info, gettext("%{name} installed.", name: title(id)))}

      {:error, :forbidden} ->
        {:noreply, put_flash(socket, :error, forbidden_message())}

      _error ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext(
             "This integration couldn't be installed. Its manifest is invalid or takes the name of an official one."
           )
         )}
    end
  end

  def handle_event("update_community", %{"id" => id}, socket) do
    case Integrations.update_community(socket.assigns.current_scope, id) do
      :ok ->
        {:noreply,
         socket |> changed(id) |> put_flash(:info, gettext("%{name} updated.", name: title(id)))}

      _error ->
        {:noreply, put_flash(socket, :error, gettext("This integration couldn't be updated."))}
    end
  end

  def handle_event("uninstall", %{"id" => id}, socket) do
    case Integrations.uninstall(socket.assigns.current_scope, id) do
      :ok ->
        {:noreply,
         socket
         |> changed(id)
         |> put_flash(:info, gettext("%{name} removed.", name: title(id)))}

      {:error, {:in_use, _flows}} ->
        {:noreply,
         socket
         |> changed(id)
         |> put_flash(:error, gettext("Flows still use %{name}.", name: title(id)))}

      _error ->
        {:noreply, put_flash(socket, :error, forbidden_message())}
    end
  end

  defp assign_create(socket, yaml, check \\ nil) do
    assign(socket, :create, %{
      form: to_form(%{"manifest" => yaml}, as: :integration),
      check: check || Integrations.check_new(yaml)
    })
  end

  defp forbidden_message, do: gettext("Your role in this workspace can't change integrations.")

  defp title(id) do
    case HeddleNodes.Integrations.get(id) || Catalog.get(id) do
      nil -> id
      %{title: title} -> title
      %{"name" => name} -> name
    end
  end

  ## The URL

  defp patch(socket, changes, options \\ []) do
    %{query: query, filter: filter, category: category, sort: sort, selected: selected} =
      socket.assigns

    params =
      %{
        "q" => query,
        "filter" => filter,
        "category" => category,
        "sort" => sort,
        "id" => selected
      }
      |> Map.merge(changes)
      |> Enum.reject(fn {key, value} ->
        value in [nil, ""] or
          {key, value} in [{"filter", "all"}, {"category", "all"}, {"sort", "relevance"}]
      end)

    push_patch(socket,
      to: ~p"/integrations?#{params}",
      replace: Keyword.get(options, :replace, false)
    )
  end

  ## The list

  # The cards start over only when what they show changes, not when details open.
  defp relist(socket) do
    %{query: query, filter: filter, category: category, sort: sort} = socket.assigns
    listing = {query, filter, category, sort}

    if socket.assigns.listing == listing do
      socket
    else
      shown = visible(socket.assigns.integrations, query, filter, category, sort)
      first = Enum.take(shown, @page)

      socket
      |> assign(listing: listing, shown: shown, loaded: length(first))
      |> stream(:cards, first, reset: true)
    end
  end

  # After an install, an update or a removal: its card changes where it is, or leaves
  # a list it no longer belongs to.
  defp changed(socket, id) do
    socket = load(socket)
    %{query: query, filter: filter, category: category, sort: sort} = socket.assigns
    shown = visible(socket.assigns.integrations, query, filter, category, sort)
    socket = assign(socket, :shown, shown)

    case Enum.find(socket.assigns.integrations, &(&1.id == id)) do
      nil ->
        socket

      integration ->
        if Enum.any?(shown, &(&1.id == id)),
          do: stream_insert(socket, :cards, integration),
          else:
            socket
            |> stream_delete(:cards, integration)
            |> assign(:loaded, socket.assigns.loaded - 1)
    end
  end

  defp load(socket) do
    scope = socket.assigns.current_scope
    installed = Integrations.installed_ids(scope)

    catalog = Catalog.all()

    known =
      Enum.map(HeddleNodes.Integrations.all(), fn integration ->
        installed? = MapSet.member?(installed, integration.id)
        flows = if installed?, do: Integrations.flows_using(scope, integration.id), else: []
        entry = catalog[integration.id] || %{}
        latest = integration.community && entry["version"]
        {triggers, actions} = Enum.split_with(integration.nodes, &trigger?/1)

        Map.merge(integration, %{
          category: category_of(integration.category, entry),
          description: entry["description"] || official_description(integration.id),
          author: entry["author"] || if(not integration.community, do: "Heddle"),
          homepage: entry["homepage"],
          installed?: installed?,
          flows: flows,
          action_names: Enum.map(integration.nodes, &action_name/1),
          actions: Enum.map(actions, &{action_name(&1), &1[:description]}),
          triggers: Enum.map(triggers, &{action_name(&1), &1[:description]}),
          update: if(latest && latest != integration.version, do: latest)
        })
      end)

    ids = MapSet.new(known, & &1.id)

    published =
      for {id, entry} <- catalog, not MapSet.member?(ids, id) do
        # An official manifest is downloaded like a community one, but it's official.
        official? = HeddleNodes.Official.manifest?(id, entry["manifest"])
        actions = entry["actions"] || []
        triggers = entry["triggers"] || []

        %{
          id: id,
          title: entry["name"] || id,
          category: category_of(nil, entry),
          icon: if(entry["logo"], do: "logo-" <> id, else: entry["icon"] || "hero-puzzle-piece"),
          color: @community_color,
          community: not official?,
          download: official?,
          version: entry["version"],
          description: entry["description"],
          author: entry["author"],
          homepage: entry["homepage"],
          action_names: triggers ++ actions,
          actions: Enum.map(actions, &{&1, nil}),
          triggers: Enum.map(triggers, &{&1, nil}),
          installed?: false,
          flows: [],
          update: nil
        }
      end

    integrations = Enum.sort_by(known ++ published, &String.downcase(&1.title))

    socket
    |> assign(:integrations, integrations)
    |> assign(:installed_count, Enum.count(integrations, & &1.installed?))
  end

  defp trigger?(node), do: node[:inputs] == [] or node[:webhook] != nil

  # The index gives each integration's category; an older index only has it in the
  # manifest.
  defp category_of(node_category, entry) do
    manifest =
      is_binary(entry["manifest"]) &&
        Regex.run(~r/^category:\s*["']?([\w-]+)/m, entry["manifest"], capture: :all_but_first)

    cond do
      is_binary(entry["category"]) ->
        entry["category"]

      manifest ->
        hd(manifest)

      is_atom(node_category) and node_category != nil ->
        Map.get(@official_categories, node_category, to_string(node_category))

      true ->
        "other"
    end
  end

  defp visible(integrations, query, filter, category, sort) do
    integrations
    |> Enum.filter(&(matches_query?(&1, query) and matches_filter?(&1, filter)))
    |> Enum.filter(&(category == "all" or &1.category == category))
    |> sorted(sort)
  end

  defp matches_query?(integration, query) do
    query = query |> String.trim() |> String.downcase()

    query == "" or String.contains?(String.downcase(integration.title), query) or
      String.contains?(String.downcase(integration.description || ""), query) or
      String.contains?(category_label(integration.category) |> String.downcase(), query) or
      Enum.any?(integration.action_names, &String.contains?(String.downcase(&1), query))
  end

  defp matches_filter?(_integration, "all"), do: true
  defp matches_filter?(integration, "installed"), do: integration.installed?
  defp matches_filter?(integration, "official"), do: not integration.community
  defp matches_filter?(integration, "community"), do: integration.community
  defp matches_filter?(integration, "updates"), do: integration.update != nil

  defp sorted(integrations, "az"), do: integrations

  defp sorted(integrations, "actions"),
    do: Enum.sort_by(integrations, &length(&1.action_names), :desc)

  # Installed first, then official, then the rest, each by name.
  defp sorted(integrations, "relevance"),
    do: Enum.sort_by(integrations, &{not &1.installed?, &1.community, String.downcase(&1.title)})

  # How many integrations each category holds, among those the search and filter show.
  defp categories(integrations, query, filter) do
    integrations
    |> Enum.filter(&(matches_query?(&1, query) and matches_filter?(&1, filter)))
    |> Enum.frequencies_by(& &1.category)
    |> Enum.sort_by(fn {category, _count} -> String.downcase(category_label(category)) end)
  end

  defp action_name(node), do: node.name |> String.split(": ", parts: 2) |> List.last()

  defp category_label("accounting"), do: gettext("Accounting")
  defp category_label("ai"), do: gettext("AI")
  defp category_label("analytics"), do: gettext("Analytics")
  defp category_label("banking"), do: gettext("Banking")
  defp category_label("cms"), do: gettext("CMS")
  defp category_label("communication"), do: gettext("Communication")
  defp category_label("crm"), do: gettext("CRM")
  defp category_label("data"), do: gettext("Data")
  defp category_label("database"), do: gettext("Databases")
  defp category_label("dev"), do: gettext("Development")
  defp category_label("devops"), do: gettext("DevOps")
  defp category_label("ecommerce"), do: gettext("E-commerce")
  defp category_label("email"), do: gettext("Email")
  defp category_label("erp"), do: gettext("ERP")
  defp category_label("esign"), do: gettext("E-signature")
  defp category_label("events"), do: gettext("Events")
  defp category_label("files"), do: gettext("Files")
  defp category_label("fiscal"), do: gettext("Invoices and taxes")
  defp category_label("forms"), do: gettext("Forms")
  defp category_label("hr"), do: gettext("HR")
  defp category_label("logistics"), do: gettext("Logistics")
  defp category_label("marketing"), do: gettext("Marketing")
  defp category_label("messaging"), do: gettext("Messaging")
  defp category_label("monitoring"), do: gettext("Monitoring")
  defp category_label("payments"), do: gettext("Payments")
  defp category_label("productivity"), do: gettext("Productivity")
  defp category_label("project"), do: gettext("Projects")
  defp category_label("scheduling"), do: gettext("Scheduling")
  defp category_label("social"), do: gettext("Social media")
  defp category_label("support"), do: gettext("Customer support")
  defp category_label("other"), do: gettext("Other")
  defp category_label(category), do: HeddleNodes.Nodes.category_label(category)

  defp category_icon(category) do
    Map.get(
      %{
        "accounting" => "hero-calculator",
        "ai" => "hero-sparkles",
        "analytics" => "hero-chart-bar",
        "banking" => "hero-building-library",
        "cms" => "hero-document-text",
        "communication" => "hero-phone",
        "crm" => "hero-user-group",
        "data" => "hero-table-cells",
        "database" => "hero-circle-stack",
        "dev" => "hero-code-bracket",
        "devops" => "hero-server-stack",
        "ecommerce" => "hero-shopping-cart",
        "email" => "hero-envelope",
        "erp" => "hero-building-office-2",
        "esign" => "hero-pencil-square",
        "events" => "hero-ticket",
        "files" => "hero-folder",
        "fiscal" => "hero-receipt-percent",
        "forms" => "hero-clipboard-document-list",
        "hr" => "hero-identification",
        "logistics" => "hero-truck",
        "marketing" => "hero-megaphone",
        "messaging" => "hero-chat-bubble-left-right",
        "monitoring" => "hero-signal",
        "payments" => "hero-credit-card",
        "productivity" => "hero-briefcase",
        "project" => "hero-view-columns",
        "scheduling" => "hero-calendar-days",
        "social" => "hero-hashtag",
        "support" => "hero-lifebuoy"
      },
      category,
      "hero-squares-2x2"
    )
  end

  defp official_description("cassandra"), do: gettext("Queries on an Apache Cassandra cluster.")

  defp official_description("dynamodb"),
    do: gettext("Items of Amazon DynamoDB tables: get, put, update, delete, query and scan.")

  defp official_description("elasticsearch"),
    do: gettext("Documents and searches in Elasticsearch indices.")

  defp official_description("email"),
    do: gettext("Send email by SMTP and read a mailbox by IMAP.")

  defp official_description("ftp"),
    do: gettext("Files on an FTP or SFTP server: list, download, upload, move and delete.")

  defp official_description("google_sheets"),
    do: gettext("Rows of a Google Sheets spreadsheet: read, add, update and clear.")

  defp official_description("mongodb"),
    do: gettext("Documents of MongoDB collections: find, insert, update, delete and aggregate.")

  defp official_description("neo4j"), do: gettext("Cypher queries on a Neo4j graph.")

  defp official_description("redis"),
    do: gettext("Keys, hashes, lists and channels of a Redis server.")

  defp official_description("s3"),
    do: gettext("Objects in an S3 bucket, of AWS or any S3-compatible storage.")

  defp official_description("slack"),
    do: gettext("Messages, channels and files in a Slack workspace.")

  defp official_description("sql"),
    do: gettext("Queries on PostgreSQL, MySQL, SQL Server and SQLite databases.")

  defp official_description(_id), do: nil

  ## The page

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:categories, categories(assigns.integrations, assigns.query, assigns.filter))
      |> assign(:total, length(assigns.integrations))
      |> assign(:official_count, Enum.count(assigns.integrations, &(not &1.community)))
      |> assign(:updates_count, Enum.count(assigns.integrations, & &1.update))
      |> assign(:shown_count, length(assigns.shown))
      |> assign(:more?, assigns.loaded < length(assigns.shown))
      |> assign(
        :filtered?,
        assigns.query != "" or assigns.filter != "all" or assigns.category != "all"
      )
      |> assign(
        :detail,
        assigns.selected && Enum.find(assigns.integrations, &(&1.id == assigns.selected))
      )

    ~H"""
    <div class="w-full max-w-[1400px] mx-auto px-4 py-6 md:px-8 md:py-8">
      <header class="relative overflow-hidden rounded-2xl border border-gray-200 bg-white px-6 py-7 dark:border-slate-800 dark:bg-slate-900">
        <div class="pointer-events-none absolute -right-16 -top-24 size-72 rounded-full bg-primary/10 blur-3xl" />
        <div class="pointer-events-none absolute -bottom-28 right-40 size-64 rounded-full bg-violet-500/10 blur-3xl" />
        <div class="relative flex flex-col gap-5 lg:flex-row lg:items-end lg:justify-between">
          <div class="max-w-2xl">
            <h1 class="text-2xl font-bold tracking-tight text-gray-900 dark:text-white md:text-3xl">
              {gettext("Integrations")}
            </h1>
            <p class="mt-2 text-sm text-gray-500 dark:text-gray-400">
              {gettext(
                "Services the flows of this workspace can reach. The editor's node sidebar shows only the installed ones."
              )}
            </p>
            <.button
              :if={@can_manage}
              id="create-integration"
              variant="primary"
              phx-click="open_create"
              class="mt-4"
            >
              <.icon name="hero-plus" class="size-4" /> {gettext("Create integration")}
            </.button>
          </div>
          <div class="flex flex-col gap-3 sm:flex-row sm:items-center">
            <dl class="grid grid-cols-3 gap-3 text-center sm:flex sm:gap-3">
              <.stat value={@total} label={gettext("available")} icon="hero-squares-2x2" />
              <.stat value={@official_count} label={gettext("official")} icon="hero-check-badge" />
              <.stat value={@installed_count} label={gettext("installed")} icon="hero-bolt" />
            </dl>
          </div>
        </div>
      </header>

      <div class="mt-6 flex gap-8">
        <aside class="hidden w-60 shrink-0 lg:block">
          <nav
            id="integration-categories"
            class="sticky top-4 max-h-[calc(100vh-2rem)] overflow-y-auto pr-1 pb-6"
          >
            <p class="px-3 pb-2 text-[11px] font-semibold uppercase tracking-wider text-gray-400 dark:text-slate-500">
              {gettext("Categories")}
            </p>
            <.category_button
              value="all"
              label={pgettext("integrations filter", "All")}
              icon="hero-squares-2x2"
              count={Enum.sum(Enum.map(@categories, &elem(&1, 1)))}
              current={@category}
            />
            <.category_button
              :for={{category, count} <- @categories}
              value={category}
              label={category_label(category)}
              icon={category_icon(category)}
              count={count}
              current={@category}
            />
          </nav>
        </aside>

        <section class="min-w-0 flex-1">
          <div class="sticky top-0 z-20 -mx-1 space-y-3 bg-gray-50/90 px-1 pt-1 pb-3 backdrop-blur dark:bg-slate-950/90">
            <div class="flex flex-col gap-3 xl:flex-row xl:items-center">
              <form
                id="integration-search"
                phx-change="search"
                phx-submit="search"
                class="relative flex-1"
              >
                <.icon
                  name="hero-magnifying-glass"
                  class="absolute left-3.5 top-1/2 size-4 -translate-y-1/2 text-gray-400 dark:text-slate-500"
                />
                <input
                  type="search"
                  name="query"
                  value={@query}
                  placeholder={gettext("Search integrations")}
                  autocomplete="off"
                  phx-debounce="200"
                  class="w-full rounded-xl border border-gray-200 bg-white py-2.5 pl-10 pr-3 text-sm text-gray-900 shadow-sm placeholder:text-gray-400 outline-none transition focus:border-primary focus:ring-2 focus:ring-primary/20 dark:border-slate-700 dark:bg-slate-900 dark:text-slate-100 dark:placeholder:text-slate-500"
                />
              </form>

              <div class="flex items-center gap-2 overflow-x-auto">
                <div
                  id="integration-filters"
                  class="inline-flex shrink-0 rounded-xl border border-gray-200 bg-white p-1 text-sm shadow-sm dark:border-slate-800 dark:bg-slate-900"
                >
                  <button
                    :for={
                      {value, label, count} <-
                        [
                          {"all", pgettext("integrations filter", "All"), @total},
                          {"installed", pgettext("integrations filter", "Installed"),
                           @installed_count},
                          {"official", pgettext("integrations filter", "Official"), @official_count},
                          {"community", pgettext("integrations filter", "Community"),
                           @total - @official_count}
                        ] ++
                          if(@updates_count > 0,
                            do: [
                              {"updates", pgettext("integrations filter", "Updates"), @updates_count}
                            ],
                            else: []
                          )
                    }
                    id={"integration-filter-#{value}"}
                    type="button"
                    phx-click="filter"
                    phx-value-filter={value}
                    class={[
                      "flex items-center gap-1.5 whitespace-nowrap rounded-lg px-3 py-1.5 font-medium transition",
                      if(@filter == value,
                        do: "bg-gray-900 text-white dark:bg-white dark:text-slate-900",
                        else:
                          "text-gray-500 hover:bg-gray-100 hover:text-gray-900 dark:text-gray-400 dark:hover:bg-slate-800 dark:hover:text-white"
                      )
                    ]}
                  >
                    {label}
                    <span class={[
                      "rounded-full px-1.5 text-[11px] tabular-nums",
                      if(@filter == value,
                        do: "bg-white/20 dark:bg-slate-900/15",
                        else: "bg-gray-100 text-gray-500 dark:bg-slate-800 dark:text-gray-400"
                      )
                    ]}>
                      {count}
                    </span>
                  </button>
                </div>

                <form id="integration-sort" phx-change="sort" class="shrink-0">
                  <label class="sr-only" for="integration-sort-select">{gettext("Sort by")}</label>
                  <select
                    id="integration-sort-select"
                    name="sort"
                    class="rounded-xl border border-gray-200 bg-white py-2 pl-3 pr-8 text-sm text-gray-700 shadow-sm outline-none focus:border-primary focus:ring-2 focus:ring-primary/20 dark:border-slate-800 dark:bg-slate-900 dark:text-gray-200"
                  >
                    <option value="relevance" selected={@sort == "relevance"}>
                      {gettext("Relevance")}
                    </option>
                    <option value="az" selected={@sort == "az"}>{gettext("Name, A to Z")}</option>
                    <option value="actions" selected={@sort == "actions"}>
                      {gettext("Most actions")}
                    </option>
                  </select>
                </form>
              </div>
            </div>

            <div class="flex gap-2 overflow-x-auto pb-1 lg:hidden" id="integration-categories-mobile">
              <button
                :for={
                  {value, label} <-
                    [{"all", gettext("All categories")}] ++
                      Enum.map(@categories, fn {c, n} -> {c, "#{category_label(c)} · #{n}"} end)
                }
                type="button"
                phx-click="category"
                phx-value-category={value}
                class={[
                  "shrink-0 whitespace-nowrap rounded-full border px-3 py-1 text-xs font-medium transition",
                  if(@category == value,
                    do: "border-primary bg-primary/10 text-primary",
                    else:
                      "border-gray-200 bg-white text-gray-600 dark:border-slate-800 dark:bg-slate-900 dark:text-gray-300"
                  )
                ]}
              >
                {label}
              </button>
            </div>

            <div class="flex items-center justify-between gap-3 text-xs text-gray-500 dark:text-gray-400">
              <p id="integrations-count">
                {ngettext("1 integration", "%{count} integrations", @shown_count)}
                <span :if={@category != "all"}>
                  {gettext("in")}
                  <span class="font-medium text-gray-700 dark:text-gray-200">
                    {category_label(@category)}
                  </span>
                </span>
              </p>
              <button
                :if={@filtered?}
                id="integration-clear"
                type="button"
                phx-click="clear"
                class="inline-flex items-center gap-1 font-medium text-primary hover:underline"
              >
                <.icon name="hero-x-mark-mini" class="size-3.5" /> {gettext("Clear filters")}
              </button>
            </div>
          </div>

          <div
            :if={@shown_count == 0}
            id="integrations-empty"
            class="mt-2 flex flex-col items-center gap-3 rounded-2xl border border-dashed border-gray-300 px-6 py-16 text-center dark:border-slate-700"
          >
            <span class="flex size-12 items-center justify-center rounded-full bg-gray-100 dark:bg-slate-800">
              <.icon name="hero-puzzle-piece" class="size-6 text-gray-400" />
            </span>
            <p class="text-sm text-gray-500 dark:text-gray-400">
              {if(@filter == "installed" and @query == "" and @category == "all",
                do: gettext("No integrations installed yet."),
                else: gettext("No integrations found.")
              )}
            </p>
            <button
              :if={@filtered?}
              type="button"
              phx-click="clear"
              class="text-sm font-medium text-primary hover:underline"
            >
              {gettext("Clear filters")}
            </button>
          </div>

          <div
            id="integrations"
            phx-update="stream"
            phx-viewport-bottom={@more? && "load_more"}
            class="mt-1 grid gap-4 sm:grid-cols-2 2xl:grid-cols-3"
          >
            <.card
              :for={{dom_id, integration} <- @streams.cards}
              id={dom_id}
              integration={integration}
              can_edit={@can_edit}
              can_manage={@can_manage}
              system_admin={@system_admin}
            />
          </div>

          <div :if={@more?} class="flex justify-center py-6">
            <button
              id="integrations-more"
              type="button"
              phx-click="load_more"
              class="inline-flex items-center gap-2 rounded-xl border border-gray-200 bg-white px-4 py-2 text-sm font-medium text-gray-600 shadow-sm hover:text-gray-900 dark:border-slate-800 dark:bg-slate-900 dark:text-gray-300 dark:hover:text-white"
            >
              <.icon name="hero-arrow-down-mini" class="size-4" />
              {gettext("Showing %{loaded} of %{total}. Show more",
                loaded: @loaded,
                total: @shown_count
              )}
            </button>
          </div>
        </section>
      </div>

      <.create_integration_modal :if={@create} form={@create.form} check={@create.check} />

      <.details
        :if={@detail}
        integration={@detail}
        can_edit={@can_edit}
        can_manage={@can_manage}
        system_admin={@system_admin}
      />
    </div>
    """
  end

  attr :value, :integer, required: true
  attr :label, :string, required: true
  attr :icon, :string, required: true

  defp stat(assigns) do
    ~H"""
    <div class="flex items-center gap-3 rounded-xl border border-gray-200 bg-gray-50/80 px-4 py-2.5 dark:border-slate-800 dark:bg-slate-950/50">
      <.icon name={@icon} class="hidden size-5 text-primary sm:block" />
      <div class="text-left">
        <dd class="text-lg font-semibold leading-tight tabular-nums text-gray-900 dark:text-white">
          {@value}
        </dd>
        <dt class="text-[11px] text-gray-500 dark:text-gray-400">{@label}</dt>
      </div>
    </div>
    """
  end

  attr :value, :string, required: true
  attr :label, :string, required: true
  attr :icon, :string, required: true
  attr :count, :integer, required: true
  attr :current, :string, required: true

  defp category_button(assigns) do
    ~H"""
    <button
      id={"integration-category-#{@value}"}
      type="button"
      phx-click="category"
      phx-value-category={@value}
      class={[
        "group flex w-full items-center gap-2.5 rounded-lg px-3 py-1.5 text-left text-sm transition",
        if(@current == @value,
          do: "bg-primary/10 font-medium text-primary",
          else:
            "text-gray-600 hover:bg-gray-100 hover:text-gray-900 dark:text-gray-400 dark:hover:bg-slate-900 dark:hover:text-white"
        )
      ]}
    >
      <.icon name={@icon} class="size-4 shrink-0 opacity-70" />
      <span class="flex-1 truncate">{@label}</span>
      <span class="text-xs tabular-nums opacity-60">{@count}</span>
    </button>
    """
  end

  attr :id, :string, required: true
  attr :integration, :map, required: true
  attr :can_edit, :boolean, required: true
  attr :can_manage, :boolean, required: true
  attr :system_admin, :boolean, required: true

  defp card(assigns) do
    ~H"""
    <article
      id={@id}
      class={[
        "integration-card group relative flex flex-col rounded-2xl border bg-white p-5 transition hover:-translate-y-0.5 hover:shadow-lg dark:bg-slate-900",
        if(@integration.installed?,
          do: "border-primary/40 shadow-sm shadow-primary/5",
          else:
            "border-gray-200 hover:border-gray-300 dark:border-slate-800 dark:hover:border-slate-700"
        )
      ]}
    >
      <div class="flex items-start gap-3.5">
        <div class="relative">
          <.logo integration={@integration} size="md" />
          <span
            :if={@integration.installed?}
            class="absolute -bottom-1 -right-1 flex size-4 items-center justify-center rounded-full bg-emerald-500 ring-2 ring-white dark:ring-slate-900"
          >
            <.icon name="hero-check-micro" class="size-3 text-white" />
          </span>
        </div>
        <div class="min-w-0 flex-1">
          <div class="flex items-center gap-1.5">
            <button
              type="button"
              phx-click="show"
              phx-value-id={@integration.id}
              class="truncate text-left font-semibold text-gray-900 after:absolute after:inset-0 after:rounded-2xl focus:outline-none dark:text-white"
            >
              {@integration.title}
            </button>
            <.icon
              :if={not @integration.community}
              name="hero-check-badge-solid"
              class="size-4 shrink-0 text-sky-500"
            />
            <span
              :if={@integration.community}
              class="relative z-10 inline-flex shrink-0"
              title={gettext("Not reviewed by Heddle. It sends what its nodes get to its service.")}
            >
              <.icon name="hero-shield-exclamation-mini" class="size-4 text-amber-500/80" />
              <span class="sr-only">{gettext("Not verified")}</span>
            </span>
          </div>
          <.source integration={@integration} brief />
        </div>
        <span
          :if={@integration.update && not @integration.installed?}
          class="shrink-0 rounded-full bg-amber-500/10 px-2 py-0.5 text-[11px] font-medium text-amber-700 dark:text-amber-300"
        >
          v{@integration.update}
        </span>
      </div>

      <p
        :if={@integration.description}
        class="mt-3 line-clamp-2 text-sm leading-relaxed text-gray-600 dark:text-gray-400"
      >
        {@integration.description}
      </p>

      <div class="mt-3 flex flex-wrap gap-1.5">
        <span
          :for={name <- Enum.take(@integration.action_names, 3)}
          class="max-w-full truncate rounded-md bg-gray-100 px-2 py-0.5 text-xs text-gray-600 dark:bg-slate-800 dark:text-gray-300"
        >
          {name}
        </span>
        <span
          :if={length(@integration.action_names) > 3}
          class="rounded-md px-1 py-0.5 text-xs text-gray-400 dark:text-gray-500"
        >
          {gettext("+%{count} more", count: length(@integration.action_names) - 3)}
        </span>
      </div>

      <div class="mt-auto flex items-center justify-between gap-2 pt-5">
        <p class="flex min-w-0 items-center gap-3 text-xs text-gray-500 dark:text-gray-400">
          <span :if={@integration.installed? and @integration.flows != []} class="sr-only">
            {gettext("Installed")}
          </span>
          <span
            :if={@integration.installed? and @integration.flows == []}
            class="inline-flex items-center gap-1 font-medium text-emerald-600 dark:text-emerald-400"
          >
            <.icon name="hero-check-circle-mini" class="size-3.5" /> {gettext("Installed")}
          </span>
          <%= if @integration.flows != [] do %>
            <span
              class="inline-flex items-center gap-1 whitespace-nowrap font-medium text-emerald-600 dark:text-emerald-400"
              title={Enum.map_join(@integration.flows, ", ", & &1.name)}
            >
              <.icon name="hero-check-circle-mini" class="size-3.5" />
              {ngettext("Used by 1 flow", "Used by %{count} flows", length(@integration.flows))}
            </span>
          <% else %>
            <span class="inline-flex items-center gap-1 whitespace-nowrap">
              <.icon name="hero-bolt-mini" class="size-3.5" />
              {ngettext("1 action", "%{count} actions", length(@integration.actions))}
            </span>
            <span
              :if={@integration.triggers != []}
              class="inline-flex items-center gap-1 whitespace-nowrap"
            >
              <.icon name="hero-play-circle-mini" class="size-3.5" />
              {ngettext("1 trigger", "%{count} triggers", length(@integration.triggers))}
            </span>
          <% end %>
        </p>

        <.buttons
          integration={@integration}
          prefix=""
          can_edit={@can_edit}
          can_manage={@can_manage}
          system_admin={@system_admin}
        />
      </div>
    </article>
    """
  end

  attr :integration, :map, required: true
  attr :brief, :boolean, default: false

  defp source(assigns) do
    ~H"""
    <p class="flex min-w-0 items-center gap-1 truncate text-xs text-gray-500 dark:text-gray-400">
      <span>{category_label(@integration.category)}</span>
      ·
      <%= if @integration.community do %>
        <span class="font-medium text-violet-600 dark:text-violet-300">{gettext("Community")}</span>
        <span :if={@integration.version}>· v{@integration.version}</span>
        <span
          :if={not @brief}
          title={gettext("Not reviewed by Heddle. It sends what its nodes get to its service.")}
        >
          · {gettext("Not verified")}
        </span>
      <% else %>
        <span class="font-medium text-sky-600 dark:text-sky-400">{gettext("Official")}</span>
      <% end %>
    </p>
    """
  end

  attr :integration, :map, required: true
  attr :size, :string, default: "md"

  defp logo(assigns) do
    ~H"""
    <span class={[
      "flex shrink-0 items-center justify-center ring-1 ring-black/5 dark:ring-white/10",
      if(@size == "lg", do: "size-14 rounded-2xl", else: "size-11 rounded-xl"),
      @integration.color
    ]}>
      <.icon name={@integration.icon} class={if(@size == "lg", do: "size-8", else: "size-6")} />
    </span>
    """
  end

  attr :integration, :map, required: true
  attr :prefix, :string, required: true
  attr :can_edit, :boolean, required: true
  attr :can_manage, :boolean, required: true
  attr :system_admin, :boolean, required: true

  defp buttons(assigns) do
    ~H"""
    <div :if={@can_edit} class="relative z-10 flex shrink-0 gap-1">
      <.button
        :if={@integration.update && @system_admin}
        id={"#{@prefix}update-#{@integration.id}"}
        variant="ghost"
        phx-click="update_community"
        phx-value-id={@integration.id}
        data-confirm={
          gettext("Every workspace that has it will run version %{version}. Update?",
            version: @integration.update
          )
        }
      >
        {gettext("Update to v%{version}", version: @integration.update)}
      </.button>
      <.button
        :if={not @integration.installed? and @integration.community and @can_manage}
        id={"#{@prefix}install-#{@integration.id}"}
        variant="primary"
        phx-click="install_community"
        phx-value-id={@integration.id}
        data-confirm={
          gettext(
            "Community integrations aren't reviewed by Heddle, and their nodes send what they get to their service. Install it?"
          )
        }
      >
        {gettext("Install")}
      </.button>
      <.button
        :if={not @integration.installed? and not @integration.community}
        id={"#{@prefix}install-#{@integration.id}"}
        variant="primary"
        phx-click={if @integration[:download], do: "install_community", else: "install"}
        phx-value-id={@integration.id}
      >
        {gettext("Install")}
      </.button>
      <.button
        :if={@integration.installed?}
        id={"#{@prefix}uninstall-#{@integration.id}"}
        variant="ghost"
        phx-click="uninstall"
        phx-value-id={@integration.id}
        disabled={@integration.flows != []}
        title={
          if(@integration.flows != [],
            do: gettext("Remove it from the flows that use it first."),
            else: gettext("Remove")
          )
        }
        data-confirm={
          if(@integration.flows == [],
            do: gettext("Its nodes will leave the sidebar. Remove it?")
          )
        }
      >
        {gettext("Remove")}
      </.button>
    </div>
    """
  end

  attr :integration, :map, required: true
  attr :can_edit, :boolean, required: true
  attr :can_manage, :boolean, required: true
  attr :system_admin, :boolean, required: true

  defp details(assigns) do
    ~H"""
    <div
      id="integration-details"
      class="fixed inset-0 z-50"
      phx-window-keydown="close"
      phx-key="Escape"
    >
      <div class="absolute inset-0 bg-slate-950/40 backdrop-blur-[2px]" phx-click="close" />
      <aside class="absolute inset-y-0 right-0 flex w-full max-w-lg flex-col border-l border-gray-200 bg-white shadow-2xl dark:border-slate-800 dark:bg-slate-900">
        <div class="flex items-start gap-4 border-b border-gray-100 p-6 dark:border-slate-800">
          <.logo integration={@integration} size="lg" />
          <div class="min-w-0 flex-1">
            <div class="flex items-center gap-1.5">
              <h2 class="truncate text-xl font-semibold text-gray-900 dark:text-white">
                {@integration.title}
              </h2>
              <.icon
                :if={not @integration.community}
                name="hero-check-badge-solid"
                class="size-5 shrink-0 text-sky-500"
              />
            </div>
            <.source integration={@integration} />
            <span
              :if={@integration.installed?}
              class="mt-2 inline-flex items-center gap-1 rounded-full bg-emerald-500/10 px-2 py-0.5 text-[11px] font-medium text-emerald-700 dark:text-emerald-300"
            >
              <.icon name="hero-check-mini" class="size-3" /> {gettext("Installed")}
            </span>
          </div>
          <button
            id="integration-details-close"
            type="button"
            phx-click="close"
            class="rounded-lg p-1.5 text-gray-400 hover:bg-gray-100 hover:text-gray-700 dark:hover:bg-slate-800 dark:hover:text-white"
            aria-label={gettext("Close")}
          >
            <.icon name="hero-x-mark" class="size-5" />
          </button>
        </div>

        <div class="flex-1 space-y-6 overflow-y-auto p-6">
          <p
            :if={@integration.description}
            class="text-sm leading-relaxed text-gray-700 dark:text-gray-300"
          >
            {@integration.description}
          </p>

          <div
            :if={@integration.community}
            class="flex gap-3 rounded-xl border border-amber-500/30 bg-amber-500/5 p-3 text-xs text-amber-800 dark:text-amber-200"
          >
            <.icon name="hero-shield-exclamation" class="size-5 shrink-0" />
            <p>{gettext("Not reviewed by Heddle. It sends what its nodes get to its service.")}</p>
          </div>

          <dl class="grid grid-cols-2 gap-3 text-sm">
            <.fact label={gettext("Category")} value={category_label(@integration.category)} />
            <.fact
              :if={@integration.version}
              label={gettext("Version")}
              value={"v#{@integration.version}"}
            />
            <.fact :if={@integration.author} label={gettext("Author")} value={@integration.author} />
            <.fact label={gettext("Actions")} value={to_string(length(@integration.actions))} />
            <.fact label={gettext("Triggers")} value={to_string(length(@integration.triggers))} />
          </dl>

          <a
            :if={@integration.homepage}
            href={@integration.homepage}
            target="_blank"
            rel="noopener noreferrer"
            class="inline-flex items-center gap-1.5 text-sm font-medium text-primary hover:underline"
          >
            <.icon name="hero-arrow-top-right-on-square-mini" class="size-4" />
            {gettext("API documentation")}
          </a>

          <div :if={@integration.flows != []}>
            <h3 class="mb-2 text-xs font-semibold uppercase tracking-wider text-gray-400">
              {gettext("Flows that use it")}
            </h3>
            <ul class="space-y-1">
              <li :for={flow <- @integration.flows}>
                <.link
                  navigate={~p"/flows/#{flow.id}"}
                  class="flex items-center gap-2 rounded-lg px-2 py-1.5 text-sm text-gray-700 hover:bg-gray-100 dark:text-gray-200 dark:hover:bg-slate-800"
                >
                  <.icon name="hero-arrows-right-left" class="size-4 text-primary" /> {flow.name}
                </.link>
              </li>
            </ul>
          </div>

          <.node_list
            :if={@integration.triggers != []}
            title={gettext("Triggers")}
            icon="hero-play-circle"
            nodes={@integration.triggers}
          />
          <.node_list
            :if={@integration.actions != []}
            title={gettext("Actions")}
            icon="hero-bolt"
            nodes={@integration.actions}
          />
        </div>

        <div class="flex items-center justify-end gap-2 border-t border-gray-100 p-4 dark:border-slate-800">
          <.buttons
            integration={@integration}
            prefix="details-"
            can_edit={@can_edit}
            can_manage={@can_manage}
            system_admin={@system_admin}
          />
        </div>
      </aside>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :string, required: true

  defp fact(assigns) do
    ~H"""
    <div class="rounded-xl bg-gray-50 px-3 py-2.5 dark:bg-slate-800/60">
      <dt class="text-[11px] text-gray-500 dark:text-gray-400">{@label}</dt>
      <dd class="mt-0.5 truncate font-medium text-gray-900 dark:text-white">{@value}</dd>
    </div>
    """
  end

  attr :title, :string, required: true
  attr :icon, :string, required: true
  attr :nodes, :list, required: true

  defp node_list(assigns) do
    ~H"""
    <div>
      <h3 class="mb-2 flex items-center gap-2 text-xs font-semibold uppercase tracking-wider text-gray-400">
        <.icon name={@icon} class="size-4" /> {@title}
        <span class="font-normal tabular-nums">{length(@nodes)}</span>
      </h3>
      <ul class="divide-y divide-gray-100 rounded-xl border border-gray-100 dark:divide-slate-800 dark:border-slate-800">
        <li :for={{name, description} <- @nodes} class="px-3 py-2">
          <p class="text-sm font-medium text-gray-800 dark:text-gray-100">{name}</p>
          <p :if={description} class="mt-0.5 line-clamp-2 text-xs text-gray-500 dark:text-gray-400">
            {description}
          </p>
        </li>
      </ul>
    </div>
    """
  end
end
