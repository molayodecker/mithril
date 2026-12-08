defmodule Mithril.DirectAdminBillingOutreachTest do
  use ExUnit.Case, async: false

  alias Mithril.DirectAdminBilling
  alias Mithril.DirectAdminBillingOutreach
  alias Mithril.DirectAdminMoneyFixtures, as: Fixtures
  alias Mithril.Repo

  setup do
    Fixtures.checkout!()
    :ok
  end

  test "a saved invoice can be approved, changed, and given an address" do
    admin_id = Fixtures.insert_user!("admin")
    invoice_id = Ecto.UUID.generate()
    assert {:ok, saved} = DirectAdminBilling.upsert_invoice(admin_id, invoice_id, invoice())
    assert saved["approvalStatus"] == "draft"
    assert saved["publicToken"] =~ ~r/^[0-9a-f]{64}$/
    assert String.ends_with?(saved["viewUrl"], "/invoices/#{saved["publicToken"]}")

    assert {:error, :invoice_not_sent} =
             DirectAdminBillingOutreach.decide(saved["publicToken"], %{"decision" => "approve"})

    mark_sent!(invoice_id)

    assert {:ok, changed} =
             DirectAdminBillingOutreach.decide(saved["publicToken"], %{
               "decision" => "changes",
               "note" => "Please remove the transport line."
             })

    assert changed["approvalStatus"] == "changes_requested"
    assert changed["approvalNote"] == "Please remove the transport line."
    assert changed["invoiceSent"]

    assert {:ok, approved} =
             DirectAdminBillingOutreach.decide(saved["publicToken"], %{"decision" => "approve"})

    assert approved["approvalStatus"] == "approved"
    assert approved["approvalNote"] == nil

    assert {:error, :already_approved} =
             DirectAdminBillingOutreach.decide(saved["publicToken"], %{"decision" => "approve"})

    assert {:ok, _} =
             DirectAdminBillingOutreach.set_team(admin_id, invoice_id, %{
               "workers" => [%{"name" => "Akosua Boateng", "role" => "Cleaner"}]
             })

    Repo.query!(
      """
      UPDATE public.admin_billing_invoices
      SET team_sent_at = now(), team_sent_channel = 'email'
      WHERE id = $1::uuid
      """,
      [Ecto.UUID.dump!(invoice_id)]
    )

    assert {:ok, revised} =
             DirectAdminBilling.upsert_invoice(
               admin_id,
               invoice_id,
               Map.put(invoice(), "project", "Different service")
             )

    assert revised["project"] == "Different service"
    assert revised["approvalStatus"] == "awaiting_approval"
    assert revised["approvedAt"] == nil
    assert revised["teamSentAt"] == nil
    assert revised["proposedWorkers"] == []

    assert {:ok, public} = DirectAdminBillingOutreach.public_show(saved["publicToken"])
    assert public["proposedWorkers"] == []

    assert {:ok, _} =
             DirectAdminBillingOutreach.set_team(admin_id, invoice_id, %{
               "workers" => [%{"name" => "Efua Mensah", "role" => "Cleaner"}]
             })

    assert {:ok, approved_again} =
             DirectAdminBillingOutreach.decide(saved["publicToken"], %{"decision" => "approve"})

    assert approved_again["approvalStatus"] == "approved"

    assert {:error, :location_not_requested} =
             DirectAdminBillingOutreach.share_location(saved["publicToken"], %{
               "address" => "14 Jungle Road, East Legon"
             })

    Repo.query!(
      "UPDATE public.admin_billing_invoices SET location_requested_at = now() WHERE id = $1::uuid",
      [Ecto.UUID.dump!(invoice_id)]
    )

    assert {:ok, located} =
             DirectAdminBillingOutreach.share_location(saved["publicToken"], %{
               "address" => "14 Jungle Road, East Legon"
             })

    assert located["serviceAddress"] == "14 Jungle Road, East Legon"
    assert located["billToAddress"] == nil
  end

  test "asking for approval again reopens an approved invoice" do
    previous_key = Application.get_env(:mithril, :resend_api_key)
    previous_req = Application.get_env(:mithril, :resend_req_options)

    on_exit(fn ->
      restore_env(:resend_api_key, previous_key)
      restore_env(:resend_req_options, previous_req)
    end)

    Application.put_env(:mithril, :resend_api_key, "re_test")

    Application.put_env(:mithril, :resend_req_options,
      plug: {Req.Test, Mithril.DirectAdminBillingOutreach}
    )

    Req.Test.stub(Mithril.DirectAdminBillingOutreach, fn conn ->
      Req.Test.json(conn, %{id: "email_1"})
    end)

    admin_id = Fixtures.insert_user!("admin")
    invoice_id = Ecto.UUID.generate()
    assert {:ok, saved} = DirectAdminBilling.upsert_invoice(admin_id, invoice_id, invoice())
    mark_sent!(invoice_id)

    assert {:ok, _} =
             DirectAdminBillingOutreach.decide(saved["publicToken"], %{"decision" => "approve"})

    assert {:ok, asked} =
             DirectAdminBillingOutreach.send(admin_id, invoice_id, %{
               "channel" => "email",
               "purpose" => "approval"
             })

    assert asked["approvalStatus"] == "awaiting_approval"
    assert asked["approvedAt"] == nil
    assert asked["approvalRequestedChannel"] == "email"

    assert {:ok, approved} =
             DirectAdminBillingOutreach.decide(saved["publicToken"], %{"decision" => "approve"})

    assert approved["approvalStatus"] == "approved"

    assert {:ok, _} =
             DirectAdminBilling.upsert_invoice(
               admin_id,
               invoice_id,
               Map.put(invoice(), "project", "Revised service")
             )

    Req.Test.stub(Mithril.DirectAdminBillingOutreach, fn conn ->
      assert {:ok, _} =
               DirectAdminBillingOutreach.decide(saved["publicToken"], %{
                 "decision" => "changes",
                 "note" => "Please adjust the revised service."
               })

      Req.Test.json(conn, %{id: "email_2"})
    end)

    assert {:ok, sent} =
             DirectAdminBillingOutreach.send(admin_id, invoice_id, %{
               "channel" => "email",
               "purpose" => "approval"
             })

    assert sent["approvalStatus"] == "changes_requested"
    assert sent["approvalNote"] == "Please adjust the revised service."
  end

  test "the proposed team is saved and can be sent only after approval" do
    admin_id = Fixtures.insert_user!("admin")
    invoice_id = Ecto.UUID.generate()
    assert {:ok, saved} = DirectAdminBilling.upsert_invoice(admin_id, invoice_id, invoice())

    assert {:ok, with_team} =
             DirectAdminBillingOutreach.set_team(admin_id, invoice_id, %{
               "workers" => [%{"name" => "Akosua Boateng", "role" => "Cleaner"}]
             })

    assert with_team["proposedWorkers"] == [%{"name" => "Akosua Boateng", "role" => "Cleaner"}]

    assert {:error, :team_not_ready} =
             DirectAdminBillingOutreach.send(admin_id, invoice_id, %{
               "channel" => "email",
               "purpose" => "team"
             })

    assert String.contains?(
             DirectAdminBillingOutreach.message(saved, "invoice"),
             "View your invoice:"
           )
  end

  test "a reviewer whatsapp send records the sender" do
    previous_from = Application.get_env(:mithril, :twilio_whatsapp_admin_from)
    previous_http = Application.get_env(:mithril, :twilio_http)

    on_exit(fn ->
      restore_env(:twilio_whatsapp_admin_from, previous_from)
      restore_env(:twilio_http, previous_http)
    end)

    Application.put_env(:mithril, :twilio_whatsapp_admin_from, "+233559100642")
    Application.put_env(:mithril, :twilio_http, :noop)

    reviewer_id = Fixtures.insert_user!("reviewer")
    invoice_id = Ecto.UUID.generate()
    assert {:ok, _} = DirectAdminBilling.upsert_invoice(reviewer_id, invoice_id, invoice())

    Repo.query!(
      """
      INSERT INTO public.whatsapp_inbox_messages
        (direction, phone_e164, body, business_phone_e164, created_at)
      VALUES ('inbound', $1, 'Hello', $2, now())
      """,
      ["+233244128801", "+233559100642"]
    )

    assert {:ok, sent} =
             DirectAdminBillingOutreach.send(reviewer_id, invoice_id, %{
               "channel" => "whatsapp",
               "purpose" => "invoice"
             })

    assert sent["sent"] == true
    assert is_binary(sent["invoiceSentAt"])

    [[sender]] =
      Repo.query!(
        "SELECT sent_by_user_id::text FROM public.whatsapp_inbox_messages WHERE direction = 'outbound'"
      ).rows

    assert sender == reviewer_id
  end

  test "whatsapp send requires a phone number before any delivery" do
    admin_id = Fixtures.insert_user!("admin")
    invoice_id = Ecto.UUID.generate()
    payload = Map.put(invoice(), "billToPhone", nil)
    assert {:ok, _saved} = DirectAdminBilling.upsert_invoice(admin_id, invoice_id, payload)

    assert {:error, :missing_phone} =
             DirectAdminBillingOutreach.send(admin_id, invoice_id, %{
               "channel" => "whatsapp",
               "purpose" => "invoice"
             })
  end

  defp restore_env(key, nil) do
    Application.delete_env(:mithril, key)
  end

  defp restore_env(key, value) do
    Application.put_env(:mithril, key, value)
  end

  defp mark_sent!(invoice_id) do
    Repo.query!(
      """
      UPDATE public.admin_billing_invoices
      SET invoice_sent_at = now(), invoice_sent_channel = 'email', approval_status = 'awaiting_approval'
      WHERE id = $1::uuid
      """,
      [Ecto.UUID.dump!(invoice_id)]
    )
  end

  defp invoice do
    %{
      "issuedOn" => "2026-11-06",
      "billToName" => "Ama Mensah",
      "billToPhone" => "+233244128801",
      "billToEmail" => "ama@household.example",
      "project" => "Deep clean",
      "lines" => [
        %{"description" => "Deep clean, 3-bedroom house", "unitMinor" => 120_000}
      ],
      "adjustmentMinor" => 0
    }
  end
end
