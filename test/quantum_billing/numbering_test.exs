defmodule QuantumBilling.NumberingTest do
  use QuantumBilling.DataCase, async: false

  import QuantumBilling.AccountsFixtures

  alias QuantumBilling.Accounts.Scope
  alias QuantumBilling.Clients.Client
  alias QuantumBilling.Compliance.GSTNExporter
  alias QuantumBilling.CreditNotes
  alias QuantumBilling.Invoices
  alias QuantumBilling.Numbering
  alias QuantumBilling.Quotations
  alias QuantumBilling.Settings

  setup do
    {:ok, organization} =
      Settings.update_section(
        Settings.get_organization(),
        %{
          "company_name" => "ABC Solutions Private Limited",
          "gstin" => "27AABCA1234A1Z5",
          "pan" => "AABCA1234A",
          "state" => "Maharashtra (27)",
          "address" => "123 Business Park, Mumbai"
        },
        :general
      )

    %{organization: organization}
  end

  defp numbering(attrs) do
    {:ok, organization} =
      Settings.update_section(
        Settings.get_organization(),
        Map.merge(%{"invoice_number_padding" => "4"}, attrs),
        :invoice
      )

    organization
  end

  defp invoice(date, over \\ %{}) do
    {:ok, invoice} =
      Invoices.create_invoice(
        Map.merge(
          %{
            "invoice_date" => Date.to_iso8601(date),
            "place_of_supply" => "Maharashtra (27)",
            "client_name" => "V2V Technologies",
            "items" => %{
              "0" => %{
                "description" => "Web Development Services",
                "hsn_sac" => "998313",
                "quantity" => "1",
                "unit" => "Nos",
                "rate" => "50000",
                "tax_rate" => "18",
                "position" => "0"
              }
            }
          },
          over
        )
      )

    invoice
  end

  describe "render_prefix/2" do
    test "fills in the financial year, which starts in April" do
      assert Numbering.render_prefix("INV/{FY}/", ~D[2026-03-31]) == "INV/25-26/"
      assert Numbering.render_prefix("INV/{FY}/", ~D[2026-04-01]) == "INV/26-27/"
      assert Numbering.render_prefix("INV/{FYYY}/", ~D[2026-04-01]) == "INV/2026-27/"
      assert Numbering.render_prefix("INV/{FY}/", ~D[2099-12-31]) == "INV/99-00/"
    end

    test "fills in the calendar year and month" do
      assert Numbering.render_prefix("B{YY}{MM}", ~D[2026-03-05]) == "B2603"
      assert Numbering.render_prefix("INV", ~D[2026-03-05]) == "INV"
    end
  end

  describe "format/4" do
    test "adds a dash unless a dated prefix already ends in a separator" do
      assert Numbering.format("INV/{FY}/", 1, 4, ~D[2026-04-01]) == "INV/26-27/0001"
      assert Numbering.format("INV-{FY}", 7, 3, ~D[2026-04-01]) == "INV-26-27-007"
      assert Numbering.format("INV/{FY}-", 7, 3, ~D[2026-04-01]) == "INV/26-27-007"
    end

    test "numbers a prefix without a token exactly as before" do
      assert Numbering.format("INV", 1, 4, ~D[2026-04-01]) == "INV-0001"
      assert Numbering.format("INV/", 1, 4, ~D[2026-04-01]) == "INV/-0001"
    end
  end

  describe "an invoice series with {FY}" do
    test "restarts on 1 April with no manual step" do
      numbering(%{"invoice_prefix" => "INV/{FY}/"})
      {:ok, _} = Numbering.put_next(Repo, :invoice, "INV/{FY}/", ~D[2026-03-31], 42)

      assert invoice(~D[2026-03-31]).invoice_number == "INV/25-26/0042"
      assert invoice(~D[2026-04-01]).invoice_number == "INV/26-27/0001"
      assert invoice(~D[2026-04-02]).invoice_number == "INV/26-27/0002"
    end

    test "gives a backdated invoice the next number of its own year" do
      numbering(%{"invoice_prefix" => "INV/{FY}/"})
      {:ok, _} = Numbering.put_next(Repo, :invoice, "INV/{FY}/", ~D[2026-03-31], 43)

      assert invoice(~D[2026-04-02]).invoice_number == "INV/26-27/0001"
      # Raised on 2 April, dated 31 March.
      assert invoice(~D[2026-03-31]).invoice_number == "INV/25-26/0043"
      assert invoice(~D[2026-04-02]).invoice_number == "INV/26-27/0002"
    end

    test "never gives two invoices the same number or leaves a gap" do
      numbering(%{"invoice_prefix" => "INV/{FY}/"})

      business = Repo.business()

      numbers =
        1..8
        |> Task.async_stream(
          fn _ ->
            Repo.put_business(business)
            invoice(~D[2026-05-10]).invoice_number
          end,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, number} -> number end)
        |> Enum.sort()

      assert numbers == for(n <- 1..8, do: "INV/26-27/000#{n}")
    end

    test "keeps invoice numbers unique across years" do
      numbering(%{"invoice_prefix" => "INV/{FY}/"})

      first = invoice(~D[2026-03-31])
      second = invoice(~D[2026-04-01])

      assert first.invoice_number != second.invoice_number
      assert Invoices.get_invoice_by_number("INV/25-26/0001").id == first.id
    end

    test "won't move a draft into another year's series" do
      numbering(%{"invoice_prefix" => "INV/{FY}/"})
      draft = invoice(~D[2026-03-30])

      assert {:error, changeset} =
               Invoices.update_invoice(draft, %{"invoice_date" => "2026-04-01"})

      assert %{invoice_date: [message]} = errors_on(changeset)
      assert message =~ "different period from the number INV/25-26/0001"

      assert {:ok, moved} = Invoices.update_invoice(draft, %{"invoice_date" => "2026-03-31"})
      assert moved.invoice_number == "INV/25-26/0001"
    end

    test "reports each year's range on its own GSTR-1 Table 13 row" do
      numbering(%{"invoice_prefix" => "INV/{FY}/"})
      invoice(~D[2026-03-30])
      invoice(~D[2026-03-31])
      invoice(~D[2026-04-01])

      assert {:ok, march} = GSTNExporter.generate_gstr1_json("032026")
      assert %{"doc_det" => [%{"docs" => [range]}]} = march["doc_issue"]
      assert %{"from" => "INV/25-26/0001", "to" => "INV/25-26/0002", "totnum" => 2} = range

      assert {:ok, april} = GSTNExporter.generate_gstr1_json("042026")
      assert %{"doc_det" => [%{"docs" => [range]}]} = april["doc_issue"]
      assert %{"from" => "INV/26-27/0001", "to" => "INV/26-27/0001", "totnum" => 1} = range
    end
  end

  describe "a series without a token" do
    test "numbers exactly as before, from the settings counter" do
      numbering(%{"invoice_prefix" => "INV", "invoice_next_number" => "7"})

      assert invoice(~D[2026-03-31]).invoice_number == "INV-0007"
      assert invoice(~D[2026-04-01]).invoice_number == "INV-0008"
      assert Settings.get_organization().invoice_next_number == 9
      assert Repo.aggregate(Numbering.DocumentCounter, :count) == 0
    end
  end

  describe "notes and quotations" do
    test "credit and debit notes restart each year too" do
      numbering(%{"credit_note_prefix" => "CN/{FY}/", "debit_note_prefix" => "DN{FY}"})

      client = Repo.insert!(%Client{name: "Epsilon LLC"})

      bill =
        invoice(~D[2026-04-02], %{"client_id" => client.id})
        |> Repo.preload([])

      {:ok, credit} =
        CreditNotes.create_credit_note_for_invoice(bill, %{
          "note_type" => "Credit",
          "grand_total" => "100"
        })

      {:ok, debit} =
        CreditNotes.create_credit_note_for_invoice(bill, %{
          "note_type" => "Debit",
          "grand_total" => "100"
        })

      fy = Numbering.render_prefix("{FY}", credit.note_date)
      assert credit.note_number == "CN/#{fy}/0001"
      assert debit.note_number == "DN#{fy}-0001"
    end

    test "a quotation is numbered from its own date" do
      numbering(%{"quotation_prefix" => "QT/{FY}/"})
      scope = %{Scope.for_user(user_fixture()) | business: Repo.business()}
      today = Quotations.today()

      {:ok, quotation} =
        Quotations.create_quotation(scope, %{
          "quotation_date" => Date.to_iso8601(today),
          "valid_until" => Date.to_iso8601(Date.add(today, 30)),
          "place_of_supply" => "Maharashtra (27)",
          "client_name" => "V2V Technologies",
          "items" => %{
            "0" => %{
              "description" => "Design",
              "quantity" => "1",
              "unit" => "Nos",
              "rate" => "1000",
              "tax_rate" => "18",
              "position" => "0"
            }
          }
        })

      assert quotation.number == Numbering.render_prefix("QT/{FY}/", today) <> "0001"
    end
  end

  describe "the settings" do
    test "accept the tokens and refuse anything else in braces" do
      organization = Settings.get_organization()

      assert {:ok, _} =
               Settings.update_section(
                 organization,
                 %{"invoice_prefix" => "INV/{FYYY}/"},
                 :invoice
               )

      assert {:error, changeset} =
               Settings.update_section(
                 organization,
                 %{"invoice_prefix" => "INV/{YEAR}/"},
                 :invoice
               )

      assert %{invoice_prefix: [message]} = errors_on(changeset)
      assert message =~ "{YEAR}"
    end

    test "refuse a prefix whose numbers GST would reject" do
      organization = Settings.get_organization()

      # January renders {MM} as 01: a number can't start with 0.
      assert {:error, changeset} =
               Settings.update_section(organization, %{"invoice_prefix" => "{MM}A"}, :invoice)

      assert %{invoice_prefix: [message]} = errors_on(changeset)
      assert message =~ "can't start with 0"

      assert {:error, changeset} =
               Settings.update_section(
                 organization,
                 %{"invoice_prefix" => "TAXINV/{FYYY}"},
                 :invoice
               )

      assert %{invoice_prefix: [message]} = errors_on(changeset)
      assert message =~ "at most 12 characters"

      # The prefix fits, but with six digits the number would not.
      assert {:error, changeset} =
               Settings.update_section(
                 organization,
                 %{"invoice_prefix" => "INV/{FYYY}/", "invoice_number_padding" => "6"},
                 :invoice
               )

      assert %{invoice_prefix: [message]} = errors_on(changeset)
      assert message =~ "longer than 16 characters"
    end

    test "set this period's next number when it is changed" do
      numbering(%{"invoice_prefix" => "INV/{FY}/", "invoice_next_number" => "120"})
      today = QuantumBilling.Compliance.local_date()

      assert Numbering.peek_counter(:invoice, "INV/{FY}/", today) == 120

      assert Settings.next_invoice_number(Settings.get_organization()) ==
               Numbering.render_prefix("INV/{FY}/", today) <> "0120"

      # The form shows the counter, not the stale setting.
      assert Settings.with_period_counters(Settings.get_organization()).invoice_next_number == 120
    end

    test "don't move a counter back from a save that didn't touch it" do
      numbering(%{"invoice_prefix" => "INV/{FY}/", "invoice_next_number" => "5"})
      today = QuantumBilling.Compliance.local_date()
      {:ok, _} = Numbering.put_next(Repo, :invoice, "INV/{FY}/", today, 9)

      # Saved from a form built without the counters: next number still 5.
      {:ok, _} =
        Settings.update_section(
          Settings.get_organization(),
          %{"invoice_due_days" => "15"},
          :invoice
        )

      assert Numbering.peek_counter(:invoice, "INV/{FY}/", today) == 9
    end
  end

  describe "a backup" do
    test "brings the period counters back, so numbering carries on" do
      numbering(%{"invoice_prefix" => "INV/{FY}/"})
      invoice(~D[2026-03-31])
      invoice(~D[2026-03-31])

      # Saving the prefix opened this year's counter; the invoices opened 25-26's.
      json = QuantumBilling.Backup.export_json()
      Repo.delete_all(Numbering.DocumentCounter)

      assert {:ok, %{document_counters: 2}} = QuantumBilling.Backup.restore_json(json)
      assert Numbering.peek_counter(:invoice, "INV/{FY}/", ~D[2026-03-31]) == 3
    end
  end
end
