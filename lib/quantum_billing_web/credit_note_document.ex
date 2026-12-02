defmodule QuantumBillingWeb.CreditNoteDocument do
  @moduledoc "Print HTML for a credit or debit note, based on the saved note and its invoice reference."
  use QuantumBillingWeb, :html

  alias QuantumBilling.CreditNotes.CreditNote
  alias QuantumBilling.Currency
  alias QuantumBillingWeb.Format

  def html(%CreditNote{} = note) do
    assigns = %{
      note: note,
      currency: (note.invoice && note.invoice.currency) || Currency.default()
    }

    assigns |> document() |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()
  end

  defp document(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta
          http-equiv="Content-Security-Policy"
          content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'"
        />
        <title>{@note.note_type} Note {@note.note_number}</title>
        <style>
          @page { size: A4; margin: 16mm; }
          body { font: 12pt system-ui, sans-serif; color: #171717; }
          h1 { margin: 0 0 1rem; font-size: 22pt; }
          dl { display: grid; grid-template-columns: max-content 1fr; gap: .35rem 1rem; }
          dd { margin: 0; overflow-wrap: anywhere; }
          .reason { white-space: pre-wrap; }
          table { width: 100%; border-collapse: collapse; margin-top: 1.5rem; }
          th, td { padding: .55rem 0; border-top: 1px solid #bbb; }
          th { text-align: left; }
          td { text-align: right; }
        </style>
      </head>
      <body>
        <h1>{@note.note_type} Note {@note.note_number}</h1>
        <dl>
          <dt>Note date</dt>
          <dd>{Format.format_date(@note.note_date)}</dd>
          <dt>Status</dt>
          <dd>{@note.status}</dd>
          <dt :if={@note.invoice}>Original invoice</dt>
          <dd :if={@note.invoice}>
            {@note.invoice.invoice_number} · {Format.format_date(@note.invoice.invoice_date)}
          </dd>
          <dt :if={@note.reason not in [nil, ""]}>Reason</dt>
          <dd :if={@note.reason not in [nil, ""]} class="reason">{@note.reason}</dd>
          <dt>Currency</dt>
          <dd>{@currency}</dd>
        </dl>

        <table aria-label="Note amounts">
          <tbody>
            <tr>
              <th scope="row">Subtotal</th>
              <td>{Format.money(@note.subtotal, @currency, decimals: 2)}</td>
            </tr>
            <tr>
              <th scope="row">Tax</th>
              <td>{Format.money(@note.tax_total, @currency, decimals: 2)}</td>
            </tr>
            <tr>
              <th scope="row">Total</th>
              <td><strong>{Format.money(@note.grand_total, @currency, decimals: 2)}</strong></td>
            </tr>
          </tbody>
        </table>
      </body>
    </html>
    """
  end
end
