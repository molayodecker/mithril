defmodule Mithril.Messenger.Inbox do
  @moduledoc """
  Staff inbox for Facebook Messenger, including chats opened from ads.

  A Messenger person is a page-scoped id, not a phone number, so these messages
  stay out of the WhatsApp inbox.
  """

  require Logger

  alias Mithril.DirectAdminWhatsApp
  alias Mithril.Repo

  @window_seconds 24 * 60 * 60

  def verify?(mode, token) do
    mode == "subscribe" and configured?(:messenger_verify_token) and
      token == config(:messenger_verify_token)
  end

  def valid_signature?(body, header) when is_binary(body) and is_binary(header) do
    case config(:messenger_app_secret) || config(:facebook_app_secret) do
      secret when is_binary(secret) and secret != "" ->
        ["sha256", digest] = String.split(header, "=", parts: 2)
        expected = :crypto.mac(:hmac, :sha256, secret, body) |> Base.encode16(case: :lower)
        byte_size(digest) == byte_size(expected) and Plug.Crypto.secure_compare(digest, expected)

      _ ->
        false
    end
  rescue
    _ -> false
  end

  def valid_signature?(_body, _header), do: false

  def ingest(body) when is_binary(body) do
    with {:ok, payload} <- Jason.decode(body),
         :ok <- ensure_schema() do
      payload
      |> events()
      |> Enum.reduce_while(:ok, fn event, :ok ->
        case record(event) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    else
      {:error, %Jason.DecodeError{}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def list_threads(user_id) when is_binary(user_id) do
    with :ok <- DirectAdminWhatsApp.require_admin(user_id),
         :ok <- ensure_schema() do
      sync_history()

      case Repo.query("""
           SELECT jsonb_build_object(
             'phoneE164', t.psid,
             'lastAt', t.created_at,
             'preview', left(t.body, 120),
             'userId', NULL,
             'displayLabel', COALESCE(NULLIF(btrim(t.sender_name), ''), 'Messenger'),
             'channel', 'messenger'
           )
           FROM (
             SELECT DISTINCT ON (psid)
               psid, created_at, body, sender_name
             FROM public.messenger_inbox_messages
             ORDER BY psid, created_at DESC
           ) t
           ORDER BY t.created_at DESC
           LIMIT 200
           """) do
        {:ok, result} -> {:ok, Enum.map(result.rows, &hd/1)}
        {:error, error} -> database_error(error)
      end
    else
      {:error, reason} -> {:error, reason}
    end
  end

  def list_messages(user_id, psid) when is_binary(user_id) and is_binary(psid) do
    with :ok <- DirectAdminWhatsApp.require_admin(user_id),
         :ok <- ensure_schema(),
         {:ok, psid} <- required_psid(psid) do
      case Repo.query(
             """
             SELECT jsonb_build_object(
               'id', m.id,
               'direction', m.direction,
               'body', m.body,
               'createdAt', m.created_at,
               'userId', NULL,
               'businessPhoneE164', NULL
             )
             FROM public.messenger_inbox_messages m
             WHERE m.psid = $1
             ORDER BY m.created_at DESC, m.id DESC
             LIMIT 500
             """,
             [psid]
           ) do
        {:ok, result} -> {:ok, Enum.reverse(Enum.map(result.rows, &hd/1))}
        {:error, error} -> database_error(error)
      end
    else
      {:error, reason} -> {:error, reason}
    end
  end

  def send_message(user_id, params) when is_binary(user_id) and is_map(params) do
    with :ok <- DirectAdminWhatsApp.require_admin(user_id),
         :ok <- ensure_schema(),
         {:ok, psid} <- required_psid(params["psid"] || params[:psid]),
         {:ok, body} <- required_body(params["body"] || params[:body]),
         :ok <- window_open?(psid),
         {:ok, message_id} <- deliver(psid, body),
         :ok <-
           insert_message(%{
             direction: "outbound",
             psid: psid,
             body: body,
             external_id: message_id,
             event_at: nil,
             page_id: config(:messenger_page_id),
             sender_name: latest_name(psid)
           }) do
      {:ok, %{"ok" => true}}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp events(%{"entry" => entries}) when is_list(entries) do
    Enum.flat_map(entries, fn entry ->
      page_id = entry["id"]

      Enum.map(entry["messaging"] || [], fn event ->
        Map.put(event, "page_id", page_id)
      end)
    end)
  end

  defp events(_), do: []

  defp record(event) do
    page_id = event["page_id"]

    if page_allowed?(page_id) and customer_event?(event) do
      {psid, direction} = parties(event)

      if is_binary(psid) and psid != "" do
        insert_message(%{
          direction: direction,
          psid: psid,
          body: event_body(event),
          external_id: external_id(event),
          event_at: event_time(event["timestamp"]),
          page_id: page_id,
          sender_name: if(direction == "inbound", do: profile_name(psid), else: latest_name(psid))
        })
      else
        :ok
      end
    else
      :ok
    end
  end

  defp customer_event?(event) do
    Enum.any?(["message", "postback", "referral"], &is_map(event[&1]))
  end

  defp event_time(timestamp) when is_integer(timestamp) do
    case DateTime.from_unix(timestamp, :millisecond) do
      {:ok, time} -> time
      {:error, _} -> nil
    end
  end

  defp event_time(_), do: nil

  defp parties(event) do
    message = event["message"] || %{}

    if message["is_echo"] == true do
      {event["recipient"]["id"], "outbound"}
    else
      {event["sender"]["id"], "inbound"}
    end
  end

  defp event_body(event) do
    message = event["message"] || %{}
    text = message["text"] || event["postback"]["title"]

    cond do
      is_binary(text) and String.trim(text) != "" -> String.trim(text)
      is_map(event["referral"]) or is_map(message["referral"]) -> "Opened from a Facebook ad"
      is_list(message["attachments"]) -> "Attachment"
      true -> "Message"
    end
  end

  defp external_id(event) do
    message = event["message"] || %{}
    message["mid"] || event["postback"]["mid"] || fallback_id(event)
  end

  defp fallback_id(event) do
    timestamp = event["timestamp"] || System.system_time(:millisecond)
    "messenger:#{event["sender"]["id"]}:#{timestamp}"
  end

  defp page_allowed?(page_id) do
    case config(:messenger_page_id) do
      configured when is_binary(configured) and configured != "" -> page_id == configured
      _ -> true
    end
  end

  defp window_open?(psid) do
    case Repo.query(
           """
           SELECT EXISTS (
             SELECT 1
             FROM public.messenger_inbox_messages
             WHERE psid = $1 AND direction = 'inbound'
               AND event_at BETWEEN statement_timestamp() - $2::integer * interval '1 second'
                            AND statement_timestamp()
           )
           """,
           [psid, @window_seconds]
         ) do
      {:ok, %{rows: [[true]]}} -> :ok
      {:ok, _} -> {:error, :messenger_window_closed}
      {:error, error} -> database_error(error)
    end
  end

  defp deliver(psid, body) do
    token = config(:messenger_page_access_token)

    if not (is_binary(token) and token != "") do
      {:error, :messenger_not_configured}
    else
      version = config(:messenger_api_version) || "v22.0"

      result =
        request(:post, "https://graph.facebook.com/#{version}/me/messages",
          auth: {:bearer, token},
          json: %{
            recipient: %{id: psid},
            messaging_type: "RESPONSE",
            message: %{text: body}
          }
        )

      case result do
        {:ok, %{status: status, body: %{"message_id" => id}}}
        when status in 200..299 and is_binary(id) and id != "" ->
          {:ok, id}

        {:ok, response} ->
          Logger.error("Messenger send rejected: #{inspect(response.body)}")
          {:error, :messenger_rejected}

        {:error, reason} ->
          Logger.error("Messenger send failed: #{inspect(reason)}")
          {:error, :messenger_rejected}
      end
    end
  end

  defp profile_name(psid) do
    token = config(:messenger_page_access_token)

    if is_binary(token) and token != "" do
      version = config(:messenger_api_version) || "v22.0"

      case request(:get, "https://graph.facebook.com/#{version}/#{psid}",
             auth: {:bearer, token},
             params: [fields: "name"]
           ) do
        {:ok, %{status: 200, body: %{"name" => name}}} when is_binary(name) -> name
        _ -> nil
      end
    end
  end

  defp latest_name(psid) do
    case Repo.query(
           """
           SELECT sender_name
           FROM public.messenger_inbox_messages
           WHERE psid = $1 AND sender_name IS NOT NULL
           ORDER BY created_at DESC
           LIMIT 1
           """,
           [psid]
         ) do
      {:ok, %{rows: [[name]]}} -> name
      _ -> nil
    end
  end

  defp sync_history do
    now = System.system_time(:second)
    last = :persistent_term.get({__MODULE__, :history_sync}, 0)

    if now - last < 60 do
      :ok
    else
      :persistent_term.put({__MODULE__, :history_sync}, now)
      _ = import_history()
      :ok
    end
  end

  defp import_history do
    token = config(:messenger_page_access_token)
    page_id = config(:messenger_page_id)

    if is_binary(token) and token != "" and is_binary(page_id) and page_id != "" do
      version = config(:messenger_api_version) || "v22.0"
      graph = "https://graph.facebook.com/#{version}"
      fields = "id,message,from,created_time,attachments"

      params = [
        platform: "messenger",
        limit: 25,
        fields: "id,participants,messages.limit(25){#{fields}}"
      ]

      fetch_page(graph, "#{page_id}/conversations", token, params)
      |> import_pages(graph, "#{page_id}/conversations", token, params, 200, fn conversation ->
        import_conversation(conversation, graph, token, page_id, fields)
      end)
    end
  end

  defp import_conversation(%{"id" => id} = conversation, graph, token, page_id, fields)
       when is_binary(id) do
    participants = conversation["participants"]["data"] || []

    customer =
      Enum.find(participants, fn
        %{"id" => person_id} when is_binary(person_id) -> person_id != page_id
        _ -> false
      end)

    if customer do
      params = [limit: 25, fields: fields]

      import = fn message -> import_message(message, page_id, customer) end
      import_pages(conversation["messages"], graph, "#{id}/messages", token, params, 500, import)
    end
  end

  defp import_conversation(_, _, _, _, _), do: :ok

  defp import_message(%{"id" => id, "from" => %{"id" => from}} = message, page_id, customer)
       when is_binary(id) and id != "" do
    if from in [page_id, customer["id"]] do
      time = history_time(message["created_time"])
      text = message["message"]
      body = if is_binary(text), do: String.trim(text), else: ""

      insert_message(%{
        direction: if(from == page_id, do: "outbound", else: "inbound"),
        psid: customer["id"],
        body: if(body == "", do: "Attachment", else: body),
        external_id: id,
        page_id: page_id,
        sender_name: customer["name"],
        created_at: time,
        event_at: time
      })
    end
  end

  defp import_message(_, _, _), do: :ok

  defp import_pages(page, graph, path, token, params, remaining, import) do
    import_pages(page, graph, path, token, params, remaining, import, MapSet.new())
  end

  defp import_pages(
         %{"data" => [_ | _] = records} = page,
         graph,
         path,
         token,
         params,
         remaining,
         import,
         seen
       ) do
    batch = Enum.take(records, remaining)
    Enum.each(batch, import)
    left = remaining - length(batch)
    cursor = get_in(page, ["paging", "cursors", "after"])

    if left > 0 and is_binary(get_in(page, ["paging", "next"])) and
         is_binary(cursor) and cursor != "" and not MapSet.member?(seen, cursor) do
      next = fetch_page(graph, path, token, Keyword.put(params, :after, cursor))
      import_pages(next, graph, path, token, params, left, import, MapSet.put(seen, cursor))
    else
      :ok
    end
  end

  defp import_pages(_, _, _, _, _, _, _, _), do: :ok

  defp fetch_page(graph, path, token, params) do
    case request(:get, "#{graph}/#{path}", auth: {:bearer, token}, params: params) do
      {:ok, %{status: 200, body: body}} -> body
      _ -> nil
    end
  end

  defp history_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, time, _} -> time
      _ -> nil
    end
  end

  defp history_time(_), do: nil

  defp insert_message(message) do
    case Repo.query(
           """
           INSERT INTO public.messenger_inbox_messages
             (direction, psid, body, external_id, page_id, sender_name, created_at, event_at)
           VALUES (
             $1, $2, $3, $4, $5, $6,
             COALESCE($7::timestamptz, clock_timestamp()),
             $8
           )
           ON CONFLICT (external_id) WHERE external_id IS NOT NULL DO NOTHING
           """,
           [
             message.direction,
             message.psid,
             message.body,
             message.external_id,
             message.page_id,
             message.sender_name,
             Map.get(message, :created_at),
             Map.get(message, :event_at)
           ]
         ) do
      {:ok, _} -> :ok
      {:error, error} -> database_error(error)
    end
  end

  defp request(method, url, opts) do
    case Application.get_env(:mithril, :messenger_request) do
      fun when is_function(fun, 3) -> fun.(method, url, opts)
      _ -> Req.request([method: method, url: url, receive_timeout: 8_000] ++ opts)
    end
  end

  defp ensure_schema do
    if :persistent_term.get({__MODULE__, :schema}, false) do
      :ok
    else
      with :ok <-
             query_ok("""
             CREATE TABLE IF NOT EXISTS public.messenger_inbox_messages (
               id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
               direction text NOT NULL,
               psid text NOT NULL,
               body text NOT NULL,
               external_id text,
               page_id text,
               sender_name text,
               created_at timestamptz NOT NULL DEFAULT now()
             )
             """),
           :ok <-
             query_ok("""
             ALTER TABLE public.messenger_inbox_messages
             ADD COLUMN IF NOT EXISTS event_at timestamptz
             """),
           :ok <-
             query_ok("""
             CREATE UNIQUE INDEX IF NOT EXISTS messenger_inbox_messages_external_id_idx
             ON public.messenger_inbox_messages (external_id)
             WHERE external_id IS NOT NULL
             """) do
        :persistent_term.put({__MODULE__, :schema}, true)
        :ok
      end
    end
  end

  defp query_ok(sql) do
    case Repo.query(sql) do
      {:ok, _} -> :ok
      {:error, error} -> database_error(error)
    end
  end

  defp required_psid(value) when is_binary(value) do
    psid = String.trim(value)
    if psid == "", do: {:error, :invalid_request}, else: {:ok, psid}
  end

  defp required_psid(_), do: {:error, :invalid_request}

  defp required_body(value) when is_binary(value) do
    body = String.trim(value)
    if body == "" or String.length(body) > 2000, do: {:error, :invalid_request}, else: {:ok, body}
  end

  defp required_body(_), do: {:error, :invalid_request}

  defp configured?(key) do
    value = config(key)
    is_binary(value) and value != ""
  end

  defp config(key), do: Application.get_env(:mithril, key)

  defp database_error(error) do
    Logger.error("Messenger inbox database error: #{inspect(error)}")
    {:error, :database_unavailable}
  end
end
