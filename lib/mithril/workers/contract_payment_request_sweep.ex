defmodule Mithril.Workers.ContractPaymentRequestSweep do
  @moduledoc """
  Sends each active contract's monthly fee as a payment request during the
  last three days of the month. Unpaid requests then follow the billing reminders.
  """

  use Oban.Worker, queue: :cron, max_attempts: 3, unique: [period: 3600]

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    case Mithril.DirectContracts.request_monthly_payments() do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
