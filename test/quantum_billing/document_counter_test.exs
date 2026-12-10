defmodule QuantumBilling.DocumentCounterTest do
  use QuantumBilling.DataCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias QuantumBilling.Backup
  alias QuantumBilling.Settings.DocumentCounter

  test "allocates separate series from the document date and resumes for a backdate" do
    march = ~D[2026-03-31]
    april = ~D[2026-04-01]

    assert {:ok, "INV/25-26/0001", "2025-26"} = issue("invoice", "INV/{FY}/", march)
    assert {:ok, "INV/26-27/0001", "2026-27"} = issue("invoice", "INV/{FY}/", april)
    assert {:ok, "INV/25-26/0002", "2025-26"} = issue("invoice", "INV/{FY}/", march)
    assert {:ok, "CN/25-26/0001", "2025-26"} = issue("credit", "CN/{FY}/", march)
    assert {:ok, "DN/25-26/0001", "2025-26"} = issue("debit", "DN/{FY}/", march)
    assert {:ok, "Q/25-26/0001", "2025-26"} = issue("quotation", "Q/{FY}/", march)
  end

  test "substitutes dates and preserves the separator and period for fixed prefixes" do
    march = ~D[2026-03-31]

    assert {:ok, "I/2025-26-0001"} = DocumentCounter.render("I/{FYYY}", march, 1, 4)
    assert {:ok, "I/2603/0001"} = DocumentCounter.render("I/{YY}{MM}/", march, 1, 4)
    assert {:ok, "INV-0001"} = DocumentCounter.render("INV", march, 1, 4)
    assert DocumentCounter.period_key("I/{YY}{MM}/", march) == "all"
    assert {:error, :invalid_document_number} = DocumentCounter.render("I/{UNKNOWN}", march, 1, 4)
    assert {:error, :legacy_series} = issue("invoice", "INV", march)
  end

  test "exhaustion and failed issuance leave the next number intact" do
    date = ~D[2026-04-01]
    prefix = "I1234567/{FY}/"

    Repo.insert!(%DocumentCounter{series: "quotation", period_key: "2026-27", next_number: 9})
    assert {:ok, "I1234567/26-27/9", "2026-27"} = issue("quotation", prefix, date, 0)
    assert {:error, :invalid_document_number} = issue("quotation", prefix, date, 0)
    assert Repo.get_by!(DocumentCounter, series: "quotation").next_number == 10

    assert {:error, :failed_insert} =
             Repo.transaction(fn ->
               assert {:ok, "I/26-27/0001", "2026-27"} =
                        DocumentCounter.allocate("invoice", "I/{FY}/", date, 4)

               Repo.rollback(:failed_insert)
             end)

    assert {:ok, "I/26-27/0001", "2026-27"} = issue("invoice", "I/{FY}/", date)
  end

  test "concurrent transactions allocate gap-free numbers for a new period" do
    business = Repo.business()
    date = ~D[2099-04-01]
    period = "2099-00"

    try do
      transactions =
        1..4
        |> Enum.map(fn _ ->
          Task.async(fn ->
            Sandbox.unboxed_run(Repo, fn ->
              Repo.with_business(business, fn -> issue("invoice", "INV/{FY}/", date) end)
            end)
          end)
        end)
        |> Task.await_many()

      assert Enum.sort(transactions) ==
               for(n <- 1..4, do: {:ok, "INV/99-00/000#{n}", period})
    after
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from counter in DocumentCounter, where: counter.period_key == ^period)
      end)
    end
  end

  test "keeps period counters across a backup restore" do
    date = ~D[2026-04-01]
    assert {:ok, "INV/26-27/0001", "2026-27"} = issue("invoice", "INV/{FY}/", date)
    backup = Backup.export_json()
    assert {:ok, %{document_counters: 1}} = Backup.restore_json(backup)
    assert {:ok, "INV/26-27/0002", "2026-27"} = issue("invoice", "INV/{FY}/", date)
  end

  defp issue(series, prefix, date, padding \\ 4) do
    {:ok, result} =
      Repo.transaction(fn -> DocumentCounter.allocate(series, prefix, date, padding) end)

    result
  end
end
