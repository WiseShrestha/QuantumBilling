defmodule QuantumBilling.Repo.TenantMigrations.CreateDocumentCounters do
  use Ecto.Migration

  @moduledoc """
  A counter for each numbering series whose prefix carries a date token, such
  as `INV/{FY}/`: one row per series and rendered prefix (`INV/25-26/`), so
  the series restarts at 1 when the financial year does.

  A prefix without a token keeps its counter in `organization_settings`, as
  before, so nothing changes for a business that doesn't use one.
  """

  def change do
    create table(:document_counters) do
      add :series, :string, null: false
      add :period_key, :string, null: false
      add :next_number, :integer, null: false, default: 1

      timestamps(type: :utc_datetime)
    end

    create unique_index(:document_counters, [:series, :period_key])

    create constraint(:document_counters, :document_counters_next_number_positive,
             check: "next_number > 0"
           )

    create constraint(:document_counters, :document_counters_series_valid,
             check: "series IN ('invoice', 'credit_note', 'debit_note', 'quotation')"
           )
  end
end
