defmodule Mithril.DirectAdminWhatsApp do
  @moduledoc "Staff WhatsApp inbox: threads, messages, and outbound session sends."

  require Logger

  alias Mithril.Auth
  alias Mithril.Auth.Phone
  alias Mithril.Auth.SMS
  alias Mithril.Repo
  alias Mithril.WhatsApp.Coexistence
  alias Mithril.WhatsApp.Recruitment.Outbound
  alias Mithril.WhatsApp.SessionFollowUpTemplate

  @admin_default ["+233559100642"]

  def record_inbound_from_webhook(params) when is_map(params) do
    case normalize_phone(params["To"] || params[:To]) do
      {:ok, business} ->
        if admin_destination?(business) do
          with {:ok, e164} <- normalize_phone(params["From"] || params[:From]),
               {:ok, body} <- inbound_body(params),
               {:ok, thread_user} <- resolve_user_id(e164) do
            insert_inbound(e164, body, thread_user, business)
          end
        else
          :ok
        end

      _ ->
        :ok
    end
  end

  def record_inbound_from_webhook(_params), do: :ok

  def admin_destination?(value) when is_binary(value) do
    case normalize_phone(value) do
      {:ok, e164} -> admin_line?(e164)
      _ -> false
    end
  end

  def admin_destination?(_), do: false

  def list_lines(user_id) do
    with {:ok, uid} <- dump_uuid(user_id),
         :ok <- require_admin(uid) do
      {:ok, Coexistence.lines()}
    else
      :error -> {:error, :invalid_user}
      {:error, reason} -> {:error, reason}
    end
  end

  def synchronize_coexistence(user_id) do
    with {:ok, uid} <- dump_uuid(user_id),
         :ok <- require_admin(uid) do
      Coexistence.synchronize()
    else
      :error -> {:error, :invalid_user}
      {:error, reason} -> {:error, reason}
    end
  end

  def record_coexistence_message(%{direction: direction} = message)
      when direction in ["inbound", "outbound"] do
    with {:ok, customer} <- normalize_phone(message.customer),
         {:ok, business} <- normalize_phone(message.business),
         {:ok, body} <- coexistence_body(message.body),
         {:ok, thread_user} <- resolve_user_id(customer) do
      insert_coexistence(
        direction,
        customer,
        body,
        thread_user,
        business,
        message[:at],
        message[:external_id]
      )
    else
      {:error, reason} when reason in [:invalid_phone, :invalid_request] -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def record_coexistence_message(_), do: :ok

  def list_threads(user_id, business \\ nil) do
    with {:ok, uid} <- dump_uuid(user_id),
         :ok <- require_admin(uid),
         {:ok, business} <- optional_business(business) do
      {filter, params} =
        if business do
          {"WHERE business_phone_e164 = $1", [business]}
        else
          {"", []}
        end

      case Repo.query(
             """
             SELECT jsonb_build_object(
               'phoneE164', t.phone_e164,
               'lastAt', t.created_at,
               'preview', left(t.body, 120),
               'userId', t.user_id,
               'displayLabel', COALESCE(
                 NULLIF(btrim(p.fullname), ''),
                 NULLIF(btrim(concat_ws(' ', p.firstname, p.lastname)), ''),
                 t.phone_e164
               )
             )
             FROM (
               SELECT DISTINCT ON (phone_e164)
                 phone_e164, created_at, body, user_id
               FROM public.whatsapp_inbox_messages
               #{filter}
               ORDER BY phone_e164, created_at DESC
             ) t
             LEFT JOIN public.profiles p ON p.id = t.user_id
             ORDER BY t.created_at DESC
             LIMIT 200
             """,
             params
           ) do
        {:ok, result} -> {:ok, Enum.map(result.rows, &hd/1)}
        {:error, error} -> database_error(error)
      end
    else
      :error -> {:error, :invalid_user}
      {:error, reason} -> {:error, reason}
    end
  end

  def list_messages(user_id, phone, business \\ nil) do
    with {:ok, uid} <- dump_uuid(user_id),
         :ok <- require_admin(uid),
         {:ok, e164} <- normalize_phone(phone),
         {:ok, business} <- optional_business(business) do
      {filter, params} =
        if business do
          {"AND m.business_phone_e164 = $2", [e164, business]}
        else
          {"", [e164]}
        end

      case Repo.query(
             """
             SELECT jsonb_build_object(
               'id', m.id,
               'direction', m.direction,
               'phoneE164', m.phone_e164,
               'body', m.body,
               'createdAt', m.created_at,
               'userId', m.user_id,
               'sentByUserId', m.sent_by_user_id,
               'businessPhoneE164', m.business_phone_e164
             )
             FROM public.whatsapp_inbox_messages m
             WHERE m.phone_e164 = $1
             #{filter}
             ORDER BY m.created_at ASC
             LIMIT 500
             """,
             params
           ) do
        {:ok, result} -> {:ok, Enum.map(result.rows, &hd/1)}
        {:error, error} -> database_error(error)
      end
    else
      :error -> {:error, :invalid_user}
      {:error, reason} -> {:error, reason}
    end
  end

  def send_message(user_id, params) when is_map(params) do
    with {:ok, admin_uid} <- dump_uuid(user_id),
         :ok <- require_admin(admin_uid) do
      deliver_as_staff(admin_uid, params)
    else
      :error -> {:error, :invalid_request}
      {:error, reason} -> {:error, reason}
    end
  end

  def deliver_as_staff(admin_uid, params) when is_map(params) and is_binary(admin_uid) do
    with {:ok, e164} <- normalize_phone(params["phoneE164"] || params[:phoneE164]),
         {:ok, body} <- required_body(params["body"] || params[:body]),
         {:ok, from} <-
           admin_from(
             params["businessPhoneE164"] || params[:businessPhoneE164] || last_business(e164)
           ),
         {:ok, sent_body} <- deliver_for_session(e164, from, body) do
      audit_outbound(e164, sent_body, admin_uid, from)
    else
      :error -> {:error, :invalid_request}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Sends an approved WhatsApp content template and keeps the readable text in the inbox.
  """
  def deliver_content_as_staff(admin_uid, params, content_sid, variables)
      when is_map(params) and is_binary(admin_uid) and is_binary(content_sid) and
             is_map(variables) do
    with {:ok, e164} <- normalize_phone(params["phoneE164"] || params[:phoneE164]),
         {:ok, body} <- required_body(params["body"] || params[:body]),
         {:ok, from} <-
           admin_from(
             params["businessPhoneE164"] || params[:businessPhoneE164] || last_business(e164)
           ),
         :ok <- deliver_content(e164, from, content_sid, variables) do
      audit_outbound(e164, body, admin_uid, from)
    else
      :error -> {:error, :invalid_request}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Creates a customer account for a WhatsApp number that is not linked yet.

  An existing account for that number is returned unchanged so staff can offer a visit.
  """
  def create_customer(user_id, params) when is_map(params) do
    with {:ok, e164} <- normalize_phone(params["phoneE164"] || params[:phoneE164]),
         {:ok, name} <- required_name(params["name"] || params[:name]),
         {:ok, admin_uid} <- dump_uuid(user_id),
         :ok <- require_admin(admin_uid) do
      open_customer(e164, name)
    else
      :error -> {:error, :invalid_request}
      {:error, reason} -> {:error, reason}
    end
  end

  def send_sms(user_id, params) when is_map(params) do
    with {:ok, uid} <- dump_uuid(user_id),
         :ok <- require_admin(uid),
         {:ok, e164} <- normalize_phone(params["phoneE164"] || params[:phoneE164]),
         {:ok, body} <- required_body(params["body"] || params[:body]) do
      case SMS.send_message(e164, body) do
        :ok -> {:ok, %{"ok" => true}}
        {:error, :sms_not_configured} -> {:error, :sms_not_configured}
        {:error, _} -> {:error, :sms_delivery_failed}
      end
    else
      :error -> {:error, :invalid_request}
      {:error, reason} -> {:error, reason}
    end
  end

  defp deliver_for_session(e164, from, body) do
    if Coexistence.line?(from) do
      deliver_coexistence_session(e164, from, body)
    else
      if SessionFollowUpTemplate.within_window?(last_inbound_at(e164, from), DateTime.utc_now()) do
        with :ok <- deliver_whatsapp(e164, from, body) do
          {:ok, body}
        end
      else
        deliver_follow_up(e164, from, body)
      end
    end
  end

  # Cloud API replies follow the 24-hour window. Messages typed on the phone do not.
  defp deliver_coexistence_session(e164, from, body) do
    if SessionFollowUpTemplate.within_window?(last_inbound_at(e164, from), DateTime.utc_now()) do
      with :ok <- Coexistence.send_text(e164, body) do
        {:ok, body}
      end
    else
      {:error, :session_window_closed}
    end
  end

  defp deliver_follow_up(e164, from, body) do
    name = customer_first_name(e164)
    rendered = SessionFollowUpTemplate.render(name, body)

    with :ok <- SessionFollowUpTemplate.validate_message(body),
         {:ok, sid} <- SessionFollowUpTemplate.content_sid(),
         :ok <- deliver_content(e164, from, sid, SessionFollowUpTemplate.variables(name, body)) do
      {:ok, rendered}
    else
      {:error, :template_not_created} -> {:error, :session_template_unavailable}
      {:error, :template_not_persisted} -> {:error, :session_template_unavailable}
      {:error, :template_storage_unavailable} -> {:error, :session_template_unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  defp last_inbound_at(e164, from) do
    case Repo.query_recoverable(
           """
           SELECT created_at
           FROM public.whatsapp_inbox_messages
           WHERE phone_e164 = $1 AND direction = 'inbound' AND business_phone_e164 = $2
           ORDER BY created_at DESC
           LIMIT 1
           """,
           [e164, digits_only(from)]
         ) do
      {:ok, %{rows: [[%DateTime{} = at]]}} ->
        DateTime.truncate(at, :second)

      {:ok, %{rows: [[%NaiveDateTime{} = at]]}} ->
        at |> DateTime.from_naive!("Etc/UTC") |> DateTime.truncate(:second)

      _ ->
        nil
    end
  end

  defp customer_first_name(e164) do
    case Repo.query_recoverable(
           """
           SELECT split_part(
             COALESCE(NULLIF(btrim(p.fullname), ''), NULLIF(btrim(p.firstname), ''), 'there'),
             ' ',
             1
           )
           FROM public.users u
           LEFT JOIN public.profiles p ON p.id = u.id
           WHERE u.phone = ANY($1::text[])
           LIMIT 1
           """,
           [phone_variants(e164)]
         ) do
      {:ok, %{rows: [[name]]}} when is_binary(name) and name != "" -> name
      _ -> "there"
    end
  end

  defp deliver_whatsapp(e164, from, body) do
    to = whatsapp_address(e164)
    from_addr = whatsapp_address(from)

    case Outbound.send_plain_text(to, from_addr, body) do
      :ok -> :ok
      {:error, :twilio_not_configured} -> {:error, :twilio_not_configured}
      {:error, :not_on_whatsapp} -> {:error, :not_on_whatsapp}
      {:error, _} -> {:error, :sms_delivery_failed}
    end
  end

  defp deliver_content(e164, from, content_sid, variables) do
    if Coexistence.line?(from) do
      {:error, :session_template_unavailable}
    else
      deliver_twilio_content(e164, from, content_sid, variables)
    end
  end

  defp deliver_twilio_content(e164, from, content_sid, variables) do
    to = whatsapp_address(e164)
    from_addr = whatsapp_address(from)

    case Outbound.send_content(to, from_addr, content_sid, variables) do
      {:ok, _sid} -> :ok
      {:error, :twilio_not_configured} -> {:error, :twilio_not_configured}
      {:error, :not_on_whatsapp} -> {:error, :not_on_whatsapp}
      {:error, _} -> {:error, :template_rejected}
    end
  end

  defp audit_outbound(e164, body, admin_uid, from) do
    # The provider has accepted the message. Local inbox bookkeeping must not
    # turn that successful external side effect into a retryable send failure.
    # The audit queries use savepoints when delivery joins a caller transaction.
    case resolve_user_id(e164) do
      {:ok, thread_user} ->
        case insert_outbound(e164, body, thread_user, admin_uid, from) do
          {:ok, result} ->
            {:ok, result}

          {:error, reason} ->
            Logger.error("WhatsApp delivered but inbox audit failed: #{inspect(reason)}")
            {:ok, %{"ok" => true, "auditRecorded" => false}}
        end

      {:error, reason} ->
        Logger.error("WhatsApp delivered but recipient lookup failed: #{inspect(reason)}")
        {:ok, %{"ok" => true, "auditRecorded" => false}}
    end
  end

  defp insert_inbound(e164, body, thread_user, business) do
    case Repo.query(
           """
           INSERT INTO public.whatsapp_inbox_messages (
             direction, phone_e164, body, user_id, business_phone_e164
           ) VALUES ('inbound', $1, $2, $3, $4)
           RETURNING id
           """,
           [e164, body, thread_user, digits_only(business)]
         ) do
      {:ok, _} -> :ok
      {:error, error} -> database_error(error)
    end
  end

  defp insert_coexistence(direction, customer, body, thread_user, business, at, external_id) do
    case Repo.query(
           """
           INSERT INTO public.whatsapp_inbox_messages (
             direction, phone_e164, body, user_id, business_phone_e164, created_at, external_id
           ) VALUES ($1, $2, $3, $4, $5, COALESCE($6, now()), $7)
           ON CONFLICT (external_id) WHERE external_id IS NOT NULL DO NOTHING
           """,
           [direction, customer, body, thread_user, digits_only(business), at, external_id]
         ) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        if missing_external_id?(error) do
          Logger.warning(
            "whatsapp_inbox_messages.external_id is missing; apply 20261202183000_whatsapp_inbox_external_id.sql"
          )

          insert_coexistence_plain(direction, customer, body, thread_user, business, at)
        else
          database_error(error)
        end
    end
  end

  defp insert_coexistence_plain(direction, customer, body, thread_user, business, at) do
    case Repo.query(
           """
           INSERT INTO public.whatsapp_inbox_messages (
             direction, phone_e164, body, user_id, business_phone_e164, created_at
           ) VALUES ($1, $2, $3, $4, $5, COALESCE($6, now()))
           """,
           [direction, customer, body, thread_user, digits_only(business), at]
         ) do
      {:ok, _} -> :ok
      {:error, error} -> database_error(error)
    end
  end

  defp missing_external_id?(%Postgrex.Error{postgres: %{code: code}})
       when code in [:undefined_column, :invalid_column_reference],
       do: true

  defp missing_external_id?(_), do: false

  defp coexistence_body(value) when is_binary(value) do
    required_body(String.slice(value, 0, 2_000))
  end

  defp coexistence_body(_), do: {:error, :invalid_request}

  defp insert_outbound(e164, body, thread_user, admin_uid, from) do
    case Repo.query_recoverable(
           """
           INSERT INTO public.whatsapp_inbox_messages (
             direction, phone_e164, body, user_id, sent_by_user_id, business_phone_e164
           ) VALUES ('outbound', $1, $2, $3, $4, $5)
           RETURNING id
           """,
           [e164, body, thread_user, admin_uid, digits_only(from)]
         ) do
      {:ok, _} -> {:ok, %{"ok" => true}}
      {:error, error} -> database_error(error)
    end
  end

  defp admin_line?(e164) do
    configured =
      (Application.get_env(:mithril, :twilio_whatsapp_admin_from) || "")
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    list = if configured == [], do: @admin_default, else: configured

    Enum.any?(list, fn phone ->
      case normalize_phone(phone) do
        {:ok, normalized} -> normalized == e164
        _ -> false
      end
    end)
  end

  defp last_business(e164) do
    case Repo.query_recoverable(
           """
           SELECT business_phone_e164
           FROM public.whatsapp_inbox_messages
           WHERE phone_e164 = $1 AND business_phone_e164 IS NOT NULL
           ORDER BY created_at DESC
           LIMIT 1
           """,
           [e164]
         ) do
      {:ok, %{rows: [[phone]]}} when is_binary(phone) -> phone
      _ -> Application.get_env(:mithril, :twilio_whatsapp_admin_from)
    end
  end

  defp admin_from(nil) do
    case Application.get_env(:mithril, :twilio_whatsapp_admin_from) do
      value when is_binary(value) and value != "" -> admin_from(value)
      _ -> {:error, :twilio_not_configured}
    end
  end

  defp admin_from(""), do: admin_from(nil)

  defp admin_from(value) when is_binary(value) do
    case normalize_phone(value) do
      {:ok, e164} -> {:ok, e164}
      _ -> {:error, :twilio_not_configured}
    end
  end

  defp admin_from(_), do: {:error, :twilio_not_configured}

  defp resolve_user_id(e164) do
    variants = phone_variants(e164)

    case Repo.query_recoverable(
           """
           SELECT id FROM public.users
           WHERE phone = ANY($1::text[])
           LIMIT 1
           """,
           [variants]
         ) do
      {:ok, %{rows: [[id]]}} -> {:ok, id}
      {:ok, %{rows: []}} -> {:ok, nil}
      {:error, error} -> database_error(error)
    end
  end

  defp phone_variants(e164) do
    digits = String.replace(e164, ~r/\D/, "")

    local =
      if String.starts_with?(digits, "233"), do: "0" <> String.slice(digits, 3..-1//1), else: nil

    [e164, "+" <> digits, digits, local] |> Enum.reject(&is_nil/1) |> Enum.uniq()
  end

  # WhatsApp media-only messages open the same customer service window as text.
  # Preserve a human-readable inbox entry even when Twilio sends an empty Body.
  defp inbound_body(params) do
    body = params["Body"] || params[:Body]

    if is_binary(body) and String.trim(body) != "" do
      required_body(body)
    else
      count = params["NumMedia"] || params[:NumMedia]

      if (is_integer(count) and count > 0) or
           (is_binary(count) and Regex.match?(~r/^[1-9][0-9]*$/, count)) do
        {:ok, "[Media message]"}
      else
        {:error, :invalid_request}
      end
    end
  end

  defp required_body(value) when is_binary(value) do
    body = String.trim(value)

    cond do
      body == "" -> {:error, :invalid_request}
      String.length(body) > 2000 -> {:error, :invalid_request}
      true -> {:ok, body}
    end
  end

  defp required_body(_), do: {:error, :invalid_request}

  defp required_name(value) when is_binary(value) do
    name = String.trim(value)

    cond do
      name == "" -> {:error, :invalid_request}
      String.length(name) > 80 -> {:error, :invalid_request}
      true -> {:ok, name}
    end
  end

  defp required_name(_), do: {:error, :invalid_request}

  defp open_customer(e164, name) do
    Repo.transaction(fn ->
      result =
        case find_customer(e164) do
          {:ok, user_id, existing_name} ->
            finish_existing_customer(user_id, existing_name, e164, name)

          {:error, :not_found} ->
            create_phone_customer(e164, name)

          {:error, reason} ->
            {:error, reason}
        end

      case result do
        {:ok, customer} -> customer
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, customer} -> {:ok, customer}
      {:error, reason} -> {:error, reason}
    end
  end

  defp create_phone_customer(e164, name) do
    case Auth.ensure_phone_account(e164) do
      {:ok, %{user_id: user_id}} ->
        with :ok <- Auth.seed_oauth_profile(user_id, %{name: name}),
             :ok <- link_inbox_customer(e164, user_id) do
          {:ok, customer_payload(user_id, name, e164, true)}
        end

      {:error, :phone_taken} ->
        case find_customer(e164) do
          {:ok, user_id, existing_name} ->
            finish_existing_customer(user_id, existing_name, e164, name)

          {:error, :not_found} ->
            {:error, :phone_taken}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp finish_existing_customer(user_id, existing_name, e164, name) do
    saved_name =
      if existing_name == "" do
        name
      else
        existing_name
      end

    with :ok <- Auth.seed_oauth_profile(user_id, %{name: saved_name}),
         :ok <- link_inbox_customer(e164, user_id) do
      {:ok, customer_payload(user_id, saved_name, e164, false)}
    end
  end

  defp find_customer(e164) do
    case Repo.query(
           """
           SELECT u.id::text,
                  COALESCE(
                    NULLIF(btrim(p.fullname), ''),
                    NULLIF(btrim(concat_ws(' ', p.firstname, p.lastname)), ''),
                    ''
                  )
           FROM public.users u
           LEFT JOIN public.mithril_auth_accounts a ON a.user_id = u.id
           LEFT JOIN public.profiles p ON p.id = u.id
           WHERE u.phone = ANY($1::text[]) OR a.phone = ANY($1::text[])
           LIMIT 1
           """,
           [phone_variants(e164)]
         ) do
      {:ok, %{rows: [[user_id, existing_name]]}} -> {:ok, user_id, existing_name}
      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, error} -> database_error(error)
    end
  end

  defp link_inbox_customer(e164, user_id) do
    case dump_uuid(user_id) do
      {:ok, dumped} ->
        case Repo.query(
               """
               UPDATE public.whatsapp_inbox_messages
               SET user_id = $2::uuid
               WHERE phone_e164 = $1 AND user_id IS NULL
               """,
               [e164, dumped]
             ) do
          {:ok, _} ->
            :ok

          {:error, error} ->
            database_error(error)
        end

      :error ->
        {:error, :invalid_request}
    end
  end

  defp customer_payload(user_id, name, phone, created) do
    %{"userId" => user_id, "name" => name, "phoneE164" => phone, "created" => created}
  end

  defp optional_business(nil), do: {:ok, nil}
  defp optional_business(""), do: {:ok, nil}

  defp optional_business(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:ok, nil}
      trimmed -> normalize_phone(trimmed)
    end
  end

  defp optional_business(_), do: {:error, :invalid_phone}

  defp normalize_phone(value) when is_binary(value) do
    stripped =
      value
      |> String.trim()
      |> String.replace(~r/^whatsapp:/i, "")

    case Phone.normalize(stripped) do
      {:ok, e164} -> {:ok, e164}
      :error -> {:error, :invalid_phone}
    end
  end

  defp normalize_phone(_), do: {:error, :invalid_phone}

  defp whatsapp_address(e164) do
    e164 = digits_only(e164)
    if String.starts_with?(e164, "whatsapp:"), do: e164, else: "whatsapp:" <> e164
  end

  defp digits_only(value) do
    value
    |> to_string()
    |> String.replace(~r/^whatsapp:/i, "")
    |> String.trim()
  end

  @doc false
  def require_admin(uid) do
    if Auth.staff_uuid?(uid), do: :ok, else: {:error, :forbidden}
  end

  defp dump_uuid(value) when is_binary(value), do: Ecto.UUID.dump(value)
  defp dump_uuid(_), do: :error

  defp database_error(error) do
    Logger.error("Direct admin whatsapp database error: #{inspect(error)}")
    {:error, :database_unavailable}
  end
end
