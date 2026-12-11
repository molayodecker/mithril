defmodule Mithril.WhatsApp.CoexistenceTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Mithril.DirectAdminWhatsApp
  alias Mithril.Repo
  alias Mithril.WhatsApp.Coexistence
  alias Mithril.WhatsApp.WorkerRemovedTemplate

  @phone "+233544415766"
  @phone_number_id "106540352242922"

  setup do
    previous = %{
      phone: Application.get_env(:mithril, :whatsapp_coexistence_phone),
      id: Application.get_env(:mithril, :whatsapp_cloud_phone_number_id),
      token: Application.get_env(:mithril, :whatsapp_cloud_access_token),
      secret: Application.get_env(:mithril, :whatsapp_cloud_app_secret),
      verify: Application.get_env(:mithril, :whatsapp_cloud_verify_token),
      request: Application.get_env(:mithril, :whatsapp_coexistence_request)
    }

    Application.put_env(:mithril, :whatsapp_coexistence_phone, @phone)
    Application.put_env(:mithril, :whatsapp_cloud_phone_number_id, @phone_number_id)
    Application.put_env(:mithril, :whatsapp_cloud_access_token, "token")
    Application.put_env(:mithril, :whatsapp_cloud_app_secret, "secret")
    Application.put_env(:mithril, :whatsapp_cloud_verify_token, "verify-token")

    on_exit(fn ->
      restore(:whatsapp_coexistence_phone, previous.phone)
      restore(:whatsapp_cloud_phone_number_id, previous.id)
      restore(:whatsapp_cloud_access_token, previous.token)
      restore(:whatsapp_cloud_app_secret, previous.secret)
      restore(:whatsapp_cloud_verify_token, previous.verify)
      restore(:whatsapp_coexistence_request, previous.request)
    end)

    :ok
  end

  test "the coexistence number is a sender line and not a Twilio number" do
    assert Coexistence.lines() == [
             %{"name" => "On phone", "phone" => @phone, "channel" => "coexistence"}
           ]

    assert Coexistence.line?("0544415766")
    refute Coexistence.line?("+233559100642")
  end

  test "webhook verification returns the challenge for the configured token" do
    assert Coexistence.verify(%{
             "hub.mode" => "subscribe",
             "hub.verify_token" => "verify-token",
             "hub.challenge" => "12345"
           }) == {:ok, "12345"}

    assert Coexistence.verify(%{"hub.mode" => "subscribe", "hub.verify_token" => "nope"}) ==
             {:error, :unauthorized}
  end

  test "webhook signatures use the app secret" do
    body = ~s({"object":"whatsapp_business_account"})

    digest =
      :crypto.mac(:hmac, :sha256, "secret", body) |> Base.encode16(case: :lower)

    assert Coexistence.valid_signature?("sha256=#{digest}", body)
    refute Coexistence.valid_signature?("sha256=deadbeef", body)
    refute Coexistence.valid_signature?(nil, body)
  end

  test "webhook signatures fail closed without an app secret" do
    body = ~s({"object":"whatsapp_business_account"})

    Application.delete_env(:mithril, :whatsapp_cloud_app_secret)
    refute Coexistence.valid_signature?(nil, body)

    Application.put_env(:mithril, :whatsapp_cloud_app_secret, "")
    refute Coexistence.valid_signature?("sha256=deadbeef", body)
  end

  test "history, phone echoes, and customer replies become inbox events" do
    events = Coexistence.events(webhook())

    assert [
             %{direction: "outbound", customer: "+16505551234", body: "Here's the info"},
             %{direction: "inbound", customer: "+16505551234", body: "Thanks"},
             %{direction: "outbound", customer: "+16505551234", body: "Sent from the phone"},
             %{direction: "inbound", customer: "+16505551234", body: "I need a clean"}
           ] = Enum.map(events, &Map.take(&1, [:direction, :customer, :body]))

    assert Enum.all?(events, &(&1.business == @phone))
  end

  test "a declined history share adds no messages" do
    assert Coexistence.events(%{
             "entry" => [
               %{
                 "changes" => [
                   %{
                     "field" => "history",
                     "value" => %{
                       "metadata" => %{"phone_number_id" => @phone_number_id},
                       "history" => [%{"errors" => [%{"code" => 2_593_109}]}]
                     }
                   }
                 ]
               }
             ]
           }) == []
  end

  test "text sends go to the Cloud API for the phone number" do
    parent = self()

    Application.put_env(:mithril, :whatsapp_coexistence_request, fn url, payload, token ->
      send(parent, {:cloud, url, payload, token})
      {:ok, %{status: 200, body: %{"messages" => [%{"id" => "wamid.1"}]}}}
    end)

    assert :ok = Coexistence.send_text("+233201111111", "On the way")

    assert_received {:cloud, url, payload, "token"}
    assert String.ends_with?(url, "/#{@phone_number_id}/messages")
    assert payload.to == "233201111111"
    assert payload.text.body == "On the way"
  end

  test "a recent inbound message on another line cannot open a Cloud API reply window" do
    setup_inbox!()

    assert :ok =
             DirectAdminWhatsApp.record_coexistence_message(%{
               direction: "inbound",
               customer: "+233201111111",
               business: "+233559100642",
               body: "Hello",
               external_id: "wamid.other-line",
               at: DateTime.utc_now()
             })

    assert {:error, :session_window_closed} =
             DirectAdminWhatsApp.deliver_as_staff(Ecto.UUID.bingenerate(), %{
               "phoneE164" => "+233201111111",
               "businessPhoneE164" => @phone,
               "body" => "On the way"
             })
  end

  test "a worker removal template falls back to Cloud API text only in an open window" do
    setup_inbox!()
    previous = Application.get_env(:mithril, :twilio_template_worker_removed)
    Application.put_env(:mithril, :twilio_template_worker_removed, "HXworkerremoved")
    on_exit(fn -> restore(:twilio_template_worker_removed, previous) end)

    parent = self()

    Application.put_env(:mithril, :whatsapp_coexistence_request, fn _url, payload, _token ->
      send(parent, {:cloud, payload})
      {:ok, %{status: 200, body: %{"messages" => [%{"id" => "wamid.removed"}]}}}
    end)

    customer = "+233201111111"
    admin = Ecto.UUID.bingenerate()

    inbound = %{
      direction: "inbound",
      customer: customer,
      business: @phone,
      body: "Hello",
      external_id: "wamid.old",
      at: DateTime.add(DateTime.utc_now(), -25, :hour)
    }

    assert :ok = DirectAdminWhatsApp.record_coexistence_message(inbound)

    assert {:error, :session_window_closed} =
             WorkerRemovedTemplate.deliver(admin, customer, "Ama", "Househelp", "Client")

    refute_received {:cloud, _}

    assert :ok =
             DirectAdminWhatsApp.record_coexistence_message(%{
               inbound
               | external_id: "wamid.recent",
                 at: DateTime.utc_now()
             })

    assert :ok = WorkerRemovedTemplate.deliver(admin, customer, "Ama", "Househelp", "Client")
    assert_received {:cloud, %{to: "233201111111", text: %{body: body}}}
    assert body == WorkerRemovedTemplate.readable("Ama", "Househelp", "Client")

    Repo.query!("ALTER TABLE public.whatsapp_inbox_messages DROP COLUMN sent_by_user_id")

    assert {:ok, :ok} =
             Repo.transaction(fn ->
               WorkerRemovedTemplate.deliver(admin, customer, "Ama", "Househelp", "Client")
             end)
  end

  test "stored history is not inserted twice" do
    setup_inbox!()

    message = %{
      direction: "inbound",
      customer: "+233201111111",
      business: @phone,
      body: "Thanks",
      external_id: "wamid.history",
      at: ~U[2026-12-01 12:00:00Z]
    }

    assert :ok = DirectAdminWhatsApp.record_coexistence_message(message)
    assert :ok = DirectAdminWhatsApp.record_coexistence_message(message)

    assert [[1]] =
             Repo.query!("SELECT count(*) FROM public.whatsapp_inbox_messages").rows
  end

  defp setup_inbox! do
    :ok = Sandbox.checkout(Repo)
    [[database]] = Repo.query!("SELECT current_database()").rows

    unless database == "mithril_test" do
      raise "Refusing to recreate inbox fixtures; expected mithril_test, got #{inspect(database)}"
    end

    for table <- ["whatsapp_inbox_messages", "users"] do
      Repo.query!("DROP TABLE IF EXISTS public.#{table} CASCADE")
    end

    Repo.query!("""
    CREATE TABLE public.users (
      id uuid PRIMARY KEY,
      email text,
      phone text
    )
    """)

    Repo.query!("""
    CREATE TABLE public.whatsapp_inbox_messages (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      direction text NOT NULL,
      phone_e164 text NOT NULL,
      body text NOT NULL,
      user_id uuid,
      sent_by_user_id uuid,
      business_phone_e164 text,
      external_id text,
      created_at timestamptz NOT NULL DEFAULT now()
    )
    """)

    Repo.query!("""
    CREATE UNIQUE INDEX whatsapp_inbox_messages_external_id_idx
      ON public.whatsapp_inbox_messages (external_id)
      WHERE external_id IS NOT NULL
    """)
  end

  defp webhook do
    %{
      "object" => "whatsapp_business_account",
      "entry" => [
        %{
          "changes" => [
            %{
              "field" => "history",
              "value" => %{
                "metadata" => %{
                  "display_phone_number" => "233544415766",
                  "phone_number_id" => @phone_number_id
                },
                "history" => [
                  %{
                    "threads" => [
                      %{
                        "id" => "16505551234",
                        "messages" => [
                          %{
                            "from" => "233544415766",
                            "to" => "16505551234",
                            "id" => "wamid.out",
                            "timestamp" => "1739230955",
                            "type" => "text",
                            "text" => %{"body" => "Here's the info"}
                          },
                          %{
                            "from" => "16505551234",
                            "id" => "wamid.in",
                            "timestamp" => "1739230970",
                            "type" => "text",
                            "text" => %{"body" => "Thanks"}
                          }
                        ]
                      }
                    ]
                  }
                ]
              }
            },
            %{
              "field" => "smb_message_echoes",
              "value" => %{
                "metadata" => %{"phone_number_id" => @phone_number_id},
                "message_echoes" => [
                  %{
                    "from" => "233544415766",
                    "to" => "16505551234",
                    "id" => "wamid.echo",
                    "timestamp" => "1739231000",
                    "type" => "text",
                    "text" => %{"body" => "Sent from the phone"}
                  }
                ]
              }
            },
            %{
              "field" => "messages",
              "value" => %{
                "metadata" => %{"phone_number_id" => @phone_number_id},
                "messages" => [
                  %{
                    "from" => "16505551234",
                    "id" => "wamid.live",
                    "timestamp" => "1739231100",
                    "type" => "text",
                    "text" => %{"body" => "I need a clean"}
                  }
                ]
              }
            }
          ]
        }
      ]
    }
  end

  defp restore(key, nil), do: Application.delete_env(:mithril, key)
  defp restore(key, value), do: Application.put_env(:mithril, key, value)
end
