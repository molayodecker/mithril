defmodule Mithril.Auth.OAuth do
  @moduledoc false

  @apple_issuer "https://appleid.apple.com"
  @apple_jwks_url "https://appleid.apple.com/auth/keys"
  @apple_clock_skew_seconds 60
  # Public bundle IDs. APPLE_CLIENT_IDS replaces this list when it is set.
  @default_apple_client_ids [
    "com.tryinstaclean.pro",
    "com.tryinstaclean.pro.preview",
    "com.tryinstaclean"
  ]

  def verify_google(id_token) when is_binary(id_token) and id_token != "" do
    client_ids = allowed_google_client_ids()

    if client_ids == [] do
      {:error, :oauth_not_configured}
    else
      url = "https://oauth2.googleapis.com/tokeninfo?id_token=#{URI.encode_www_form(id_token)}"

      with {:ok, body} <- get_json(url),
           {:ok, sub} <- required_string(body, "sub"),
           :ok <- assert_audience(body["aud"], client_ids) do
        {:ok,
         %{
           provider: "google",
           subject: sub,
           email: verified_google_email(body),
           name: optional_string(body["name"]),
           given_name: optional_string(body["given_name"]),
           family_name: optional_string(body["family_name"]),
           picture: optional_string(body["picture"])
         }}
      else
        {:error, :oauth_not_configured} -> {:error, :oauth_not_configured}
        _other -> {:error, :invalid_oauth_token}
      end
    end
  end

  def verify_google(_), do: {:error, :invalid_oauth_token}

  def verify_facebook(access_token) when is_binary(access_token) and access_token != "" do
    app_id = Application.get_env(:mithril, :facebook_app_id)
    app_secret = Application.get_env(:mithril, :facebook_app_secret)

    cond do
      not present?(app_id) or not present?(app_secret) ->
        {:error, :oauth_not_configured}

      true ->
        with :ok <- debug_facebook(access_token, app_id, app_secret),
             {:ok, body} <-
               get_json(
                 "https://graph.facebook.com/me?fields=id,email,name&access_token=#{URI.encode_www_form(access_token)}"
               ),
             {:ok, subject} <- required_string(body, "id") do
          {:ok,
           %{
             provider: "facebook",
             subject: subject,
             email: optional_email(body["email"]),
             name: optional_string(body["name"])
           }}
        else
          {:error, :oauth_not_configured} -> {:error, :oauth_not_configured}
          _other -> {:error, :invalid_oauth_token}
        end
    end
  end

  def verify_facebook(_), do: {:error, :invalid_oauth_token}

  def verify_apple(id_token, opts \\ [])

  def verify_apple(id_token, opts)
      when is_binary(id_token) and id_token != "" and is_list(opts) do
    client_ids = allowed_apple_client_ids()

    if client_ids == [] do
      {:error, :oauth_not_configured}
    else
      with {:ok, header} <- jwt_header(id_token),
           :ok <- assert_rs256(header["alg"]),
           {:ok, jwk} <- fetch_apple_jwk(header["kid"]),
           {:ok, claims} <- verify_rs256(id_token, jwk),
           :ok <- assert_issuer(claims["iss"]),
           :ok <- assert_audience(claims["aud"], client_ids),
           :ok <- assert_not_expired(claims["exp"]),
           :ok <- assert_apple_nonce(claims["nonce"], Keyword.get(opts, :nonce)),
           {:ok, subject} <- required_string(claims, "sub") do
        {:ok,
         %{
           provider: "apple",
           subject: subject,
           email: verified_apple_email(claims)
         }}
      else
        {:error, :oauth_not_configured} -> {:error, :oauth_not_configured}
        _other -> {:error, :invalid_oauth_token}
      end
    end
  end

  def verify_apple(_, _), do: {:error, :invalid_oauth_token}

  def google_configured?, do: allowed_google_client_ids() != []

  def facebook_configured? do
    present?(Application.get_env(:mithril, :facebook_app_id)) and
      present?(Application.get_env(:mithril, :facebook_app_secret))
  end

  def apple_configured?, do: allowed_apple_client_ids() != []

  defp debug_facebook(access_token, app_id, app_secret) do
    app_token = "#{app_id}|#{app_secret}"

    url =
      "https://graph.facebook.com/debug_token?input_token=#{URI.encode_www_form(access_token)}&access_token=#{URI.encode_www_form(app_token)}"

    case get_json(url) do
      {:ok, %{"data" => data}} ->
        if data["is_valid"] == true and to_string(data["app_id"] || "") == app_id do
          :ok
        else
          {:error, :invalid_oauth_token}
        end

      _other ->
        {:error, :invalid_oauth_token}
    end
  end

  defp allowed_google_client_ids do
    Application.get_env(:mithril, :google_client_ids, [])
    |> split_client_ids()
  end

  defp allowed_apple_client_ids do
    Application.get_env(:mithril, :apple_client_ids, @default_apple_client_ids)
    |> split_client_ids()
  end

  defp split_client_ids(ids) do
    ids
    |> List.wrap()
    |> Enum.flat_map(&String.split(to_string(&1), ",", trim: true))
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp assert_audience(aud, allowed) when is_binary(aud) do
    if aud in allowed, do: :ok, else: {:error, :invalid_oauth_token}
  end

  defp assert_audience(auds, allowed) when is_list(auds) do
    if Enum.any?(auds, &(&1 in allowed)), do: :ok, else: {:error, :invalid_oauth_token}
  end

  defp assert_audience(_, _), do: {:error, :invalid_oauth_token}

  defp assert_rs256("RS256"), do: :ok
  defp assert_rs256(_), do: {:error, :invalid_oauth_token}

  defp assert_issuer(@apple_issuer), do: :ok
  defp assert_issuer(_), do: {:error, :invalid_oauth_token}

  defp assert_not_expired(exp) when is_integer(exp) do
    if exp > System.system_time(:second) - @apple_clock_skew_seconds do
      :ok
    else
      {:error, :invalid_oauth_token}
    end
  end

  defp assert_not_expired(exp) when is_float(exp), do: assert_not_expired(trunc(exp))

  defp assert_not_expired(exp) when is_binary(exp) do
    case Integer.parse(exp) do
      {seconds, ""} -> assert_not_expired(seconds)
      _other -> {:error, :invalid_oauth_token}
    end
  end

  defp assert_not_expired(_), do: {:error, :invalid_oauth_token}

  # The mobile client hashes the raw nonce before signInAsync. Apple stores that
  # hash in the identity token, and the login request sends the raw nonce back.
  # A missing or different nonce is a replay, so it cannot open a session.
  defp assert_apple_nonce(claim, raw_nonce) when is_binary(claim) and is_binary(raw_nonce) do
    raw_nonce = String.trim(raw_nonce)
    claim = claim |> String.trim() |> String.downcase()
    expected = :crypto.hash(:sha256, raw_nonce) |> Base.encode16(case: :lower)

    if raw_nonce != "" and byte_size(expected) == byte_size(claim) and
         Plug.Crypto.secure_compare(expected, claim) do
      :ok
    else
      {:error, :invalid_oauth_token}
    end
  end

  defp assert_apple_nonce(_, _), do: {:error, :invalid_oauth_token}

  defp fetch_apple_jwk(kid) when is_binary(kid) and kid != "" do
    with {:ok, body} <- get_json(@apple_jwks_url),
         keys when is_list(keys) <- body["keys"],
         %{} = jwk <-
           Enum.find(keys, fn key ->
             key["kid"] == kid and key["kty"] == "RSA" and key["alg"] in [nil, "RS256"]
           end) do
      {:ok, jwk}
    else
      _other -> {:error, :invalid_oauth_token}
    end
  end

  defp fetch_apple_jwk(_), do: {:error, :invalid_oauth_token}

  defp verify_rs256(token, jwk) do
    signer = Joken.Signer.create("RS256", jwk)

    case Joken.verify(token, signer) do
      {:ok, claims} when is_map(claims) -> {:ok, stringify_keys(claims)}
      _other -> {:error, :invalid_oauth_token}
    end
  end

  defp stringify_keys(map) do
    Map.new(map, fn
      {key, value} when is_atom(key) -> {Atom.to_string(key), value}
      pair -> pair
    end)
  end

  defp jwt_header(token) do
    case String.split(token, ".", parts: 3) do
      [header, _payload, _signature] ->
        case decode_json_part(header) do
          {:ok, map} -> {:ok, map}
          _other -> {:error, :invalid_oauth_token}
        end

      _other ->
        {:error, :invalid_oauth_token}
    end
  end

  defp decode_json_part(part) do
    with {:ok, json} <- Base.url_decode64(part, padding: false),
         {:ok, map} when is_map(map) <- Jason.decode(json) do
      {:ok, map}
    else
      _other -> :error
    end
  end

  defp get_json(url) do
    client = Application.get_env(:mithril, :auth_http, &default_get/1)

    case client.(url) do
      {:ok, %{status: 200, body: body}} when is_map(body) -> {:ok, body}
      {:ok, %{status: 200, body: body}} when is_binary(body) -> Jason.decode(body)
      _other -> {:error, :invalid_oauth_token}
    end
  end

  defp default_get(url) do
    Req.get(url, decode_json: [keys: :strings])
  end

  defp required_string(map, key) do
    case optional_string(map[key]) do
      nil -> :error
      value -> {:ok, value}
    end
  end

  defp verified_google_email(body) do
    if verified_claim?(body["email_verified"]) do
      optional_email(body["email"])
    end
  end

  defp verified_apple_email(claims) do
    if verified_claim?(claims["email_verified"]) do
      optional_email(claims["email"])
    end
  end

  defp verified_claim?(true), do: true
  defp verified_claim?("true"), do: true
  defp verified_claim?(_), do: false

  defp optional_email(value) do
    case optional_string(value) do
      nil -> nil
      email -> String.downcase(email)
    end
  end

  defp optional_string(value) when is_binary(value) do
    value = String.trim(value)
    if value == "", do: nil, else: value
  end

  defp optional_string(_), do: nil

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_), do: false
end
