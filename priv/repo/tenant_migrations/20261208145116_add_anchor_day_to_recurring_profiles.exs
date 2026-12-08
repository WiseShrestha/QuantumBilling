defmodule QuantumBilling.Repo.TenantMigrations.AddAnchorDayToRecurringProfiles do
  use Ecto.Migration

  @moduledoc """
  Recurring profiles remember the day of the month they bill on, so a
  31st-of-the-month profile goes back to the 31st after a short month.

  Existing profiles take the day of their current next run date, so no
  schedule moves. A profile that has already drifted from the 31st to the
  28th can be put back by choosing "Last day of the month".
  """

  def up do
    alter table(:recurring_profiles) do
      add :anchor_day, :smallint
    end

    execute """
    UPDATE "#{prefix()}"."recurring_profiles"
    SET anchor_day = EXTRACT(DAY FROM next_run_date)::smallint
    WHERE next_run_date IS NOT NULL
    """

    create constraint(:recurring_profiles, :recurring_profiles_anchor_day_valid,
             check: "anchor_day IS NULL OR anchor_day BETWEEN 1 AND 31"
           )
  end

  def down do
    drop constraint(:recurring_profiles, :recurring_profiles_anchor_day_valid)

    alter table(:recurring_profiles) do
      remove :anchor_day
    end
  end

end
