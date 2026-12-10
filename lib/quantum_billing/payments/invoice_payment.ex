defmodule QuantumBilling.Payments.InvoicePayment do
  @moduledoc "A tenant-local record of the principal applied to an invoice."

  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query, only: [from: 2]

  alias QuantumBilling.Invoices.Invoice
  alias QuantumBilling.Repo

  schema "invoice_payments" do
    belongs_to :invoice, Invoice
    field :amount, :integer
    field :currency, :string
    field :paid_on, :date
    field :method, :string
    field :reference, :string
    field :provider_payment_id, :string
    field :note, :string
    field :actor_id, :integer
    field :inferred, :boolean, default: false
    timestamps(type: :utc_datetime)
  end

  def insert_settlement(%Invoice{} = invoice, attrs) do
    %__MODULE__{
      invoice_id: invoice.id,
      amount: invoice.settled_amount,
      currency: invoice.currency || "INR"
    }
    |> change(attrs)
    |> unique_constraint(:provider_payment_id)
    |> Repo.insert()
  end

  @doc false
  def backfill_from_paid_invoices do
    now = DateTime.utc_now(:second)

    paid =
      from invoice in Invoice,
        where: invoice.status == "Paid",
        select: %{
          invoice_id: invoice.id,
          amount: coalesce(invoice.settled_amount, coalesce(invoice.grand_total, 0)),
          currency: coalesce(invoice.currency, "INR"),
          reference: invoice.razorpay_payment_id,
          inferred: true,
          inserted_at: ^now,
          updated_at: ^now
        }

    {count, _} = Repo.insert_all(__MODULE__, paid)
    count
  end
end
