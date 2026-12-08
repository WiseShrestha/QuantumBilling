defmodule QuantumBilling.InvoicesPageTest do
  use QuantumBilling.DataCase, async: true

  alias QuantumBilling.Clients.Client
  alias QuantumBilling.CreditNotes
  alias QuantumBilling.Invoices
  alias QuantumBilling.Invoices.Invoice

  # A credit note belongs to a client as well as to an invoice, so the netting
  # tests need one behind their invoices.
  defp billed_client do
    Repo.insert!(%Client{name: "Acme Corp", email: "billing@acme.test"})
  end

  defp insert_invoice(attrs) do
    Repo.insert!(
      struct(
        %Invoice{
          invoice_date: ~D[2026-03-01],
          place_of_supply: "Maharashtra",
          company_state: "Maharashtra",
          client_name: "Acme Corp",
          taxable_value: 1_000_000,
          cgst_amount: 90_000,
          sgst_amount: 90_000,
          grand_total: 1_180_000,
          status: "Draft"
        },
        attrs
      )
      |> paid_in_full()
    )
  end

  # A paid invoice has its payments recorded, as the ledger's migration does
  # for every invoice paid before it.
  defp paid_in_full(%Invoice{status: "Paid", amount_paid: 0} = invoice),
    do: %{invoice | amount_paid: invoice.grand_total}

  defp paid_in_full(invoice), do: invoice

  describe "page/1" do
    defp matches(opts), do: length(Invoices.page([per_page: 100] ++ opts).rows)

    setup do
      for n <- 1..25 do
        insert_invoice(%{
          invoice_number: "INV-#{String.pad_leading(to_string(n), 4, "0")}",
          invoice_date: Date.add(~D[2026-01-01], n),
          client_name: if(rem(n, 2) == 0, do: "Acme Corp", else: "Globex Ltd"),
          client_gstin: if(rem(n, 2) == 0, do: "27AAACA1234A1Z5", else: "29AAACG5678B1Z2"),
          status: if(rem(n, 5) == 0, do: "Paid", else: "Draft"),
          grand_total: n * 100_000
        })
      end

      :ok
    end

    test "reads one page and looks one row ahead" do
      result = Invoices.page(page: 1, per_page: 10)

      assert length(result.rows) == 10
      assert result.has_next?
      assert result.page == 1
      refute Map.has_key?(result, :total)
    end

    test "has a next page only while a row is left over" do
      assert Invoices.page(page: 1, per_page: 24).has_next?
      refute Invoices.page(page: 1, per_page: 25).has_next?
      refute Invoices.page(page: 3, per_page: 10).has_next?
    end

    test "counts only when asked to" do
      result = Invoices.page(page: 1, per_page: 10, count: true)

      assert result.total == 25
      assert result.total_pages == 3
      assert result.has_next?
    end

    test "a forged page number lands on the last real page" do
      result = Invoices.page(page: 10_000_000, per_page: 10)

      assert result.page == 3
      assert length(result.rows) == 5
      refute result.has_next?
    end

    test "clamps a page beyond the end rather than returning nothing" do
      result = Invoices.page(page: 99, per_page: 10)

      assert result.page == 3
      assert length(result.rows) == 5
      refute result.has_next?
    end

    test "searches the number, the client and the GSTIN" do
      assert matches(search: "INV-0007") == 1
      assert matches(search: "globex") == 13
      assert matches(search: "27AAACA1234A1Z5") == 12
      assert matches(search: "nothing matches this") == 0
    end

    test "filters by status, and 'All Status' means no filter" do
      assert matches(status: "Paid") == 5
      assert matches(status: "All Status") == 25
      assert matches(status: nil) == 25
    end

    test "sorts on the allowlisted columns in both directions" do
      newest = Invoices.page(sort_field: :invoice_date, sort_dir: :desc, per_page: 1)
      oldest = Invoices.page(sort_field: :invoice_date, sort_dir: :asc, per_page: 1)

      assert hd(newest.rows).number == "INV-0025"
      assert hd(oldest.rows).number == "INV-0001"

      largest = Invoices.page(sort_field: :amount, sort_dir: :desc, per_page: 1)
      assert hd(largest.rows).amount == 2_500_000
    end

    test "an unknown sort field falls back rather than reaching the query" do
      result = Invoices.page(sort_field: :drop_table, sort_dir: :desc, per_page: 1)

      assert hd(result.rows).number == "INV-0025"
    end

    test "pages do not overlap or drop rows when dates collide" do
      # Every row on the same date: without a tie-breaker in the ordering, the
      # database is free to return them in a different order per page, which
      # shows one invoice twice and hides another.
      Repo.update_all(Invoice, set: [invoice_date: ~D[2026-06-01]])

      first = Invoices.page(page: 1, per_page: 10).rows
      second = Invoices.page(page: 2, per_page: 10).rows
      third = Invoices.page(page: 3, per_page: 10).rows

      numbers = Enum.map(first ++ second ++ third, & &1.number)

      assert length(numbers) == 25
      assert length(Enum.uniq(numbers)) == 25
    end

    test "per_page is clamped to something a page can render" do
      assert Invoices.page(per_page: 100_000).per_page == 200
      assert Invoices.page(per_page: 0).per_page == 1
      assert Invoices.page(per_page: "10").per_page == 1
    end
  end

  describe "totals/0 and status_counts/0" do
    test "are computed by the database, not by loading every row" do
      insert_invoice(%{invoice_number: "INV-A", grand_total: 100_000, status: "Draft"})
      insert_invoice(%{invoice_number: "INV-B", grand_total: 200_000, status: "Paid"})
      insert_invoice(%{invoice_number: "INV-C", grand_total: 400_000, status: "Cancelled"})

      totals = Invoices.totals()

      assert totals.count == 3
      assert totals.revenue == 700_000
      assert totals.paid_count == 1
      # Paid and cancelled invoices are not owed.
      assert totals.outstanding == 100_000
      assert totals.tax == 3 * 180_000

      assert %{"Draft" => 1, "Paid" => 1, "Cancelled" => 1} = Invoices.status_counts()
    end

    test "answers zero on an empty table rather than nil" do
      assert %{count: 0, revenue: 0, outstanding: 0} = Invoices.totals()
    end

    test "nets credit notes off what is still owed" do
      invoice =
        insert_invoice(%{
          client_id: billed_client().id,
          invoice_number: "INV-CN",
          grand_total: 1_000_000
        })

      assert Invoices.totals().outstanding == 1_000_000

      {:ok, _note} =
        CreditNotes.create_credit_note_for_invoice(invoice, %{
          "note_type" => "Credit",
          "grand_total" => Decimal.new("4000")
        })

      # A partly credited invoice is partly owed.
      assert Invoices.totals().outstanding == 600_000
    end

    test "adds debit notes to what is owed" do
      invoice =
        insert_invoice(%{
          client_id: billed_client().id,
          invoice_number: "INV-DN",
          grand_total: 1_000_000
        })

      {:ok, _note} =
        CreditNotes.create_credit_note_for_invoice(invoice, %{
          "note_type" => "Debit",
          "grand_total" => Decimal.new("2500")
        })

      assert Invoices.totals().outstanding == 1_250_000
    end

    test "a credit on one client's paid invoice does not reduce what others owe" do
      paid =
        insert_invoice(%{
          client_id: billed_client().id,
          invoice_number: "INV-PAID",
          grand_total: 1_000_000,
          status: "Paid"
        })

      owed = insert_invoice(%{invoice_number: "INV-OWED", grand_total: 300_000})

      {:ok, _note} =
        CreditNotes.create_credit_note_for_invoice(paid, %{
          "note_type" => "Credit",
          "grand_total" => Decimal.new("10000")
        })

      # The credit is the paid client's to use, and must not eat into what
      # other customers still owe.
      assert Invoices.totals().outstanding == 300_000
      assert owed.grand_total == 300_000
    end

    test "never reports a negative receivable" do
      client = billed_client()

      paid =
        insert_invoice(%{
          client_id: client.id,
          invoice_number: "INV-OVER",
          grand_total: 1_000_000,
          status: "Paid"
        })

      insert_invoice(%{client_id: client.id, invoice_number: "INV-SMALL", grand_total: 200_000})

      {:ok, _note} =
        CreditNotes.create_credit_note_for_invoice(paid, %{
          "note_type" => "Credit",
          "grand_total" => Decimal.new("9000")
        })

      assert Invoices.totals().outstanding == 0
    end

    test "nets a credit on a paid invoice against what the same client owes" do
      client = billed_client()

      paid =
        insert_invoice(%{
          client_id: client.id,
          invoice_number: "INV-RETURN",
          grand_total: 1_000_000,
          status: "Paid"
        })

      insert_invoice(%{client_id: client.id, invoice_number: "INV-NEXT", grand_total: 600_000})

      {:ok, _note} =
        CreditNotes.create_credit_note_for_invoice(paid, %{
          "note_type" => "Credit",
          "grand_total" => Decimal.new("2500")
        })

      assert Invoices.totals().outstanding == 350_000
    end

    test "ignores a cancelled note" do
      invoice =
        insert_invoice(%{
          client_id: billed_client().id,
          invoice_number: "INV-VOIDCN",
          grand_total: 1_000_000
        })

      {:ok, note} =
        CreditNotes.create_credit_note_for_invoice(invoice, %{
          "note_type" => "Credit",
          "grand_total" => Decimal.new("4000")
        })

      Repo.update!(Ecto.Changeset.change(note, status: "Cancelled"))

      assert Invoices.totals().outstanding == 1_000_000
    end
  end
end
