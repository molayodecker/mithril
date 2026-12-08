defmodule Mithril.Auth do
  @moduledoc """
  Mithril login for API clients. Supports email/password, phone OTP,
  Google, Facebook, and Sign in with Apple, and issues JWTs.
  """

  require Logger

  alias Mithril.Auth.OAuth
  alias Mithril.Auth.Phone
  alias Mithril.Auth.SMS
  alias Mithril.Auth.TestPhones
  alias Mithril.Auth.Token
  alias Mithril.Auth.WhatsAppOtp
  alias Mithril.Notifications.Resend
  alias Mithril.Repo

  @password_reset_ttl_seconds 1800
  @password_reset_cooldown_seconds 60
  @default_password_reset_redirect "instaclean-pro://reset-password"
  @otp_ttl_seconds 600
  @otp_resend_seconds 30
  @otp_max_attempts 5
  @otp_phone_hourly_limit 5
  @otp_ip_hourly_limit 25

  def methods do
    %{
      email_password: true,
      phone: SMS.configured?(),
      google: OAuth.google_configured?(),
      facebook: OAuth.facebook_configured?(),
      apple: OAuth.apple_configured?()
    }
  end

  def login(identifier, password) when is_binary(identifier) and is_binary(password) do
    identifier = normalize_login(identifier)

    with {:ok, account} <- fetch_account_for_login(identifier),
         :ok <- verify_password(password, account.password_hash),
         {:ok, tokens} <- issue_session(account) do
      {:ok, tokens}
    else
      :error -> {:error, :invalid_credentials}
      {:error, :invalid_credentials} -> {:error, :invalid_credentials}
      {:error, :password_not_set} -> {:error, :password_not_set}
      {:error, reason} -> {:error, reason}
    end
  end

  def login(_, _), do: {:error, :invalid_credentials}

  def request_otp(phone, opts \\ %{}) do
    should_create_user? =
      truthy?(Map.get(opts, "should_create_user", Map.get(opts, :should_create_user, true)))

    request_ip =
      normalize_request_ip(Map.get(opts, "request_ip", Map.get(opts, :request_ip)))

    with {:ok, phone} <- normalize_phone(phone),
         :ok <- ensure_sms_configured(phone),
         :ok <- ensure_otp_account(phone, should_create_user?),
         {:ok, code} <- create_otp(phone, request_ip),
         {:ok, delivery} <- deliver_phone_otp(phone, code) do
      {:ok, %{ok: true, whatsapp_sent: delivery.whatsapp_sent}}
    end
  end

  def verify_otp(phone, token) when is_binary(token) do
    with {:ok, phone} <- normalize_phone(phone),
         {:ok, account} <- consume_otp(phone, token),
         {:ok, tokens} <- issue_session(account) do
      {:ok, tokens}
    end
  end

  def verify_otp(_, _), do: {:error, :invalid_otp}

  def oauth(provider, token, opts \\ [])

  def oauth(provider, token, opts)
      when provider in ["google", "facebook", "apple"] and is_binary(token) and is_list(opts) do
    with {:ok, identity} <- verify_oauth(provider, token, opts),
         identity = apply_client_apple_name(identity, opts),
         {:ok, account} <- find_or_create_oauth_account(identity),
         {:ok, tokens} <- issue_session(account) do
      {:ok, tokens}
    end
  end

  def oauth(_, _, _), do: {:error, :invalid_provider}

  def refresh(refresh_token) when is_binary(refresh_token) do
    hash = hash_refresh(refresh_token)

    Repo.transaction(fn ->
      with {:ok, user_id, purpose} <- claim_refresh(hash),
           :ok <- if(purpose == "password_reset", do: {:error, :invalid_refresh_token}, else: :ok),
           {:ok, account} <- fetch_account_by_id(user_id),
           {:ok, tokens} <- issue_session_for_purpose(account, purpose) do
        tokens
      else
        {:error, :not_found} -> Repo.rollback(:invalid_refresh_token)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, tokens} -> {:ok, tokens}
      {:error, reason} -> {:error, reason}
    end
  end

  def refresh(_), do: {:error, :invalid_refresh_token}

  def logout(refresh_token) when is_binary(refresh_token) do
    _ = revoke_refresh(hash_refresh(refresh_token))
    :ok
  end

  def logout(_), do: :ok

  def me(user_id) when is_binary(user_id) do
    with {:ok, account} <- fetch_account_by_id(user_id),
         {:ok, roles} <- fetch_roles(user_id),
         {:ok, cleaner_state} <- fetch_cleaner_state(user_id),
         {:ok, profile} <- fetch_profile(user_id) do
      user =
        account
        |> session_user(profile)
        |> Map.put(:status, account.status)
        |> Map.put(:admin, "admin" in roles)
        |> Map.put(:reviewer, "reviewer" in roles)
        |> Map.put(:roles, roles)
        |> Map.put(
          :permissions,
          Enum.filter(roles, &Mithril.OpsPermissions.valid?/1)
        )
        |> Map.put(:cleanerVerified, cleaner_state.verified)
        |> Map.put(:cleanerStatus, cleaner_state.status)
        |> Map.put(:first_name, profile.first_name)
        |> Map.put(:last_name, profile.last_name)
        |> Map.put(:avatar_url, profile.avatar_url)
        |> Map.put(:address, profile.address)
        |> Map.put(:location, profile.location)

      {:ok, user}
    end
  end

  @doc """
  Server-side activation checklist for the signed-in cleaner.

  Mirrors mobile `cleaner-activate-profile` / `cleanerActivation` rules so the app
  can load status over GET `/auth/*` when `/mobile/query` is unavailable.
  """
  def cleaner_activation_status(user_id) when is_binary(user_id) do
    uuid = dump_uuid(user_id)

    with {:ok, profile} <- fetch_profile(user_id),
         {:ok, cleaner} <- fetch_cleaner_activation_row(uuid),
         {:ok, payout_count} <- count_payout_methods_for_user(uuid) do
      specialties = cleaner.specialties
      has_offered = is_list(specialties) and specialties != []

      {:ok,
       %{
         hasOfferedServices: has_offered,
         hasConfirmedRate: hourly_rate_confirmed?(cleaner.hourly_rate, cleaner.rate_set_at),
         hasPayoutMethod: payout_count > 0,
         hasUploadedPhoto: uploaded_profile_photo?(profile.avatar_url),
         hasServiceLocation: service_location_step_complete?(profile),
         specialties: specialties || [],
         serviceCategories: cleaner.service_categories || [],
         hourlyRate: decimal_to_float(cleaner.hourly_rate),
         rateSetAt: datetime_to_iso8601(cleaner.rate_set_at),
         avatarUrl: profile.avatar_url,
         address: profile.address
       }}
    end
  end

  def cleaner_activation_status(_), do: {:error, :invalid_credentials}

  @profile_roles MapSet.new(["customer", "cleaner"])

  def update_profile(user_id, attrs) when is_binary(user_id) and is_map(attrs) do
    with {:ok, _account} <- fetch_account_by_id(user_id),
         {:ok, fields} <- normalize_profile_attrs(attrs),
         :ok <- persist_profile(user_id, fields) do
      me(user_id)
    end
  end

  def update_profile(_, _), do: {:error, :invalid_profile}

  def check_availability(params, exclude_user_id \\ nil) when is_map(params) do
    email = profile_optional_string(params, ["email", :email])
    phone = profile_optional_string(params, ["phone", :phone])

    if is_nil(email) and is_nil(phone) do
      {:error, :invalid_profile}
    else
      with {:ok, email_exists} <- email_taken?(email, exclude_user_id),
           {:ok, phone_exists} <- phone_taken?(phone, exclude_user_id) do
        {:ok, availability_payload(email, phone, email_exists, phone_exists)}
      end
    end
  end

  @doc """
  Read-only sign-in lookup used by the phone and email screens before a session exists.

  Returns the mobile `lookup_sign_in_account` row. The caller already supplied the
  identifier, and the result says whether that account can use phone OTP or must
  continue with another provider. Password hashes are never returned.
  """
  def lookup_sign_in_account(identifier) when is_binary(identifier) do
    raw = String.trim(identifier)

    cond do
      raw == "" or byte_size(raw) > 320 ->
        {:ok, empty_sign_in_lookup()}

      String.contains?(raw, "@") ->
        lookup_sign_in_account(:email, normalize_login(raw))

      true ->
        case Phone.normalize(raw) do
          {:ok, e164} -> lookup_sign_in_account(:phone, phone_lookup_variants(e164))
          :error -> {:ok, empty_sign_in_lookup()}
        end
    end
  end

  def lookup_sign_in_account(_), do: {:ok, empty_sign_in_lookup()}

  def admin?(user_id) when is_binary(user_id), do: has_role?(user_id, "admin")

  def reviewer?(user_id) when is_binary(user_id), do: has_role?(user_id, "reviewer")

  def staff?(user_id) when is_binary(user_id),
    do: admin?(user_id) or reviewer?(user_id) or ops_access?(user_id)

  def ops_access?(user_id) when is_binary(user_id) do
    case Repo.query(
           """
           SELECT EXISTS (
             SELECT 1
             FROM public.user_roles
             WHERE user_id = $1::uuid
               AND role_id = ANY($2::text[])
           )
           """,
           [dump_uuid(user_id), Mithril.OpsPermissions.ids()]
         ) do
      {:ok, %{rows: [[true]]}} -> true
      _ -> false
    end
  end

  def ops_access?(_), do: false

  def find_user_for_staff_access(attrs) when is_map(attrs) do
    email = blank_to_nil(Map.get(attrs, :email) || Map.get(attrs, "email"))
    phone = blank_to_nil(Map.get(attrs, :phone) || Map.get(attrs, "phone"))
    user_id = blank_to_nil(Map.get(attrs, :user_id) || Map.get(attrs, "userId"))
    find_staff_user(email, phone, user_id)
  end

  def sync_staff_roles(user_id, desired_roles)
      when is_binary(user_id) and is_list(desired_roles) do
    desired = Enum.filter(desired_roles, &(&1 in ~w(admin reviewer))) |> Enum.uniq()

    with {:ok, roles} <- fetch_roles(user_id) do
      current = Enum.filter(roles, &(&1 in ~w(admin reviewer)))
      to_add = desired -- current
      to_remove = current -- desired

      with :ok <-
             Enum.reduce_while(to_add, :ok, fn role, :ok ->
               case insert_staff_role(user_id, role) do
                 :ok -> {:cont, :ok}
                 {:error, reason} -> {:halt, {:error, reason}}
               end
             end),
           :ok <-
             Enum.reduce_while(to_remove, :ok, fn role, :ok ->
               case revoke_staff_role(user_id, role) do
                 :ok -> {:cont, :ok}
                 {:error, :role_not_assigned} -> {:cont, :ok}
                 {:error, reason} -> {:halt, {:error, reason}}
               end
             end) do
        :ok
      end
    end
  end

  def sync_ops_permissions(user_id, desired_ids)
      when is_binary(user_id) and is_list(desired_ids) do
    desired = Enum.filter(desired_ids, &Mithril.OpsPermissions.valid?/1) |> Enum.uniq()

    with {:ok, roles} <- fetch_roles(user_id) do
      current =
        Enum.filter(roles, &Mithril.OpsPermissions.valid?/1)

      to_add = desired -- current
      to_remove = current -- desired

      with :ok <-
             Enum.reduce_while(to_add, :ok, fn role, :ok ->
               case assign_user_role(user_id, role) do
                 :ok -> {:cont, :ok}
                 {:error, reason} -> {:halt, {:error, reason}}
               end
             end),
           :ok <-
             Enum.reduce_while(to_remove, :ok, fn role, :ok ->
               case delete_user_role(user_id, role) do
                 :ok -> {:cont, :ok}
                 {:error, :role_not_assigned} -> {:cont, :ok}
                 {:error, reason} -> {:halt, {:error, reason}}
               end
             end) do
        :ok
      end
    end
  end

  def staff_uuid?(uid) when is_binary(uid) do
    case Ecto.UUID.cast(uid) do
      {:ok, user_id} -> staff?(user_id)
      :error -> false
    end
  end

  defp has_role?(user_id, role) when is_binary(user_id) and is_binary(role) do
    case Repo.query(
           """
           SELECT EXISTS (
             SELECT 1
             FROM public.user_roles
             WHERE user_id = $1::uuid
               AND role_id = $2
           )
           """,
           [dump_uuid(user_id), role]
         ) do
      {:ok, %{rows: [[true]]}} -> true
      _other -> false
    end
  end

  defp fetch_roles(user_id) do
    case Repo.query(
           """
           SELECT role_id::text
           FROM public.user_roles
           WHERE user_id = $1::uuid
           ORDER BY role_id
           """,
           [dump_uuid(user_id)]
         ) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &hd/1)}
      {:error, error} -> database_error(error)
    end
  end

  defp fetch_cleaner_state(user_id) do
    case Repo.query(
           """
           SELECT COALESCE(verified, false), status::text
           FROM public.cleaner_data
           WHERE user_id = $1::uuid
           LIMIT 1
           """,
           [dump_uuid(user_id)]
         ) do
      {:ok, %{rows: [[verified, status]]}} -> {:ok, %{verified: verified == true, status: status}}
      {:ok, %{rows: []}} -> {:ok, %{verified: false, status: nil}}
      {:error, error} -> database_error(error)
    end
  end

  def provision_admin(email, password) when is_binary(email) and is_binary(password) do
    provision_admin(%{email: email, password: password})
  end

  def provision_admin(_, _), do: {:error, :invalid_email}

  def provision_admin(attrs) when is_map(attrs) do
    email = blank_to_nil(Map.get(attrs, :email) || Map.get(attrs, "email"))
    phone = blank_to_nil(Map.get(attrs, :phone) || Map.get(attrs, "phone"))
    password = blank_to_nil(Map.get(attrs, :password) || Map.get(attrs, "password"))

    with {:ok, email, phone} <- normalize_admin_identifiers(email, phone),
         :ok <- validate_admin_credentials(email, phone, password) do
      password_hash = if password, do: Bcrypt.hash_pwd_salt(password)

      case fetch_or_link_admin_account(email, phone) do
        {:ok, account} ->
          with :ok <- sync_admin_contact(account.user_id, email, phone),
               :ok <- maybe_upsert_phone_identity(account.user_id, phone) do
            finalize_admin(account.user_id, password_hash)
          end

        {:error, :not_found} ->
          with {:ok, user_id} <-
                 insert_user_and_account(%{
                   email: email,
                   phone: phone,
                   password_hash: password_hash
                 }),
               :ok <- maybe_upsert_phone_identity(user_id, phone) do
            finalize_admin(user_id, nil)
          end

        other ->
          other
      end
    end
  end

  def grant_staff(attrs) when is_map(attrs) do
    role = to_string(Map.get(attrs, :role) || Map.get(attrs, "role") || "admin")
    email = blank_to_nil(Map.get(attrs, :email) || Map.get(attrs, "email"))
    phone = blank_to_nil(Map.get(attrs, :phone) || Map.get(attrs, "phone"))
    user_id = blank_to_nil(Map.get(attrs, :user_id) || Map.get(attrs, "userId"))

    with {:ok, role} <- staff_role(role),
         {:ok, user} <- find_staff_user(email, phone, user_id),
         :ok <- insert_staff_role(user.id, role) do
      {:ok,
       %{
         id: user.id,
         email: user.email,
         phone: user.phone,
         role: role,
         admin: admin?(user.id),
         reviewer: reviewer?(user.id)
       }}
    end
  end

  def revoke_staff_role(user_id, role) when is_binary(user_id) and is_binary(role) do
    with {:ok, role} <- staff_role(role),
         :ok <- delete_user_role(user_id, role) do
      :ok
    end
  end

  def set_password(user_id, password, current_password \\ nil)

  def set_password(_user_id, password, _current_password)
      when not is_binary(password) or password == "" do
    {:error, :weak_password}
  end

  def set_password(user_id, password, {:recovery, access_token})
      when is_binary(user_id) and is_binary(password) and is_binary(access_token) do
    with :ok <- validate_password(password),
         {:ok, _account} <- fetch_account_by_id(user_id) do
      password_hash = Bcrypt.hash_pwd_salt(password)

      Repo.transaction(fn ->
        case Repo.query(
               """
               UPDATE public.mithril_password_resets
               SET used_at = now()
               WHERE user_id = $1::uuid
                 AND access_token_hash = $2
                 AND used_at IS NULL
                 AND expires_at > now()
               RETURNING id
               """,
               [dump_uuid(user_id), hash_refresh(access_token)]
             ) do
          {:ok, %{num_rows: 1}} ->
            case update_password_and_revoke_sessions(user_id, password_hash) do
              :ok -> :ok
              {:error, reason} -> Repo.rollback(reason)
            end

          _ ->
            Repo.rollback(:invalid_credentials)
        end
      end)
      |> case do
        {:ok, :ok} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def set_password(_user_id, _password, :recovery), do: {:error, :invalid_credentials}

  def set_password(user_id, password, current_password)
      when is_binary(user_id) and is_binary(password) do
    with :ok <- validate_password(password),
         {:ok, account} <- fetch_account_by_id(user_id),
         :ok <- authorize_password_change(account, current_password) do
      password_hash = Bcrypt.hash_pwd_salt(password)
      update_password_and_revoke_sessions(user_id, password_hash)
    end
  end

  def request_password_reset(email, redirect_to \\ nil)

  def request_password_reset(email, redirect_to) when is_binary(email) do
    email = normalize_login(email)

    with :ok <- validate_email(email) do
      case fetch_account_for_login(email) do
        {:ok, account} ->
          deliver_password_reset(account, redirect_to)

        :error ->
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def request_password_reset(_email, _redirect_to), do: {:error, :invalid_email}

  defp deliver_password_reset(account, redirect_to) do
    case reserve_password_reset(account.user_id) do
      {:ok, :cooldown} ->
        :ok

      {:ok, reset_id} ->
        with {:ok, session} <- issue_recovery_session(account),
             :ok <- activate_password_reset(reset_id, session) do
          case send_password_reset_email(account.email, session, redirect_to) do
            :ok ->
              :ok

            {:error, reason} ->
              _ = revoke_refresh(hash_refresh(session.refresh_token))
              {:error, reason}
          end
        else
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp reserve_password_reset(user_id) do
    Repo.transaction(fn ->
      with :ok <- lock_transaction_keys(["password-reset:#{user_id}"]) do
        cutoff = DateTime.add(DateTime.utc_now(), -@password_reset_cooldown_seconds, :second)

        case Repo.query(
               """
               INSERT INTO public.mithril_password_resets (user_id, token_hash, expires_at)
               SELECT $1::uuid, $2, now() + ($3 * interval '1 second')
               WHERE NOT EXISTS (
                 SELECT 1 FROM public.mithril_password_resets
                 WHERE user_id = $1::uuid AND inserted_at > $4
               )
               RETURNING id::text
               """,
               [
                 dump_uuid(user_id),
                 hash_refresh(Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)),
                 @password_reset_ttl_seconds,
                 cutoff
               ]
             ) do
          {:ok, %{rows: [[id]]}} -> id
          {:ok, %{rows: []}} -> :cooldown
          {:error, error} -> Repo.rollback(error)
        end
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, result} -> {:ok, result}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      {:error, error} -> database_error(error)
    end
  end

  defp activate_password_reset(reset_id, session) do
    case Repo.query(
           """
           UPDATE public.mithril_password_resets
           SET token_hash = $2, access_token_hash = $3
           WHERE id = $1::uuid AND used_at IS NULL AND expires_at > now()
           """,
           [
             dump_uuid(reset_id),
             hash_refresh(session.refresh_token),
             hash_refresh(session.access_token)
           ]
         ) do
      {:ok, %{num_rows: 1}} -> :ok
      {:error, error} -> database_error(error)
      _ -> {:error, :invalid_refresh_token}
    end
  end

  defp send_password_reset_email(email, session, redirect_to) do
    link = password_reset_link(redirect_to, session)

    Resend.deliver(%{
      to: email,
      subject: "Reset your Instaclean password",
      text: """
      Reset your Instaclean password by opening this link on your phone:

      #{link}

      This link expires in 30 minutes. If you did not ask for a reset, you can ignore this email.
      """,
      html: """
      <p>Reset your Instaclean password by opening this link on your phone:</p>
      <p><a href="#{html_escape(link)}">Reset password</a></p>
      <p>This link expires in 30 minutes. If you did not ask for a reset, you can ignore this email.</p>
      """
    })
  end

  defp password_reset_link(redirect_to, session) do
    base = normalize_password_reset_redirect(redirect_to)
    separator = if String.contains?(base, "?"), do: "&", else: "?"

    access_token = URI.encode_www_form(session.access_token)
    refresh_token = URI.encode_www_form(session.refresh_token)
    "#{base}#{separator}access_token=#{access_token}&refresh_token=#{refresh_token}&type=recovery"
  end

  defp normalize_password_reset_redirect(redirect_to) when is_binary(redirect_to) do
    uri = URI.parse(String.trim(redirect_to))

    if allowed_password_reset_redirect?(uri) do
      URI.to_string(%{uri | query: nil, fragment: nil})
    else
      @default_password_reset_redirect
    end
  end

  defp normalize_password_reset_redirect(_redirect_to), do: @default_password_reset_redirect

  defp allowed_password_reset_redirect?(%URI{scheme: scheme, host: host, path: path}) do
    cond do
      scheme in ["instaclean-pro", "instaclean-pro-dev", "instaclean-pro-preview", "instaclean"] and
          (host in ["reset-password", nil, ""] or path in ["/reset-password", "reset-password"]) ->
        true

      scheme == "https" and host in ["tryinstaclean.com", "www.tryinstaclean.com"] and
        is_binary(path) and String.starts_with?(path, "/reset-password") ->
        true

      true ->
        false
    end
  end

  defp html_escape(value) do
    value
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end

  def register(email, password) when is_binary(email) and is_binary(password) do
    email = normalize_login(email)

    with :ok <- validate_email(email),
         :ok <- validate_password(password) do
      password_hash = Bcrypt.hash_pwd_salt(password)

      with {:ok, user_id} <-
             insert_user_and_account(%{email: email, password_hash: password_hash}),
           {:ok, account} <- fetch_account_by_id(user_id),
           {:ok, tokens} <- issue_session(account) do
        Mithril.Auth.SignupEmail.deliver(account)
        {:ok, tokens}
      end
    end
  end

  def register(_, _), do: {:error, :invalid_email}

  defp issue_session(account), do: issue_session(account, purpose: nil, ttl: nil)

  defp issue_recovery_session(account) do
    issue_session(account, purpose: "password_reset", ttl: @password_reset_ttl_seconds)
  end

  defp issue_session_for_purpose(account, _purpose), do: issue_session(account)

  defp issue_session(account, opts) do
    user = session_user(account)
    purpose = Keyword.get(opts, :purpose)
    ttl = Keyword.get(opts, :ttl)
    exp = if is_integer(ttl), do: DateTime.to_unix(DateTime.add(DateTime.utc_now(), ttl, :second))

    with {:ok, access_token, _claims} <-
           Token.issue(account.user_id, %{
             email: user.email,
             phone: user.phone,
             purpose: purpose,
             exp: exp
           }),
         {:ok, refresh_token} <- persist_refresh(account.user_id, purpose: purpose, ttl: ttl) do
      {:ok,
       %{
         access_token: access_token,
         refresh_token: refresh_token,
         token_type: "bearer",
         expires_in: ttl || Token.access_ttl(),
         user: user
       }}
    end
  end

  defp persist_refresh(user_id, opts) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    hash = hash_refresh(token)
    ttl = Keyword.get(opts, :ttl) || Token.refresh_ttl()
    expires_at = DateTime.add(DateTime.utc_now(), ttl, :second)

    case Repo.query(
           """
           INSERT INTO public.mithril_refresh_tokens (user_id, token_hash, expires_at, purpose)
           VALUES ($1::uuid, $2, $3, $4)
           """,
           [dump_uuid(user_id), hash, expires_at, Keyword.get(opts, :purpose)]
         ) do
      {:ok, _} -> {:ok, token}
      {:error, error} -> database_error(error)
    end
  end

  defp claim_refresh(hash) do
    case Repo.query(
           """
           UPDATE public.mithril_refresh_tokens
           SET revoked_at = now()
           WHERE token_hash = $1
             AND revoked_at IS NULL
             AND expires_at > now()
           RETURNING user_id::text, purpose
           """,
           [hash]
         ) do
      {:ok, %{num_rows: 1, rows: [[user_id, purpose]]}} -> {:ok, user_id, purpose}
      {:ok, _} -> {:error, :invalid_refresh_token}
      {:error, error} -> database_error(error)
    end
  end

  defp revoke_refresh(hash) do
    Repo.query(
      "UPDATE public.mithril_refresh_tokens SET revoked_at = now() WHERE token_hash = $1 AND revoked_at IS NULL",
      [hash]
    )
  end

  defp fetch_account_for_login(identifier) do
    phone =
      case Phone.normalize(identifier) do
        {:ok, value} -> value
        :error -> nil
      end

    case Repo.query(
           """
           SELECT a.user_id::text, a.email, a.phone, a.password_hash, u.status::text
           FROM public.mithril_auth_accounts a
           JOIN public.users u ON u.id = a.user_id
           WHERE u.status::text = 'active'
             AND (
               lower(coalesce(a.email, '')) = $1
               OR a.phone = $1
               OR a.phone = $2
               OR lower(btrim(coalesce(u.phone, ''))) = $1
               OR ($2 IS NOT NULL AND lower(btrim(coalesce(u.phone, ''))) = $2)
             )
           """,
           [identifier, phone]
         ) do
      {:ok, %{num_rows: 1, rows: [[user_id, email, stored_phone, password_hash, status]]}} ->
        {:ok, account(user_id, email, stored_phone, password_hash, status)}

      {:ok, _} ->
        _ = Bcrypt.no_user_verify()
        :error

      {:error, error} ->
        database_error(error)
    end
  end

  defp fetch_account_by_id(user_id) do
    case Repo.query(
           """
           SELECT a.user_id::text, a.email, a.phone, a.password_hash, u.status::text
           FROM public.mithril_auth_accounts a
           JOIN public.users u ON u.id = a.user_id
           WHERE a.user_id = $1::uuid
             AND u.status::text = 'active'
           """,
           [dump_uuid(user_id)]
         ) do
      {:ok, %{num_rows: 1, rows: [[id, email, phone, password_hash, status]]}} ->
        {:ok, account(id, email, phone, password_hash, status)}

      {:ok, _} ->
        {:error, :not_found}

      {:error, error} ->
        database_error(error)
    end
  end

  defp fetch_account_by_phone(phone) do
    case Repo.query(
           """
           SELECT a.user_id::text, a.email, a.phone, a.password_hash, u.status::text
           FROM public.mithril_auth_accounts a
           JOIN public.users u ON u.id = a.user_id
           WHERE u.status::text = 'active'
             AND (a.phone = $1 OR lower(coalesce(a.email, '')) = $1)
           """,
           [phone]
         ) do
      {:ok, %{num_rows: 1, rows: [[id, email, stored_phone, password_hash, status]]}} ->
        {:ok, account(id, email, stored_phone, password_hash, status)}

      {:ok, _} ->
        {:error, :not_found}

      {:error, error} ->
        database_error(error)
    end
  end

  defp fetch_account_by_email(email) when is_binary(email) do
    case Repo.query(
           """
           SELECT a.user_id::text, a.email, a.phone, a.password_hash, u.status::text
           FROM public.mithril_auth_accounts a
           JOIN public.users u ON u.id = a.user_id
           WHERE u.status::text = 'active'
             AND (
               lower(coalesce(a.email, '')) = $1
               OR lower(coalesce(u.email, '')) = $1
             )
           """,
           [email]
         ) do
      {:ok, %{num_rows: 1, rows: [[id, stored_email, phone, password_hash, status]]}} ->
        {:ok, account(id, stored_email, phone, password_hash, status)}

      {:ok, _} ->
        {:error, :not_found}

      {:error, error} ->
        database_error(error)
    end
  end

  defp fetch_account_by_email(_), do: {:error, :not_found}

  defp fetch_account_by_identity(provider, subject) do
    case Repo.query(
           """
           SELECT a.user_id::text, a.email, a.phone, a.password_hash, u.status::text
           FROM public.mithril_auth_identities i
           JOIN public.mithril_auth_accounts a ON a.user_id = i.user_id
           JOIN public.users u ON u.id = a.user_id
           WHERE i.provider = $1
             AND i.provider_subject = $2
             AND u.status::text = 'active'
           """,
           [provider, subject]
         ) do
      {:ok, %{num_rows: 1, rows: [[id, email, phone, password_hash, status]]}} ->
        {:ok, account(id, email, phone, password_hash, status)}

      {:ok, _} ->
        {:error, :not_found}

      {:error, error} ->
        database_error(error)
    end
  end

  defp verify_password(_password, hash) when hash in [nil, ""] do
    {:error, :password_not_set}
  end

  defp verify_password(password, hash) do
    if Bcrypt.verify_pass(password, hash) do
      :ok
    else
      {:error, :invalid_credentials}
    end
  end

  defp authorize_password_change(%{password_hash: hash}, _current) when hash in [nil, ""] do
    :ok
  end

  defp authorize_password_change(%{password_hash: hash}, current) when is_binary(current) do
    verify_password(current, hash)
  end

  defp authorize_password_change(_account, _current) do
    {:error, :current_password_required}
  end

  defp ensure_sms_configured(phone) do
    if SMS.deliverable?(phone), do: :ok, else: {:error, :sms_not_configured}
  end

  # Sign-in always sends the same code by SMS and WhatsApp. A WhatsApp miss
  # (not on WhatsApp, blocked recipient, template failure) does not fail the text.
  defp deliver_phone_otp(phone, code) do
    case SMS.send_otp(phone, code) do
      :ok ->
        {:ok, %{whatsapp_sent: send_whatsapp_otp(phone, code)}}

      {:error, reason} ->
        if send_whatsapp_otp(phone, code) do
          {:ok, %{whatsapp_sent: true}}
        else
          {:error, reason}
        end
    end
  end

  defp send_whatsapp_otp(phone, code) do
    WhatsAppOtp.send(phone, code) == :ok
  end

  defp ensure_otp_account(_phone, true), do: :ok

  defp ensure_otp_account(phone, false) do
    case fetch_account_by_phone(phone) do
      {:ok, _} -> :ok
      {:error, :not_found} -> {:error, :user_not_found}
      other -> other
    end
  end

  defp create_otp(phone, request_ip) do
    lock_keys = ["otp-phone:#{phone}"] ++ maybe_lock_key("otp-ip", request_ip)

    Repo.transaction(fn ->
      with :ok <- lock_transaction_keys(lock_keys),
           :ok <- maybe_enforce_otp_rate_limit(phone, request_ip),
           {:ok, code} <- persist_otp(phone, request_ip) do
        code
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, code} -> {:ok, code}
      {:error, reason} -> {:error, reason}
    end
  end

  defp maybe_enforce_otp_rate_limit(phone, request_ip) do
    if TestPhones.configured?(phone) do
      :ok
    else
      ensure_otp_not_rate_limited(phone, request_ip)
    end
  end

  defp ensure_otp_not_rate_limited(phone, request_ip) do
    case Repo.query(
           """
           SELECT
             EXISTS (
               SELECT 1
               FROM public.mithril_auth_otps
               WHERE phone = $1
                 AND inserted_at > now() - ($2 * interval '1 second')
             ) AS resend_limited,
             (
               SELECT count(*)
               FROM public.mithril_auth_otps
               WHERE phone = $1
                 AND inserted_at > now() - interval '1 hour'
             ) >= $3 AS phone_limited,
             CASE
               WHEN $4::text IS NULL OR $4::text = '' THEN false
               ELSE (
                 SELECT count(*)
                 FROM public.mithril_auth_otps
                 WHERE request_ip = $4::text
                   AND inserted_at > now() - interval '1 hour'
               ) >= $5
             END AS ip_limited
           """,
           [
             phone,
             @otp_resend_seconds,
             @otp_phone_hourly_limit,
             request_ip,
             @otp_ip_hourly_limit
           ]
         ) do
      {:ok, %{rows: [[false, false, false]]}} -> :ok
      {:ok, %{rows: [[_, _, _]]}} -> {:error, :otp_rate_limited}
      {:error, error} -> database_error(error)
    end
  end

  defp persist_otp(phone, request_ip) do
    code = TestPhones.lookup(phone) || otp_code()
    hash = hash_refresh(code)
    expires_at = DateTime.add(DateTime.utc_now(), @otp_ttl_seconds, :second)

    with {:ok, _} <-
           Repo.query(
             """
             UPDATE public.mithril_auth_otps
             SET consumed_at = now()
             WHERE phone = $1 AND consumed_at IS NULL
             """,
             [phone]
           ),
         {:ok, _} <-
           Repo.query(
             """
             INSERT INTO public.mithril_auth_otps (phone, code_hash, expires_at, request_ip)
             VALUES ($1, $2, $3, $4)
             """,
             [phone, hash, expires_at, request_ip]
           ) do
      {:ok, code}
    else
      {:error, error} -> database_error(error)
    end
  end

  defp consume_otp(phone, token) do
    token = String.trim(token)

    Repo.transaction(fn ->
      case Repo.query(
             """
             SELECT id::text, code_hash, attempt_count, expires_at
             FROM public.mithril_auth_otps
             WHERE phone = $1
               AND consumed_at IS NULL
             ORDER BY inserted_at DESC
             LIMIT 1
             FOR UPDATE
             """,
             [phone]
           ) do
        {:ok, %{num_rows: 1, rows: [[id, code_hash, attempts, expires_at]]}} ->
          consume_locked_otp(id, code_hash, attempts, expires_at, phone, token)

        {:ok, _} ->
          {:error, :invalid_otp}

        {:error, error} ->
          Repo.rollback({:database_error, error})
      end
    end)
    |> case do
      {:ok, result} -> result
      {:error, {:database_error, error}} -> database_error(error)
      {:error, reason} -> {:error, reason}
    end
  end

  defp consume_locked_otp(id, code_hash, attempts, expires_at, phone, token) do
    cond do
      expired?(expires_at) ->
        {:error, :otp_expired}

      attempts >= @otp_max_attempts ->
        {:error, :invalid_otp}

      not otp_matches?(token, code_hash) ->
        case Repo.query(
               "UPDATE public.mithril_auth_otps SET attempt_count = attempt_count + 1 WHERE id = $1::uuid",
               [dump_uuid(id)]
             ) do
          {:ok, _} -> {:error, :invalid_otp}
          {:error, error} -> Repo.rollback({:database_error, error})
        end

      true ->
        case Repo.query(
               "UPDATE public.mithril_auth_otps SET consumed_at = now() WHERE id = $1::uuid AND consumed_at IS NULL",
               [dump_uuid(id)]
             ) do
          {:ok, %{num_rows: 1}} ->
            case find_or_create_phone_account(phone) do
              {:ok, account} -> {:ok, account}
              {:error, reason} -> Repo.rollback(reason)
            end

          {:ok, _} ->
            {:error, :invalid_otp}

          {:error, error} ->
            Repo.rollback({:database_error, error})
        end
    end
  end

  @doc false
  def ensure_phone_account(phone) when is_binary(phone) do
    find_or_create_phone_account(phone)
  end

  defp find_or_create_phone_account(phone) do
    case fetch_account_by_phone(phone) do
      {:ok, account} ->
        maybe_set_phone(account, phone)

      {:error, :not_found} ->
        with {:ok, user_id} <- insert_user(%{phone: phone}),
             :ok <- insert_account(user_id, %{phone: phone}),
             :ok <- upsert_identity(user_id, %{provider: "phone", subject: phone, email: nil}) do
          fetch_account_by_id(user_id)
        end

      other ->
        other
    end
  end

  defp maybe_set_phone(%{phone: phone} = account, phone), do: {:ok, account}

  defp maybe_set_phone(account, phone) do
    case Repo.query(
           """
           UPDATE public.mithril_auth_accounts
           SET phone = $2, updated_at = now()
           WHERE user_id = $1::uuid AND phone IS NULL
           """,
           [dump_uuid(account.user_id), phone]
         ) do
      {:ok, _} -> {:ok, %{account | phone: phone}}
      {:error, error} -> database_error(error)
    end
  end

  defp verify_oauth("google", token, _opts), do: OAuth.verify_google(token)
  defp verify_oauth("facebook", token, _opts), do: OAuth.verify_facebook(token)
  defp verify_oauth("apple", token, opts), do: OAuth.verify_apple(token, opts)

  defp find_or_create_oauth_account(identity) do
    lock_keys =
      ["oauth:#{identity.provider}:#{identity.subject}"] ++
        maybe_lock_key("auth-email", identity.email)

    Repo.transaction(fn ->
      with :ok <- lock_transaction_keys(lock_keys),
           {:ok, account} <- resolve_oauth_account(identity),
           :ok <- upsert_identity(account.user_id, identity),
           :ok <- seed_oauth_profile(account.user_id, identity) do
        account
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, account} ->
        {:ok, account}

      {:error, :oauth_identity_conflict} ->
        fetch_account_by_identity(identity.provider, identity.subject)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_oauth_account(identity) do
    case fetch_account_by_identity(identity.provider, identity.subject) do
      {:ok, account} ->
        {:ok, account}

      {:error, :not_found} ->
        resolve_oauth_account_by_email(identity)

      other ->
        other
    end
  end

  defp resolve_oauth_account_by_email(identity) do
    case fetch_account_by_email(identity.email) do
      {:ok, account} ->
        {:ok, account}

      {:error, :not_found} ->
        case link_existing_user_by_email(identity.email) do
          {:ok, account} ->
            {:ok, account}

          {:error, :not_found} ->
            create_oauth_user(identity)

          other ->
            other
        end

      other ->
        other
    end
  end

  defp create_oauth_user(identity) do
    with {:ok, user_id} <- insert_user(%{email: identity.email}),
         :ok <- insert_account(user_id, %{email: identity.email}) do
      fetch_account_by_id(user_id)
    else
      {:error, :email_taken} ->
        case link_existing_user_by_email(identity.email) do
          {:ok, account} -> {:ok, account}
          {:error, :not_found} -> {:error, :email_taken}
          other -> other
        end

      other ->
        other
    end
  end

  defp link_existing_user_by_email(email) when is_binary(email) and email != "" do
    case fetch_public_user_for_admin(email, nil) do
      {:ok, user_id, stored_email, stored_phone, password_hash, status} ->
        attrs = %{
          email: stored_email || email,
          phone: stored_phone,
          password_hash: password_hash
        }

        case insert_account(user_id, attrs) do
          :ok -> {:ok, account(user_id, attrs.email, stored_phone, password_hash, status)}
          {:error, :email_taken} -> fetch_account_by_email(email)
          other -> other
        end

      other ->
        other
    end
  end

  defp link_existing_user_by_email(_), do: {:error, :not_found}

  defp upsert_identity(user_id, identity) do
    case Repo.query(
           """
           INSERT INTO public.mithril_auth_identities AS identities
             (user_id, provider, provider_subject, email)
           VALUES ($1::uuid, $2, $3, $4)
           ON CONFLICT (provider, provider_subject) DO UPDATE
           SET email = COALESCE(EXCLUDED.email, identities.email),
               updated_at = now()
           WHERE identities.user_id = EXCLUDED.user_id
           RETURNING identities.user_id::text
           """,
           [
             dump_uuid(user_id),
             identity.provider,
             identity.subject,
             identity[:email] || identity.email
           ]
         ) do
      {:ok, %{num_rows: 1, rows: [[^user_id]]}} -> :ok
      {:ok, %{num_rows: 1}} -> :ok
      {:ok, %{num_rows: 0}} -> {:error, :oauth_identity_conflict}
      {:error, error} -> database_error(error)
    end
  end

  defp insert_user_and_account(attrs) do
    with {:ok, user_id} <- insert_user(attrs),
         :ok <- insert_account(user_id, attrs) do
      {:ok, user_id}
    end
  end

  defp insert_user(attrs) do
    user_id = Ecto.UUID.generate()
    email = attrs[:email]
    phone = attrs[:phone]
    password_hash = attrs[:password_hash]
    public_password_hash = password_hash || ""

    Repo.transaction(fn ->
      with {:ok, _} <-
             Repo.query(
               """
               INSERT INTO auth.users (id, email, phone, encrypted_password, created_at, updated_at)
               VALUES ($1::uuid, $2, $3, $4, now(), now())
               """,
               [dump_uuid(user_id), email, phone, password_hash]
             ),
           {:ok, _} <-
             Repo.query(
               """
               INSERT INTO public.users (id, email, phone, password_hash, status, created_at, updated_at)
               VALUES ($1::uuid, $2, $3, $4, 'active', now(), now())
               ON CONFLICT (id) DO UPDATE
               SET email = COALESCE(EXCLUDED.email, public.users.email),
                   phone = COALESCE(EXCLUDED.phone, public.users.phone),
                   password_hash = COALESCE(NULLIF(EXCLUDED.password_hash, ''), public.users.password_hash),
                   status = 'active',
                   updated_at = now()
               """,
               [dump_uuid(user_id), email, phone, public_password_hash]
             ) do
        user_id
      else
        {:error, %{postgres: %{code: :unique_violation}}} ->
          Repo.rollback(taken_error(email))

        {:error, error} ->
          Repo.rollback(error)
      end
    end)
    |> case do
      {:ok, registered_user_id} -> {:ok, registered_user_id}
      {:error, :email_taken} -> {:error, :email_taken}
      {:error, :phone_taken} -> {:error, :phone_taken}
      {:error, error} -> database_error(error)
    end
  end

  defp insert_account(user_id, attrs) do
    email = attrs[:email]
    phone = attrs[:phone]
    password_hash = attrs[:password_hash]

    case Repo.query(
           """
           INSERT INTO public.mithril_auth_accounts (user_id, email, phone, password_hash)
           VALUES ($1::uuid, $2, $3, $4)
           """,
           [dump_uuid(user_id), email, phone, password_hash]
         ) do
      {:ok, _} -> :ok
      {:error, %{postgres: %{code: :unique_violation}}} -> {:error, taken_error(email)}
      {:error, error} -> database_error(error)
    end
  end

  defp finalize_admin(user_id, nil) do
    with :ok <- grant_admin(user_id),
         {:ok, account} <- fetch_account_by_id(user_id) do
      {:ok, Map.put(session_user(account), :admin, true)}
    end
  end

  defp finalize_admin(user_id, password_hash) do
    with :ok <- update_password_and_revoke_sessions(user_id, password_hash) do
      finalize_admin(user_id, nil)
    end
  end

  defp grant_admin(user_id), do: assign_user_role(user_id, "admin")

  defp update_password_and_revoke_sessions(user_id, password_hash) do
    Repo.transaction(fn ->
      with {:ok, _} <-
             Repo.query(
               """
               UPDATE public.mithril_auth_accounts
               SET password_hash = $2, updated_at = now()
               WHERE user_id = $1::uuid
               """,
               [dump_uuid(user_id), password_hash]
             ),
           {:ok, _} <-
             Repo.query(
               """
               UPDATE public.users
               SET password_hash = $2, updated_at = now()
               WHERE id = $1::uuid
               """,
               [dump_uuid(user_id), password_hash]
             ),
           {:ok, _} <-
             Repo.query(
               """
               UPDATE auth.users
               SET encrypted_password = $2, updated_at = now()
               WHERE id = $1::uuid
               """,
               [dump_uuid(user_id), password_hash]
             ),
           {:ok, _} <-
             Repo.query(
               """
               UPDATE public.mithril_refresh_tokens
               SET revoked_at = now()
               WHERE user_id = $1::uuid
                 AND revoked_at IS NULL
               """,
               [dump_uuid(user_id)]
             ) do
        :ok
      else
        {:error, error} -> Repo.rollback(error)
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, error} -> database_error(error)
    end
  end

  defp lock_transaction_keys(keys) do
    keys
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.reduce_while(:ok, fn key, :ok ->
      case Repo.query("SELECT pg_advisory_xact_lock(hashtext($1)::bigint)", [key]) do
        {:ok, _} -> {:cont, :ok}
        {:error, error} -> {:halt, database_error(error)}
      end
    end)
  end

  defp maybe_lock_key(_prefix, value) when value in [nil, ""], do: []
  defp maybe_lock_key(prefix, value), do: ["#{prefix}:#{value}"]

  defp taken_error(email) when is_binary(email), do: :email_taken
  defp taken_error(_), do: :phone_taken

  defp normalize_admin_identifiers(email, phone) do
    email = if email, do: normalize_login(email)

    with :ok <- if(email, do: validate_email(email), else: :ok),
         {:ok, phone} <- normalize_optional_phone(phone) do
      if email || phone do
        {:ok, email, phone}
      else
        {:error, :invalid_email}
      end
    end
  end

  defp normalize_optional_phone(nil), do: {:ok, nil}

  defp normalize_optional_phone(phone) do
    case normalize_phone(phone) do
      {:ok, value} -> {:ok, value}
      other -> other
    end
  end

  defp validate_admin_credentials(email, nil, password)
       when is_binary(email) and (not is_binary(password) or password == "") do
    {:error, :weak_password}
  end

  defp validate_admin_credentials(_email, _phone, password) when is_binary(password) do
    validate_password(password)
  end

  defp validate_admin_credentials(_email, phone, _password) when is_binary(phone), do: :ok
  defp validate_admin_credentials(_, _, _), do: {:error, :invalid_email}

  defp fetch_or_link_admin_account(email, phone) do
    case fetch_admin_account(email, phone) do
      {:ok, account} ->
        {:ok, account}

      {:error, :not_found} ->
        case fetch_public_user_for_admin(email, phone) do
          {:ok, user_id, stored_email, stored_phone, password_hash, status} ->
            with :ok <-
                   insert_account(user_id, %{
                     email: email || stored_email,
                     phone: phone || stored_phone,
                     password_hash: password_hash
                   }) do
              {:ok,
               account(
                 user_id,
                 email || stored_email,
                 phone || stored_phone,
                 password_hash,
                 status
               )}
            end

          other ->
            other
        end

      other ->
        other
    end
  end

  defp fetch_admin_account(email, phone) do
    case Repo.query(
           """
           SELECT a.user_id::text, a.email, a.phone, a.password_hash, u.status::text
           FROM public.mithril_auth_accounts a
           JOIN public.users u ON u.id = a.user_id
           WHERE u.status::text = 'active'
             AND (
               ($1::text IS NOT NULL AND lower(coalesce(a.email, '')) = $1)
               OR (
                 $2::text IS NOT NULL
                 AND (
                   a.phone = $2
                   OR lower(btrim(coalesce(u.phone, ''))) = $2
                 )
               )
             )
           """,
           [email, phone]
         ) do
      {:ok, %{num_rows: 1, rows: [[id, stored_email, stored_phone, password_hash, status]]}} ->
        {:ok, account(id, stored_email, stored_phone, password_hash, status)}

      {:ok, %{num_rows: 0}} ->
        {:error, :not_found}

      {:ok, _} ->
        {:error, :account_conflict}

      {:error, error} ->
        database_error(error)
    end
  end

  defp fetch_public_user_for_admin(email, phone) do
    case Repo.query(
           """
           SELECT u.id::text,
                  coalesce(u.email, au.email),
                  coalesce(u.phone, au.phone),
                  u.password_hash,
                  u.status::text
           FROM public.users u
           JOIN auth.users au ON au.id = u.id
           WHERE u.status::text = 'active'
             AND (
               ($1::text IS NOT NULL AND (
                 lower(coalesce(u.email, '')) = $1
                 OR lower(coalesce(au.email, '')) = $1
               ))
               OR (
                 $2::text IS NOT NULL
                 AND (
                   u.phone = $2
                   OR au.phone = $2
                   OR lower(btrim(coalesce(u.phone, ''))) = $2
                   OR lower(btrim(coalesce(au.phone, ''))) = $2
                 )
               )
             )
           """,
           [email, phone]
         ) do
      {:ok, %{num_rows: 1, rows: [[id, stored_email, stored_phone, password_hash, status]]}} ->
        {:ok, id, stored_email, stored_phone, password_hash, status}

      {:ok, %{num_rows: 0}} ->
        {:error, :not_found}

      {:ok, _} ->
        {:error, :account_conflict}

      {:error, error} ->
        database_error(error)
    end
  end

  defp sync_admin_contact(user_id, email, phone) do
    Repo.transaction(fn ->
      with :ok <-
             maybe_update_admin_column(
               "public.mithril_auth_accounts",
               "user_id",
               user_id,
               email,
               phone
             ),
           :ok <- maybe_update_admin_column("public.users", "id", user_id, email, phone),
           :ok <- maybe_update_admin_auth_user(user_id, email, phone) do
        :ok
      else
        {:error, error} -> Repo.rollback(error)
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, %{postgres: %{code: :unique_violation}}} -> {:error, taken_error(email)}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      {:error, error} -> database_error(error)
    end
  end

  defp maybe_update_admin_column(table, id_column, user_id, email, phone) do
    case Repo.query(
           """
           UPDATE #{table}
           SET email = COALESCE($2, email),
               phone = COALESCE($3, phone),
               updated_at = now()
           WHERE #{id_column} = $1::uuid
           """,
           [dump_uuid(user_id), email, phone]
         ) do
      {:ok, _} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp maybe_update_admin_auth_user(user_id, email, phone) do
    case Repo.query(
           """
           UPDATE auth.users
           SET email = COALESCE($2, email),
               phone = COALESCE($3, phone),
               updated_at = now()
           WHERE id = $1::uuid
           """,
           [dump_uuid(user_id), email, phone]
         ) do
      {:ok, _} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp maybe_upsert_phone_identity(_user_id, nil), do: :ok

  defp maybe_upsert_phone_identity(user_id, phone) do
    upsert_identity(user_id, %{provider: "phone", subject: phone, email: nil})
  end

  defp staff_role(role) when role in ~w(admin reviewer), do: {:ok, role}
  defp staff_role(_), do: {:error, :invalid_role}

  defp find_staff_user(email, phone, user_id) do
    cond do
      is_binary(user_id) ->
        fetch_user_by_id(user_id)

      is_binary(phone) ->
        with {:ok, phone} <- normalize_phone(phone),
             {:ok, user} <- fetch_user_by_phone(phone) do
          {:ok, user}
        end

      is_binary(email) ->
        fetch_user_by_email(normalize_login(email))

      true ->
        {:error, :invalid_request}
    end
  end

  defp fetch_user_by_id(user_id) do
    case Ecto.UUID.cast(user_id) do
      {:ok, _} ->
        case Repo.query(
               """
               SELECT id::text, email, phone
               FROM public.users
               WHERE id = $1::uuid
               LIMIT 1
               """,
               [dump_uuid(user_id)]
             ) do
          {:ok, %{num_rows: 1, rows: [[id, email, phone]]}} ->
            {:ok, %{id: id, email: email, phone: phone}}

          {:ok, _} ->
            {:error, :not_found}

          {:error, error} ->
            database_error(error)
        end

      :error ->
        {:error, :invalid_request}
    end
  end

  defp fetch_user_by_phone(phone) do
    case Repo.query(
           """
           SELECT id::text, email, phone
           FROM public.users
           WHERE phone = $1
              OR lower(coalesce(email, '')) = $1
           LIMIT 1
           """,
           [phone]
         ) do
      {:ok, %{num_rows: 1, rows: [[id, email, stored_phone]]}} ->
        {:ok, %{id: id, email: email, phone: stored_phone}}

      {:ok, _} ->
        {:error, :not_found}

      {:error, error} ->
        database_error(error)
    end
  end

  defp fetch_user_by_email(email) do
    case Repo.query(
           """
           SELECT id::text, email, phone
           FROM public.users
           WHERE lower(coalesce(email, '')) = $1
           LIMIT 1
           """,
           [email]
         ) do
      {:ok, %{num_rows: 1, rows: [[id, stored_email, phone]]}} ->
        {:ok, %{id: id, email: stored_email, phone: phone}}

      {:ok, _} ->
        {:error, :not_found}

      {:error, error} ->
        database_error(error)
    end
  end

  defp insert_staff_role(user_id, role), do: assign_user_role(user_id, role)

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value -> value
    end
  end

  defp blank_to_nil(_), do: nil

  defp validate_email(email) do
    if String.contains?(email, "@") and String.length(email) >= 3 and String.length(email) <= 255 do
      :ok
    else
      {:error, :invalid_email}
    end
  end

  defp validate_password(password) do
    if String.length(password) >= 8 do
      :ok
    else
      {:error, :weak_password}
    end
  end

  defp normalize_login(value), do: value |> String.trim() |> String.downcase()

  defp normalize_phone(value) do
    case Phone.normalize(value) do
      {:ok, phone} -> {:ok, phone}
      :error -> {:error, :invalid_phone}
    end
  end

  defp normalize_request_ip(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      ip -> ip
    end
  end

  defp normalize_request_ip(_), do: nil

  defp session_user(account, profile \\ nil) do
    phone = account.phone || e164_if_phone(account.email)
    email = if phone && account.email == phone, do: nil, else: account.email

    %{
      id: account.user_id,
      email: email,
      phone: phone,
      name: session_display_name(account.user_id, profile)
    }
  end

  defp session_display_name(_user_id, %{name: name}) when is_binary(name) and name != "", do: name
  defp session_display_name(user_id, _profile), do: profile_display_name(user_id)

  defp profile_display_name(user_id) do
    case Repo.query(
           """
           SELECT COALESCE(
             NULLIF(btrim(fullname), ''),
             NULLIF(btrim(concat_ws(' ', firstname, lastname)), '')
           )
           FROM public.profiles
           WHERE id = $1::uuid
           LIMIT 1
           """,
           [dump_uuid(user_id)]
         ) do
      {:ok, %{rows: [[name]]}} when is_binary(name) and name != "" -> name
      _other -> nil
    end
  end

  defp empty_profile do
    %{
      first_name: nil,
      last_name: nil,
      name: nil,
      avatar_url: nil,
      address: nil,
      location: nil
    }
  end

  defp fetch_profile(user_id) do
    uuid = dump_uuid(user_id)

    postgis = """
    SELECT
      NULLIF(btrim(firstname), ''),
      NULLIF(btrim(lastname), ''),
      NULLIF(btrim(fullname), ''),
      NULLIF(btrim(avatar_url), ''),
      NULLIF(btrim(address), ''),
      CASE WHEN location_wkt IS NULL THEN NULL ELSE ST_Y(location_wkt::geometry) END,
      CASE WHEN location_wkt IS NULL THEN NULL ELSE ST_X(location_wkt::geometry) END,
      CASE WHEN location_wkt IS NULL THEN NULL ELSE ST_AsText(location_wkt::geometry) END
    FROM public.profiles
    WHERE id = $1::uuid
    LIMIT 1
    """

    case Repo.query(postgis, [uuid]) do
      {:ok, %{rows: []}} ->
        {:ok, empty_profile()}

      {:ok, %{rows: [[first_name, last_name, fullname, avatar_url, address, lat, lng, wkt]]}} ->
        {:ok,
         profile_from_row(first_name, last_name, fullname, avatar_url, address, lat, lng, wkt)}

      {:error, _postgis_unavailable} ->
        fetch_profile_from_text(uuid)
    end
  end

  defp fetch_profile_from_text(uuid) do
    case Repo.query(
           """
           SELECT
             NULLIF(btrim(firstname), ''),
             NULLIF(btrim(lastname), ''),
             NULLIF(btrim(fullname), ''),
             NULLIF(btrim(avatar_url), ''),
             NULLIF(btrim(address), ''),
             location_wkt
           FROM public.profiles
           WHERE id = $1::uuid
           LIMIT 1
           """,
           [uuid]
         ) do
      {:ok, %{rows: []}} ->
        {:ok, empty_profile()}

      {:ok, %{rows: [[first_name, last_name, fullname, avatar_url, address, wkt]]}} ->
        {:ok,
         profile_from_row(
           first_name,
           last_name,
           fullname,
           avatar_url,
           address,
           parse_wkt_location(wkt)
         )}

      {:error, error} ->
        database_error(error)
    end
  end

  defp profile_from_row(first_name, last_name, fullname, avatar_url, address, lat, lng, wkt) do
    profile_from_row(
      first_name,
      last_name,
      fullname,
      avatar_url,
      address,
      location_payload(lat, lng, wkt)
    )
  end

  defp profile_from_row(first_name, last_name, fullname, avatar_url, address, location) do
    name =
      cond do
        is_binary(fullname) and fullname != "" ->
          fullname

        true ->
          [first_name, last_name]
          |> Enum.filter(&(is_binary(&1) and &1 != ""))
          |> Enum.join(" ")
          |> case do
            "" -> nil
            joined -> joined
          end
      end

    %{
      first_name: first_name,
      last_name: last_name,
      name: name,
      avatar_url: avatar_url,
      address: address,
      location: location
    }
  end

  defp availability_payload(email, phone, email_exists, phone_exists) do
    cond do
      is_binary(email) and is_binary(phone) ->
        %{
          exists: email_exists or phone_exists,
          email_exists: email_exists,
          phone_exists: phone_exists
        }

      is_binary(email) ->
        %{exists: email_exists}

      true ->
        %{exists: phone_exists}
    end
  end

  defp email_taken?(nil, _exclude_user_id), do: {:ok, false}

  defp email_taken?(email, exclude_user_id) do
    identifier_occupied?(
      email_occupied_sql(true),
      email_occupied_sql(false),
      [normalize_login(email), dump_exclude_uuid(exclude_user_id)]
    )
  end

  defp phone_taken?(nil, _exclude_user_id), do: {:ok, false}

  defp phone_taken?(phone, exclude_user_id) do
    case Phone.normalize(phone) do
      {:ok, e164} ->
        identifier_occupied?(
          phone_occupied_sql(true),
          phone_occupied_sql(false),
          [phone_lookup_variants(e164), dump_exclude_uuid(exclude_user_id)]
        )

      :error ->
        {:ok, false}
    end
  end

  defp lookup_sign_in_account(:email, email) do
    account_predicate =
      "lower(btrim(coalesce(a.email, ''))) = $1 OR lower(btrim(coalesce(u.email, ''))) = $1"

    user_predicate = "lower(btrim(coalesce(u.email, ''))) = $1"
    auth_predicate = "lower(btrim(coalesce(au.email, ''))) = $1"

    finish_sign_in_lookup(account_predicate, user_predicate, auth_predicate, [email], "email")
  end

  defp lookup_sign_in_account(:phone, variants) do
    account_predicate = "a.phone = ANY($1::text[]) OR u.phone = ANY($1::text[])"
    user_predicate = "u.phone = ANY($1::text[])"
    auth_predicate = "au.phone = ANY($1::text[])"

    finish_sign_in_lookup(
      account_predicate,
      user_predicate,
      auth_predicate,
      [variants],
      "phone"
    )
  end

  defp finish_sign_in_lookup(
         account_predicate,
         user_predicate,
         auth_predicate,
         params,
         matched_by
       ) do
    sql = sign_in_match_sql(account_predicate, user_predicate, auth_predicate)
    fallback = sign_in_match_sql(account_predicate, user_predicate, nil)

    case query_sign_in_match(sql, fallback, params) do
      {:ok, {user_id, email, phone, password_hash}} ->
        with {:ok, providers} <- identity_providers(user_id) do
          {:ok, sign_in_lookup_row(user_id, email, phone, password_hash, matched_by, providers)}
        end

      :none ->
        {:ok, empty_sign_in_lookup()}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp sign_in_match_sql(account_predicate, user_predicate, nil) do
    """
    SELECT id::text, email, phone, password_hash
    FROM (
      SELECT a.user_id AS id,
             nullif(btrim(coalesce(a.email, u.email)), '') AS email,
             nullif(btrim(coalesce(a.phone, u.phone)), '') AS phone,
             coalesce(nullif(a.password_hash, ''), nullif(u.password_hash, '')) AS password_hash,
             coalesce(a.updated_at, u.updated_at) AS updated_at,
             0 AS match_rank
      FROM public.mithril_auth_accounts a
      JOIN public.users u ON u.id = a.user_id
      WHERE #{account_predicate}

      UNION ALL

      SELECT u.id,
             nullif(btrim(u.email), ''),
             nullif(btrim(u.phone), ''),
             nullif(u.password_hash, ''),
             u.updated_at,
             1 AS match_rank
      FROM public.users u
      WHERE #{user_predicate}
        AND NOT EXISTS (
          SELECT 1 FROM public.mithril_auth_accounts a WHERE a.user_id = u.id
        )
    ) matches
    ORDER BY match_rank ASC, updated_at DESC NULLS LAST
    LIMIT 1
    """
  end

  defp sign_in_match_sql(account_predicate, user_predicate, auth_predicate) do
    """
    SELECT id::text, email, phone, password_hash
    FROM (
      SELECT a.user_id AS id,
             nullif(btrim(coalesce(a.email, u.email)), '') AS email,
             nullif(btrim(coalesce(a.phone, u.phone)), '') AS phone,
             coalesce(nullif(a.password_hash, ''), nullif(u.password_hash, '')) AS password_hash,
             coalesce(a.updated_at, u.updated_at) AS updated_at,
             0 AS match_rank
      FROM public.mithril_auth_accounts a
      JOIN public.users u ON u.id = a.user_id
      WHERE #{account_predicate}

      UNION ALL

      SELECT u.id,
             nullif(btrim(u.email), ''),
             nullif(btrim(u.phone), ''),
             nullif(u.password_hash, ''),
             u.updated_at,
             1 AS match_rank
      FROM public.users u
      WHERE #{user_predicate}
        AND NOT EXISTS (
          SELECT 1 FROM public.mithril_auth_accounts a WHERE a.user_id = u.id
        )

      UNION ALL

      SELECT au.id,
             nullif(btrim(au.email), ''),
             nullif(btrim(au.phone), ''),
             nullif(au.encrypted_password, ''),
             au.created_at,
             2 AS match_rank
      FROM auth.users au
      WHERE #{auth_predicate}
        AND NOT EXISTS (SELECT 1 FROM public.users pu WHERE pu.id = au.id)
    ) matches
    ORDER BY match_rank ASC, updated_at DESC NULLS LAST
    LIMIT 1
    """
  end

  defp query_sign_in_match(sql, fallback_sql, params) do
    case Repo.query(sql, params) do
      {:ok, %{rows: [[user_id, email, phone, password_hash]]}} ->
        {:ok, {user_id, email, phone, password_hash}}

      {:ok, %{rows: []}} ->
        :none

      {:error, error} ->
        if fallback_sql && missing_auth_users?(error) do
          query_sign_in_match(fallback_sql, nil, params)
        else
          database_error(error)
        end
    end
  end

  defp sign_in_lookup_row(user_id, email, phone, password_hash, matched_by, stored_providers) do
    phone_e164 = canonical_sign_in_phone(phone)
    phone_otp_ready = phone_otp_account?(user_id, phone_e164)
    providers = sign_in_providers(stored_providers, password_hash, phone_otp_ready)

    %{
      email: email,
      has_account: true,
      matched_by: matched_by,
      phone_e164: phone_e164,
      providers: providers,
      supports_email_password: password_set?(password_hash) or "email" in providers,
      supports_phone_otp: phone_otp_ready,
      user_id: user_id
    }
  end

  defp phone_otp_account?(_user_id, nil), do: false

  defp phone_otp_account?(user_id, phone_e164) do
    case fetch_account_by_phone(phone_e164) do
      {:ok, %{user_id: ^user_id}} -> true
      _ -> false
    end
  end

  defp empty_sign_in_lookup do
    %{
      email: nil,
      has_account: false,
      matched_by: nil,
      phone_e164: nil,
      providers: [],
      supports_email_password: false,
      supports_phone_otp: false,
      user_id: nil
    }
  end

  defp sign_in_providers(stored_providers, password_hash, phone_otp_ready) do
    providers =
      stored_providers
      |> Enum.reject(&(String.downcase(&1) == "phone" and not phone_otp_ready))
      |> prepend_provider(if(password_set?(password_hash), do: ["email"], else: []))
      |> prepend_provider(if(phone_otp_ready, do: ["phone"], else: []))

    providers
    |> Enum.map(&String.downcase/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp prepend_provider(providers, extra), do: extra ++ providers

  defp identity_providers(user_id) do
    case Repo.query(
           """
           SELECT DISTINCT lower(provider)
           FROM public.mithril_auth_identities
           WHERE user_id = $1::uuid
           """,
           [dump_uuid(user_id)]
         ) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, fn [provider] -> provider end)}
      {:error, error} -> database_error(error)
    end
  end

  defp canonical_sign_in_phone(phone) when is_binary(phone) and phone != "" do
    case Phone.normalize(phone) do
      {:ok, e164} -> e164
      :error -> nil
    end
  end

  defp canonical_sign_in_phone(_), do: nil

  defp password_set?(hash) when is_binary(hash) and hash != "", do: true
  defp password_set?(_), do: false

  @doc false
  def phone_lookup_variants(e164) do
    digits = String.replace_prefix(e164, "+", "")

    variants = [e164, digits]

    variants =
      if String.starts_with?(digits, "233") and byte_size(digits) == 12 do
        ["0" <> String.slice(digits, 3, 9) | variants]
      else
        variants
      end

    Enum.uniq(variants)
  end

  defp email_occupied_sql(include_auth_users?) do
    """
    SELECT (
      EXISTS (
        SELECT 1
        FROM public.mithril_auth_accounts a
        WHERE lower(btrim(coalesce(a.email, ''))) = $1
          AND ($2::uuid IS NULL OR a.user_id <> $2::uuid)
      )
      OR EXISTS (
        SELECT 1
        FROM public.users u
        WHERE lower(btrim(coalesce(u.email, ''))) = $1
          AND ($2::uuid IS NULL OR u.id <> $2::uuid)
      )
      #{auth_users_occupied_sql(include_auth_users?, "lower(btrim(coalesce(au.email, ''))) = $1")}
    )
    """
  end

  defp phone_occupied_sql(include_auth_users?) do
    """
    SELECT (
      EXISTS (
        SELECT 1
        FROM public.mithril_auth_accounts a
        WHERE a.phone = ANY($1::text[])
          AND ($2::uuid IS NULL OR a.user_id <> $2::uuid)
      )
      OR EXISTS (
        SELECT 1
        FROM public.users u
        WHERE u.phone = ANY($1::text[])
          AND ($2::uuid IS NULL OR u.id <> $2::uuid)
      )
      #{auth_users_occupied_sql(include_auth_users?, "au.phone = ANY($1::text[])")}
    )
    """
  end

  defp auth_users_occupied_sql(true, predicate) do
    """
    OR EXISTS (
      SELECT 1
      FROM auth.users au
      WHERE #{predicate}
        AND ($2::uuid IS NULL OR au.id <> $2::uuid)
    )
    """
  end

  defp auth_users_occupied_sql(false, _predicate), do: ""

  defp identifier_occupied?(sql_with_auth, sql_without_auth, params) do
    case Repo.query(sql_with_auth, params) do
      {:ok, %{rows: [[true]]}} ->
        {:ok, true}

      {:ok, _} ->
        {:ok, false}

      {:error, error} ->
        if missing_auth_users?(error) do
          case Repo.query(sql_without_auth, params) do
            {:ok, %{rows: [[true]]}} -> {:ok, true}
            {:ok, _} -> {:ok, false}
            {:error, retry_error} -> database_error(retry_error)
          end
        else
          database_error(error)
        end
    end
  end

  defp missing_auth_users?(%Postgrex.Error{postgres: %{code: code}})
       when code in [:undefined_table, :invalid_schema_name],
       do: true

  defp missing_auth_users?(_), do: false

  defp dump_exclude_uuid(user_id) when is_binary(user_id) do
    case Ecto.UUID.cast(user_id) do
      {:ok, _} -> dump_uuid(user_id)
      :error -> nil
    end
  end

  defp dump_exclude_uuid(_), do: nil

  @point_wkt ~r/^POINT\s*\(\s*([+-]?\d+(?:\.\d+)?)\s+([+-]?\d+(?:\.\d+)?)\s*\)/i

  defp parse_wkt_location(wkt) when is_binary(wkt) do
    case Regex.run(@point_wkt, String.trim(wkt)) do
      [_, lng, lat] -> location_payload(lat, lng, String.trim(wkt))
      _other -> nil
    end
  end

  defp parse_wkt_location(_), do: nil

  defp location_payload(lat, lng, wkt) do
    latitude = coord_float(lat)
    longitude = coord_float(lng)

    if is_float(latitude) and is_float(longitude) and latitude >= -90 and latitude <= 90 and
         longitude >= -180 and longitude <= 180 do
      %{
        latitude: latitude,
        longitude: longitude,
        location_wkt: wkt_string(wkt, longitude, latitude)
      }
    end
  end

  defp wkt_string(wkt, _lng, _lat) when is_binary(wkt) and wkt != "", do: wkt
  defp wkt_string(_wkt, lng, lat), do: "POINT(#{lng} #{lat})"

  defp coord_float(%Decimal{} = value), do: Decimal.to_float(value)
  defp coord_float(value) when is_float(value), do: value
  defp coord_float(value) when is_integer(value), do: value * 1.0

  defp coord_float(value) when is_binary(value) do
    case Float.parse(value) do
      {number, ""} -> number
      _other -> nil
    end
  end

  defp coord_float(_), do: nil

  @doc false
  def seed_oauth_profile(user_id, identity) do
    {first_name, last_name, fullname} = oauth_name_parts(identity)
    avatar_url = blank_to_nil(identity[:picture])

    if is_nil(first_name) and is_nil(avatar_url) do
      :ok
    else
      case Repo.query(
             """
             INSERT INTO public.profiles (
               id, user_id, firstname, lastname, fullname, avatar_url
             )
             VALUES ($1::uuid, $1::uuid, $2, $3, $4, $5)
             ON CONFLICT (id) DO UPDATE
             SET firstname = COALESCE(NULLIF(btrim(public.profiles.firstname), ''), EXCLUDED.firstname),
                 lastname = COALESCE(NULLIF(btrim(public.profiles.lastname), ''), EXCLUDED.lastname),
                 fullname = COALESCE(NULLIF(btrim(public.profiles.fullname), ''), EXCLUDED.fullname),
                 avatar_url = COALESCE(NULLIF(btrim(public.profiles.avatar_url), ''), EXCLUDED.avatar_url)
             """,
             [dump_uuid(user_id), first_name, last_name, fullname, avatar_url]
           ) do
        {:ok, _} -> :ok
        {:error, error} -> unique_or_database_error(error)
      end
    end
  end

  # Apple's identity token includes the email, not the name. The name is returned
  # once by Authentication Services and must be stored on this first sign-in.
  defp apply_client_apple_name(%{provider: "apple"} = identity, opts) do
    given = oauth_person_name(Keyword.get(opts, :given_name))
    family = oauth_person_name(Keyword.get(opts, :family_name))
    full = oauth_person_name(Keyword.get(opts, :name)) || joined_apple_name(given, family)

    identity
    |> put_apple_name(:given_name, given)
    |> put_apple_name(:family_name, family)
    |> put_apple_name(:name, full)
  end

  defp apply_client_apple_name(identity, _opts), do: identity

  defp put_apple_name(identity, key, value) when is_binary(value) do
    case Map.get(identity, key) do
      existing when is_binary(existing) and existing != "" -> identity
      _other -> Map.put(identity, key, value)
    end
  end

  defp put_apple_name(identity, _key, _value), do: identity

  defp joined_apple_name(given, family) do
    [given, family]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
    |> oauth_person_name()
  end

  defp oauth_person_name(value) do
    case blank_to_nil(value) do
      nil ->
        nil

      name ->
        cleaned =
          name
          |> String.replace(~r/[[:cntrl:]]/u, "")
          |> String.trim()
          |> String.slice(0, 80)

        blank_to_nil(cleaned)
    end
  end

  defp oauth_name_parts(identity) do
    given = blank_to_nil(identity[:given_name])
    family = blank_to_nil(identity[:family_name]) || ""
    full = blank_to_nil(identity[:name])

    cond do
      is_binary(given) ->
        {given, family, Enum.join(Enum.reject([given, family], &(&1 == "")), " ")}

      is_binary(full) ->
        case String.split(full, ~r/\s+/, parts: 2) do
          [first, last] -> {first, last, full}
          [first] -> {first, "", full}
          _ -> {nil, nil, nil}
        end

      true ->
        {nil, nil, nil}
    end
  end

  defp e164_if_phone(value) do
    case Phone.normalize(value) do
      {:ok, phone} -> phone
      :error -> nil
    end
  end

  defp account(user_id, email, phone, password_hash, status) do
    %{user_id: user_id, email: email, phone: phone, password_hash: password_hash, status: status}
  end

  defp normalize_profile_attrs(attrs) do
    first_name = profile_string(attrs, ["first_name", "firstname", :first_name, :firstname])
    last_name = profile_string(attrs, ["last_name", "lastname", :last_name, :lastname])
    phone = profile_string(attrs, ["phone", :phone])
    email = profile_optional_string(attrs, ["email", :email])
    avatar_url = profile_optional_string(attrs, ["avatar_url", :avatar_url])
    address = profile_optional_string(attrs, ["address", :address])
    location_wkt = profile_optional_string(attrs, ["location_wkt", :location_wkt])
    write_email? = profile_has_key?(attrs, ["email", :email])
    write_avatar_url? = profile_has_key?(attrs, ["avatar_url", :avatar_url])
    write_address? = profile_has_key?(attrs, ["address", :address])
    write_location_wkt? = profile_has_key?(attrs, ["location_wkt", :location_wkt])
    roles = profile_roles(attrs)

    cond do
      is_nil(first_name) ->
        {:error, :invalid_profile}

      true ->
        with {:ok, phone} <- normalize_phone(phone || "") do
          {:ok,
           %{
             first_name: first_name,
             last_name: last_name || "",
             phone: phone,
             email: email,
             write_email?: write_email?,
             avatar_url: avatar_url,
             write_avatar_url?: write_avatar_url?,
             address: address,
             write_address?: write_address?,
             location_wkt: location_wkt,
             write_location_wkt?: write_location_wkt?,
             roles: roles
           }}
        end
    end
  end

  defp persist_profile(user_id, fields) do
    Repo.transaction(fn ->
      with :ok <- update_public_user_profile(user_id, fields),
           :ok <- update_auth_account_profile(user_id, fields),
           :ok <- update_auth_user_profile(user_id, fields),
           :ok <- sync_phone_identity(user_id, fields.phone),
           :ok <- upsert_public_profile(user_id, fields),
           :ok <- ensure_profile_roles(user_id, fields.roles) do
        :ok
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} when is_atom(reason) -> {:error, reason}
      {:error, error} -> database_error(error)
    end
  end

  defp update_public_user_profile(user_id, fields) do
    sql =
      if fields.write_email? do
        """
        UPDATE public.users
        SET phone = $2,
            email = $3,
            updated_at = now()
        WHERE id = $1::uuid
        """
      else
        """
        UPDATE public.users
        SET phone = $2,
            updated_at = now()
        WHERE id = $1::uuid
        """
      end

    params =
      if fields.write_email? do
        [dump_uuid(user_id), fields.phone, fields.email]
      else
        [dump_uuid(user_id), fields.phone]
      end

    case Repo.query(sql, params) do
      {:ok, %{num_rows: 1}} -> :ok
      {:ok, %{num_rows: 0}} -> {:error, :user_not_found}
      {:error, error} -> unique_or_database_error(error)
    end
  end

  defp update_auth_account_profile(user_id, fields) do
    sql =
      if fields.write_email? do
        """
        UPDATE public.mithril_auth_accounts
        SET phone = $2,
            email = $3,
            updated_at = now()
        WHERE user_id = $1::uuid
        """
      else
        """
        UPDATE public.mithril_auth_accounts
        SET phone = $2,
            updated_at = now()
        WHERE user_id = $1::uuid
        """
      end

    params =
      if fields.write_email? do
        [dump_uuid(user_id), fields.phone, fields.email]
      else
        [dump_uuid(user_id), fields.phone]
      end

    case Repo.query(sql, params) do
      {:ok, %{num_rows: rows}} when rows in [0, 1] -> :ok
      {:error, error} -> unique_or_database_error(error)
    end
  end

  defp update_auth_user_profile(user_id, fields) do
    sql =
      if fields.write_email? do
        """
        UPDATE auth.users
        SET phone = $2,
            email = $3,
            updated_at = now()
        WHERE id = $1::uuid
        """
      else
        """
        UPDATE auth.users
        SET phone = $2,
            updated_at = now()
        WHERE id = $1::uuid
        """
      end

    params =
      if fields.write_email? do
        [dump_uuid(user_id), fields.phone, fields.email]
      else
        [dump_uuid(user_id), fields.phone]
      end

    case Repo.query(sql, params) do
      {:ok, _} -> :ok
      {:error, %Postgrex.Error{postgres: %{code: :undefined_table}}} -> :ok
      {:error, error} -> unique_or_database_error(error)
    end
  end

  defp sync_phone_identity(user_id, phone) do
    case Repo.query(
           """
           UPDATE public.mithril_auth_identities
           SET provider_subject = $2,
               updated_at = now()
           WHERE user_id = $1::uuid
             AND provider = 'phone'
             AND provider_subject IS DISTINCT FROM $2
           """,
           [dump_uuid(user_id), phone]
         ) do
      {:ok, _} ->
        :ok

      {:error, %Postgrex.Error{postgres: %{code: :unique_violation}}} ->
        {:error, :phone_taken}

      {:error, error} ->
        database_error(error)
    end
  end

  defp upsert_public_profile(user_id, fields) do
    fullname =
      [fields.first_name, fields.last_name]
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(" ")
      |> case do
        "" -> fields.first_name
        name -> name
      end

    case Repo.query(
           """
           INSERT INTO public.profiles (
             id, user_id, firstname, lastname, fullname, avatar_url, address, location_wkt
           )
           VALUES (
             $1::uuid,
             $1::uuid,
             $2,
             $3,
             $4,
             $5,
             $6,
             -- Bind WKT as text. A geography parameter makes Postgrex crash with
             -- "type geography can not be handled by Postgrex.DefaultTypes".
             CASE
               WHEN $7::text IS NULL OR btrim($7::text) = '' THEN NULL
               ELSE ST_GeogFromText($7::text)
             END
           )
           ON CONFLICT (id) DO UPDATE
           SET firstname = EXCLUDED.firstname,
               lastname = EXCLUDED.lastname,
               fullname = EXCLUDED.fullname,
               avatar_url = CASE
                 WHEN $8::boolean THEN EXCLUDED.avatar_url
                 ELSE public.profiles.avatar_url
               END,
               address = CASE
                 WHEN $9::boolean THEN EXCLUDED.address
                 ELSE public.profiles.address
               END,
               location_wkt = CASE
                 WHEN $10::boolean THEN EXCLUDED.location_wkt
                 ELSE public.profiles.location_wkt
               END
           """,
           [
             dump_uuid(user_id),
             fields.first_name,
             fields.last_name,
             fullname,
             fields.avatar_url,
             fields.address,
             fields.location_wkt,
             fields.write_avatar_url?,
             fields.write_address?,
             fields.write_location_wkt?
           ]
         ) do
      {:ok, _} -> :ok
      {:error, error} -> unique_or_database_error(error)
    end
  end

  defp ensure_profile_roles(_user_id, []), do: :ok

  defp ensure_profile_roles(user_id, roles) do
    Enum.reduce_while(roles, :ok, fn role, :ok ->
      case assign_user_role(user_id, role) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  # Staging/prod `user_roles.role_id` references `roles(id)`. An empty catalog
  # makes onboarding PATCH /auth/me fail with 23503 and roll back the profile.
  defp assign_user_role(user_id, role) do
    with :ok <- ensure_role_catalog_row(role) do
      insert_user_role(user_id, role)
    end
  end

  defp ensure_role_catalog_row(role) when is_binary(role) do
    case Repo.query(
           """
           INSERT INTO public.roles (id, description)
           VALUES ($1, $2)
           ON CONFLICT (id) DO NOTHING
           """,
           [role, role]
         ) do
      {:ok, _} -> :ok
      {:error, error} -> unique_or_database_error(error)
    end
  end

  defp insert_user_role(user_id, role) do
    case Repo.query(
           """
           INSERT INTO public.user_roles (user_id, role_id)
           VALUES ($1::uuid, $2)
           ON CONFLICT (user_id, role_id) DO NOTHING
           """,
           [dump_uuid(user_id), role]
         ) do
      {:ok, _} -> :ok
      {:error, error} -> unique_or_database_error(error)
    end
  end

  defp delete_user_role(user_id, role) do
    case Repo.query(
           """
           DELETE FROM public.user_roles
           WHERE user_id = $1::uuid AND role_id = $2
           """,
           [dump_uuid(user_id), role]
         ) do
      {:ok, %{num_rows: 0}} -> {:error, :role_not_assigned}
      {:ok, _} -> :ok
      {:error, error} -> database_error(error)
    end
  end

  defp unique_or_database_error(error) do
    postgres = Map.get(error, :postgres) || %{}
    constraint = postgres[:constraint] || ""
    message = postgres[:message] || Exception.message(error)
    haystack = String.downcase("#{constraint} #{message}")

    cond do
      postgres[:code] != :unique_violation ->
        database_error(error)

      String.contains?(haystack, "email") ->
        {:error, :email_taken}

      String.contains?(haystack, "phone") ->
        {:error, :phone_taken}

      true ->
        {:error, :email_taken}
    end
  end

  defp profile_string(attrs, keys) do
    case profile_optional_string(attrs, keys) do
      nil -> nil
      value -> value
    end
  end

  defp profile_optional_string(attrs, keys) do
    keys
    |> Enum.find_value(&Map.get(attrs, &1))
    |> case do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          trimmed -> trimmed
        end

      _other ->
        nil
    end
  end

  defp profile_has_key?(attrs, keys) do
    Enum.any?(keys, &Map.has_key?(attrs, &1))
  end

  defp profile_roles(attrs) do
    raw = Map.get(attrs, "roles") || Map.get(attrs, :roles) || []

    raw
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&MapSet.member?(@profile_roles, &1))
    |> Enum.uniq()
  end

  defp dump_uuid(user_id) do
    case Ecto.UUID.dump(user_id) do
      {:ok, dumped} -> dumped
      :error -> user_id
    end
  end

  defp fetch_cleaner_activation_row(uuid) do
    case Repo.query(
           """
           SELECT specialties, service_categories, hourly_rate, rate_set_at
           FROM public.cleaner_data
           WHERE user_id = $1::uuid
           LIMIT 1
           """,
           [uuid]
         ) do
      {:ok, %{rows: [[specialties, service_categories, hourly_rate, rate_set_at]]}} ->
        {:ok,
         %{
           specialties: specialties,
           service_categories: service_categories,
           hourly_rate: hourly_rate,
           rate_set_at: rate_set_at
         }}

      {:ok, %{rows: []}} ->
        {:ok,
         %{
           specialties: [],
           service_categories: [],
           hourly_rate: nil,
           rate_set_at: nil
         }}

      {:error, error} ->
        database_error(error)
    end
  end

  defp count_payout_methods_for_user(uuid) do
    case Repo.query(
           """
           SELECT COUNT(*)::int
           FROM public.payout_methods
           WHERE user_id = $1::uuid
             AND purpose = 'payout'
           """,
           [uuid]
         ) do
      {:ok, %{rows: [[count]]}} when is_integer(count) -> {:ok, count}
      {:error, error} -> database_error(error)
    end
  end

  defp hourly_rate_confirmed?(hourly_rate, rate_set_at) do
    cond do
      is_nil(rate_set_at) -> false
      is_nil(hourly_rate) -> false
      match?(%Decimal{}, hourly_rate) -> Decimal.compare(hourly_rate, 0) == :gt
      is_number(hourly_rate) -> hourly_rate > 0
      true -> false
    end
  end

  defp uploaded_profile_photo?(avatar_url) when is_binary(avatar_url) do
    trimmed = String.trim(avatar_url)

    trimmed != "" and
      not String.contains?(String.downcase(trimmed), "ui-avatars.com")
  end

  defp uploaded_profile_photo?(_), do: false

  defp service_location_step_complete?(profile) do
    has_address =
      case profile.address do
        value when is_binary(value) -> String.trim(value) != ""
        _ -> false
      end

    has_address or not is_nil(profile.location)
  end

  defp decimal_to_float(%Decimal{} = value), do: Decimal.to_float(value)
  defp decimal_to_float(value) when is_number(value), do: value * 1.0
  defp decimal_to_float(_), do: nil

  defp datetime_to_iso8601(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp datetime_to_iso8601(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp datetime_to_iso8601(_), do: nil

  defp hash_refresh(token) do
    :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)
  end

  defp otp_code do
    :crypto.strong_rand_bytes(4)
    |> :binary.decode_unsigned()
    |> rem(1_000_000)
    |> Integer.to_string()
    |> String.pad_leading(6, "0")
  end

  defp otp_matches?(token, hash), do: hash_refresh(token) == hash

  defp expired?(%DateTime{} = expires_at) do
    DateTime.compare(DateTime.utc_now(), expires_at) != :lt
  end

  defp expired?(expires_at) do
    case DateTime.from_naive(expires_at, "Etc/UTC") do
      {:ok, datetime} -> expired?(datetime)
      {:error, _} -> true
    end
  end

  defp truthy?(value) when value in [true, "true", "1", 1, "yes"], do: true
  defp truthy?(_), do: false

  defp database_error(error) do
    Logger.error("Auth database operation failed: #{Exception.message(error)}")
    {:error, :database_unavailable}
  end
end
