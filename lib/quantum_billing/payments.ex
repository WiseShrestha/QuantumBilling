defmodule QuantumBilling.Payments do
  @moduledoc "Payment links, UPI QR payloads and Razorpay reconciliation."

  alias QuantumBilling.Invoices
  alias QuantumBilling.Invoices.Invoice
  alias QuantumBilling.Payments.RazorpayClient
  alias QuantumBilling.InvoiceNotifier
  alias QuantumBilling.Audit
  alias QuantumBilling.Compliance
  alias QuantumBilling.CreditNotes.CreditNote
  alias QuantumBilling.Money
  alias QuantumBilling.Notifications
  alias QuantumBilling.Payments.InvoicePayment
  alias QuantumBilling.Repo
  alias QuantumBilling.Settings
  alias QuantumBilling.Settings.Organization
  alias QuantumBilling.Webhooks
  alias QuantumBillingWeb.Format

  import Ecto.Query, only: [from: 2]

  # A customer who bears the gateway fee pays a little over the total (about
  # 2-3.5% with GST). Anything beyond this is not that, so it is not applied.
  @overpayment_tolerance_percent 5

  @doc """
  The secret that verifies Razorpay webhooks delivered to `business`'s URL:
  `{:ok, secret}`, or `{:error, :not_configured}`.

  Each business's own, so knowing one firm's secret signs nothing for another.
  Only business 1, the one the legacy unslugged URL reaches, falls back to the
  server-wide `RAZORPAY_WEBHOOK_SECRET` while it has none of its own.
  """
  def webhook_secret(%{id: business_id} = business) do
    organization = Repo.with_business(business, &Settings.get_organization/0)

    cond do
      Organization.razorpay_webhook_secret_set?(organization) ->
        {:ok, organization.razorpay_webhook_secret}

      business_id == 1 and present?(System.get_env("RAZORPAY_WEBHOOK_SECRET")) ->
        {:ok, System.get_env("RAZORPAY_WEBHOOK_SECRET")}

      true ->
        {:error, :not_configured}
    end
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  @doc """
  `url` if it is safe to link a customer to (`https://`, a host, no credentials), else `nil`.

  Checked where it is used, since it lands in a redirect and an `href`.
  """
  def safe_payment_url(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil}}
      when is_binary(host) and host != "" ->
        url

      _other ->
        nil
    end
  end

  def safe_payment_url(_url), do: nil

  @doc "Whether the invoice can still be paid at all: not once it is paid, credited or cancelled."
  def open_for_payment?(%Invoice{status: status}),
    do: status not in ["Paid", "Credited", "Cancelled"]

  @doc "Whether Razorpay and UPI can collect this invoice: they take INR only."
  def online_payable?(%Invoice{currency: currency}), do: currency in [nil, "INR"]

  @doc "What to show instead of a payment option for another currency."
  def unavailable_message(%Invoice{currency: currency}),
    do: "Online payment not available for #{currency}"

  @doc """
  Generates a dynamic payment link and UPI QR payload for an invoice, for
  its balance due.

  Refused with `:already_paid`, `:credited`, `:cancelled` or `:unsupported_currency`.
  """
  def generate_payment_link(%Invoice{} = invoice) do
    balance = balance_due(invoice)

    cond do
      invoice.status == "Paid" -> {:error, :already_paid}
      invoice.status == "Credited" -> {:error, :credited}
      invoice.status == "Cancelled" -> {:error, :cancelled}
      not online_payable?(invoice) -> {:error, :unsupported_currency}
      balance <= 0 -> {:error, :already_paid}
      true -> create_payment_link(invoice, balance)
    end
  end

  defp create_payment_link(invoice, balance) do
    case RazorpayClient.create_payment_link(invoice, balance) do
      {:ok, %{link_id: link_id, short_url: url}} ->
        changeset =
          Ecto.Changeset.change(invoice, %{
            razorpay_payment_link_id: link_id,
            razorpay_payment_url: url
          })

        case Repo.update(changeset) do
          {:ok, updated} ->
            Audit.log_event(:generate_payment_link, "Invoice", updated.id,
              details: %{payment_link: url}
            )

            {:ok, updated}

          {:error, cs} ->
            {:error, cs}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Processes a Razorpay payment webhook and reconciles the invoice.

  A valid signature doesn't prove the payment is for this invoice, so the full
  amount, currency and payment link are checked first. A mismatch is rejected,
  audited and raised with the owner.
  """
  def process_razorpay_webhook(%{"event" => "payment_link.paid", "payload" => payload}) do
    payment_link = get_in(payload, ["payment_link", "entity"]) || %{}
    payment = get_in(payload, ["payment", "entity"]) || %{}

    # A link for a balance has its own reference id (Razorpay wants each one
    # unique), so the invoice number in its notes comes first.
    ref_id = get_in(payment_link, ["notes", "invoice_number"]) || payment_link["reference_id"]
    payment_id = payment["id"] || payment_link["id"]

    received = %{
      amount: payment_link["amount_paid"] || payment["amount"],
      currency: payment_link["currency"] || payment["currency"],
      link_id: payment_link["id"]
    }

    with %Invoice{} = invoice <- ref_id && invoice_for_payment(ref_id),
         :ok <- verify_payment(invoice, received, payment_id) do
      reconcile_payment(invoice, payment_id, received.amount, [])
    else
      nil -> {:error, :invoice_not_found}
      {:error, _reason} = error -> error
    end
  end

  def process_razorpay_webhook(%{"event" => "payment.captured", "payload" => payload}) do
    payment = get_in(payload, ["payment", "entity"]) || %{}
    received = %{amount: payment["amount"], currency: payment["currency"]}

    with number when is_binary(number) <- captured_invoice_number(payment),
         %Invoice{} = invoice <- invoice_for_payment(number),
         :ok <- verify_payment(invoice, received, payment["id"]) do
      reconcile_payment(invoice, payment["id"], received.amount, [])
    else
      {:error, _reason} = error -> error
      _not_found -> {:error, :invoice_not_found}
    end
  end

  def process_razorpay_webhook(_other), do: {:ok, :ignored}

  # The notes set on the payment link name the invoice exactly; the description
  # is free text, so it is only a fallback, and the amount check still applies.
  defp captured_invoice_number(payment) do
    case payment["notes"] do
      %{"invoice_number" => number} when is_binary(number) and number != "" ->
        number

      _no_notes ->
        case Regex.run(~r/INV-\d+/, payment["description"] || "") do
          [number] -> number
          _ -> nil
        end
    end
  end

  # Its link may still be paid; the money has to go back, not into the books.
  defp verify_payment(%Invoice{status: "Cancelled"} = invoice, received, payment_id),
    do: reject_payment(invoice, :invoice_cancelled, received, payment_id)

  # Credit notes already cover it; a payment now is owed back to the client.
  defp verify_payment(%Invoice{status: "Credited"} = invoice, received, payment_id),
    do: reject_payment(invoice, :invoice_credited, received, payment_id)

  defp verify_payment(%Invoice{} = invoice, received, payment_id) do
    if recorded?(payment_id),
      # A redelivery: reconcile_payment/4 recognises it and changes nothing.
      do: :ok,
      else: verify_new_payment(invoice, received, payment_id)
  end

  # The link asks for the balance due, so that is what a payment must cover.
  defp verify_new_payment(%Invoice{} = invoice, received, payment_id) do
    expected_amount = balance_due(invoice)
    expected_currency = invoice.currency || "INR"
    ceiling = expected_amount + div(expected_amount * @overpayment_tolerance_percent, 100)

    cond do
      expected_amount <= 0 ->
        reject_payment(invoice, :already_paid, received, payment_id)

      not is_integer(received.amount) or received.amount < expected_amount or
          received.amount > ceiling ->
        reject_payment(invoice, :amount_mismatch, received, payment_id)

      received.currency != expected_currency ->
        reject_payment(invoice, :currency_mismatch, received, payment_id)

      invoice.razorpay_payment_link_id not in [nil, ""] and
        Map.has_key?(received, :link_id) and
          received.link_id != invoice.razorpay_payment_link_id ->
        reject_payment(invoice, :unknown_payment_link, received, payment_id)

      true ->
        :ok
    end
  end

  defp recorded?(payment_id) when is_binary(payment_id),
    do: Repo.exists?(from p in InvoicePayment, where: p.razorpay_payment_id == ^payment_id)

  defp recorded?(_no_id), do: false

  defp reject_payment(%Invoice{} = invoice, reason, received, payment_id) do
    Audit.log_event(:payment_rejected, "Invoice", invoice.id,
      details: %{
        reason: reason,
        payment_id: payment_id,
        expected_amount: balance_due(invoice),
        expected_currency: invoice.currency || "INR",
        received_amount: received.amount,
        received_currency: received.currency,
        payment_link_id: received[:link_id]
      }
    )

    {title, body} = rejection_message(invoice, reason, payment_id || "unknown")

    Notifications.notify(%{
      kind: "payment",
      severity: "error",
      title: title,
      body: body,
      path: "/invoices/#{invoice.id}",
      dedupe_key: "payment_rejected:#{payment_id || "invoice-#{invoice.id}"}"
    })

    {:error, reason}
  end

  defp rejection_message(invoice, :invoice_cancelled, payment_id) do
    {"Payment received for cancelled #{invoice.invoice_number}",
     "Not applied, as the invoice is cancelled. Refund payment #{payment_id} in Razorpay."}
  end

  defp rejection_message(invoice, :invoice_credited, payment_id) do
    {"Payment received for credited #{invoice.invoice_number}",
     "Not applied, as credit notes already cover the invoice. Refund payment #{payment_id} in Razorpay."}
  end

  defp rejection_message(invoice, :already_paid, payment_id) do
    {"Payment received for paid #{invoice.invoice_number}",
     "Not applied, as nothing is owed on the invoice. Refund payment #{payment_id} in Razorpay."}
  end

  defp rejection_message(invoice, reason, payment_id) do
    {"Payment for #{invoice.invoice_number} did not match the invoice",
     "Not marked paid (#{reason}). Review payment #{payment_id} in Razorpay."}
  end

  @doc """
  The part of a Razorpay webhook kept in the ledger. Payer details (email, phone, UPI, card, bank) are dropped.
  """
  def webhook_record(params) when is_map(params) do
    payload = if is_map(params["payload"]), do: params["payload"], else: %{}

    %{
      "event" => params["event"],
      "payment_link" =>
        payload
        |> entity("payment_link")
        |> Map.take(~w(id reference_id amount amount_paid currency status)),
      "payment" =>
        payload
        |> entity("payment")
        |> Map.take(~w(id order_id amount currency status method captured))
        |> put_invoice_note(entity(payload, "payment"))
    }
    |> Map.reject(fn {_key, value} -> value in [nil, %{}] end)
  end

  def webhook_record(_params), do: %{}

  defp entity(payload, name) do
    case get_in(payload, [name, "entity"]) do
      %{} = entity -> entity
      _missing -> %{}
    end
  end

  # Notes are free-form and may carry anything; only the invoice reference is ours.
  defp put_invoice_note(kept, %{"notes" => %{"invoice_number" => number}})
       when is_binary(number),
       do: Map.put(kept, "notes", %{"invoice_number" => number})

  defp put_invoice_note(kept, _payment), do: kept

  # Binned invoices included: a payment link may be paid after the invoice was binned.
  defp invoice_for_payment(invoice_number) do
    Invoices.get_invoice_by_number(invoice_number, include_binned: true)
  end

  @doc """
  What `invoice` still owes, in minor units: its total, plus its debit notes,
  less its credit notes and the payments received. Never below 0.
  """
  def balance_due(%Invoice{} = invoice), do: max(owed(Repo, invoice), 0)

  @doc """
  `balance_due/1` for many invoices, as a map of id to minor units, in one
  query for their notes.
  """
  def balances([]), do: %{}

  def balances(invoices) when is_list(invoices) do
    ids = Enum.map(invoices, & &1.id)

    nets =
      Repo.all(
        from n in CreditNote,
          where: n.invoice_id in ^ids and n.status != "Cancelled",
          group_by: n.invoice_id,
          select:
            {n.invoice_id,
             type(
               sum(
                 fragment(
                   "CASE WHEN ? = 'Credit' THEN -? ELSE ? END",
                   n.note_type,
                   n.grand_total,
                   n.grand_total
                 )
               ),
               :integer
             )}
      )
      |> Map.new()

    Map.new(invoices, fn invoice ->
      owed =
        (invoice.grand_total || 0) + Map.get(nets, invoice.id, 0) - (invoice.amount_paid || 0)

      {invoice.id, max(owed, 0)}
    end)
  end

  # May be negative: an invoice paid and then credited leaves the client credit.
  defp owed(repo, %Invoice{id: id} = invoice) do
    (invoice.grand_total || 0) + notes_net(repo, id) - (invoice.amount_paid || 0)
  end

  @doc """
  The net of `invoice_id`'s notes, in minor units: debit notes less credit
  notes. Cancelled notes do not count.
  """
  def notes_net(repo \\ Repo, invoice_id) do
    repo.one(
      from n in CreditNote,
        where: n.invoice_id == ^invoice_id and n.status != "Cancelled",
        select:
          type(
            coalesce(
              sum(
                fragment(
                  "CASE WHEN ? = 'Credit' THEN -? ELSE ? END",
                  n.note_type,
                  n.grand_total,
                  n.grand_total
                )
              ),
              0
            ),
            :integer
          )
    )
  end

  @doc """
  The status `invoice` should have once `owed` (minor units, after payments
  and notes) is left and `amount_paid` has been received.

  Nothing owed is "Paid" if any money came in, else "Credited". Something
  owed is "Partially Paid" if any money came in. An invoice that was paid or
  credited and is owed again with nothing received goes back to what it was
  before: registered with the IRP, or a draft. A cancelled invoice stays so.
  """
  def settled_status(%Invoice{status: "Cancelled"}, _owed, _amount_paid), do: "Cancelled"

  def settled_status(%Invoice{} = invoice, owed, amount_paid) do
    cond do
      owed <= 0 and amount_paid > 0 -> "Paid"
      owed <= 0 -> "Credited"
      amount_paid > 0 -> "Partially Paid"
      invoice.status in ["Paid", "Partially Paid", "Credited"] -> unpaid_status(invoice)
      true -> invoice.status
    end
  end

  defp unpaid_status(%Invoice{irn: irn}) when is_binary(irn) and irn != "",
    do: "E-Invoice Generated"

  defp unpaid_status(_invoice), do: "Draft"

  @doc "`invoice`'s payments, oldest first."
  def list_payments(%Invoice{id: id}) do
    Repo.all(
      from p in InvoicePayment, where: p.invoice_id == ^id, order_by: [asc: p.paid_on, asc: p.id]
    )
  end

  @doc "A changeset for the record-payment form, with the balance due as the amount."
  def change_payment(%Invoice{} = invoice, attrs \\ %{}) do
    defaults = %{
      "amount" => Money.to_input(balance_due(invoice), invoice.currency),
      "paid_on" => Date.to_iso8601(Compliance.local_date()),
      "method" => "bank_transfer"
    }

    InvoicePayment.changeset(%InvoicePayment{}, Map.merge(defaults, attrs), invoice.currency)
  end

  @doc """
  Records a payment against `invoice` from the record-payment form: `amount`
  in major units, `paid_on`, `method`, `reference`, `note`.

  It may be part of what is owed, and at most the balance due plus the
  gateway-fee tolerance. A client's TDS is recorded with `method` "tds".
  Refused for cancelled or credited invoices, and with `:already_paid` once
  nothing is owed. `audit_opts` carries the audit fields.
  """
  def add_payment(%Invoice{} = invoice, attrs, audit_opts \\ []) when is_map(attrs) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)

    case apply_payment(invoice, attrs, %{}) do
      {:ok, {:recorded, updated, payment, previous}} ->
        announce(updated, payment, previous, audit_opts)
        {:ok, updated}

      {:error, :invoice_cancelled} ->
        {:error, :cancelled}

      {:error, :invoice_credited} ->
        {:error, :credited}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Records a payment made outside the gateway against `invoice`, for the API.

  `amount` is in minor units and may be part of what is owed. `reference`
  names the payment; `opts` may carry `:method` (default "bank_transfer"),
  `:paid_on` (default today) and the audit fields. Refused for paid, credited
  or cancelled invoices.
  """
  def record_payment(%Invoice{} = invoice, reference, amount, opts \\ [])
      when is_binary(reference) and is_integer(amount) do
    add_payment(
      invoice,
      %{
        "amount" => Money.to_decimal(amount, invoice.currency),
        "reference" => reference,
        "method" => Keyword.get(opts, :method) || "bank_transfer",
        "paid_on" => Keyword.get(opts, :paid_on) || Compliance.local_date()
      },
      opts
    )
  end

  @doc """
  Records a gateway payment of `amount` (minor units) against `invoice`, or
  the whole balance due when `amount` is nil.

  The same `payment_id` is recorded once, however often it is delivered:
  later deliveries return `{:ok, invoice}` untouched. Refused with
  `:invoice_cancelled` or `:invoice_credited`.
  """
  def reconcile_payment(invoice, payment_id, audit_opts \\ []),
    do: reconcile_payment(invoice, payment_id, nil, audit_opts)

  def reconcile_payment(%Invoice{} = invoice, payment_id, amount, audit_opts) do
    trusted = %{razorpay_payment_id: payment_id, amount: amount}

    attrs = %{
      "method" => "razorpay",
      "reference" => payment_id,
      "paid_on" => Compliance.local_date()
    }

    case apply_payment(invoice, attrs, trusted) do
      {:ok, {:recorded, updated, payment, previous}} ->
        announce(updated, payment, previous, audit_opts)
        {:ok, updated}

      {:ok, {:duplicate, current}} ->
        {:ok, current}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The row is locked and read again, so two payments at once can't both see
  # the same balance, and an invoice cancelled since `invoice` was loaded is
  # not paid. cancel_invoice/3 and notes take the same lock.
  defp apply_payment(%Invoice{id: id}, attrs, trusted) do
    gateway_id = trusted[:razorpay_payment_id]

    Repo.transaction(fn ->
      locked = Repo.one(from i in Invoice, where: i.id == ^id, lock: "FOR UPDATE")

      cond do
        is_nil(locked) ->
          Repo.rollback(:invoice_not_found)

        gateway_id &&
            Repo.exists?(from p in InvoicePayment, where: p.razorpay_payment_id == ^gateway_id) ->
          {:duplicate, locked}

        locked.status == "Cancelled" ->
          Repo.rollback(:invoice_cancelled)

        locked.status == "Credited" ->
          Repo.rollback(:invoice_credited)

        # Asked to record "the balance" when there is none: nothing to do.
        gateway_id && is_nil(trusted[:amount]) && owed(Repo, locked) <= 0 ->
          {:duplicate, locked}

        true ->
          insert_payment(locked, attrs, trusted)
      end
    end)
  end

  defp insert_payment(locked, attrs, trusted) do
    owed = owed(Repo, locked)
    gateway? = is_binary(trusted[:razorpay_payment_id])

    # A gateway payment has already been checked against the link and the
    # money has arrived, so it is recorded as it is; one by hand is limited
    # to the balance due.
    {attrs, limit} =
      cond do
        gateway? ->
          amount = trusted[:amount] || owed
          {Map.put(attrs, "amount", Money.to_decimal(amount, locked.currency)), nil}

        owed <= 0 ->
          Repo.rollback(:already_paid)

        true ->
          {attrs, {owed, owed + div(owed * @overpayment_tolerance_percent, 100)}}
      end

    changeset =
      %InvoicePayment{invoice_id: locked.id, razorpay_payment_id: trusted[:razorpay_payment_id]}
      |> InvoicePayment.changeset(attrs, locked.currency || "INR", limit)

    with {:ok, payment} <- Repo.insert(changeset),
         amount_paid = (locked.amount_paid || 0) + payment.amount,
         {:ok, settled} <-
           locked |> settle(owed - payment.amount, amount_paid, payment) |> Repo.update(),
         {:ok, updated} <- retire_stale_link(payment, settled) do
      {:recorded, updated, payment, locked.status}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp settle(invoice, owed, amount_paid, payment) do
    changes = %{amount_paid: amount_paid, status: settled_status(invoice, owed, amount_paid)}

    changes =
      if payment.razorpay_payment_id,
        do: Map.put(changes, :razorpay_payment_id, payment.razorpay_payment_id),
        else: changes

    Ecto.Changeset.change(invoice, changes)
  end

  # A payment link asks for a fixed amount. Once money arrives some other way
  # it asks for too much, so it is cancelled in the background and a new one
  # can be made for the balance. A payment still made on it is over the new
  # balance, so it is refused and the owner told to refund it.
  defp retire_stale_link(%InvoicePayment{razorpay_payment_id: nil}, %Invoice{} = updated)
       when is_binary(updated.razorpay_payment_link_id) and updated.razorpay_payment_link_id != "" do
    with {:ok, _job} <-
           %{"invoice_id" => updated.id, "link_id" => updated.razorpay_payment_link_id}
           |> QuantumBilling.Workers.PaymentLinkCancelWorker.new()
           |> Oban.insert() do
      updated
      |> Ecto.Changeset.change(razorpay_payment_link_id: nil, razorpay_payment_url: nil)
      |> Repo.update()
    end
  end

  # Paid through the link itself, or no link.
  defp retire_stale_link(_payment, updated), do: {:ok, updated}

  defp announce(%Invoice{} = updated, %InvoicePayment{} = payment, previous_status, audit_opts) do
    updated = Repo.get!(Invoice, updated.id)
    unit = QuantumBilling.Currency.unit(updated.currency)
    balance = balance_due(updated)
    paid_in_full? = updated.status == "Paid" and previous_status != "Paid"

    Audit.log_event(
      :payment_received,
      "Invoice",
      updated.id,
      Keyword.take(audit_opts, [:user_id, :api_key_id, :ip_address]) ++
        [
          label: updated.invoice_number,
          details: %{
            payment_id: payment.razorpay_payment_id || payment_reference(payment),
            # Whole units, as older entries in the log hold.
            amount: div(payment.amount, unit),
            method: payment.method,
            balance_due: Format.money(balance, updated.currency)
          }
        ]
    )

    # Queued: this may run inside a timed webhook request. One receipt for each payment.
    if updated.client_email && updated.client_email != "" do
      InvoiceNotifier.deliver_invoice_pdf_async(updated.client_email, updated,
        kind: "payment_receipt"
      )
    end

    Invoices.broadcast_change(updated)

    # Not gated. Keyed on the payment so a redelivered webhook adds nothing.
    Notifications.notify(%{
      kind: "payment",
      severity: "success",
      title: "Payment received for #{updated.invoice_number}",
      body:
        "#{updated.client_name} · #{Format.money(payment.amount, updated.currency)}" <>
          if(balance > 0, do: " · #{Format.money(balance, updated.currency)} still due", else: ""),
      path: "/invoices/#{updated.id}",
      dedupe_key: "payment:#{payment.razorpay_payment_id || "ledger-#{payment.id}"}"
    })

    Webhooks.publish("invoice.payment_recorded", updated.id, %{
      invoice_number: updated.invoice_number,
      invoice_id: updated.id,
      payment_id: payment.id,
      # Minor units, as the rest of the API counts.
      amount: payment.amount,
      currency: payment.currency,
      method: payment.method,
      reference: payment.reference,
      paid_on: Date.to_iso8601(payment.paid_on),
      amount_paid: updated.amount_paid,
      balance_due: balance,
      status: updated.status
    })

    if paid_in_full? do
      Webhooks.publish("invoice.paid", updated.id, %{
        invoice_number: updated.invoice_number,
        invoice_id: updated.id,
        # Whole units (rupees, dinars), as integrations have always received it.
        amount: div(updated.grand_total, unit),
        payment_id: payment.razorpay_payment_id || payment_reference(payment),
        client_name: updated.client_name
      })
    end

    :ok
  end

  defp payment_reference(%InvoicePayment{reference: nil}), do: nil
  defp payment_reference(%InvoicePayment{reference: reference}), do: "ext:" <> reference

  @doc """
  Removes a payment recorded by mistake, and works the invoice's status out
  again. Refused with `:not_found` if it has gone already.
  """
  def delete_payment(%InvoicePayment{id: payment_id, invoice_id: invoice_id}, audit_opts \\ []) do
    Repo.transaction(fn ->
      locked = Repo.one(from i in Invoice, where: i.id == ^invoice_id, lock: "FOR UPDATE")
      payment = locked && Repo.get(InvoicePayment, payment_id)

      if is_nil(payment), do: Repo.rollback(:not_found)

      {:ok, _deleted} = Repo.delete(payment)
      amount_paid = max((locked.amount_paid || 0) - payment.amount, 0)
      owed = owed(Repo, %{locked | amount_paid: amount_paid})

      locked
      |> Ecto.Changeset.change(
        amount_paid: amount_paid,
        status: settled_status(locked, owed, amount_paid)
      )
      |> Repo.update()
      |> case do
        {:ok, updated} -> {updated, payment}
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
    |> case do
      {:ok, {updated, payment}} ->
        Audit.log_event(
          :payment_deleted,
          "Invoice",
          updated.id,
          Keyword.take(audit_opts, [:user_id, :api_key_id, :ip_address]) ++
            [
              label: updated.invoice_number,
              details: %{
                amount: Format.money(payment.amount, updated.currency),
                method: payment.method,
                reference: payment.reference,
                paid_on: Date.to_iso8601(payment.paid_on),
                balance_due: Format.money(balance_due(updated), updated.currency)
              }
            ]
        )

        Invoices.broadcast_change(updated)
        {:ok, updated}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
