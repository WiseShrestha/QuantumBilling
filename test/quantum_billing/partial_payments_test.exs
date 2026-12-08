defmodule QuantumBilling.PartialPaymentsTest do
  @moduledoc """
  The payment ledger: part payments, the balance due, and the status they
  give an invoice, with credit notes, Razorpay, cancelling and backups.
  """
  use QuantumBilling.DataCase, async: false

  import Ecto.Query

  alias QuantumBilling.Backup
  alias QuantumBilling.Clients.Client
  alias QuantumBilling.CreditNotes
  alias QuantumBilling.Invoices
  alias QuantumBilling.Invoices.Invoice
  alias QuantumBilling.Mail.Delivery
  alias QuantumBilling.Payments
  alias QuantumBilling.Payments.InvoicePayment

  # ₹10,000.
  defp invoice(attrs \\ %{}) do
    client = Repo.insert!(%Client{name: "Epsilon LLC", email: "accounts@epsilon.test"})

    Repo.insert!(
      struct(
        %Invoice{
          invoice_number: "INV-#{System.unique_integer([:positive])}",
          invoice_date: ~D[2026-03-01],
          place_of_supply: "Maharashtra",
          company_state: "Maharashtra",
          client_id: client.id,
          client_name: client.name,
          client_email: client.email,
          taxable_value: 847_458,
          cgst_amount: 76_271,
          sgst_amount: 76_271,
          grand_total: 1_000_000
        },
        attrs
      )
    )
  end

  defp pay(invoice, rupees, attrs \\ %{}) do
    Payments.add_payment(
      reload(invoice),
      Map.merge(
        %{"amount" => rupees, "paid_on" => "2026-03-10", "method" => "bank_transfer"},
        attrs
      )
    )
  end

  defp reload(invoice), do: Repo.get!(Invoice, invoice.id)

  defp receipts(invoice),
    do:
      Repo.aggregate(
        from(d in Delivery, where: d.invoice_id == ^invoice.id and d.kind == "payment_receipt"),
        :count
      )

  defp link_paid(invoice, payment_id, amount) do
    %{
      "event" => "payment_link.paid",
      "payload" => %{
        "payment_link" => %{
          "entity" => %{
            "id" => invoice.razorpay_payment_link_id,
            "reference_id" => "#{invoice.invoice_number}/#{amount}",
            "amount_paid" => amount,
            "currency" => "INR",
            "notes" => %{"invoice_number" => invoice.invoice_number}
          }
        },
        "payment" => %{"entity" => %{"id" => payment_id}}
      }
    }
  end

  describe "paying in parts" do
    test "₹6,000 then ₹4,000 move it Draft → Partially Paid → Paid, with a receipt each" do
      invoice = invoice()
      assert invoice.status == "Draft"

      assert {:ok, part} = pay(invoice, "6000")
      assert part.status == "Partially Paid"
      assert part.amount_paid == 600_000
      assert Payments.balance_due(part) == 400_000
      assert receipts(invoice) == 1

      assert {:ok, paid} = pay(invoice, "4000")
      assert paid.status == "Paid"
      assert Payments.balance_due(paid) == 0
      assert receipts(invoice) == 2

      assert [%{amount: 600_000}, %{amount: 400_000}] = Payments.list_payments(invoice)
    end

    test "won't take more than the balance due, beyond the gateway-fee tolerance" do
      invoice = invoice()
      {:ok, _} = pay(invoice, "6000")

      assert {:error, changeset} = pay(invoice, "5000")
      assert %{amount: [message]} = errors_on(changeset)
      assert message =~ "4000.00 due on this invoice"

      # 5% over the ₹4,000 left is a fee the customer bore, not a mistake.
      assert {:ok, %{status: "Paid"}} = pay(invoice, "4200")
      assert {:error, :already_paid} = pay(invoice, "1")
    end

    test "counts tax the client withheld at source towards the total" do
      invoice = invoice()

      {:ok, _} = pay(invoice, "200", %{"method" => "tds", "reference" => "16A-0042"})
      assert {:ok, %{status: "Paid"}} = pay(invoice, "9800")

      assert [%{method: "tds", reference: "16A-0042"}, %{method: "bank_transfer"}] =
               Payments.list_payments(invoice)
    end

    test "a credit note counts too: ₹9,000 pays a ₹10,000 invoice credited ₹1,000" do
      invoice = invoice()

      {:ok, _note} =
        CreditNotes.create_credit_note_for_invoice(invoice, %{"grand_total" => "1000"})

      assert Payments.balance_due(reload(invoice)) == 900_000
      assert {:ok, %{status: "Paid"}} = pay(invoice, "9000")
    end

    test "a credit note that covers what is left after a payment settles it as Paid" do
      invoice = invoice()
      {:ok, _} = pay(invoice, "6000")

      {:ok, _note} =
        CreditNotes.create_credit_note_for_invoice(reload(invoice), %{"grand_total" => "4000"})

      assert reload(invoice).status == "Paid"
    end

    test "a debit note on a paid invoice makes it owed again" do
      invoice = invoice()
      {:ok, _} = pay(invoice, "10000")

      {:ok, _note} =
        CreditNotes.create_credit_note_for_invoice(reload(invoice), %{
          "note_type" => "Debit",
          "grand_total" => "500"
        })

      assert reload(invoice).status == "Partially Paid"
      assert Payments.balance_due(reload(invoice)) == 50_000
    end

    test "removing a payment works the status out again" do
      invoice = invoice()
      {:ok, _} = pay(invoice, "6000")
      {:ok, _} = pay(invoice, "4000")

      [first, second] = Payments.list_payments(invoice)

      assert {:ok, %{status: "Partially Paid", amount_paid: 600_000}} =
               Payments.delete_payment(second)

      assert {:ok, %{status: "Draft", amount_paid: 0}} = Payments.delete_payment(first)
      assert {:error, :not_found} = Payments.delete_payment(first)

      assert Repo.exists?(
               from l in QuantumBilling.Audit.AuditLog, where: l.action == "payment_deleted"
             )
    end

    test "an invoice with an IRN goes back to E-Invoice Generated, not Draft" do
      invoice = invoice(%{status: "E-Invoice Generated", irn: "irn-123"})
      {:ok, _} = pay(invoice, "100")

      [payment] = Payments.list_payments(invoice)
      assert {:ok, %{status: "E-Invoice Generated"}} = Payments.delete_payment(payment)
    end

    test "two payments at once can't take the total over the invoice" do
      invoice = invoice()
      business = Repo.business()

      # The sandbox shares one connection, so these run one after the other
      # here; in production the row lock is what serialises them.
      results =
        [invoice, invoice]
        |> Task.async_stream(
          fn invoice ->
            Repo.put_business(business)
            pay(invoice, "6000")
          end,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert Enum.count(results, &match?({:error, %Ecto.Changeset{}}, &1)) == 1
      assert reload(invoice).amount_paid == 600_000
    end
  end

  describe "refusals" do
    test "a cancelled or credited invoice takes no payment, as before" do
      assert {:error, :cancelled} = pay(invoice(%{status: "Cancelled"}), "100")
      assert {:error, :credited} = pay(invoice(%{status: "Credited"}), "100")
    end

    test "an invoice with payments can't be cancelled" do
      invoice = invoice()
      {:ok, _} = pay(invoice, "100")

      assert {:error, :has_payments} = Invoices.cancel_invoice(reload(invoice), "Duplicate")
      assert reload(invoice).status == "Partially Paid"
    end
  end

  describe "Razorpay" do
    test "a link for a part-paid invoice asks for the balance" do
      invoice = invoice()
      {:ok, _} = pay(invoice, "6000")

      assert {:ok, linked} = Payments.generate_payment_link(reload(invoice))
      assert linked.razorpay_payment_link_id =~ "plink_"
    end

    test "a payment recorded by hand retires a link that asks for too much" do
      invoice = invoice()
      {:ok, linked} = Payments.generate_payment_link(invoice)
      link_id = linked.razorpay_payment_link_id

      {:ok, part} = pay(invoice, "6000")
      assert part.razorpay_payment_link_id == nil

      # Jobs run inline in tests: the old link has been cancelled already.
      assert %{details: %{"payment_link_id" => ^link_id}} =
               Repo.one(
                 from l in QuantumBilling.Audit.AuditLog,
                   where: l.action == "payment_link_cancelled"
               )
    end

    test "the balance paid on a new link is accepted, and recorded once however often it arrives" do
      invoice = invoice()
      {:ok, _} = pay(invoice, "6000")
      {:ok, linked} = Payments.generate_payment_link(reload(invoice))

      payload = link_paid(linked, "pay_balance", 400_000)

      assert {:ok, %{status: "Paid"} = paid} = Payments.process_razorpay_webhook(payload)
      assert paid.amount_paid == 1_000_000
      assert {:ok, %{amount_paid: 1_000_000}} = Payments.process_razorpay_webhook(payload)

      assert [_bank, %{method: "razorpay", razorpay_payment_id: "pay_balance"}] =
               Payments.list_payments(invoice)
    end

    test "a payment for the whole total on a part-paid invoice is refused" do
      invoice = invoice(%{razorpay_payment_link_id: "plink_old"})
      {:ok, _} = pay(invoice, "6000")
      stale = %{reload(invoice) | razorpay_payment_link_id: "plink_old"}

      assert {:error, :amount_mismatch} =
               Payments.process_razorpay_webhook(link_paid(stale, "pay_old", 1_000_000))

      assert reload(invoice).amount_paid == 600_000
    end

    test "a new payment for a paid invoice is refused, so it can be refunded" do
      invoice = invoice(%{razorpay_payment_link_id: "plink_1"})
      {:ok, _} = pay(invoice, "10000")
      paid = %{reload(invoice) | razorpay_payment_link_id: "plink_1"}

      assert {:error, :already_paid} =
               Payments.process_razorpay_webhook(link_paid(paid, "pay_twice", 1_000_000))
    end
  end

  describe "receivables" do
    test "what clients owe is the sum of the balances due" do
      a = invoice()
      b = invoice()
      c = invoice()
      {:ok, _} = pay(a, "6000")
      {:ok, _} = pay(b, "10000")
      {:ok, _} = CreditNotes.create_credit_note_for_invoice(c, %{"grand_total" => "1000"})

      balances = Enum.map([a, b, c], &Payments.balance_due(reload(&1)))
      assert balances == [400_000, 0, 900_000]

      assert Invoices.totals().outstanding == Enum.sum(balances)
    end
  end

  describe "backups" do
    test "carry the ledger" do
      invoice = invoice()
      {:ok, _} = pay(invoice, "6000", %{"reference" => "UTR-1"})

      json = Backup.export_json()
      assert {:ok, %{invoice_payments: 1}} = Backup.restore_json(json)

      restored = reload(invoice)
      assert restored.status == "Partially Paid"
      assert restored.amount_paid == 600_000
      assert [%{reference: "UTR-1"}] = Payments.list_payments(restored)
    end

    test "a file from before the ledger gives its paid invoices a payment for the total" do
      paid = invoice(%{status: "Paid", razorpay_payment_id: "ext:NEFT-9"})
      open = invoice()

      data =
        Backup.export_json()
        |> Jason.decode!()
        |> Map.delete("invoice_payments")
        |> Map.update!("invoices", fn rows -> Enum.map(rows, &Map.delete(&1, "amount_paid")) end)

      assert {:ok, _counts} = Backup.restore_json(Jason.encode!(data))

      assert reload(paid).amount_paid == 1_000_000
      assert Payments.balance_due(reload(paid)) == 0
      assert [%{method: "other", reference: "NEFT-9"}] = Payments.list_payments(paid)

      assert reload(open).amount_paid == 0
      assert Repo.aggregate(InvoicePayment, :count) == 1
    end
  end
end
