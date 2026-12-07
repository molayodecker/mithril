defmodule MithrilWeb.WhatsAppCoexistenceController do
  @moduledoc false

  use Phoenix.Controller, formats: [:json, :html]

  alias Mithril.WhatsApp.Coexistence
  alias MithrilWeb.CacheBodyReader

  def verify(conn, params) do
    case Coexistence.verify(params) do
      {:ok, challenge} ->
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(200, challenge)

      {:error, _} ->
        send_resp(conn, 403, "forbidden")
    end
  end

  def receive(conn, _params) do
    raw = CacheBodyReader.body(conn)
    signature = conn |> get_req_header("x-hub-signature-256") |> List.first()

    if Coexistence.valid_signature?(signature, raw) do
      case Coexistence.ingest(conn.body_params) do
        :ok -> json(conn, %{ok: true})
        {:error, _} -> conn |> put_status(500) |> json(%{ok: false})
      end
    else
      send_resp(conn, 403, "forbidden")
    end
  end
end
