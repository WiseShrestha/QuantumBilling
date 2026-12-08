defmodule QuantumBilling.Numbering do
  @moduledoc """
  Document numbers: invoices, credit notes, debit notes and quotations.

  A series prefix may carry date tokens, filled in from the **document's**
  date, so a series can restart each financial year as Rule 46(b) allows:

    * `{FY}` - financial year, short: `25-26`
    * `{FYYY}` - financial year, long: `2025-26`
    * `{YY}` - calendar year: `26`
    * `{MM}` - month: `04`

  With a token, each rendered prefix (`INV/25-26/`) has its own counter in
  `document_counters`, starting at 1; a backdated document takes the next
  number of its own period. The number is the rendered prefix, a `-` unless
  the prefix already ends in `/` or `-`, then the padded counter:
  `INV/{FY}/` gives `INV/25-26/0001`.

  Without a token the counter is the business's `*_next_number` setting and
  numbers look as they always have: `INV-0001`.

  Callers take a number inside the transaction that inserts the document,
  after locking the organization row, with `reserve/4` then `advance/3`.
  """

  import Ecto.Query, only: [from: 2]

  alias QuantumBilling.Compliance
  alias QuantumBilling.Numbering.DocumentCounter
  alias QuantumBilling.Settings.Organization

  @series %{
    invoice: {:invoice_prefix, :invoice_next_number, "INV"},
    credit_note: {:credit_note_prefix, :credit_note_next_number, "CN"},
    debit_note: {:debit_note_prefix, :debit_note_next_number, "DN"},
    quotation: {:quotation_prefix, :quotation_next_number, "QT"}
  }

  @tokens ~w({FYYY} {FY} {YY} {MM})

  @doc "The series, as atoms."
  def series, do: Map.keys(@series)

  @doc "The tokens a prefix may use."
  def tokens, do: @tokens

  @doc "The settings fields of `series`: `{prefix_field, next_number_field}`."
  def fields(series) do
    {prefix, next, _default} = Map.fetch!(@series, series)
    {prefix, next}
  end

  @doc "Whether `prefix` carries a date token."
  def tokens?(prefix) when is_binary(prefix),
    do: Enum.any?(@tokens, &String.contains?(prefix, &1))

  def tokens?(_prefix), do: false

  @doc "`prefix` with any `{...}` that is not a known token, or nil."
  def unknown_token(prefix) when is_binary(prefix) do
    stripped = Enum.reduce(@tokens, prefix, &String.replace(&2, &1, ""))

    case Regex.run(~r/\{[^}]*\}?/, stripped) do
      [token] -> token
      nil -> if String.contains?(stripped, "}"), do: "}", else: nil
    end
  end

  def unknown_token(_prefix), do: nil

  @doc "`prefix` with its tokens filled in for `date`."
  def render_prefix(prefix, %Date{} = date) do
    {fy_start, _fy_end} = Compliance.financial_year(date)
    next_short = fy_start.year |> Kernel.+(1) |> rem(100) |> pad2()

    prefix
    |> String.replace("{FYYY}", "#{fy_start.year}-#{next_short}")
    |> String.replace("{FY}", "#{pad2(rem(fy_start.year, 100))}-#{next_short}")
    |> String.replace("{YY}", pad2(rem(date.year, 100)))
    |> String.replace("{MM}", pad2(date.month))
  end

  defp pad2(number), do: number |> to_string() |> String.pad_leading(2, "0")

  @doc """
  The number `counter` gives in a series with `prefix` and `padding`, for a
  document dated `date`.
  """
  def format(prefix, counter, padding, date) do
    if tokens?(prefix) do
      rendered = render_prefix(prefix, date)
      separator = if String.ends_with?(rendered, ["/", "-"]), do: "", else: "-"
      rendered <> separator <> pad(counter, padding)
    else
      Organization.document_number(prefix, counter, padding)
    end
  end

  defp pad(counter, padding),
    do: counter |> to_string() |> String.pad_leading(padding || 0, "0")

  @doc """
  The number the next document of `series` dated `date` would get, without
  taking it. For screens that show the number before it is assigned.
  """
  def peek(series, %Organization{} = organization, %Date{} = date, repo \\ QuantumBilling.Repo) do
    prefix = prefix(series, organization)

    counter =
      if tokens?(prefix),
        do: peek_counter(series, prefix, date, repo),
        else: next(series, organization)

    format(prefix, counter, organization.invoice_number_padding, date)
  end

  @doc "The next number of the counter `prefix` uses for `date`, without taking it."
  def peek_counter(series, prefix, %Date{} = date, repo \\ QuantumBilling.Repo) do
    key = render_prefix(prefix, date)

    repo.one(
      from c in DocumentCounter,
        where: c.series == ^to_string(series) and c.period_key == ^key,
        select: c.next_number
    ) || 1
  end

  @doc """
  The number the series settings in `organization` would give a document
  dated `date`, taking the next number as written in the settings. For the
  settings form's preview.
  """
  def preview(series, %Organization{} = organization, %Date{} = date) do
    format(
      prefix(series, organization),
      next(series, organization),
      organization.invoice_number_padding,
      date
    )
  end

  @doc """
  Reserves the next number of `series` for a document dated `date`. Call it
  in the inserting transaction with the organization row already locked,
  then `advance/3` once the document is in.

  Returns `{:ok, reservation}` with `reservation.number`.
  """
  def reserve(repo, series, %Organization{} = organization, %Date{} = date) do
    prefix = prefix(series, organization)
    padding = organization.invoice_number_padding

    if tokens?(prefix) do
      key = render_prefix(prefix, date)
      counter = lock_counter(repo, series, key)

      {:ok,
       %{
         series: series,
         counter: counter,
         number: format(prefix, counter.next_number, padding, date)
       }}
    else
      {:ok,
       %{
         series: series,
         counter: nil,
         number: format(prefix, next(series, organization), padding, date)
       }}
    end
  end

  @doc "Moves the series on past a reserved number."
  def advance(repo, %{counter: %DocumentCounter{} = counter}, _organization) do
    counter
    |> Ecto.Changeset.change(next_number: counter.next_number + 1)
    |> repo.update()
  end

  def advance(repo, %{series: series, counter: nil}, %Organization{} = organization) do
    {_prefix, field} = fields(series)

    organization
    |> Ecto.Changeset.change(%{field => next(series, organization) + 1})
    |> repo.insert_or_update()
  end

  @doc """
  Sets the next number of `series` for the period of `date`, for a series
  whose prefix carries a token. The settings form's "next number" means
  this period's.
  """
  def put_next(repo, series, prefix, %Date{} = date, next_number)
      when is_integer(next_number) and next_number > 0 do
    counter = lock_counter(repo, series, render_prefix(prefix, date))

    if counter.next_number == next_number do
      {:ok, counter}
    else
      counter |> Ecto.Changeset.change(next_number: next_number) |> repo.update()
    end
  end

  @doc """
  Refuses a change of `date_field` that moves a document numbered from a
  dated series (`INV/25-26/0042`) into another period: its number would then
  belong to the wrong financial year. Renumbering would leave a gap in the
  series, so the document has to be cancelled and raised again instead.
  """
  def validate_date_in_series(changeset, series, number_field, date_field, organization) do
    prefix = prefix(series, organization)
    number = Ecto.Changeset.get_field(changeset, number_field)
    old_date = Map.get(changeset.data, date_field)
    new_date = Ecto.Changeset.get_change(changeset, date_field)

    with true <- tokens?(prefix),
         %Date{} <- old_date,
         %Date{} <- new_date,
         true <- is_binary(number),
         old_prefix = render_prefix(prefix, old_date),
         true <- String.starts_with?(number, old_prefix),
         false <- render_prefix(prefix, new_date) == old_prefix do
      Ecto.Changeset.add_error(
        changeset,
        date_field,
        "is in a different period from the number #{number}; cancel this document and raise a new one dated #{new_date}"
      )
    else
      _same_period_or_undated_series -> changeset
    end
  end

  # Made on first use; the row lock keeps two documents from sharing a number.
  defp lock_counter(repo, series, key) do
    now = DateTime.utc_now(:second)

    repo.insert_all(
      DocumentCounter,
      [
        %{
          series: to_string(series),
          period_key: key,
          next_number: 1,
          inserted_at: now,
          updated_at: now
        }
      ],
      on_conflict: :nothing,
      conflict_target: [:series, :period_key]
    )

    repo.one!(
      from c in DocumentCounter,
        where: c.series == ^to_string(series) and c.period_key == ^key,
        lock: "FOR UPDATE"
    )
  end

  defp prefix(series, organization) do
    {field, _next, default} = Map.fetch!(@series, series)
    Map.get(organization, field) || default
  end

  defp next(series, organization) do
    {_prefix, field} = fields(series)
    Map.get(organization, field) || 1
  end
end
