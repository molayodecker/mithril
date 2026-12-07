defmodule MithrilWeb.MessengerWebhookController do
  use Phoenix.Controller, formats: [:json, :text]

  alias Mithril.Messenger.Inbox
  alias MithrilWeb.CacheBodyReader

  def verify(conn, params) do
    mode = params["hub.mode"] || params["hub_mode"]
    token = params["hub.verify_token"] || params["hub_verify_token"]
    challenge = params["hub.challenge"] || params["hub_challenge"]

    if Inbox.verify?(mode, token) and is_binary(challenge) do
      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(200, challenge)
    else
      send_resp(conn, 403, "")
    end
  end

  def receive(conn, _params) do
    raw = CacheBodyReader.body(conn)
    signature = conn |> get_req_header("x-hub-signature-256") |> List.first()

    cond do
      not Inbox.valid_signature?(raw, signature) ->
        send_resp(conn, 403, "")

      true ->
        case Inbox.ingest(raw) do
          :ok -> json(conn, %{ok: true})
          {:error, :database_unavailable} -> send_error(conn, 500, "database_unavailable")
        end
    end
  end

  defp send_error(conn, status, reason) do
    conn
    |> put_status(status)
    |> json(%{error: reason})
  end
end
