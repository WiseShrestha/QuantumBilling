defmodule QuantumBilling.ClockTest do
  use QuantumBilling.DataCase, async: true

  alias QuantumBilling.Clock
  alias QuantumBilling.Compliance
  alias QuantumBilling.Settings
  alias QuantumBilling.TimeZones

  describe "today/2" do
    test "is already 1 April in India at 00:30 IST, while UTC is still on 31 March" do
      now = ~U[2026-03-31 19:00:00Z]

      assert Clock.today(now, "Asia/Kolkata") == ~D[2026-04-01]
      assert DateTime.to_date(now) == ~D[2026-03-31]
    end

    test "turns over at 18:30 UTC for India" do
      assert Clock.today(~U[2026-04-01 18:29:59Z], "Asia/Kolkata") == ~D[2026-04-01]
      assert Clock.today(~U[2026-04-01 18:30:00Z], "Asia/Kolkata") == ~D[2026-04-02]
    end

    test "follows the UK clocks through GMT and BST" do
      # GMT (UTC+0) in winter: local midnight is 00:00 UTC.
      assert Clock.today(~U[2026-01-15 23:59:59Z], "Europe/London") == ~D[2026-01-15]
      assert Clock.today(~U[2026-01-16 00:00:00Z], "Europe/London") == ~D[2026-01-16]

      # BST (UTC+1) from 29 March 2026: local midnight is 23:00 UTC the day before.
      assert Clock.today(~U[2026-03-29 22:59:59Z], "Europe/London") == ~D[2026-03-29]
      assert Clock.today(~U[2026-03-29 23:00:00Z], "Europe/London") == ~D[2026-03-30]

      # Back to GMT on 25 October 2026.
      assert Clock.today(~U[2026-10-25 23:30:00Z], "Europe/London") == ~D[2026-10-25]
    end

    test "uses the selected business's zone when none is given" do
      {:ok, _organization} =
        Settings.update_section(
          Settings.ensure_organization(),
          %{"company_name" => "Acme", "timezone" => "Asia/Dubai"},
          :general
        )

      assert Clock.timezone() == "Asia/Dubai"
      assert Clock.today(~U[2026-06-30 20:30:00Z]) == ~D[2026-07-01]
    end

    test "falls back to India for a zone it does not know" do
      assert Clock.today(~U[2026-03-31 19:00:00Z], "Mars/Olympus") == ~D[2026-04-01]
    end

    test "Compliance.local_date/2 still answers the same question" do
      assert Compliance.local_date(~U[2026-03-31 19:00:00Z], "Asia/Kolkata") == ~D[2026-04-01]

      assert Compliance.local_time(~U[2026-03-31 19:00:00Z], "Asia/Kolkata") ==
               ~N[2026-04-01 00:30:00]
    end
  end

  describe "the zones on offer" do
    test "are all known to the time zone database" do
      for zone <- TimeZones.zones() do
        assert {:ok, _local} = DateTime.shift_zone(~U[2026-01-01 00:00:00Z], zone), zone
      end
    end

    # The daily jobs run between 01:30 and 03:00 UTC (config/config.exs). For
    # them to bill and remind on the business's own date, that has to be after
    # local midnight everywhere, in summer and in winter.
    test "have all passed local midnight when the daily jobs run" do
      for zone <- TimeZones.zones(),
          at <- [~U[2026-01-15 01:30:00Z], ~U[2026-07-15 01:30:00Z]] do
        assert Clock.today(at, zone) == DateTime.to_date(at), zone
      end
    end

    test "cover every VAT country" do
      for country <- QuantumBilling.Tax.country_codes() do
        assert TimeZones.for_country(country) in TimeZones.zones(), country
      end
    end
  end

  describe "a business's time zone" do
    test "can be one outside India" do
      organization = Settings.ensure_organization()

      assert {:ok, updated} =
               Settings.update_section(
                 organization,
                 %{"company_name" => "Acme", "timezone" => "Europe/London"},
                 :general
               )

      assert updated.timezone == "Europe/London"

      assert {:error, changeset} =
               Settings.update_section(updated, %{"timezone" => "America/Nowhere"}, :general)

      assert %{timezone: [_message]} = errors_on(changeset)
    end

    test "follows the VAT country when it was still India's" do
      organization = Settings.ensure_organization()

      assert {:ok, updated} =
               Settings.update_section(
                 organization,
                 %{"tax_regime" => "vat", "vat_country" => "AE"},
                 :tax
               )

      assert updated.timezone == "Asia/Dubai"
    end

    test "is left alone when the owner chose one" do
      {:ok, organization} =
        Settings.update_section(
          Settings.ensure_organization(),
          %{"company_name" => "Acme", "timezone" => "Europe/London"},
          :general
        )

      assert {:ok, updated} =
               Settings.update_section(
                 organization,
                 %{"tax_regime" => "vat", "vat_country" => "DE"},
                 :tax
               )

      assert updated.timezone == "Europe/London"
    end
  end

  # Business dates come from Clock.today/0. A UTC date is only right for
  # instants that are not business dates, and those use DateTime.utc_now/0.
  test "no business code reads today's date in UTC" do
    offenders =
      Path.wildcard("lib/**/*.{ex,exs,heex}")
      |> Enum.filter(fn path ->
        path != "lib/quantum_billing/clock.ex" and File.read!(path) =~ "Date.utc_today("
      end)

    assert offenders == [],
           "use QuantumBilling.Clock.today/0 instead of Date.utc_today/0 in: " <>
             Enum.join(offenders, ", ")
  end
end
