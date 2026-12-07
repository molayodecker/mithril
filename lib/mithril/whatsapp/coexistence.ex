defmodule Mithril.WhatsApp.Coexistence do
  @moduledoc """
  WhatsApp Business app coexistence on the Cloud API.

  One business number stays on the phone and also sends from Instaclean Chat.
  Meta calls this coexistence. Twilio sender registration cannot do it, because
  registering a sender removes the number from the WhatsApp Business app.
  """

  require Logger

  alias Mithril.Auth.Phone

  @graph "https://graph.facebook.com"
  @default_version "v22.0"

  def lines do
    case configured_phone() do
      {:ok, phone} -> [%{"name" => "On phone", "phone" => phone, "channel" => "coexistence"}]
      :error -> []
    end
  end

  def line?(phone) do
    case {configured_phone(), Phone.normalize(to_string(phone))} do
      {{:ok, configured}, {:ok, e164}} -> configured == e164
      _ -> false
    end
  end

  def verify(params) when is_map(params) do
    mode = params["hub.mode"]
    token = params["hub.verify_token"]
    challenge = params["hub.challenge"]
    expected = Application.get_env(:mithril, :whatsapp_cloud_verify_token)

    if mode == "subscribe" and is_binary(challenge) and challenge != "" and
         secure_match?(token, expected) do
      {:ok, challenge}
    else
      {:error, :unauthorized}
    end
  end

  def verify(_), do: {:error, :unauthorized}

  def valid_signature?(header, body) when is_binary(body) do
    secret = Application.get_env(:mithril, :whatsapp_cloud_app_secret)

    if is_binary(secret) and secret != "" do
      case header do
        "sha256=" <> digest ->
          computed =
            :crypto.mac(:hmac, :sha256, secret, body) |> Base.encode16(case: :lower)

          secure_match?(String.downcase(digest), computed)

        _ ->
          false
      end
    else
      Logger.warning("WhatsApp coexistence webhook accepted without WHATSAPP_CLOUD_APP_SECRET")
      true
    end
  end

  def valid_signature?(_, _), do: false

  @doc """
  Turns a Cloud API webhook into inbox messages.

  Live customer messages, phone-app echoes, and shared chat history all land
  on the same thread. A declined history share is ignored.
  """
  def ingest(payload) when is_map(payload) do
    payload
    |> events()
    |> Enum.reduce_while(:ok, fn event, :ok ->
      case Mithril.DirectAdminWhatsApp.record_coexistence_message(event) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  def ingest(_), do: :ok

  def events(payload) when is_map(payload) do
    for entry <- list(payload["entry"]),
        change <- list(entry["changes"]),
        event <- change_events(change),
        do: event
  end

  def events(_), do: []

  def send_text(to_e164, body) when is_binary(to_e164) and is_binary(body) do
    with {:ok, env} <- credentials() do
      payload = %{
        messaging_product: "whatsapp",
        recipient_type: "individual",
        to: String.trim_leading(to_e164, "+"),
        type: "text",
        text: %{preview_url: false, body: body}
      }

      env
      |> post("/#{env.phone_number_id}/messages", payload)
      |> interpret_send()
    end
  end

  @doc """
  Asks Meta to mirror the phone's contacts and the last 180 days of chats.

  Meta allows each sync once per onboarding. History arrives later on the webhook.
  """
  def synchronize do
    with {:ok, env} <- credentials() do
      contacts = smb(env, "smb_app_state_sync")
      history = smb(env, "history")

      case {contacts, history} do
        {{:error, _}, {:error, _}} -> {:error, :cloud_api_rejected}
        _ -> {:ok, %{"ok" => true}}
      end
    end
  end

  defp change_events(%{"field" => field, "value" => value}) when is_map(value) do
    if ours?(value["metadata"]) do
      business = business_phone(value["metadata"])

      case field do
        "messages" ->
          Enum.flat_map(list(value["messages"]), &live_message(&1, business))

        "smb_message_echoes" ->
          Enum.flat_map(list(value["message_echoes"]), &echo_message(&1, business))

        "history" ->
          history_events(value, business)

        _ ->
          []
      end
    else
      []
    end
  end

  defp change_events(_), do: []

  defp history_events(value, business) do
    cond do
      declined_history?(value) ->
        Logger.info("WhatsApp coexistence history sharing is off for #{business}")
        []

      is_list(value["history"]) ->
        Enum.flat_map(value["history"], &history_chunk(&1, business))

      is_list(value["messages"]) ->
        Enum.flat_map(value["messages"], &history_media(&1, business))

      true ->
        []
    end
  end

  defp declined_history?(%{"history" => chunks}) when is_list(chunks) do
    Enum.any?(chunks, fn chunk ->
      Enum.any?(list(chunk["errors"]), &(&1["code"] == 2_593_109))
    end)
  end

  defp declined_history?(_), do: false

  defp history_chunk(%{"threads" => threads}, business) when is_list(threads) do
    Enum.flat_map(threads, fn thread ->
      customer = thread["id"] || get_in(thread, ["context", "wa_id"])

      Enum.flat_map(list(thread["messages"]), fn message ->
        from_business = same_phone?(message["from"], business)

        customer_phone =
          if from_business, do: message["to"] || customer, else: message["from"] || customer

        direction = if from_business, do: "outbound", else: "inbound"
        build(direction, customer_phone, business, message)
      end)
    end)
  end

  defp history_chunk(_, _), do: []

  defp history_media(message, business) do
    direction = if same_phone?(message["from"], business), do: "outbound", else: "inbound"
    customer = if direction == "inbound", do: message["from"], else: message["to"]
    build(direction, customer, business, message)
  end

  defp live_message(message, business) do
    build("inbound", message["from"], business, message)
  end

  defp echo_message(message, business) do
    build("outbound", message["to"], business, message)
  end

  defp build(direction, customer, business, message) do
    with body when is_binary(body) and body != "" <- text(message),
         {:ok, customer} <- Phone.normalize(to_string(customer || "")),
         {:ok, business} <- Phone.normalize(to_string(business || "")) do
      [
        %{
          direction: direction,
          customer: customer,
          business: business,
          body: body,
          external_id: message["id"],
          at: sent_at(message["timestamp"])
        }
      ]
    else
      _ -> []
    end
  end

  defp text(%{"type" => "text", "text" => %{"body" => body}}) when is_binary(body),
    do: String.trim(body)

  defp text(%{"type" => "image", "image" => media}), do: caption(media, "[Image]")
  defp text(%{"type" => "video", "video" => media}), do: caption(media, "[Video]")
  defp text(%{"type" => "audio"}), do: "[Audio]"
  defp text(%{"type" => "document", "document" => media}), do: caption(media, "[Document]")
  defp text(%{"type" => "sticker"}), do: "[Sticker]"
  defp text(%{"type" => "location"}), do: "[Location]"
  defp text(%{"type" => "contacts"}), do: "[Contact]"
  defp text(%{"type" => "media_placeholder"}), do: "[Media message]"

  defp text(%{"type" => "button", "button" => %{"text" => body}}) when is_binary(body),
    do: String.trim(body)

  defp text(%{"text" => %{"body" => body}}) when is_binary(body), do: String.trim(body)
  defp text(_), do: nil

  defp caption(media, fallback) when is_map(media) do
    case media["caption"] do
      caption when is_binary(caption) and caption != "" -> String.trim(caption)
      _ -> fallback
    end
  end

  defp caption(_, fallback), do: fallback

  defp sent_at(value) when is_integer(value), do: unix(value)

  defp sent_at(value) when is_binary(value) do
    case Integer.parse(value) do
      {unix, _} -> unix(unix)
      :error -> nil
    end
  end

  defp sent_at(_), do: nil

  defp unix(seconds) do
    case DateTime.from_unix(seconds) do
      {:ok, at} -> at
      _ -> nil
    end
  end

  defp ours?(metadata) when is_map(metadata) do
    id = metadata["phone_number_id"]
    configured_id = Application.get_env(:mithril, :whatsapp_cloud_phone_number_id)

    id_match = is_binary(configured_id) and configured_id != "" and id == configured_id
    phone_match = same_phone?(metadata["display_phone_number"], configured_phone_value())
    id_match or phone_match
  end

  defp ours?(_), do: false

  defp business_phone(metadata) when is_map(metadata) do
    case Phone.normalize(to_string(metadata["display_phone_number"] || "")) do
      {:ok, e164} -> e164
      :error -> configured_phone_value()
    end
  end

  defp business_phone(_), do: configured_phone_value()

  defp same_phone?(left, {:ok, right}), do: same_phone?(left, right)

  defp same_phone?(left, right) when is_binary(right) do
    case Phone.normalize(to_string(left || "")) do
      {:ok, e164} -> e164 == right
      :error -> false
    end
  end

  defp same_phone?(_, _), do: false

  defp smb(env, sync_type) do
    post(env, "/#{env.phone_number_id}/smb_app_data", %{
      messaging_product: "whatsapp",
      sync_type: sync_type
    })
    |> interpret_send()
  end

  defp post(env, path, payload) do
    url = "#{@graph}/#{version()}#{path}"

    case Application.get_env(:mithril, :whatsapp_coexistence_request) do
      fun when is_function(fun, 3) ->
        fun.(url, payload, env.token)

      _ ->
        Req.post(url, json: payload, auth: {:bearer, env.token}, receive_timeout: 20_000)
    end
  end

  defp interpret_send({:ok, %{status: status}}) when status in 200..299, do: :ok

  defp interpret_send({:ok, %{status: status, body: body}}) do
    code =
      case body do
        %{"error" => %{"code" => code}} -> code
        _ -> nil
      end

    Logger.error("WhatsApp Cloud API failed: HTTP #{status} code=#{inspect(code)}")
    {:error, send_error(code)}
  end

  defp interpret_send({:error, reason}) do
    Logger.error("WhatsApp Cloud API request failed: #{inspect(reason)}")
    {:error, :cloud_api_rejected}
  end

  defp send_error(131_047), do: :session_window_closed
  defp send_error(131_026), do: :not_on_whatsapp
  defp send_error(_), do: :cloud_api_rejected

  defp credentials do
    with {:ok, phone} <- configured_phone(),
         {:ok, id} <- present(:whatsapp_cloud_phone_number_id),
         {:ok, token} <- present(:whatsapp_cloud_access_token) do
      {:ok, %{phone: phone, phone_number_id: id, token: token}}
    else
      _ -> {:error, :cloud_api_not_configured}
    end
  end

  defp configured_phone do
    case Phone.normalize(to_string(configured_phone_value() || "")) do
      {:ok, e164} -> {:ok, e164}
      :error -> :error
    end
  end

  defp configured_phone_value do
    Application.get_env(:mithril, :whatsapp_coexistence_phone)
  end

  defp present(key) do
    case Application.get_env(:mithril, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> :error
    end
  end

  defp version do
    case Application.get_env(:mithril, :whatsapp_cloud_api_version) do
      value when is_binary(value) and value != "" -> value
      _ -> @default_version
    end
  end

  defp list(value) when is_list(value), do: value
  defp list(_), do: []

  defp secure_match?(left, right)
       when is_binary(left) and is_binary(right) and left != "" and
              byte_size(left) == byte_size(right) do
    Plug.Crypto.secure_compare(left, right)
  end

  defp secure_match?(_, _), do: false
end
