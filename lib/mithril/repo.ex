defmodule Mithril.Repo do
  use Ecto.Repo,
    otp_app: :mithril,
    adapter: Ecto.Adapters.Postgres

  @doc """
  Runs a query whose caller handles failures without aborting an open transaction.
  """
  def query_recoverable(sql, params) do
    mode = if in_transaction?(), do: :savepoint, else: :transaction
    query(sql, params, mode: mode)
  end
end
