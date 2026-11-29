defmodule HeddleCore.Repo.Migrations.AddTriggeredByToExecutions do
  use Ecto.Migration

  def change do
    alter table(:executions) do
      # The person who started the run, if one did: schedules and webhooks have none.
      add :triggered_by_id, references(:users, on_delete: :nilify_all)
      # The run this one runs again, from the Executions page.
      add :replay_of_id, references(:executions, type: :binary_id, on_delete: :nilify_all)
    end

    create index(:executions, [:triggered_by_id])
    create index(:executions, [:replay_of_id])
    create index(:executions, [:inserted_at])
  end
end
