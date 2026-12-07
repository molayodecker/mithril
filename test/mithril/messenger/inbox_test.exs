defmodule Mithril.Messenger.InboxTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Mithril.Messenger.Inbox
  alias Mithril.Repo
  alias MithrilWeb.MessengerWebhookController

  setup do
    :ok = Sandbox.checkout(Repo)
    :persistent_term.erase({Inbox, :schema})
    :persistent_term.erase({Inbox, :history_sync})

    [[database]] = Repo.query!("SELECT current_database()").rows

    unless database == "mithril_test" do
      raise "Refusing to recreate messenger fixtures; expected mithril_test, got #{inspect(database)}"
    end

    for table <- ["messenger_inbox_messages", "user_roles", "profiles", "users"] do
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
    CREATE TABLE public.profiles (
      id uuid PRIMARY KEY,
      fullname text
    )
    """)

    Repo.query!("""
    CREATE TABLE public.user_roles (
      user_id uuid NOT NULL,
      role_id text NOT NULL
    )
    """)

    previous = Application.get_env(:mithril, :messenger_request)
    Application.put_env(:mithril, :messenger_verify_token, "verify-token")
    Application.put_env(:mithril, :messenger_app_secret, "app-secret")
    Application.put_env(:mithril, :messenger_page_access_token, "page-token")
    Application.put_env(:mithril, :messenger_page_id, "page-1")

    on_exit(fn ->
      :persistent_term.erase({Inbox, :history_sync})

      if is_nil(previous) do
        Application.delete_env(:mithril, :messenger_request)
      else
        Application.put_env(:mithril, :messenger_request, previous)
      end
    end)

    :ok
  end

  test "answers the webhook challenge" do
    conn =
      MessengerWebhookController.verify(Phoenix.ConnTest.build_conn(), %{
        "hub.mode" => "subscribe",
        "hub.verify_token" => "verify-token",
        "hub.challenge" => "12345"
      })

    assert conn.status == 200
    assert conn.resp_body == "12345"
  end

  test "stores an ad referral and a later text, once each" do
    Application.put_env(:mithril, :messenger_request, fn :get, _url, _opts ->
      {:ok, %{status: 200, body: %{"name" => "Ama Mensah"}}}
    end)

    payload = %{
      "object" => "page",
      "entry" => [
        %{
          "id" => "page-1",
          "messaging" => [
            %{
              "sender" => %{"id" => "psid-1"},
              "recipient" => %{"id" => "page-1"},
              "timestamp" => 1,
              "referral" => %{"source" => "ADS", "ad_id" => "ad-9"}
            },
            %{
              "sender" => %{"id" => "psid-1"},
              "recipient" => %{"id" => "page-1"},
              "timestamp" => 2,
              "message" => %{"mid" => "m-1", "text" => "How much is a clean?"}
            },
            %{
              "sender" => %{"id" => "psid-1"},
              "recipient" => %{"id" => "page-1"},
              "timestamp" => 3,
              "message" => %{"mid" => "m-1", "text" => "How much is a clean?"}
            }
          ]
        }
      ]
    }

    assert :ok = Inbox.ingest(Jason.encode!(payload))

    admin_id = insert_admin!()
    assert {:ok, [thread]} = Inbox.list_threads(admin_id)
    assert thread["phoneE164"] == "psid-1"
    assert thread["displayLabel"] == "Ama Mensah"
    assert thread["channel"] == "messenger"
    assert thread["preview"] == "How much is a clean?"

    assert {:ok, messages} = Inbox.list_messages(admin_id, "psid-1")

    assert Enum.map(messages, & &1["body"]) == [
             "Opened from a Facebook ad",
             "How much is a clean?"
           ]
  end

  test "sends a reply inside the 24-hour window" do
    Application.put_env(:mithril, :messenger_request, fn
      :get, _url, _opts -> {:ok, %{status: 200, body: %{"name" => "Ama Mensah"}}}
      :post, _url, _opts -> {:ok, %{status: 200, body: %{"message_id" => "reply-2"}}}
    end)

    assert :ok =
             Inbox.ingest(
               Jason.encode!(%{
                 "entry" => [
                   %{
                     "id" => "page-1",
                     "messaging" => [
                       %{
                         "sender" => %{"id" => "psid-2"},
                         "timestamp" => System.system_time(:millisecond),
                         "message" => %{"mid" => "m-2", "text" => "Hello"}
                       }
                     ]
                   }
                 ]
               })
             )

    admin_id = insert_admin!()

    assert {:ok, %{"ok" => true}} =
             Inbox.send_message(admin_id, %{"psid" => "psid-2", "body" => "Friday works."})

    assert :ok =
             ingest_event(%{
               "recipient" => %{"id" => "psid-2"},
               "message" => %{"mid" => "reply-2", "text" => "Friday works.", "is_echo" => true}
             })

    assert {:ok, [_, _] = messages} = Inbox.list_messages(admin_id, "psid-2")
    assert List.last(messages)["direction"] == "outbound"
    assert List.last(messages)["body"] == "Friday works."
  end

  test "a delayed webhook does not reopen a closed reply window" do
    Application.put_env(:mithril, :messenger_request, fn :get, _url, _opts ->
      {:ok, %{status: 200, body: %{}}}
    end)

    assert :ok =
             ingest_event(%{
               "sender" => %{"id" => "psid-old"},
               "timestamp" => System.system_time(:millisecond) - 25 * 60 * 60 * 1000,
               "message" => %{"mid" => "old-message", "text" => "Hello"}
             })

    assert {:error, :messenger_window_closed} =
             Inbox.send_message(insert_admin!(), %{"psid" => "psid-old", "body" => "Still there?"})
  end

  test "signature verification fails closed without an app secret" do
    for key <- [:messenger_app_secret, :facebook_app_secret] do
      previous = Application.fetch_env(:mithril, key)
      Application.delete_env(:mithril, key)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:mithril, key, value)
          :error -> Application.delete_env(:mithril, key)
        end
      end)
    end

    refute Inbox.valid_signature?("{}", "sha256=invalid")
  end

  test "a long thread returns the newest 500 messages in chronological order" do
    admin_id = insert_admin!()
    assert {:ok, []} = Inbox.list_messages(admin_id, "long-thread")

    Repo.query!("""
    INSERT INTO public.messenger_inbox_messages (direction, psid, body, created_at)
    SELECT 'inbound', 'long-thread', n::text, now() + n * interval '1 second'
    FROM generate_series(1, 501) AS n
    """)

    assert {:ok, messages} = Inbox.list_messages(admin_id, "long-thread")
    assert Enum.map(messages, & &1["body"]) == Enum.map(2..501, &Integer.to_string/1)
  end

  test "Messenger routes use the customer messaging desk grant" do
    alias MithrilWeb.Plugs.DirectOpsAuthorization

    assert DirectOpsAuthorization.permissions_for(["messenger", "threads"], "GET") ==
             ["whatsapp_inbox"]

    assert DirectOpsAuthorization.permissions_for(["messenger", "messages"], "GET") ==
             ["whatsapp_inbox"]

    assert DirectOpsAuthorization.permissions_for(["messenger", "send"], "POST") ==
             ["whatsapp_inbox"]
  end

  test "imports subsequent conversation and message pages with names and attachments" do
    recent = DateTime.utc_now()
    older = DateTime.add(recent, -60, :second)
    attachment = history_message("attachment", "customer", older, "")
    reply = history_message("reply", "page-1", recent, "Received")
    second = history_message("second", "other", older, "Hello")

    Application.put_env(:mithril, :messenger_request, fn :get, url, opts ->
      page =
        case {URI.parse(url).path, opts[:params][:after]} do
          {"/v22.0/page-1/conversations", nil} ->
            [history_thread("thread-1", "customer", [reply], "message-next")]
            |> history_page("thread-next")

          {"/v22.0/page-1/conversations", "thread-next"} ->
            %{"data" => [history_thread("thread-2", "other", [second], nil)]}

          {"/v22.0/thread-1/messages", "message-next"} ->
            %{"data" => [attachment]}
        end

      {:ok, %{status: 200, body: page}}
    end)

    admin_id = insert_admin!()
    assert {:ok, [first, second]} = Inbox.list_threads(admin_id)
    assert first["displayLabel"] == "customer"
    assert first["preview"] == "Received"
    assert second["phoneE164"] == "other"
    assert {:ok, messages} = Inbox.list_messages(admin_id, "customer")
    assert Enum.map(messages, & &1["body"]) == ["Attachment", "Received"]

    assert %{rows: [[true]]} =
             Repo.query!(
               "SELECT event_at IS NOT NULL FROM public.messenger_inbox_messages WHERE external_id = 'attachment'"
             )
  end

  defp history_message(id, from, time, text) do
    %{
      "id" => id,
      "from" => %{"id" => from},
      "created_time" => DateTime.to_iso8601(time),
      "message" => text
    }
  end

  defp history_thread(id, customer, messages, next) do
    %{
      "id" => id,
      "participants" => %{"data" => [%{"id" => customer, "name" => customer}]},
      "messages" => history_page(messages, next)
    }
  end

  defp history_page(data, nil), do: %{"data" => data}

  defp history_page(data, cursor) do
    %{"data" => data, "paging" => %{"next" => "present", "cursors" => %{"after" => cursor}}}
  end

  defp ingest_event(event) do
    Inbox.ingest(Jason.encode!(%{"entry" => [%{"id" => "page-1", "messaging" => [event]}]}))
  end

  defp insert_admin! do
    id = Ecto.UUID.generate()
    uid = Ecto.UUID.dump!(id)

    Repo.query!("INSERT INTO public.users (id, email, phone) VALUES ($1, $2, $3)", [
      uid,
      "ops@tryinstaclean.com",
      "+233500000099"
    ])

    Repo.query!("INSERT INTO public.profiles (id, fullname) VALUES ($1, 'Ops')", [uid])

    Repo.query!("INSERT INTO public.user_roles (user_id, role_id) VALUES ($1, 'admin')", [uid])

    id
  end
end
