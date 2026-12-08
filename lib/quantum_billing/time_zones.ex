defmodule QuantumBilling.TimeZones do
  @moduledoc """
  The time zones a business can choose, and the zone a VAT country uses.

  Every zone offered is between UTC and UTC+8 all year, so the daily jobs
  that run at 01:30-03:00 UTC (`config/config.exs`) always run after local
  midnight, on the business's own date. A zone outside that range needs the
  cron schedule looked at before it is added here.
  """

  @zones [
    {"Asia/Kolkata", "India (IST, UTC+5:30)"},
    {"Asia/Dubai", "United Arab Emirates (UTC+4)"},
    {"Asia/Muscat", "Oman (UTC+4)"},
    {"Asia/Riyadh", "Saudi Arabia (UTC+3)"},
    {"Asia/Bahrain", "Bahrain (UTC+3)"},
    {"Europe/London", "United Kingdom (GMT/BST)"},
    {"Europe/Dublin", "Ireland (GMT/IST)"},
    {"Europe/Lisbon", "Portugal (WET/WEST)"},
    {"Europe/Amsterdam", "Netherlands (CET/CEST)"},
    {"Europe/Berlin", "Germany (CET/CEST)"},
    {"Europe/Bratislava", "Slovakia (CET/CEST)"},
    {"Europe/Brussels", "Belgium (CET/CEST)"},
    {"Europe/Budapest", "Hungary (CET/CEST)"},
    {"Europe/Copenhagen", "Denmark (CET/CEST)"},
    {"Europe/Ljubljana", "Slovenia (CET/CEST)"},
    {"Europe/Luxembourg", "Luxembourg (CET/CEST)"},
    {"Europe/Madrid", "Spain (CET/CEST)"},
    {"Europe/Malta", "Malta (CET/CEST)"},
    {"Europe/Paris", "France (CET/CEST)"},
    {"Europe/Prague", "Czechia (CET/CEST)"},
    {"Europe/Rome", "Italy (CET/CEST)"},
    {"Europe/Stockholm", "Sweden (CET/CEST)"},
    {"Europe/Vienna", "Austria (CET/CEST)"},
    {"Europe/Warsaw", "Poland (CET/CEST)"},
    {"Europe/Zagreb", "Croatia (CET/CEST)"},
    {"Europe/Athens", "Greece (EET/EEST)"},
    {"Europe/Bucharest", "Romania (EET/EEST)"},
    {"Europe/Helsinki", "Finland (EET/EEST)"},
    {"Europe/Riga", "Latvia (EET/EEST)"},
    {"Europe/Sofia", "Bulgaria (EET/EEST)"},
    {"Europe/Tallinn", "Estonia (EET/EEST)"},
    {"Europe/Vilnius", "Lithuania (EET/EEST)"},
    {"Asia/Nicosia", "Cyprus (EET/EEST)"}
  ]

  # The zone each VAT country's capital keeps.
  @country_zones %{
    "AE" => "Asia/Dubai",
    "SA" => "Asia/Riyadh",
    "BH" => "Asia/Bahrain",
    "OM" => "Asia/Muscat",
    "GB" => "Europe/London",
    "AT" => "Europe/Vienna",
    "BE" => "Europe/Brussels",
    "BG" => "Europe/Sofia",
    "HR" => "Europe/Zagreb",
    "CY" => "Asia/Nicosia",
    "CZ" => "Europe/Prague",
    "DK" => "Europe/Copenhagen",
    "EE" => "Europe/Tallinn",
    "FI" => "Europe/Helsinki",
    "FR" => "Europe/Paris",
    "DE" => "Europe/Berlin",
    "GR" => "Europe/Athens",
    "HU" => "Europe/Budapest",
    "IE" => "Europe/Dublin",
    "IT" => "Europe/Rome",
    "LV" => "Europe/Riga",
    "LT" => "Europe/Vilnius",
    "LU" => "Europe/Luxembourg",
    "MT" => "Europe/Malta",
    "NL" => "Europe/Amsterdam",
    "PL" => "Europe/Warsaw",
    "PT" => "Europe/Lisbon",
    "RO" => "Europe/Bucharest",
    "SK" => "Europe/Bratislava",
    "SI" => "Europe/Ljubljana",
    "ES" => "Europe/Madrid",
    "SE" => "Europe/Stockholm"
  }

  @default "Asia/Kolkata"

  @doc "The zone a business starts with."
  def default, do: @default

  @doc "Every zone on offer, as IANA names."
  def zones, do: Enum.map(@zones, &elem(&1, 0))

  @doc "`{label, zone}` pairs for a select."
  def options, do: Enum.map(@zones, fn {zone, label} -> {label, zone} end)

  @doc "The zone VAT `country` uses, or nil for one this list doesn't know."
  def for_country(country), do: Map.get(@country_zones, country)
end
