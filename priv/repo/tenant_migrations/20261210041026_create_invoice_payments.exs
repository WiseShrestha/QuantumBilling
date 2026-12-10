defmodule QuantumBilling.Repo.TenantMigrations.CreateInvoicePayments do
  use Ecto.Migration

  def up do
    create table(:invoice_payments) do
      add :invoice_id, references(:invoices, on_delete: :delete_all), null: false
      add :amount, :bigint, null: false
      add :currency, :string, size: 3, null: false
      add :paid_on, :date
      add :method, :string
      add :reference, :text
      add :provider_payment_id, :string
      add :note, :text
      add :actor_id, :bigint
      add :inferred, :boolean, default: false, null: false
      timestamps(type: :utc_datetime)
    end

    create index(:invoice_payments, [:invoice_id])

    create unique_index(:invoice_payments, [:provider_payment_id],
             where: "provider_payment_id IS NOT NULL"
           )

    create constraint(:invoice_payments, :invoice_payments_nonnegative_amount,
             check: "amount >= 0"
           )

    execute("""
    INSERT INTO "#{prefix()}".invoice_payments
      (invoice_id, amount, currency, reference, inferred, inserted_at, updated_at)
    SELECT id, COALESCE(settled_amount, grand_total, 0), COALESCE(currency, 'INR'),
      razorpay_payment_id, TRUE, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP
    FROM "#{prefix()}".invoices
    WHERE status = 'Paid'
    """)
  end

  def down do
    drop table(:invoice_payments)
  end
end
