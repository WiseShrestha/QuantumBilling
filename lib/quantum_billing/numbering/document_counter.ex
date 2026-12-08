defmodule QuantumBilling.Numbering.DocumentCounter do
  @moduledoc """
  The next number of one numbering series in one period: `series` is
  `"invoice"`, `"credit_note"`, `"debit_note"` or `"quotation"`, and
  `period_key` is the series prefix as rendered for the period, such as
  `"INV/25-26/"`. Written only by `QuantumBilling.Numbering`.
  """
  use Ecto.Schema

  schema "document_counters" do
    field :series, :string
    field :period_key, :string
    field :next_number, :integer, default: 1

    timestamps(type: :utc_datetime)
  end
end
