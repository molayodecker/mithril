defmodule Mithril.ScheduledJobs.BookingOpsRemindersTest do
  use ExUnit.Case, async: true

  alias Mithril.DbUuid

  test "database booking ids encode as text Slack can send" do
    raw = Ecto.UUID.dump!("79bddfe0-928d-4f43-b316-a5952be6c083")
    text = DbUuid.encode(raw)

    assert text == "79bddfe0-928d-4f43-b316-a5952be6c083"
    assert {:ok, _} = Jason.encode(%{text: "Booking ID: #{text}"})
  end
end
