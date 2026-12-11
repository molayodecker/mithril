import Config

# Phoenix 1.8 starts Bandit only when the endpoint has server: true.
# MIX_ENV=test compiles with server: false, so CI must set PHX_SERVER=true
# here — before the application boots — rather than relying on mix phx.server.
if System.get_env("PHX_SERVER") do
  config :mithril, MithrilWeb.Endpoint, server: true
end

parse_positive_integer = fn name, default ->
  value = System.get_env(name) || default

  case Integer.parse(value) do
    {integer, ""} when integer > 0 ->
      integer

    _ ->
      raise "#{name} must be a positive integer, got: #{inspect(value)}"
  end
end

truthy_env? = fn name ->
  System.get_env(name) in ~w(1 true TRUE yes YES)
end

pool_size = parse_positive_integer.("POOL_SIZE", "10")

repo_opts = fn database_url ->
  socket_options =
    cond do
      String.contains?(database_url, "flympg.net") or
        String.contains?(database_url, ".flycast") or
          String.contains?(database_url, ".internal") ->
        [:inet6]

      truthy_env?.("ECTO_IPV6") ->
        [:inet6]

      true ->
        []
    end

  opts = [
    url: database_url,
    pool_size: pool_size,
    socket_options: socket_options
  ]

  opts =
    if String.contains?(database_url, "pgbouncer") or String.contains?(database_url, ":6432") do
      Keyword.put(opts, :prepare, :unnamed)
    else
      opts
    end

  cond do
    truthy_env?.("FLY_DATABASE_SSL_DISABLE") ->
      opts

    String.contains?(database_url, "flympg.net") ->
      Keyword.put(opts, :ssl, true)

    true ->
      opts
  end
end

# Tests must use config/test.exs (local mithril_test). A shell/direnv
# DATABASE_URL often points at production and would make mix test mutate it.
if config_env() != :test do
  {database_backend, database_url} = Mithril.DatabaseBackend.resolve()

  config :mithril, :database_backend, database_backend

  if database_url do
    config :mithril, Mithril.Repo, repo_opts.(database_url)
  end
end

config :mithril, :direct_client_bookings, truthy_env?.("DIRECT_CLIENT_BOOKINGS")

if open_api_docs_host = System.get_env("OPEN_API_DOCS_HOST") do
  case String.trim(open_api_docs_host) do
    "" -> :ok
    host -> config :mithril, :open_api_docs_hosts, [host]
  end
end

stripe_checkout_env_gate =
  case System.get_env("STRIPE_BOOKING_CHECKOUT_ENABLED")
       |> to_string()
       |> String.trim()
       |> String.downcase() do
    "" -> :unset
    value when value in ~w(false 0 off) -> :off
    value when value in ~w(true 1 on) -> :on
    _ -> :off
  end

config :mithril, :stripe_booking_checkout_env_gate, stripe_checkout_env_gate

if parity_token = System.get_env("MITHRIL_PARITY_TOKEN") do
  config :mithril, :parity_token, parity_token
end

if direct_gateway_token = System.get_env("MITHRIL_DIRECT_TOKEN") do
  config :mithril, :direct_gateway_token, direct_gateway_token
end

if jwt_secret = System.get_env("AUTH_JWT_SECRET") do
  config :mithril, :auth_jwt_secret, jwt_secret
end

if System.get_env("AUTH_ACCESS_TTL") do
  config :mithril, :auth_access_ttl, parse_positive_integer.("AUTH_ACCESS_TTL", "3600")
end

if System.get_env("AUTH_REFRESH_TTL") do
  config :mithril, :auth_refresh_ttl, parse_positive_integer.("AUTH_REFRESH_TTL", "2592000")
end

if google_client_ids = System.get_env("GOOGLE_CLIENT_IDS") do
  config :mithril, :google_client_ids, google_client_ids
end

if apple_client_ids = System.get_env("APPLE_CLIENT_IDS") do
  config :mithril, :apple_client_ids, apple_client_ids
end

if facebook_app_id = System.get_env("FACEBOOK_APP_ID") do
  config :mithril, :facebook_app_id, facebook_app_id
end

if facebook_app_secret = System.get_env("FACEBOOK_APP_SECRET") do
  config :mithril, :facebook_app_secret, facebook_app_secret
end

if messenger_verify_token = System.get_env("MESSENGER_VERIFY_TOKEN") do
  config :mithril, :messenger_verify_token, messenger_verify_token
end

if messenger_page_access_token = System.get_env("MESSENGER_PAGE_ACCESS_TOKEN") do
  config :mithril, :messenger_page_access_token, messenger_page_access_token
end

if messenger_page_id = System.get_env("MESSENGER_PAGE_ID") do
  config :mithril, :messenger_page_id, messenger_page_id
end

if messenger_app_secret = System.get_env("MESSENGER_APP_SECRET") do
  config :mithril, :messenger_app_secret, messenger_app_secret
end

if messenger_api_version = System.get_env("MESSENGER_API_VERSION") do
  config :mithril, :messenger_api_version, messenger_api_version
end

if twilio_sid = System.get_env("TWILIO_ACCOUNT_SID") do
  config :mithril, :twilio_account_sid, twilio_sid
end

if twilio_token = System.get_env("TWILIO_AUTH_TOKEN") do
  config :mithril, :twilio_auth_token, twilio_token
end

if twilio_from = System.get_env("TWILIO_PHONE_NUMBER") || System.get_env("TWILIO_FROM_NUMBER") do
  config :mithril, :twilio_from_number, twilio_from
end

# Public number clients and workers dial. Voice must be enabled on this number.
# Falls back to the SMS number only when that value is already an E.164 phone.
if twilio_voice_number = System.get_env("TWILIO_VOICE_NUMBER") do
  config :mithril, :twilio_voice_number, twilio_voice_number
end

if twilio_voice_webhook = System.get_env("TWILIO_VOICE_WEBHOOK_URL") do
  config :mithril, :twilio_voice_webhook_url, twilio_voice_webhook
end

if twilio_voice_webhook_alias = System.get_env("TWILIO_VOICE_WEBHOOK_URL_ALIAS") do
  config :mithril, :twilio_voice_webhook_url_alias, twilio_voice_webhook_alias
end

if messaging_service = System.get_env("TWILIO_MESSAGING_SERVICE_SID") do
  config :mithril, :twilio_messaging_service_sid, messaging_service
end

# Messaging Service that contains TWILIO_WHATSAPP_FROM.
if whatsapp_messaging_service = System.get_env("TWILIO_WHATSAPP_MESSAGING_SERVICE_SID") do
  config :mithril, :twilio_whatsapp_messaging_service_sid, whatsapp_messaging_service
end

# Messaging Service that contains TWILIO_WHATSAPP_ADMIN_FROM.
if admin_messaging_service = System.get_env("TWILIO_WHATSAPP_ADMIN_MESSAGING_SERVICE_SID") do
  config :mithril, :twilio_whatsapp_admin_messaging_service_sid, admin_messaging_service
end

if System.get_env("TWILIO_ACCOUNT_SID") && System.get_env("TWILIO_AUTH_TOKEN") &&
     (System.get_env("TWILIO_MESSAGING_SERVICE_SID") || System.get_env("TWILIO_PHONE_NUMBER") ||
        System.get_env("TWILIO_FROM_NUMBER")) do
  config :mithril, :sms_adapter, Mithril.Auth.SMS.Twilio
end

if test_phones = System.get_env("AUTH_TEST_PHONES") do
  config :mithril, :sms_test_phones, Mithril.Auth.TestPhones.parse(test_phones)
end

if paystack_secret = System.get_env("PAYSTACK_SECRET_KEY") do
  config :mithril, :paystack_secret_key, paystack_secret
  config :mithril, :paystack_adapter, Mithril.Paystack.HTTP
end

if payment_request_secret = System.get_env("PAYSTACK_PAYMENT_REQUEST_SECRET_KEY") do
  config :mithril, :paystack_payment_request_secret_key, payment_request_secret
end

if stripe_secret = System.get_env("STRIPE_SECRET_KEY") do
  config :mithril, :stripe_secret_key, stripe_secret
  config :mithril, :stripe_adapter, Mithril.Stripe.HTTP
end

if stripe_webhook_secret = System.get_env("STRIPE_WEBHOOK_SECRET") do
  config :mithril, :stripe_webhook_secret, String.trim(stripe_webhook_secret)
end

if google_maps_key = System.get_env("GOOGLE_MAPS_API_KEY") do
  config :mithril, :google_maps_api_key, google_maps_key
end

if openai_api_key = System.get_env("OPENAI_API_KEY") do
  trimmed = String.trim(openai_api_key)

  if trimmed != "" do
    config :mithril, :openai_api_key, trimmed
  end
end

locationiq_token =
  System.get_env("LOCATIONIQ_ACCESS_TOKEN") || System.get_env("LOCATIONIQ_API_KEY")

if locationiq_token && String.trim(locationiq_token) != "" do
  config :mithril, :locationiq_access_token, String.trim(locationiq_token)
end

if locationiq_base = System.get_env("LOCATIONIQ_BASE_URL") do
  trimmed = String.trim(locationiq_base)

  if trimmed != "" do
    config :mithril, :locationiq_base_url, trimmed
  end
end

if uber_client_id = System.get_env("UBER_CLIENT_ID") do
  trimmed = String.trim(uber_client_id)

  if trimmed != "" do
    config :mithril, :uber_client_id, trimmed
  end
end

if otp_delivery_encryption_key = System.get_env("OTP_DELIVERY_ENCRYPTION_KEY") do
  config :mithril, :otp_delivery_encryption_key, otp_delivery_encryption_key
end

config :mithril, :support_email, System.get_env("SUPPORT_EMAIL") || "support@tryinstaclean.com"

if sumsub_webhook_secret = System.get_env("SUMSUB_WEBHOOK_SECRET") do
  config :mithril, :sumsub_webhook_secret, sumsub_webhook_secret
end

sumsub_level_name =
  ["SUMSUB_WORKER_LEVEL_NAME", "SUMSUB_LEVEL_NAME"]
  |> Enum.find_value(fn name ->
    case System.get_env(name) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end)

if sumsub_level_name do
  config :mithril, :sumsub_level_name, sumsub_level_name
end

if sumsub_app_token = System.get_env("SUMSUB_APP_TOKEN") do
  config :mithril, :sumsub_app_token, sumsub_app_token
end

if sumsub_secret_key = System.get_env("SUMSUB_SECRET_KEY") do
  config :mithril, :sumsub_secret_key, sumsub_secret_key
end

sumsub_base_url =
  case System.get_env("SUMSUB_BASE_URL") || System.get_env("SUMSUB_API_URL") do
    url when is_binary(url) ->
      case String.trim(url) do
        "" -> "https://api.sumsub.com"
        trimmed -> String.trim_trailing(trimmed, "/")
      end

    _ ->
      "https://api.sumsub.com"
  end

config :mithril, :sumsub_base_url, sumsub_base_url

sumsub_default_country =
  case System.get_env("SUMSUB_DEFAULT_COUNTRY") do
    value when is_binary(value) ->
      case String.trim(value) do
        "" -> "GHA"
        trimmed -> trimmed
      end

    _ ->
      "GHA"
  end

config :mithril, :sumsub_default_country, sumsub_default_country

sumsub_default_nationality =
  case System.get_env("SUMSUB_DEFAULT_NATIONALITY") do
    value when is_binary(value) ->
      case String.trim(value) do
        "" -> "GHA"
        trimmed -> trimmed
      end

    _ ->
      "GHA"
  end

config :mithril, :sumsub_default_nationality, sumsub_default_nationality

if posthog_api_key =
     System.get_env("POSTHOG_PROJECT_API_KEY") || System.get_env("POSTHOG_API_KEY") do
  config :mithril, :posthog_project_api_key, posthog_api_key
end

if posthog_flags_host = System.get_env("POSTHOG_FLAGS_HOST") do
  config :mithril, :posthog_flags_host, posthog_flags_host
end

if resend_api_key = System.get_env("RESEND_API_KEY") do
  config :mithril, :resend_api_key, resend_api_key
end

if resend_from = System.get_env("RESEND_FROM") do
  config :mithril, :resend_from, resend_from
end

if tax_subaccount = System.get_env("PAYSTACK_TAX_SUBACCOUNT") do
  config :mithril, :paystack_tax_subaccount, tax_subaccount
end

if vendor_subaccount = System.get_env("PAYSTACK_VENDOR_SUBACCOUNT") do
  config :mithril, :paystack_vendor_subaccount, vendor_subaccount
end

if slack_ops_webhook =
     System.get_env("SUPPORT_OPS_SLACK_WEBHOOK_URL") || System.get_env("SLACK_OPS_WEBHOOK_URL") do
  config :mithril, :support_ops_slack_webhook_url, String.trim(slack_ops_webhook)
end

if ops_emails =
     System.get_env("SUPPORT_OPS_EMAILS") || System.get_env("CLEANER_APPLICATION_OPS_EMAILS") do
  config :mithril, :support_ops_emails, ops_emails
end

if ops_phones =
     System.get_env("SUPPORT_OPS_PHONES") || System.get_env("CLEANER_APPLICATION_OPS_PHONES") do
  config :mithril, :support_ops_phones, ops_phones
end

if send_notification_url = System.get_env("SEND_NOTIFICATION_URL") do
  config :mithril, :send_notification_url, send_notification_url
end

if send_notification_token = System.get_env("SEND_NOTIFICATION_TOKEN") do
  config :mithril, :send_notification_token, send_notification_token
end

if pay2own_token = System.get_env("PAY2OWN_INTAKE_TOKEN") do
  config :mithril, :pay2own_intake_token, pay2own_token
end

if whatsapp_from = System.get_env("TWILIO_WHATSAPP_FROM") do
  config :mithril, :twilio_whatsapp_from, whatsapp_from
end

if reminder_sid = System.get_env("TWILIO_TEMPLATE_BOOKING_REMINDER") do
  config :mithril, :twilio_template_booking_reminder, reminder_sid
end

for {env_key, config_key} <- [
      {"TWILIO_TEMPLATE_REVIEW_REQUEST", :twilio_template_review_request},
      {"TWILIO_TEMPLATE_CLEANER_EN_ROUTE", :twilio_template_cleaner_en_route},
      {"TWILIO_TEMPLATE_CLEANER_ARRIVED", :twilio_template_cleaner_arrived},
      {"TWILIO_TEMPLATE_CLEANER_ASSIGNED", :twilio_template_cleaner_assigned},
      {"TWILIO_TEMPLATE_NEW_BOOKING", :twilio_template_new_booking},
      {"TWILIO_TEMPLATE_PAYMENT_RECEIVED", :twilio_template_payment_received},
      {"TWILIO_TEMPLATE_PAYMENT_REQUEST", :twilio_template_payment_request},
      {"TWILIO_TEMPLATE_INVOICE", :twilio_template_invoice},
      {"TWILIO_TEMPLATE_BILLING_INVOICE", :twilio_template_billing_invoice},
      {"TWILIO_TEMPLATE_BILLING_INVOICE_APPROVAL", :twilio_template_billing_invoice_approval},
      {"TWILIO_TEMPLATE_BILLING_INVOICE_LOCATION", :twilio_template_billing_invoice_location},
      {"TWILIO_TEMPLATE_BILLING_INVOICE_TEAM", :twilio_template_billing_invoice_team},
      {"TWILIO_TEMPLATE_CONTRACT_LETTER", :twilio_template_contract_letter},
      {"TWILIO_TEMPLATE_GOOGLE_REVIEW", :twilio_template_google_review},
      {"TWILIO_TEMPLATE_CONTRACT_WORKER_RATING", :twilio_template_contract_worker_rating},
      {"TWILIO_TEMPLATE_JOB_OFFER", :twilio_template_job_offer},
      {"TWILIO_TEMPLATE_SESSION_FOLLOW_UP", :twilio_template_session_follow_up},
      {"TWILIO_TEMPLATE_WORKER_ADDED", :twilio_template_worker_added},
      {"TWILIO_TEMPLATE_WORKER_REMOVED", :twilio_template_worker_removed},
      {"TWILIO_TEMPLATE_ACCOUNT_COMPLETION", :twilio_template_account_completion}
    ] do
  if content_sid = System.get_env(env_key) do
    config :mithril, config_key, content_sid
  end
end

config :mithril,
       :google_review_ensure_template,
       System.get_env("TWILIO_ACCOUNT_SID") not in [nil, ""]

if direct_public_url = System.get_env("DIRECT_PUBLIC_URL") do
  config :mithril, :direct_public_url, direct_public_url
end

if app_url = System.get_env("APP_URL") do
  config :mithril, :app_url, String.trim_trailing(app_url, "/")
end

if chef_webhook_url = System.get_env("TWILIO_CHEF_WEBHOOK_URL") do
  config :mithril, :twilio_chef_webhook_url, chef_webhook_url
end

if chef_webhook_alias = System.get_env("TWILIO_CHEF_WEBHOOK_URL_ALIAS") do
  config :mithril, :twilio_chef_webhook_url_alias, chef_webhook_alias
end

config :mithril,
  twilio_job_offer_webhook_url:
    System.get_env(
      "TWILIO_JOB_OFFER_WEBHOOK_URL",
      "https://api.tryinstaclean.com/whatsapp/job-offer"
    ),
  twilio_job_offer_webhook_url_alias:
    System.get_env(
      "TWILIO_JOB_OFFER_WEBHOOK_URL_ALIAS",
      "https://api.tryinstaclean.com/functions/v1/job-offer"
    ),
  twilio_job_offer_autocreate: config_env() != :test,
  twilio_booking_offer_webhook_url:
    System.get_env(
      "TWILIO_BOOKING_OFFER_WEBHOOK_URL",
      "https://api.tryinstaclean.com/whatsapp/booking-offer"
    ),
  twilio_booking_offer_webhook_url_alias:
    System.get_env(
      "TWILIO_BOOKING_OFFER_WEBHOOK_URL_ALIAS",
      "https://api.tryinstaclean.com/functions/v1/booking-offer"
    ),
  twilio_booking_offer_content_sid: System.get_env("TWILIO_BOOKING_OFFER_CONTENT_SID"),
  booking_offer_model: System.get_env("OPENAI_BOOKING_OFFER_MODEL", "gpt-4.1-mini")

if chef_whatsapp_from = System.get_env("TWILIO_CHEF_WHATSAPP_FROM") do
  config :mithril, :twilio_chef_whatsapp_from, chef_whatsapp_from
end

if twilio_webhook_url = System.get_env("TWILIO_WEBHOOK_URL") do
  config :mithril, :twilio_webhook_url, twilio_webhook_url
end

if payment_callback = System.get_env("TWILIO_PAYMENT_STATUS_CALLBACK_URL") do
  config :mithril, :twilio_payment_status_callback_url, payment_callback
end

if twilio_webhook_alias = System.get_env("TWILIO_WEBHOOK_URL_ALIAS") do
  config :mithril, :twilio_webhook_url_alias, twilio_webhook_alias
end

if recruitment_upload_secret = System.get_env("RECRUITMENT_UPLOAD_SECRET") do
  config :mithril, :recruitment_upload_secret, recruitment_upload_secret
end

if recruitment_sync_secret = System.get_env("RECRUITMENT_LEAD_APPLICATION_SYNC_SECRET") do
  config :mithril, :recruitment_lead_application_sync_secret, recruitment_sync_secret
end

if supabase_url = System.get_env("SUPABASE_URL") do
  config :mithril, :supabase_url, String.trim_trailing(supabase_url, "/")
end

if supabase_service_role_key = System.get_env("SUPABASE_SERVICE_ROLE_KEY") do
  config :mithril, :supabase_service_role_key, supabase_service_role_key
end

# Deleted: GHANA_CARD_RECRUITMENT_BUCKET / :ghana_card_recruitment_bucket.
# Recruitment storage uses the hardcoded cleaner-ghana-card-id bucket.

if admin_from = System.get_env("TWILIO_WHATSAPP_ADMIN_FROM") do
  config :mithril, :twilio_whatsapp_admin_from, admin_from
end

# WhatsApp Business app coexistence. The phone number stays on the handset
# and Instaclean Chat sends through the Cloud API for that same number.
if coexistence_phone = System.get_env("WHATSAPP_COEXISTENCE_PHONE") do
  config :mithril, :whatsapp_coexistence_phone, coexistence_phone
end

if cloud_phone_number_id = System.get_env("WHATSAPP_CLOUD_PHONE_NUMBER_ID") do
  config :mithril, :whatsapp_cloud_phone_number_id, cloud_phone_number_id
end

if cloud_access_token = System.get_env("WHATSAPP_CLOUD_ACCESS_TOKEN") do
  config :mithril, :whatsapp_cloud_access_token, cloud_access_token
end

if cloud_app_secret = System.get_env("WHATSAPP_CLOUD_APP_SECRET") do
  config :mithril, :whatsapp_cloud_app_secret, cloud_app_secret
end

if cloud_verify_token = System.get_env("WHATSAPP_CLOUD_VERIFY_TOKEN") do
  config :mithril, :whatsapp_cloud_verify_token, cloud_verify_token
end

if cloud_api_version = System.get_env("WHATSAPP_CLOUD_API_VERSION") do
  config :mithril, :whatsapp_cloud_api_version, cloud_api_version
end

if welcome_sid = System.get_env("TWILIO_WHATSAPP_WELCOME_CONTENT_SID") do
  config :mithril, :twilio_whatsapp_welcome_content_sid, welcome_sid
end

if yes_no_sid = System.get_env("TWILIO_WHATSAPP_YES_NO_CONTENT_SID") do
  config :mithril, :twilio_whatsapp_yes_no_content_sid, yes_no_sid
end

if accept_sid = System.get_env("TWILIO_WHATSAPP_ACCEPT_CONTENT_SID") do
  config :mithril, :twilio_whatsapp_accept_content_sid, accept_sid
end

if submit_sid = System.get_env("TWILIO_WHATSAPP_SUBMIT_CONTENT_SID") do
  config :mithril, :twilio_whatsapp_submit_content_sid, submit_sid
end

if equipment_sid = System.get_env("TWILIO_WHATSAPP_EQUIPMENT_CONTENT_SID") do
  config :mithril, :twilio_whatsapp_equipment_content_sid, equipment_sid
end

if otp_sid = System.get_env("TWILIO_WHATSAPP_OTP_CONTENT_SID") do
  config :mithril, :twilio_whatsapp_otp_content_sid, otp_sid
end

if config_env() != :prod and truthy_env?.("DISABLE_TWILIO_SIGNATURE_VALIDATION") do
  config :mithril, :disable_twilio_signature_validation, true
end

if config_env() != :test do
  sentry_environment =
    case System.get_env("SENTRY_ENVIRONMENT") do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> Atom.to_string(config_env())
          trimmed -> trimmed
        end

      _ ->
        Atom.to_string(config_env())
    end

  config :sentry, environment_name: sentry_environment

  sentry_dsn =
    case System.get_env("SENTRY_DSN") do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end

  if sentry_dsn do
    # Load the sampler before Sentry validates its configuration at startup.
    Code.ensure_loaded!(Mithril.Sentry)

    config :sentry,
      dsn: sentry_dsn,
      traces_sampler: &Mithril.Sentry.traces_sampler/1,
      logs: Mithril.Sentry.logger_capture_config()

    config :opentelemetry,
      traces_exporter: :none,
      span_processor: {Sentry.OpenTelemetry.SpanProcessor, []},
      sampler: {Sentry.OpenTelemetry.Sampler, []},
      text_map_propagators: [:trace_context, :baggage, Sentry.OpenTelemetry.Propagator]
  end
end

if config_env() == :prod do
  {database_backend, database_url} = Mithril.DatabaseBackend.resolve!()
  secret_key_base = System.fetch_env!("SECRET_KEY_BASE")
  host = System.fetch_env!("PHX_HOST")
  port = parse_positive_integer.("PORT", "4000")

  config :mithril, :database_backend, database_backend

  config :mithril, Mithril.Repo, repo_opts.(database_url)

  config :mithril, MithrilWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [ip: {0, 0, 0, 0, 0, 0, 0, 0}, port: port],
    secret_key_base: secret_key_base,
    server: true
end

if config_env() != :test do
  oban_config = Application.fetch_env!(:mithril, Oban)

  plugins =
    Enum.map(oban_config[:plugins], fn
      {Oban.Plugins.Cron, cron_opts} ->
        {Oban.Plugins.Cron, Keyword.put(cron_opts, :crontab, Mithril.Cron.Jobs.oban_crontab())}

      other ->
        other
    end)

  config :mithril, Oban, Keyword.put(oban_config, :plugins, plugins)
end
