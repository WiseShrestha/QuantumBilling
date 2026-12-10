defmodule QuantumBilling.Repo.TenantMigrations.CreateDocumentCounters do
  use Ecto.Migration

  def change do
    create table(:document_counters) do
      add :series, :string, null: false
      add :period_key, :string, null: false
      add :next_number, :bigint, null: false, default: 1
    end

    create unique_index(:document_counters, [:series, :period_key])

    create constraint(:document_counters, :document_counters_series,
             check: "series IN ('invoice', 'credit', 'debit', 'quotation')"
           )

    create constraint(:document_counters, :document_counters_positive_next_number,
             check: "next_number > 0"
           )
  end
end
