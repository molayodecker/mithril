import Config

config :mithril, Mithril.Repo,
  username: System.get_env("POSTGRES_USER") || "postgres",
  password: System.get_env("POSTGRES_PASSWORD") || "postgres",
  hostname: System.get_env("POSTGRES_HOST") || "localhost",
  database: "mithril_test",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 10

config :mithril, MithrilWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base:
    "test-only-secret-key-base-mithril-000000000000000000000000000000000000000000000000",
  server: false

config :mithril, Mithril.PromEx,
  disabled: true,
  metrics_server: :disabled

config :mithril, :metrics_server, :disabled

config :logger, level: :warning

config :sentry,
  dsn: nil,
  environment_name: :test,
  test_mode: true,
  traces_sample_rate: nil,
  traces_sampler: nil,
  logs: nil

config :opentelemetry, traces_exporter: :none
config :phoenix, :plug_init_mode, :runtime

config :bcrypt_elixir, log_rounds: 4

config :mithril,
  open_api_docs_hosts: ["openapi.example.com"],
  auth_jwt_secret: "test-only-mithril-jwt-secret-000000000000000000000000",
  auth_access_ttl: 3600,
  auth_refresh_ttl: 86_400,
  sms_adapter: Mithril.Auth.SMS.Test,
  otp_whatsapp_delivery: :test,
  resend_adapter: Mithril.Notifications.Resend.Test,
  paystack_adapter: Mithril.Paystack.Test,
  paystack_secret_key: "sk_test_webhook_secret",
  stripe_adapter: Mithril.Stripe.Test,
  stripe_secret_key: "sk_test_stripe_secret",
  stripe_webhook_secret: "whsec_test_stripe_webhook",
  stripe_booking_checkout_env_gate: :on,
  start_oban: false,
  verify_schema: false,
  outbox_dispatcher: false,
  worker_id_pass_listener: false,
  google_client_ids: ["test-google-client"],
  apple_client_ids: ["com.tryinstaclean.pro"],
  facebook_app_id: "test-facebook-app",
  facebook_app_secret: "test-facebook-secret",
  transport_router: Mithril.Transport.Router.Stub,
  app_url: "https://tryinstaclean.com",
  twilio_account_sid: "ACtestrecruitment",
  twilio_auth_token: "test-twilio-auth-token",
  twilio_webhook_url: "https://api.tryinstaclean.com/whatsapp/join-as-cleaner-bot",
  twilio_webhook_url_alias: "https://api.tryinstaclean.com/functions/v1/join-as-cleaner-bot",
  twilio_whatsapp_from: "whatsapp:+233246326939",
  twilio_chef_webhook_url: "https://api.tryinstaclean.com/whatsapp/chef-intake",
  twilio_chef_webhook_url_alias: "https://api.tryinstaclean.com/functions/v1/chef-intake",
  twilio_job_offer_webhook_url: "https://api.tryinstaclean.com/whatsapp/job-offer",
  twilio_job_offer_webhook_url_alias: "https://api.tryinstaclean.com/functions/v1/job-offer",
  twilio_chef_whatsapp_from: "whatsapp:+233200000001",
  sumsub_webhook_secret: "test-sumsub-webhook-secret",
  recruitment_upload_secret: "test-recruitment-upload-secret",
  whatsapp_recruitment_store: Mithril.WhatsApp.Recruitment.Leads.Memory,
  twilio_http: :noop,
  twilio_voice_number: "+233200000099",
  twilio_voice_webhook_url: "https://api.tryinstaclean.com/voice/booking-call",
  voice_call_store: Mithril.Voice.BookingCall.Memory,
  ai_match_settings: %{"enabled" => false}
