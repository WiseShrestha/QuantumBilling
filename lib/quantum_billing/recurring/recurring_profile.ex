defmodule QuantumBilling.Recurring.RecurringProfile do
  @moduledoc """
  A schedule profile for automatically issuing recurring GST invoices.

  Deleting a profile sets `deleted_at` and moves it to the Bin. `kept/1` is the
  filter every read goes through, and the one that matters most is the billing
  sweep: a profile in the Bin must not go on issuing invoices.
  """
  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query, only: [from: 2]

  alias QuantumBilling.CustomFields

  @frequencies ["Monthly", "Quarterly", "Annually"]
  @statuses ["Active", "Paused"]

  schema "recurring_profiles" do
    field :title, :string
    field :frequency, :string, default: "Monthly"
    field :next_run_date, :date
    # Day of the month the schedule returns to after a shorter month (31 for
    # month-end). Derived from `next_run_date` or `month_end`; never cast.
    field :anchor_day, :integer
    # Form flag: bill on the last day of every month.
    field :month_end, :boolean, virtual: true, default: false
    field :status, :string, default: "Active"
    field :auto_send_email, :boolean, default: true
    field :items_json, :string

    # Set when the profile is moved to the Bin. Never cast.
    field :deleted_at, :utc_datetime

    belongs_to :client, QuantumBilling.Clients.Client

    # Values for the business's own fields. Written only by CustomFields.cast/4.
    field :custom_fields, :map, default: %{}

    timestamps(type: :utc_datetime)
  end

  @castable ~w(title frequency next_run_date status auto_send_email client_id items_json
                month_end)a

  def changeset(profile, attrs) do
    profile
    |> cast(attrs, @castable)
    |> validate_required([:title, :frequency, :next_run_date, :client_id])
    |> validate_inclusion(:frequency, @frequencies)
    |> validate_inclusion(:status, @statuses)
    |> put_anchor_day()
    |> CustomFields.cast("recurring_profile", attrs)
  end

  # A chosen date sets the day the schedule keeps to; "last day of the month"
  # moves the date to its month's end and keeps to the end of every month.
  defp put_anchor_day(changeset) do
    date = get_field(changeset, :next_run_date)

    cond do
      is_nil(date) ->
        changeset

      not changed?(changeset, :month_end) and not changed?(changeset, :next_run_date) ->
        changeset

      get_field(changeset, :month_end) == true ->
        changeset
        |> put_change(:next_run_date, Date.end_of_month(date))
        |> put_change(:anchor_day, 31)

      true ->
        put_change(changeset, :anchor_day, date.day)
    end
  end

  @doc "Whether the profile bills on the last day of every month."
  def month_end?(%__MODULE__{anchor_day: 31}), do: true
  def month_end?(%__MODULE__{}), do: false

  @doc "Narrows `query` to profiles that are not in the Bin."
  def kept(query \\ __MODULE__) do
    from p in query, where: is_nil(p.deleted_at)
  end

  @doc "Narrows `query` to profiles that are in the Bin."
  def binned(query \\ __MODULE__) do
    from p in query, where: not is_nil(p.deleted_at)
  end

  @doc "Moves a profile to the Bin."
  def bin_changeset(profile), do: change(profile, deleted_at: DateTime.utc_now(:second))

  @doc "Takes a profile back out of the Bin."
  def restore_changeset(profile), do: change(profile, deleted_at: nil)
end
