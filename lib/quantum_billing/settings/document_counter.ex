defmodule QuantumBilling.Settings.DocumentCounter do
  @moduledoc "Tenant counters and number rendering for financial-year document series."

  use Ecto.Schema
  import Ecto.Query, only: [from: 2]

  alias QuantumBilling.Compliance
  alias QuantumBilling.Repo
  alias QuantumBilling.Settings.Organization

  @series ~w(invoice credit debit quotation)
  @year_tokens ["{FY}", "{FYYY}"]
  @token_pattern ~r/\{(?:FY|FYYY|YY|MM)\}/

  schema "document_counters" do
    field :series, :string
    field :period_key, :string
    field :next_number, :integer, default: 1
  end

  @doc "The key for the document's financial year, or all for a fixed series."
  def period_key(prefix, %Date{} = date) do
    if String.contains?(prefix, @year_tokens) do
      {start, finish} = Compliance.financial_year(date)
      "#{start.year}-#{two_digits(rem(finish.year, 100))}"
    else
      "all"
    end
  end

  @doc "Renders the number and checks GST's document-number format and length."
  def render(prefix, %Date{} = date, number, padding)
      when is_integer(number) and number > 0 do
    {start, finish} = Compliance.financial_year(date)
    first = two_digits(rem(start.year, 100))
    last = two_digits(rem(finish.year, 100))

    tokens = %{
      "{FY}" => "#{first}-#{last}",
      "{FYYY}" => "#{start.year}-#{last}",
      "{YY}" => two_digits(rem(date.year, 100)),
      "{MM}" => two_digits(date.month)
    }

    rendered = Regex.replace(@token_pattern, prefix, &Map.fetch!(tokens, &1))

    document_number =
      if rendered != prefix and String.ends_with?(rendered, ["/", "-"]) do
        rendered <> String.pad_leading(Integer.to_string(number), padding || 0, "0")
      else
        Organization.document_number(rendered, number, padding)
      end

    if Compliance.document_number_valid?(document_number),
      do: {:ok, document_number},
      else: {:error, :invalid_document_number}
  end

  @doc """
  Advances a financial-year counter in the caller's transaction.

  The issuer must take its organization lock first and roll back its transaction
  if issuing the document fails. Fixed series still use the organization counter.
  """
  def allocate(series, prefix, %Date{} = date, padding) when series in @series do
    unless Repo.in_transaction?(), do: raise(ArgumentError, "allocation requires a transaction")

    case period_key(prefix, date) do
      "all" -> {:error, :legacy_series}
      period -> allocate_for_period(series, period, prefix, date, padding)
    end
  end

  defp allocate_for_period(series, period, prefix, date, padding) do
    Repo.insert_all(__MODULE__, [%{series: series, period_key: period, next_number: 1}],
      on_conflict: :nothing,
      conflict_target: [:series, :period_key]
    )

    counter =
      Repo.one!(
        from counter in __MODULE__,
          where: counter.series == ^series and counter.period_key == ^period,
          lock: "FOR UPDATE"
      )

    case render(prefix, date, counter.next_number, padding) do
      {:ok, number} ->
        counter
        |> Ecto.Changeset.change(next_number: counter.next_number + 1)
        |> Repo.update!()

        {:ok, number, period}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp two_digits(value), do: value |> Integer.to_string() |> String.pad_leading(2, "0")
end
