defmodule QuantumBilling.Repo.Migrations.RestrictOrganizationLogoPaths do
  use Ecto.Migration

  def up do
    execute("""
    UPDATE "#{prefix()}".organization_settings SET doc_logo_path = NULL
    WHERE doc_logo_path !~ '^/uploads/(biz_[1-9][0-9]*-[0-9a-f]{32}|[a-z0-9]{8,64})[.](png|jpg|gif|webp)$'
    """)
  end

  # Restore from a backup to recover a cleared value.
  def down, do: :ok
end
