defmodule Mithril.SupportOpsTest do
  use ExUnit.Case, async: true

  alias Mithril.SupportOps

  test "slack messages use the Instaclean Alerts name and the alert title" do
    message =
      SupportOps.slack_message(
        "[Instaclean] New booking",
        """
        A new booking was created.

        Booking ID: 79bddfe0-928d-4f43-b316-a5952be6c083

        Admin: https://tryinstaclean.com/admin/bookings
        """
      )

    assert message.username == "Instaclean Alerts"
    assert message.text == "[Instaclean] New booking"

    [header, body, actions] = message.blocks
    assert header.text.text == "[Instaclean] New booking"
    assert body.text.text =~ "Booking ID: 79bddfe0-928d-4f43-b316-a5952be6c083"
    assert hd(actions.elements).url == "https://tryinstaclean.com/admin/bookings"
    assert {:ok, _} = Jason.encode(message)
  end

  test "slack alert titles stay within Slack's header limit" do
    message = SupportOps.slack_message(String.duplicate("A", 200), "Payment failed.")

    assert message.text == String.duplicate("A", 150)
    assert hd(message.blocks).text.text == String.duplicate("A", 150)
  end
end
