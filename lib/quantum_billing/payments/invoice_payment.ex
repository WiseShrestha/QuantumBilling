defmodule QuantumBilling.Payments.InvoicePayment do
  @moduledoc """
  One payment received against an invoice: an advance, an instalment, the
  balance, or tax the client withheld at source (`method` "tds").

  The amount is typed in major units of the invoice's currency and held in
  its minor units. `invoice_id`, `currency` and `razorpay_payment_id` are set
  by `QuantumBilling.Payments`, never cast from params.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias QuantumBilling.Money

  @methods [
    {"Bank transfer (NEFT/RTGS/IMPS)", "bank_transfer"},
    {"UPI", "upi"},
    {"Cash", "cash"},
    {"Cheque", "cheque"},
    {"TDS withheld by the client", "tds"},
    {"Razorpay", "razorpay"},
    {"Other", "other"}
  ]

  schema "invoice_payments" do
    field :amount, :integer
    field :currency, :string, default: "INR"
    field :paid_on, :date
    field :method, :string, default: "bank_transfer"
    field :reference, :string
    field :razorpay_payment_id, :string
    field :note, :string

    belongs_to :invoice, QuantumBilling.Invoices.Invoice

    timestamps(type: :utc_datetime)
  end

  @doc "Every method, as `{label, value}` pairs for a select."
  def methods, do: @methods

  @doc "The methods someone can record by hand: Razorpay records itself."
  def manual_methods, do: Enum.reject(@methods, fn {_label, value} -> value == "razorpay" end)

  @doc "A method's label, for tables and receipts."
  def method_label(value) do
    Enum.find_value(@methods, value, fn
      {label, ^value} -> label
      _other -> nil
    end)
  end

  @doc """
  `currency` reads the amount. `limit` is `{due, ceiling}` in minor units:
  what the invoice still owes, and the most this payment may be (the balance
  due plus the gateway-fee tolerance).
  """
  def changeset(payment, attrs, currency, limit \\ nil) do
    payment
    |> cast(attrs, [:paid_on, :method, :reference, :note])
    |> Money.cast_amount(attrs, :amount, currency)
    |> put_change(:currency, currency)
    |> update_change(:reference, &trim/1)
    |> update_change(:note, &trim/1)
    |> validate_required([:amount, :paid_on, :method])
    |> validate_number(:amount, greater_than: 0)
    |> validate_ceiling(limit, currency)
    |> validate_inclusion(:method, Enum.map(@methods, &elem(&1, 1)))
    |> validate_length(:reference, max: 100)
    |> validate_length(:note, max: 500)
    |> check_constraint(:amount, name: :invoice_payments_amount_positive)
    |> unique_constraint(:razorpay_payment_id)
    |> foreign_key_constraint(:invoice_id)
  end

  defp validate_ceiling(changeset, nil, _currency), do: changeset

  defp validate_ceiling(changeset, {due, ceiling}, currency) do
    validate_number(changeset, :amount,
      less_than_or_equal_to: ceiling,
      message: "is more than the #{Money.to_input(due, currency)} due on this invoice"
    )
  end

  defp trim(nil), do: nil

  defp trim(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end
end
