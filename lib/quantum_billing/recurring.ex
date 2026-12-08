defmodule QuantumBilling.Recurring do
  @moduledoc """
  Recurring billing profiles.

  `enqueue_due_profiles/0` runs daily and queues one job per due profile, so
  one failure doesn't block the rest. Double billing is prevented by job
  uniqueness and by advancing `next_run_date` in the invoice transaction.
  Deleting moves a profile to the Bin, where it stops billing.

  A profile keeps to its `anchor_day`, so one billed on the 31st returns to
  the 31st after February. When the sweep has missed cycles (the server was
  down), the next run bills each missed cycle, up to 12 at a time, dated
  the day it is issued and naming the cycle it is for. Resuming a paused
  profile skips the cycles that fell while it was paused.
  """

  import Ecto.Query, warn: false

  require Logger

  alias Ecto.Multi
  alias QuantumBilling.Audit
  alias QuantumBilling.CustomFields
  alias QuantumBilling.InvoiceNotifier
  alias QuantumBilling.Invoices
  alias QuantumBilling.Notifications
  alias QuantumBilling.Paging
  alias QuantumBilling.Recurring.RecurringProfile
  alias QuantumBilling.Repo
  alias QuantumBilling.Workers.RecurringInvoiceWorker

  @default_per_page 10
  @max_per_page 200

  # Missed cycles billed in one run; any beyond wait for the next day's run.
  @max_cycles_per_run 12

  @doc "Lists profiles, soonest first. Unbounded; the page uses `page/1`."
  def list_profiles do
    Repo.all(
      from p in RecurringProfile.kept(), order_by: [asc: p.next_run_date], preload: [:client]
    )
  end

  @doc "One page of profiles, soonest first."
  def page(opts \\ []) do
    per_page = opts |> Keyword.get(:per_page, @default_per_page) |> clamp(1, @max_per_page)

    result =
      RecurringProfile.kept()
      |> status_where(Keyword.get(opts, :status))
      # The id breaks ties so paging is stable.
      |> Paging.page(&order_by(&1, [p], asc: p.next_run_date, asc: p.id),
        page: Keyword.get(opts, :page, 1),
        per_page: per_page
      )

    %{result | rows: Repo.preload(result.rows, :client)}
  end

  defp status_where(query, status) when status in [nil, "", "All Status"], do: query
  defp status_where(query, status), do: where(query, [p], p.status == ^status)

  defp clamp(value, minimum, maximum) when is_integer(value),
    do: value |> max(minimum) |> min(maximum)

  defp clamp(_value, minimum, _maximum), do: minimum

  @doc "Gets a profile by id, raising when it does not exist or is in the Bin."
  def get_profile!(id) do
    RecurringProfile.kept()
    |> Repo.get!(id)
    |> Repo.preload(:client)
  end

  @doc "Gets a profile by id, or `nil`. A profile in the Bin is `nil` here."
  def get_profile(id), do: fetch_by_id(RecurringProfile.kept(), id)

  @doc "Gets a profile that is in the Bin, or `nil`."
  def get_deleted_profile(id), do: fetch_by_id(RecurringProfile.binned(), id)

  @doc "Profiles in the Bin, most recently binned first; `limit:` bounds the rows."
  def list_deleted_profiles(opts \\ []) do
    from(p in RecurringProfile.binned(),
      order_by: [desc: p.deleted_at, desc: p.id],
      preload: [:client]
    )
    |> Paging.bounded(opts)
    |> Repo.all()
  end

  @doc "How many profiles are in the Bin."
  def count_deleted_profiles, do: Repo.aggregate(RecurringProfile.binned(), :count)

  defp fetch_by_id(query, id) do
    case Integer.parse(to_string(id)) do
      {int_id, ""} ->
        case Repo.get(query, int_id) do
          nil -> nil
          profile -> Repo.preload(profile, :client)
        end

      _not_an_id ->
        nil
    end
  end

  @doc """
  Builds a changeset for a recurring profile.
  """
  def change_profile(%RecurringProfile{} = profile \\ %RecurringProfile{}, attrs \\ %{}) do
    RecurringProfile.changeset(profile, attrs)
  end

  @doc """
  Creates a recurring profile.
  """
  def create_profile(attrs) do
    %RecurringProfile{}
    |> RecurringProfile.changeset(attrs)
    |> Repo.insert()
    |> Audit.record(:recurring_profile_created, "RecurringProfile", &audit_opts/1)
  end

  @doc """
  Updates a recurring profile. Pausing and resuming are logged as such; a
  save that changes nothing is not logged.
  """
  def update_profile(
        %RecurringProfile{} = profile,
        attrs,
        today \\ QuantumBilling.Compliance.local_date()
      ) do
    changeset = RecurringProfile.changeset(profile, attrs)
    asked = Audit.changes(changeset, summarize: [:items_json])
    changeset = skip_paused_cycles(changeset, profile, today)
    changes = Audit.changes(changeset, summarize: [:items_json])

    action =
      case asked do
        %{"status" => %{"to" => "Paused"}} when map_size(asked) == 1 ->
          :recurring_profile_paused

        %{"status" => %{"to" => "Active"}} when map_size(asked) == 1 ->
          :recurring_profile_resumed

        _other ->
          :recurring_profile_updated
      end

    changeset
    |> Repo.update()
    |> Audit.record(action, "RecurringProfile", fn updated ->
      if changes == %{}, do: :skip, else: [changes: changes] ++ audit_opts(updated)
    end)
  end

  # A paused profile bills nothing for the cycles that fell while it was
  # paused: on resuming, its next run moves to the first cycle from today.
  defp skip_paused_cycles(changeset, %RecurringProfile{status: "Paused"} = profile, today) do
    next = Ecto.Changeset.get_field(changeset, :next_run_date)

    if Ecto.Changeset.get_change(changeset, :status) == "Active" and is_struct(next, Date) and
         Date.compare(next, today) == :lt do
      frequency = Ecto.Changeset.get_field(changeset, :frequency)
      anchor = Ecto.Changeset.get_field(changeset, :anchor_day) || profile.anchor_day

      Ecto.Changeset.put_change(
        changeset,
        :next_run_date,
        first_cycle_from(next, frequency, anchor, today)
      )
    else
      changeset
    end
  end

  defp skip_paused_cycles(changeset, _profile, _today), do: changeset

  defp first_cycle_from(date, frequency, anchor, today) do
    if Date.compare(date, today) == :lt,
      do: first_cycle_from(advance_date(date, frequency, anchor), frequency, anchor, today),
      else: date
  end

  @doc """
  Moves a profile to the Bin. It stops billing; its schedule is kept.

  `opts` may carry `:user_id` for the audit entry.
  """
  def delete_profile(%RecurringProfile{} = profile, opts \\ []) do
    profile
    |> RecurringProfile.bin_changeset()
    |> Repo.update()
    |> audited(:bin_recurring_profile, opts)
  end

  @doc "Restores a profile. If overdue, it bills once on the next sweep."
  def restore_profile(%RecurringProfile{} = profile, opts \\ []) do
    profile
    |> RecurringProfile.restore_changeset()
    |> Repo.update()
    |> audited(:restore_recurring_profile, opts)
  end

  @doc "Deletes a binned profile for good. Its invoices are untouched."
  def purge_profile(profile, opts \\ [])

  def purge_profile(%RecurringProfile{deleted_at: nil}, _opts), do: {:error, :not_in_bin}

  def purge_profile(%RecurringProfile{} = profile, opts) do
    profile
    |> Repo.delete()
    |> audited(:purge_recurring_profile, opts)
  end

  defp audited({:ok, profile} = result, action, opts) do
    Audit.log_event(
      action,
      "RecurringProfile",
      profile.id,
      [user_id: Keyword.get(opts, :user_id)] ++ audit_opts(profile)
    )

    result
  end

  defp audited({:error, _changeset} = result, _action, _opts), do: result

  defp audit_opts(%RecurringProfile{} = profile),
    do: [label: profile.title, details: %{title: profile.title, frequency: profile.frequency}]

  @doc "Profiles due to bill on `date`. Profiles of binned clients are skipped."
  def due_profiles(date \\ Date.utc_today()) do
    Repo.all(
      from p in RecurringProfile.kept(),
        left_join: c in assoc(p, :client),
        where: p.status == "Active" and p.next_run_date <= ^date,
        where: is_nil(c.deleted_at),
        order_by: [asc: p.next_run_date, asc: p.id],
        preload: [:client]
    )
  end

  @doc "Queues one billing job per due profile and returns the count."
  def enqueue_due_profiles(date \\ Date.utc_today()) do
    date
    |> due_profiles()
    |> Enum.reduce(0, fn profile, queued ->
      case %{"profile_id" => profile.id} |> RecurringInvoiceWorker.new() |> Oban.insert() do
        # Already queued by an earlier sweep.
        {:ok, %Oban.Job{conflict?: true}} ->
          queued

        {:ok, _job} ->
          queued + 1

        {:error, reason} ->
          Logger.error("[Recurring] could not queue profile #{profile.id}: #{inspect(reason)}")

          queued
      end
    end)
  end

  @doc "Bills every due profile inline. For consoles and tests."
  def process_due_profiles(date \\ Date.utc_today()) do
    date
    |> due_profiles()
    |> Enum.map(&process_profile(&1, date))
  end

  @doc """
  Issues a profile's invoices for every cycle due by `today` (at most
  #{@max_cycles_per_run} in one run) and advances its schedule.

  Returns `{:ok, invoice}` with the last invoice issued, `{:skip, reason}` or
  `{:error, reason}`. If a later cycle fails, the cycles already billed stay
  billed and the error is returned.
  """
  def process_profile(profile, today \\ Date.utc_today())

  # Binned after the sweep queued it.
  def process_profile(%RecurringProfile{deleted_at: %DateTime{}}, _today) do
    {:skip, :deleted}
  end

  def process_profile(%RecurringProfile{status: status}, _today) when status != "Active" do
    {:skip, :not_active}
  end

  def process_profile(%RecurringProfile{} = profile, today) do
    profile = Repo.preload(profile, :client)

    cond do
      is_nil(profile.next_run_date) ->
        {:skip, :no_schedule}

      Date.compare(profile.next_run_date, today) == :gt ->
        {:skip, :not_due}

      is_nil(profile.client) ->
        {:skip, :client_missing}

      not is_nil(profile.client.deleted_at) ->
        {:skip, :client_deleted}

      true ->
        bill_due_cycles(profile, today, [])
    end
  end

  defp bill_due_cycles(%RecurringProfile{} = profile, today, issued) do
    due? = Date.compare(profile.next_run_date, today) != :gt

    if due? and length(issued) < @max_cycles_per_run do
      case bill(profile, today) do
        {:ok, invoice, profile} ->
          bill_due_cycles(profile, today, [invoice | issued])

        # Another run billed this cycle first.
        {:error, :already_billed} when issued == [] ->
          {:skip, :already_billed}

        {:error, :already_billed} ->
          notify_catch_up(profile, issued)
          {:ok, hd(issued)}

        {:error, reason} ->
          notify_catch_up(profile, issued)
          {:error, reason}
      end
    else
      notify_catch_up(profile, issued)
      {:ok, hd(issued)}
    end
  end

  defp bill(%RecurringProfile{} = profile, today) do
    client = profile.client
    cycle = profile.next_run_date

    # The profile row is locked and must still be due for this cycle, so a
    # second runner holding the same profile stops before issuing anything.
    Multi.new()
    |> Multi.run(:due, fn repo, _changes ->
      query =
        from p in RecurringProfile,
          where: p.id == ^profile.id and p.next_run_date == ^cycle,
          lock: "FOR UPDATE"

      if repo.exists?(query), do: {:ok, cycle}, else: {:error, :already_billed}
    end)
    |> Multi.run(:invoice, fn _repo, _changes ->
      Invoices.create_invoice(invoice_attrs(profile, client, today))
    end)
    # Same transaction as the invoice, so a cycle is never billed twice.
    |> Multi.run(:profile, fn repo, _changes ->
      next = advance_date(cycle, profile.frequency, profile.anchor_day)

      repo.update_all(from(p in RecurringProfile, where: p.id == ^profile.id),
        set: [next_run_date: next, updated_at: DateTime.utc_now(:second)]
      )

      {:ok, %{profile | next_run_date: next}}
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{invoice: invoice, profile: advanced}} ->
        maybe_queue_email(profile, client, invoice)
        {:ok, invoice, advanced}

      {:error, _step, reason, _changes} ->
        {:error, reason}
    end
  end

  defp notify_catch_up(%RecurringProfile{} = profile, issued) when length(issued) > 1 do
    numbers = issued |> Enum.reverse() |> Enum.map_join(", ", & &1.invoice_number)

    Notifications.notify(%{
      kind: "invoice",
      title: "#{length(issued)} missed cycles billed for #{profile.title}",
      body: "Recurring billing caught up on cycles it had missed: #{numbers}.",
      path: "/recurring",
      dedupe_key: "recurring_catch_up:#{profile.id}:#{hd(issued).id}"
    })

    :ok
  end

  defp notify_catch_up(_profile, _issued), do: :ok

  # Queued, not sent: a mail failure must not roll back the billing.
  defp maybe_queue_email(%RecurringProfile{auto_send_email: true}, client, invoice) do
    if is_binary(client.email) and String.trim(client.email) != "" do
      case InvoiceNotifier.deliver_invoice_pdf_async(client.email, invoice) do
        {:ok, _delivery} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "[Recurring] invoice #{invoice.invoice_number} could not be queued for " <>
              "email: #{inspect(reason)}"
          )
      end
    end
  end

  defp maybe_queue_email(_profile, _client, _invoice), do: :ok

  defp invoice_attrs(%RecurringProfile{} = profile, client, today) do
    %{
      client_id: client.id,
      client_name: client.name,
      client_gstin: client.gstin,
      client_email: client.email,
      client_state: client.billing_state,
      client_billing_address: billing_address(client),
      place_of_supply: client.billing_state,
      invoice_date: today,
      due_date: Date.add(today, client.payment_terms_days || 30),
      remarks: remarks(profile, today),
      items: items(profile),
      custom_fields: carried_fields(profile),
      custom_fields_system: true
    }
  end

  # Profile values go to the invoice fields with the same key and type.
  defp carried_fields(%RecurringProfile{custom_fields: values}) when values in [nil, %{}], do: %{}

  defp carried_fields(%RecurringProfile{custom_fields: values}) do
    CustomFields.carry_over(
      values,
      CustomFields.active_definitions("recurring_profile"),
      CustomFields.active_definitions("invoice"),
      QuantumBilling.Settings.currency_code()
    )
  end

  defp billing_address(client) do
    [client.billing_line1, client.billing_line2, client.billing_city, client.billing_state]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(", ")
    |> then(fn address ->
      case client.billing_pin do
        pin when is_binary(pin) and pin != "" -> address <> " - " <> pin
        _no_pin -> address
      end
    end)
  end

  # A profile with no items bills a single line for its title.
  defp items(%RecurringProfile{items_json: json, title: title}) do
    case Jason.decode(json || "[]") do
      {:ok, [_ | _] = parsed} ->
        parsed

      _empty_or_invalid ->
        [
          %{
            "description" => title,
            "hsn_sac" => "998314",
            "quantity" => 1,
            "unit" => "Nos",
            "rate" => 10_000,
            "tax_rate" => 18,
            "position" => 1
          }
        ]
    end
  end

  # A cycle billed late says which cycle it is for; the invoice itself is
  # dated the day it is issued.
  defp remarks(%RecurringProfile{} = profile, today) do
    base = "Generated automatically from recurring profile: #{profile.title}"

    if Date.compare(profile.next_run_date, today) == :lt,
      do: base <> " (billing cycle of #{Calendar.strftime(profile.next_run_date, "%d %b %Y")})",
      else: base
  end

  @doc """
  The next billing date after `date`, stepping calendar months and keeping to
  `anchor_day` (the day of the month the profile bills on): with an anchor
  of 31, 31 Jan → 28 Feb → 31 Mar. Without an anchor, `date`'s own day is used.
  """
  def advance_date(date, frequency, anchor_day \\ nil)

  def advance_date(%Date{} = date, frequency, anchor_day) do
    add_months(date, months(frequency), anchor_day || date.day)
  end

  defp months("Quarterly"), do: 3
  defp months("Annually"), do: 12
  defp months(_monthly_or_unknown), do: 1

  defp add_months(%Date{} = date, months, anchor_day) do
    total = date.year * 12 + (date.month - 1) + months
    year = div(total, 12)
    month = rem(total, 12) + 1
    day = min(anchor_day, Date.days_in_month(Date.new!(year, month, 1)))

    Date.new!(year, month, day)
  end
end
