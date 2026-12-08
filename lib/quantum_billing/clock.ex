defmodule QuantumBilling.Clock do
  @moduledoc """
  Today's date and the time of day where the business is.

  Business dates (an invoice's default date, "this month" on the dashboard,
  when a return falls due, when a recurring profile bills) follow the
  business's own time zone, not UTC: India is UTC+5:30, so between 00:00 and
  05:29 IST the UTC date is still yesterday.

  Use `today/0` for those. Keep `DateTime.utc_now/0` for instants that are
  not business dates: token expiry, audit and database timestamps, Oban.
  `test/quantum_billing/clock_test.exs` fails on a new `Date.utc_today()`
  under `lib/`.

  Each function takes the moment as an argument, so tests can pass a fixed
  one instead of the real time.
  """

  alias QuantumBilling.TimeZones

  @doc "Today's date where the business is, at `now`."
  def today(%DateTime{} = now \\ DateTime.utc_now(), timezone \\ nil) do
    now |> local_time(timezone) |> NaiveDateTime.to_date()
  end

  @doc "`now` as wall-clock time where the business is."
  def local_time(%DateTime{} = now \\ DateTime.utc_now(), timezone \\ nil) do
    now |> in_zone(timezone) |> DateTime.to_naive()
  end

  @doc """
  `now` shifted into `timezone` (default: the selected business's zone). An
  unknown zone falls back to the default rather than raising.
  """
  def in_zone(%DateTime{} = now, timezone \\ nil) do
    case DateTime.shift_zone(now, timezone || timezone()) do
      {:ok, local} -> local
      {:error, _reason} -> DateTime.shift_zone!(now, TimeZones.default())
    end
  end

  @doc """
  The selected business's time zone, or the default when no business is
  selected or it has none.
  """
  def timezone do
    if QuantumBilling.Repo.business() do
      case QuantumBilling.Settings.get_organization() do
        %{timezone: zone} when is_binary(zone) and zone != "" -> zone
        _none -> TimeZones.default()
      end
    else
      TimeZones.default()
    end
  end
end
