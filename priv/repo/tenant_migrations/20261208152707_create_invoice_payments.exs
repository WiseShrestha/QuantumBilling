defmodule QuantumBilling.Repo.TenantMigrations.CreateInvoicePayments do
  use Ecto.Migration

  @moduledoc """
  A ledger of the payments received against each invoice, so an invoice can
  be paid in parts.

  `invoices.amount_paid` is the sum of an invoice's rows, kept in step in the
  same transaction that writes them, so the outstanding queries need no join.

  Every invoice already marked Paid gets one row for its grand total, dated
  the day it was last changed, so its balance due is 0 after the migration.
  """

  def up do
    create table(:invoice_payments) do
      add :invoice_id, references(:invoices, on_delete: :delete_all), null: false
      add :amount, :bigint, null: false
      add :currency, :string, null: false, default: "INR"
      add :paid_on, :date, null: false
      add :method, :string, null: false
      add :reference, :string
      add :razorpay_payment_id, :string
      add :note, :text

      timestamps(type: :utc_datetime)
    end

    create index(:invoice_payments, [:invoice_id])

    # The same gateway payment is recorded once, however often it is delivered.
    create unique_index(:invoice_payments, [:razorpay_payment_id],
             where: "razorpay_payment_id IS NOT NULL"
           )

    create constraint(:invoice_payments, :invoice_payments_amount_positive, check: "amount > 0")

    create constraint(:invoice_payments, :invoice_payments_method_valid,
             check:
               "method IN ('razorpay', 'bank_transfer', 'upi', 'cash', 'cheque', 'tds', 'other')"
           )

    alter table(:invoices) do
      add :amount_paid, :bigint, null: false, default: 0
    end

    flush()

    # "ext:" ids came from Payments.record_payment/4: the reference, not a
    # gateway payment. A gateway id shared by two invoices keeps it on one.
    execute("""
    INSERT INTO "#{prefix()}"."invoice_payments"
      (invoice_id, amount, currency, paid_on, method, reference, razorpay_payment_id,
       note, inserted_at, updated_at)
    SELECT id,
           grand_total,
           COALESCE(currency, 'INR'),
           COALESCE(updated_at::date, invoice_date, CURRENT_DATE),
           CASE WHEN razorpay_payment_id IS NULL OR razorpay_payment_id LIKE 'ext:%'
                THEN 'other' ELSE 'razorpay' END,
           CASE WHEN razorpay_payment_id LIKE 'ext:%'
                THEN substr(razorpay_payment_id, 5) END,
           CASE WHEN razorpay_payment_id IS NOT NULL AND razorpay_payment_id NOT LIKE 'ext:%'
                 AND row_number() OVER (PARTITION BY razorpay_payment_id ORDER BY id) = 1
                THEN razorpay_payment_id END,
           'Recorded before the payment ledger existed',
           now(),
           now()
    FROM "#{prefix()}"."invoices"
    WHERE status = 'Paid' AND grand_total > 0
    """)

    execute("""
    UPDATE "#{prefix()}"."invoices"
    SET amount_paid = grand_total
    WHERE status = 'Paid' AND grand_total > 0
    """)
  end

  # The code before this migration knows no "Partially Paid", so such an
  # invoice goes back to the status it had before any payment came in.
  def down do
    execute("""
    UPDATE "#{prefix()}"."invoices"
    SET status = CASE WHEN irn IS NOT NULL THEN 'E-Invoice Generated' ELSE 'Draft' END
    WHERE status = 'Partially Paid'
    """)

    alter table(:invoices) do
      remove :amount_paid
    end

    drop table(:invoice_payments)
  end
end
