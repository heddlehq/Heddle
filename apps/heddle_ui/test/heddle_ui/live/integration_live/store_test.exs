defmodule HeddleUI.IntegrationLive.StoreTest do
  use HeddleUI.ConnCase, async: false

  import HeddleCore.AccountsFixtures
  import Phoenix.LiveViewTest

  alias HeddleUI.Integrations.Catalog

  # Thirty published integrations, a page and a bit, half of them payments.
  defp entry(n) do
    id = "svc#{String.pad_leading(to_string(n), 2, "0")}"
    category = if rem(n, 2) == 0, do: "payments", else: "crm"

    {id,
     %{
       "id" => id,
       "name" => "Service #{n}",
       "version" => "1.0.0",
       "description" => "Does #{id} things",
       "author" => "Someone",
       "homepage" => "https://#{id}.test/docs",
       "category" => category,
       "actions" => ["Create #{id}", "Get #{id}"],
       "triggers" => ["On #{id}"],
       "manifest" => "id: #{id}\nname: Service #{n}\ncategory: #{category}\n"
     }}
  end

  setup %{conn: conn} do
    Catalog.put(Map.new(1..30, &entry/1))
    on_exit(&Catalog.clear/0)

    admin = user_fixture()
    workspace_fixture(admin)
    %{conn: log_in_user(conn, admin)}
  end

  test "the cards come a page at a time, and more as the list scrolls", %{conn: conn} do
    # By name, "Service 30" is the 24th and "Service 4" the 25th.
    {:ok, lv, _html} = live(conn, ~p"/integrations?sort=az&q=svc")

    assert has_element?(lv, "#integration-svc30")
    refute has_element?(lv, "#integration-svc04")
    assert has_element?(lv, "#integrations-more", "Showing 24 of 30")

    render_hook(lv, "load_more", %{})

    assert has_element?(lv, "#integration-svc04")
    assert has_element?(lv, "#integration-svc30")
    refute has_element?(lv, "#integrations-more")
  end

  test "a category, a search and a sort live in the URL", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/integrations")

    lv |> element("#integration-category-payments") |> render_click()
    assert_patch(lv, ~p"/integrations?category=payments")
    assert has_element?(lv, "#integration-svc02")
    refute has_element?(lv, "#integration-svc01")

    lv |> form("#integration-search", %{"query" => "svc04"}) |> render_change()
    assert has_element?(lv, "#integration-svc04")
    refute has_element?(lv, "#integration-svc02")

    lv |> element("#integration-clear") |> render_click()
    assert has_element?(lv, "#integration-svc01")

    {:ok, lv, _html} = live(conn, ~p"/integrations?category=crm&q=svc03")
    assert has_element?(lv, "#integration-svc03")
    refute has_element?(lv, "#integration-svc05")
    assert has_element?(lv, "#integrations-count", "1 integration")
  end

  test "an integration's details show its actions, triggers and docs", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/integrations?q=svc07")

    lv |> element("#integration-svc07 button", "Service 7") |> render_click()
    assert_patch(lv, ~p"/integrations?id=svc07&q=svc07")

    assert has_element?(lv, "#integration-details", "Create svc07")
    assert has_element?(lv, "#integration-details", "On svc07")
    assert has_element?(lv, "#integration-details a[href='https://svc07.test/docs']")
    assert has_element?(lv, "#details-install-svc07")

    lv |> element("#integration-details-close") |> render_click()
    refute has_element?(lv, "#integration-details")
  end
end
