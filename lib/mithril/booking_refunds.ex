defmodule Mithril.BookingRefunds do
  @moduledoc false

  alias Mithril.Repo

  def heal_booking_payment_status(_booking_uuid, nil), do: :ok

  def heal_booking_payment_status(booking_uuid, payment_status) do
    case Repo.query(
           """
           UPDATE public.bookings
           SET payment_status = $2,
               updated_at = now()
           WHERE id = $1
             AND payment_status IS DISTINCT FROM $2
           """,
           [booking_uuid, payment_status]
         ) do
      {:ok, _} -> :ok
      {:error, error} -> Repo.rollback(error)
    end
  end
end
