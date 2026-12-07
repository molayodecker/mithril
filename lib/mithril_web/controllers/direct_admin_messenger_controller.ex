defmodule MithrilWeb.DirectAdminMessengerController do
  use Phoenix.Controller, formats: [:json]

  alias Mithril.Messenger.Inbox

  def index(conn, _params) do
    respond(conn, Inbox.list_threads(user_id(conn)), fn threads -> %{threads: threads} end)
  end

  def messages(conn, params) do
    respond(conn, Inbox.list_messages(user_id(conn), params["psid"]), fn messages ->
      %{messages: messages}
    end)
  end

  def send(conn, params) do
    respond(conn, Inbox.send_message(user_id(conn), params))
  end

  defp user_id(conn), do: conn.assigns.instaclean_user_id

  defp respond(conn, result, mapper \\ & &1)

  defp respond(conn, {:ok, value}, mapper) do
    json(conn, mapper.(value))
  end

  defp respond(conn, {:error, reason}, _mapper) do
    {status, message} = error_response(reason)

    conn
    |> put_status(status)
    |> json(%{error: message})
  end

  defp error_response(:forbidden), do: {403, "forbidden"}
  defp error_response(:invalid_request), do: {422, "invalid_request"}
  defp error_response(:messenger_not_configured), do: {503, "messenger_not_configured"}
  defp error_response(:messenger_rejected), do: {502, "messenger_rejected"}
  defp error_response(:messenger_window_closed), do: {422, "messenger_window_closed"}
  defp error_response(:database_unavailable), do: {503, "database_unavailable"}
  defp error_response(reason) when is_atom(reason), do: {422, Atom.to_string(reason)}
  defp error_response(_), do: {500, "internal_error"}
end
