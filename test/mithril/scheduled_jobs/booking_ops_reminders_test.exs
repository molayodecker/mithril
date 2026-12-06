defmodule Mithril.ScheduledJobs.BookingOpsRemindersTest do
  use ExUnit.Case, async: true

  alias Mithril.ScheduledJobs.BookingOpsReminders

  test "display_id turns a database uuid into text Slack can encode" do
    raw = Ecto.UUID.dump!("79bddfe0-928d-4f43-b316-a5952be6c083")
    text = BookingOpsReminders.display_id(raw)

    assert text == "79bddfe0-928d-4f43-b316-a5952be6c083"
    assert {:ok, _} = Jason.encode(%{text: "Booking ID: #{text}"})
  end
end
