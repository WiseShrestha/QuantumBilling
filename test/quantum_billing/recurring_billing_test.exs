defmodule QuantumBilling.RecurringBillingTest do
  use QuantumBilling.DataCase, async: true

  alias QuantumBilling.Audit
  alias QuantumBilling.Clients
  alias QuantumBilling.Invoices
  alias QuantumBilling.Mail
  alias QuantumBilling.Recurring
  alias QuantumBilling.Recurring.RecurringProfile
  alias QuantumBilling.Workers.RecurringInvoiceWorker

  defp client_fixture(attrs \\ %{}) do
    {:ok, client} =
      Clients.create_client(
        Map.merge(
          %{
            client_type: "Registered Business",
            name: "Acme Corp",
            gstin: "27AAACA1234A1Z5",
            phone: "9876543210",
            email: "billing@acme.test",
            billing_line1: "Main St",
            billing_city: "Mumbai",
            billing_state: "Maharashtra (27)",
            billing_pin: "400001"
          },
          attrs
        )
      )

    client
  end

  defp profile_fixture(client, attrs \\ %{}) do
    {:ok, profile} =
      Recurring.create_profile(
        Map.merge(
          %{
            title: "Monthly Retainer",
            frequency: "Monthly",
            next_run_date: Date.utc_today(),
            client_id: client.id,
            auto_send_email: false
          },
          attrs
        )
      )

    profile
  end

  describe "advance_date/3" do
    test "steps by calendar months, not by 30 days" do
      assert Recurring.advance_date(~D[2026-01-31], "Monthly") == ~D[2026-02-28]
      assert Recurring.advance_date(~D[2026-01-15], "Quarterly") == ~D[2026-04-15]
      assert Recurring.advance_date(~D[2026-01-15], "Annually") == ~D[2027-01-15]
    end

    test "lands on the last day of a shorter month" do
      assert Recurring.advance_date(~D[2026-08-31], "Monthly") == ~D[2026-09-30]
      assert Recurring.advance_date(~D[2024-01-31], "Monthly") == ~D[2024-02-29]
    end

    test "returns to the anchor day after a shorter month" do
      assert Recurring.advance_date(~D[2026-02-28], "Monthly", 31) == ~D[2026-03-31]
      assert Recurring.advance_date(~D[2026-03-31], "Monthly", 31) == ~D[2026-04-30]
      assert Recurring.advance_date(~D[2026-04-30], "Monthly", 31) == ~D[2026-05-31]
      assert Recurring.advance_date(~D[2026-02-28], "Monthly", 30) == ~D[2026-03-30]
      assert Recurring.advance_date(~D[2025-11-30], "Quarterly", 31) == ~D[2026-02-28]
      assert Recurring.advance_date(~D[2026-02-28], "Quarterly", 31) == ~D[2026-05-31]
      assert Recurring.advance_date(~D[2024-02-29], "Annually", 29) == ~D[2025-02-28]
      assert Recurring.advance_date(~D[2025-02-28], "Annually", 29) == ~D[2026-02-28]
    end

    test "a month-end schedule keeps to the end of every month" do
      dates =
        Enum.scan(1..5, ~D[2026-01-31], fn _step, date ->
          Recurring.advance_date(date, "Monthly", 31)
        end)

      assert dates == [
               ~D[2026-02-28],
               ~D[2026-03-31],
               ~D[2026-04-30],
               ~D[2026-05-31],
               ~D[2026-06-30]
             ]
    end

    test "without an anchor, the date's own day is kept" do
      assert Recurring.advance_date(~D[2026-02-28], "Monthly") == ~D[2026-03-28]
      assert Recurring.advance_date(~D[2026-01-15], "Monthly", nil) == ~D[2026-02-15]
    end

    test "a year of monthly billing issues twelve invoices, not thirteen" do
      dates =
        Enum.reduce(1..12, {~D[2026-01-01], []}, fn _step, {date, acc} ->
          next = Recurring.advance_date(date, "Monthly")
          {next, [next | acc]}
        end)
        |> elem(1)

      assert length(Enum.uniq(dates)) == 12
      assert List.first(dates) == ~D[2027-01-01]
    end
  end

  describe "process_profile/2" do
    test "issues the invoice and moves the schedule in one step" do
      client = client_fixture()
      profile = profile_fixture(client)
      today = Date.utc_today()

      assert {:ok, invoice} = Recurring.process_profile(profile, today)

      assert invoice.client_name == "Acme Corp"
      assert invoice.client_email == "billing@acme.test"
      assert invoice.remarks =~ "Monthly Retainer"
      assert invoice.invoice_date == today

      assert Recurring.get_profile!(profile.id).next_run_date ==
               Recurring.advance_date(today, "Monthly")
    end

    test "skips a profile whose schedule has already moved on" do
      client = client_fixture()
      profile = profile_fixture(client, %{next_run_date: Date.add(Date.utc_today(), 5)})

      assert {:skip, :not_due} = Recurring.process_profile(profile)
    end

    test "skips a paused profile" do
      client = client_fixture()
      profile = profile_fixture(client, %{status: "Paused"})

      assert {:skip, :not_active} = Recurring.process_profile(profile)
    end

    test "queues the invoice email instead of sending it inline" do
      client = client_fixture()
      profile = profile_fixture(client, %{auto_send_email: true})

      assert {:ok, invoice} = Recurring.process_profile(profile)

      assert [delivery] = Mail.list_recent_deliveries()
      assert delivery.invoice_id == invoice.id
      assert delivery.to_email == "billing@acme.test"
    end

    test "bills the stored line items when there are any" do
      client = client_fixture()

      items =
        Jason.encode!([
          %{
            "description" => "Support hours",
            "hsn_sac" => "998313",
            "quantity" => 4,
            "unit" => "Hrs",
            "rate" => 2_500,
            "tax_rate" => 18,
            "position" => 1
          }
        ])

      profile = profile_fixture(client, %{items_json: items})

      assert {:ok, invoice} = Recurring.process_profile(profile)

      invoice = Repo.preload(invoice, :items)
      assert [item] = invoice.items
      assert item.description == "Support hours"
      # Stored rates are rupees, read through the same cast as the form: 4 × ₹2,500.
      assert item.amount == 1_000_000
    end
  end

  describe "anchor day" do
    test "is taken from the chosen date" do
      client = client_fixture()
      profile = profile_fixture(client, %{next_run_date: ~D[2026-01-31]})

      assert profile.anchor_day == 31
      assert RecurringProfile.month_end?(profile)
      assert profile_fixture(client, %{next_run_date: ~D[2026-01-15]}).anchor_day == 15
    end

    test "\"last day of the month\" moves the date to its month's end" do
      client = client_fixture()
      profile = profile_fixture(client, %{next_run_date: ~D[2026-02-10], month_end: "true"})

      assert profile.next_run_date == ~D[2026-02-28]
      assert profile.anchor_day == 31
    end

    test "a profile starting 31 Jan bills on 28 Feb, 31 Mar, 30 Apr and 31 May" do
      client = client_fixture()
      profile = profile_fixture(client, %{next_run_date: ~D[2026-01-31]})

      dates =
        Enum.map([~D[2026-01-31], ~D[2026-02-28], ~D[2026-03-31], ~D[2026-04-30]], fn day ->
          assert {:ok, invoice} =
                   Recurring.process_profile(Recurring.get_profile!(profile.id), day)

          assert invoice.invoice_date == day
          Recurring.get_profile!(profile.id).next_run_date
        end)

      assert dates == [~D[2026-02-28], ~D[2026-03-31], ~D[2026-04-30], ~D[2026-05-31]]
    end

    test "a profile on the 15th is unchanged" do
      client = client_fixture()
      profile = profile_fixture(client, %{next_run_date: ~D[2026-01-15]})

      assert {:ok, _invoice} = Recurring.process_profile(profile, ~D[2026-01-15])
      assert Recurring.get_profile!(profile.id).next_run_date == ~D[2026-02-15]
    end

    test "a profile without one (from an older backup) keeps its date's day" do
      client = client_fixture()
      profile = profile_fixture(client, %{next_run_date: ~D[2026-02-28]})
      Repo.update_all(RecurringProfile, set: [anchor_day: nil])

      assert {:ok, _invoice} =
               Recurring.process_profile(Recurring.get_profile!(profile.id), ~D[2026-02-28])

      assert Recurring.get_profile!(profile.id).next_run_date == ~D[2026-03-28]
    end
  end

  describe "missed cycles" do
    test "are each billed in one run, dated the day they are issued" do
      client = client_fixture()
      today = ~D[2026-05-02]
      profile = profile_fixture(client, %{next_run_date: ~D[2026-01-31]})

      assert {:ok, last} = Recurring.process_profile(profile, today)

      invoices =
        Enum.map(Enum.sort_by(Invoices.list_invoices(), & &1.id), &Invoices.get_invoice!(&1.id))

      assert length(invoices) == 4
      assert List.last(invoices).id == last.id
      assert Enum.all?(invoices, &(&1.invoice_date == today))

      assert Enum.map(invoices, & &1.remarks) == [
               "Generated automatically from recurring profile: Monthly Retainer (billing cycle of 31 Jan 2026)",
               "Generated automatically from recurring profile: Monthly Retainer (billing cycle of 28 Feb 2026)",
               "Generated automatically from recurring profile: Monthly Retainer (billing cycle of 31 Mar 2026)",
               "Generated automatically from recurring profile: Monthly Retainer (billing cycle of 30 Apr 2026)"
             ]

      assert Recurring.get_profile!(profile.id).next_run_date == ~D[2026-05-31]
    end

    test "tell the owner how many were billed" do
      client = client_fixture()
      profile = profile_fixture(client, %{next_run_date: ~D[2026-01-15]})

      assert {:ok, _invoice} = Recurring.process_profile(profile, ~D[2026-03-20])

      assert [notification] =
               Enum.filter(QuantumBilling.Notifications.recent(), &(&1.path == "/recurring"))

      assert notification.title == "3 missed cycles billed for Monthly Retainer"
      assert notification.body =~ "INV-0001, INV-0002, INV-0003"
    end

    test "are billed at most twelve at a time" do
      client = client_fixture()
      profile = profile_fixture(client, %{next_run_date: ~D[2024-01-10]})

      assert {:ok, _invoice} = Recurring.process_profile(profile, ~D[2026-01-20])

      assert length(Invoices.list_invoices()) == 12
      assert Recurring.get_profile!(profile.id).next_run_date == ~D[2025-01-10]
    end

    test "are never billed twice, even when the run repeats the same day" do
      client = client_fixture()
      profile = profile_fixture(client, %{next_run_date: ~D[2026-03-15]})

      assert {:ok, _invoice} = Recurring.process_profile(profile, ~D[2026-04-20])

      assert {:skip, :not_due} =
               Recurring.process_profile(Recurring.get_profile!(profile.id), ~D[2026-04-20])

      # A runner still holding the old struct finds the cycle already billed.
      assert {:skip, :already_billed} = Recurring.process_profile(profile, ~D[2026-04-20])

      assert length(Invoices.list_invoices()) == 2
    end

    test "that fell while a profile was paused are skipped when it is resumed" do
      client = client_fixture()
      profile = profile_fixture(client, %{next_run_date: ~D[2026-01-31], status: "Paused"})

      assert {:ok, resumed} =
               Recurring.update_profile(profile, %{status: "Active"}, ~D[2026-05-10])

      assert resumed.next_run_date == ~D[2026-05-31]
      assert resumed.anchor_day == 31

      assert Enum.any?(
               Audit.list_audit_logs(),
               &(&1.action == "recurring_profile_resumed" and
                   &1.resource_id == to_string(profile.id))
             )
    end

    test "are not skipped by resuming a profile that is not overdue" do
      client = client_fixture()
      profile = profile_fixture(client, %{next_run_date: ~D[2026-06-15], status: "Paused"})

      assert {:ok, resumed} =
               Recurring.update_profile(profile, %{status: "Active"}, ~D[2026-05-10])

      assert resumed.next_run_date == ~D[2026-06-15]
    end
  end

  describe "enqueue_due_profiles/1" do
    test "queues one job per due profile and skips the rest" do
      client = client_fixture()
      profile_fixture(client)

      profile_fixture(client, %{
        title: "Not due yet",
        next_run_date: Date.add(Date.utc_today(), 7)
      })

      profile_fixture(client, %{title: "Paused", status: "Paused"})

      assert Recurring.enqueue_due_profiles() == 1
    end

    test "the sweep reports how many it queued" do
      client = client_fixture()
      profile_fixture(client, %{title: "Due now"})

      assert {:ok, %{processed_count: count}} =
               RecurringInvoiceWorker.perform(%Oban.Job{args: %{"business_id" => 1}})

      assert is_integer(count)
    end

    test "a job for a profile that no longer exists is discarded, not retried" do
      assert :discard =
               RecurringInvoiceWorker.perform(%Oban.Job{args: %{"profile_id" => 0}})
    end
  end

  describe "a profile in the Bin" do
    test "leaves the list without being lost" do
      client = client_fixture()
      kept = profile_fixture(client, %{title: "Kept"})
      gone = profile_fixture(client, %{title: "Binned"})

      assert {:ok, binned} = Recurring.delete_profile(gone)
      assert %DateTime{} = binned.deleted_at

      assert Enum.map(Recurring.list_profiles(), & &1.id) == [kept.id]
      assert %{rows: [row]} = Recurring.page()
      assert row.id == kept.id

      assert Recurring.get_profile(gone.id) == nil
      assert_raise Ecto.NoResultsError, fn -> Recurring.get_profile!(gone.id) end

      assert [%{id: id, client: %{name: "Acme Corp"}}] = Recurring.list_deleted_profiles()
      assert id == gone.id
      assert Recurring.get_deleted_profile(gone.id).title == "Binned"
      assert Recurring.get_deleted_profile(kept.id) == nil
      assert Recurring.get_deleted_profile("not-an-id") == nil
    end

    # The read that matters most: a profile somebody deleted must not go on
    # raising invoices against the client.
    test "stops billing" do
      client = client_fixture()
      profile = profile_fixture(client)
      {:ok, binned} = Recurring.delete_profile(profile)

      assert Recurring.due_profiles() == []
      assert Recurring.enqueue_due_profiles() == 0
      assert Recurring.process_due_profiles() == []

      # A job queued just before the profile was binned finds nothing to bill,
      # and a caller that still holds the struct is turned away as well.
      assert :discard =
               RecurringInvoiceWorker.perform(%Oban.Job{args: %{"profile_id" => profile.id}})

      assert {:skip, :deleted} = Recurring.process_profile(binned)
      assert Invoices.list_invoices() == []
    end

    test "is billed again once it is restored" do
      client = client_fixture()
      {:ok, binned} = client |> profile_fixture() |> Recurring.delete_profile()

      assert {:ok, restored} = Recurring.restore_profile(binned)
      assert restored.deleted_at == nil

      assert Recurring.list_deleted_profiles() == []
      assert Enum.map(Recurring.due_profiles(), & &1.id) == [restored.id]
      assert Recurring.enqueue_due_profiles() == 1
    end

    test "can be deleted for good, and only from the Bin" do
      client = client_fixture()
      profile = profile_fixture(client)

      assert {:error, :not_in_bin} = Recurring.purge_profile(profile)
      assert Repo.get(RecurringProfile, profile.id)

      {:ok, binned} = Recurring.delete_profile(profile)

      assert {:ok, _purged} = Recurring.purge_profile(binned)
      refute Repo.get(RecurringProfile, profile.id)
      assert Recurring.list_deleted_profiles() == []
    end

    test "each step is written to the audit trail" do
      client = client_fixture()
      profile = profile_fixture(client)

      {:ok, binned} = Recurring.delete_profile(profile)
      {:ok, restored} = Recurring.restore_profile(binned)
      {:ok, binned} = Recurring.delete_profile(restored)
      {:ok, _purged} = Recurring.purge_profile(binned)

      actions =
        Audit.list_audit_logs()
        |> Enum.filter(&(&1.resource_type == "RecurringProfile"))
        |> Enum.map(& &1.action)
        |> Enum.sort()

      assert actions == [
               "bin_recurring_profile",
               "bin_recurring_profile",
               "purge_recurring_profile",
               "recurring_profile_created",
               "restore_recurring_profile"
             ]
    end
  end
end
