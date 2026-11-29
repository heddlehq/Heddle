defmodule HeddleNodes.IntegrationsTest do
  use ExUnit.Case, async: true

  alias HeddleNodes.Integrations

  test "holds every action of a service, and none of the core" do
    ids = Enum.map(Integrations.all(), & &1.id)

    assert "email" in ids
    assert "mongodb" in ids
    assert "sql" in ids
    refute "spool" in ids
    assert ids == Enum.uniq(ids)

    email = Integrations.get("email")
    assert email.title == "Email"
    assert length(email.nodes) == 7
    assert Enum.all?(email.nodes, &String.starts_with?(&1.name, "Email: "))
  end

  test "tells which integration a node belongs to" do
    assert Integrations.integration_of("Email: Send Email") == "email"
    assert Integrations.integration_of("SQL: Run Query") == "sql"
    assert Integrations.integration_of("HTTP Request") == nil
    assert Integrations.integration_of("Spool: Find Rows") == nil
    assert Integrations.integration_of("Nothing") == nil
  end

  test "a workspace has what it installed and what its flows use" do
    installed = Integrations.installed_ids(["redis"], ["Email: Send Email", "HTTP Request"])

    assert MapSet.equal?(installed, MapSet.new(["redis", "email"]))
  end

  test "core nodes are always available, the others once installed" do
    http = HeddleNodes.Nodes.get_node("HTTP Request")
    email = HeddleNodes.Nodes.get_node("Email: Send Email")

    assert Integrations.available?(http, MapSet.new())
    refute Integrations.available?(email, MapSet.new())
    assert Integrations.available?(email, MapSet.new(["email"]))
  end
end
