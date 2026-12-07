defmodule Mithril.WhatsApp.RecruitmentTest do
  use ExUnit.Case, async: false

  alias Mithril.WhatsApp.Recruitment
  alias Mithril.WhatsApp.Recruitment.Leads

  @auth_token "test-twilio-auth-token"
  @url "https://api.tryinstaclean.com/whatsapp/join-as-cleaner-bot"
  @from "whatsapp:+233555000111"
  @to "whatsapp:+233246326939"

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Mithril.Repo)
    Leads.Memory.reset()
    :ok
  end

  test "APPLY starts with the worker's first name" do
    {:ok, xml} = Recruitment.handle_webhook(signed_params("APPLY"), sign(signed_params("APPLY")))

    assert xml =~ "What is your first name?"
    assert {:ok, lead} = Leads.get_or_create("+233555000111")
    assert lead.current_step == "personal_first_name"
  end

  test "customer replies on the support line do not get a recruitment reply" do
    previous_admin_from = Application.get_env(:mithril, :twilio_whatsapp_admin_from)
    Application.put_env(:mithril, :twilio_whatsapp_admin_from, "+233559100642")

    on_exit(fn ->
      if is_nil(previous_admin_from) do
        Application.delete_env(:mithril, :twilio_whatsapp_admin_from)
      else
        Application.put_env(:mithril, :twilio_whatsapp_admin_from, previous_admin_from)
      end
    end)

    for body <- ["Approved", "APPLY"] do
      params =
        signed_params(body)
        |> Map.put("To", "whatsapp:+233559100642")

      {:ok, xml} = Recruitment.handle_webhook(params, sign(params))

      assert xml == ~s(<?xml version="1.0" encoding="UTF-8"?><Response></Response>)
      refute xml =~ "customer support"
      refute xml =~ "join-as-cleaner"
      refute xml =~ "Reply WEB anytime"
    end

    state = Agent.get(Leads.Memory, & &1)
    refute Map.has_key?(state.by_phone, "+233555000111")
  end

  test "a driver skips the cleaner experience question and is asked for a guarantor" do
    phone = "+233555000222"

    say = fn body ->
      params = signed_params(body) |> Map.put("From", "whatsapp:#{phone}")
      Recruitment.handle_webhook(params, sign(params))
    end

    assert {:ok, _} = say.("APPLY")
    assert {:ok, _} = say.("Ama")
    assert {:ok, _} = say.("Owusu")
    assert {:ok, email} = say.("SKIP")
    assert email =~ "home address"
    assert {:ok, _} = say.("East Legon, near American House")
    assert {:ok, _} = say.("1")
    assert {:ok, _} = say.("SKIP")
    assert {:ok, role} = say.("4")

    assert role =~ "Guarantor 1"
    refute role =~ "worked as a cleaner"
    assert {:ok, lead} = Leads.get_or_create(phone)
    assert lead.current_step == "ref1_name"
    assert get_in(lead.payload, ["services", "workerRoles"]) == ["driver"]
  end

  test "CHEF points to the separate chef WhatsApp bot" do
    {:ok, xml} = Recruitment.handle_webhook(signed_params("CHEF"), sign(signed_params("CHEF")))

    assert xml =~ "Chef enquiries have their own WhatsApp bot"
    assert xml =~ "https://wa.me/233200000001"
    refute xml =~ "Instaclean Chef Services"
  end

  test "rejects an invalid Twilio signature" do
    assert {:error, :unauthorized} =
             Recruitment.handle_webhook(signed_params("APPLY"), "not-a-real-signature")
  end

  test "skips in-flight Ghana Card steps and continues at terms" do
    previous_twilio_http = Application.get_env(:mithril, :twilio_http)
    Application.put_env(:mithril, :twilio_http, {:error, :unavailable})

    on_exit(fn ->
      if previous_twilio_http == nil do
        Application.delete_env(:mithril, :twilio_http)
      else
        Application.put_env(:mithril, :twilio_http, previous_twilio_http)
      end
    end)

    {:ok, lead} = Leads.get_or_create("+233555000111")

    :ok =
      Leads.persist(lead.phone, %{
        current_step: "ghana_card_front",
        step: "ghana_card_front",
        step_history: ["international_languages", "ghana_card_front"]
      })

    params = signed_params("CONTINUE")
    {:ok, xml} = Recruitment.handle_webhook(params, sign(params))

    assert xml =~ "Agree to the Terms of Service"
    refute xml =~ "Ghana Card"
    assert {:ok, updated} = Leads.get_or_create("+233555000111")
    assert updated.current_step == "terms_agreement"
    refute "ghana_card_front" in updated.step_history
  end

  defp signed_params(body) do
    %{
      "AccountSid" => "ACtestrecruitment",
      "Body" => body,
      "From" => @from,
      "To" => @to
    }
  end

  defp sign(params) do
    payload =
      params
      |> Enum.map(fn {key, value} -> {to_string(key), to_string(value)} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce(@url, fn {key, value}, acc -> acc <> key <> value end)

    :crypto.mac(:hmac, :sha, @auth_token, payload) |> Base.encode64()
  end
end
