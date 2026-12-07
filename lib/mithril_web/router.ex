defmodule MithrilWeb.Router do
  use Phoenix.Router

  require MithrilWeb.MobileCallRouter

  pipeline :api do
    plug :accepts, ["json"]
    plug OpenApiSpex.Plug.PutApiSpec, module: MithrilWeb.ApiSpec
  end

  pipeline :parity do
    plug MithrilWeb.Plugs.ParityAuth
  end

  pipeline :pay2own do
    plug MithrilWeb.Plugs.Pay2OwnAuth
  end

  pipeline :direct_gateway do
    plug MithrilWeb.Plugs.DirectGatewayAuth
    plug MithrilWeb.Plugs.DirectOpsAuthorization
  end

  pipeline :user_auth do
    plug MithrilWeb.Plugs.UserAuth
  end

  pipeline :mobile_guest do
    plug :accepts, ["json"]
    plug OpenApiSpex.Plug.PutApiSpec, module: MithrilWeb.ApiSpec
    plug MithrilWeb.Plugs.GuestMobileRateLimit
  end

  pipeline :whatsapp do
    plug :accepts, ["html", "xml", "json"]
  end

  pipeline :open_api_docs_site do
    plug MithrilWeb.Plugs.OpenApiDocsHost
    plug OpenApiSpex.Plug.PutApiSpec, module: MithrilWeb.ApiSpec
  end

  pipeline :open_api_browser_docs do
    plug :accepts, ["html"]
    plug OpenApiSpex.Plug.PutApiSpec, module: MithrilWeb.ApiSpec
  end

  scope "/" do
    pipe_through :open_api_docs_site

    get "/", OpenApiSpex.Plug.SwaggerUI,
      path: "/openapi.json",
      display_operation_id: true

    get "/redoc", MithrilWeb.OpenApiDocsController, :redoc
  end

  scope "/" do
    pipe_through :open_api_browser_docs

    get "/docs", OpenApiSpex.Plug.SwaggerUI,
      path: "/openapi.json",
      display_operation_id: true

    get "/docs/redoc", MithrilWeb.OpenApiDocsController, :redoc
  end

  scope "/pay2own", MithrilWeb do
    pipe_through [:api, :pay2own]

    post "/workers/lookup", Pay2OwnWorkerController, :lookup
  end

  scope "/", MithrilWeb do
    pipe_through :api

    get "/health", HealthController, :show
    get "/ready", ReadyController, :show
    post "/webhooks/sumsub", SumsubWebhookController, :create
    post "/webhooks/paystack", PaystackWebhookController, :create
    post "/webhooks/stripe", StripeWebhookController, :create
    post "/functions/v1/send-notification", SendNotificationController, :create
  end

  scope "/", MithrilWeb do
    pipe_through :whatsapp

    get "/webhooks/meta/messenger", MessengerWebhookController, :verify
    post "/webhooks/meta/messenger", MessengerWebhookController, :receive
    get "/webhooks/meta/whatsapp", WhatsAppCoexistenceController, :verify
    post "/webhooks/meta/whatsapp", WhatsAppCoexistenceController, :receive

    post "/webhooks/twilio/payment-status/:token", DirectPaymentStatusController, :update
    post "/voice/booking-call", VoiceBookingCallWebhookController, :inbound

    post "/whatsapp/chef-intake", WhatsAppChefController, :receive_message
    post "/functions/v1/chef-intake", WhatsAppChefController, :receive_message

    post "/whatsapp/job-offer", WhatsAppJobOfferController, :receive_message
    post "/functions/v1/job-offer", WhatsAppJobOfferController, :receive_message

    post "/whatsapp/booking-offer", WhatsAppBookingOfferController, :receive_message
    post "/functions/v1/booking-offer", WhatsAppBookingOfferController, :receive_message

    get "/whatsapp/join-as-cleaner-bot", WhatsAppRecruitmentController, :serve
    post "/whatsapp/join-as-cleaner-bot", WhatsAppRecruitmentController, :serve
    options "/whatsapp/join-as-cleaner-bot", WhatsAppRecruitmentController, :serve

    get "/functions/v1/join-as-cleaner-bot", WhatsAppRecruitmentController, :serve
    post "/functions/v1/join-as-cleaner-bot", WhatsAppRecruitmentController, :serve
    options "/functions/v1/join-as-cleaner-bot", WhatsAppRecruitmentController, :serve

    get "/auth/confirm-email", AuthController, :confirm_email
  end

  scope "/" do
    pipe_through :api

    get "/openapi.json", OpenApiSpex.Plug.RenderSpec, []
  end

  scope "/auth", MithrilWeb do
    pipe_through :api

    get "/methods", AuthController, :methods
    post "/login", AuthController, :login
    post "/otp", AuthController, :request_otp
    post "/otp/verify", AuthController, :verify_otp
    post "/oauth/:provider", AuthController, :oauth
    post "/refresh", AuthController, :refresh
    post "/logout", AuthController, :logout
    post "/register", AuthController, :register
    post "/password", AuthController, :password
    get "/availability", AuthController, :availability
  end

  scope "/auth", MithrilWeb do
    pipe_through [:api, :user_auth]

    get "/me", AuthController, :me
    get "/cleaner-activation-status", AuthController, :cleaner_activation_status
    patch "/me", AuthController, :update_me
  end

  scope "/bookings", MithrilWeb do
    pipe_through :whatsapp

    get "/:id", DirectPaystackReturnController, :show
  end

  scope "/bookings", MithrilWeb do
    pipe_through [:api, :user_auth]

    get "/:id/transport-estimate", BookingTransportController, :estimate
  end

  scope "/internal/parity", MithrilWeb do
    pipe_through [:api, :parity]

    get "/bookings/:id", ParityBookingController, :show
  end

  scope "/direct", MithrilWeb do
    pipe_through [:api]

    get "/invoices/:token", DirectAdminInvoicesController, :public_show
    get "/billing-invoices/:token", DirectAdminBillingController, :public_show
    post "/billing-invoices/:token/decision", DirectAdminBillingController, :decide
    post "/billing-invoices/:token/location", DirectAdminBillingController, :share_location
    get "/contract-invoices/:token", DirectAdminContractsController, :public_show
    get "/contract-ratings/:token", DirectAdminContractsController, :public_rating
    post "/contract-ratings/:token", DirectAdminContractsController, :submit_rating
    get "/contract-letters/:token", DirectAdminContractsController, :public_letter
    post "/contract-letters/:token/sign", DirectAdminContractsController, :sign_public_letter
    get "/worker-letters/:token", DirectAdminContractsController, :public_worker_letter
    post "/worker-letters/:token/sign", DirectAdminContractsController, :sign_public_worker_letter
    get "/pay/:token", DirectPaymentRequestsController, :public_show
    post "/pay/:token/checkout", DirectPaymentRequestsController, :checkout
    post "/pay/:token/stripe-checkout", DirectPaymentRequestsController, :stripe_checkout
    post "/pay/:token/stripe-confirm", DirectPaymentRequestsController, :stripe_confirm
    post "/pay/:token/verify", DirectPaymentRequestsController, :verify
    # Catalog, worker list, and price preview do not use the caller id.
    # Booking writes stay behind :direct_gateway.
    get "/booking-services", DirectBookingController, :list_services
    get "/booking-categories", DirectBookingController, :list_categories
    get "/booking-cleaners", DirectBookingController, :list_cleaners
    post "/booking-price", DirectBookingController, :preview_price
    post "/quotes", DirectMarketingQuotesController, :create
  end

  scope "/direct", MithrilWeb do
    pipe_through [:api, :direct_gateway]

    post "/bookings", DirectBookingController, :create
    get "/bookings", DirectBookingController, :index
    get "/bookings/:id", DirectBookingController, :show
    get "/bookings/:id/cancellation-policy", DirectOperationsController, :cancellation_policy
    post "/bookings/:id/refund-request", DirectOperationsController, :request_refund
    post "/bookings/:id/cancel", DirectBookingController, :cancel
    post "/bookings/:id/replace-unpaid", DirectBookingController, :replace_unpaid
    post "/bookings/:id/reschedule", DirectBookingController, :reschedule
    post "/bookings/:id/payment", DirectBookingController, :initialize_payment
    post "/bookings/:id/payment/verify", DirectBookingController, :verify_payment
    post "/bookings/:id/replacement-request", DirectDispatchController, :request_replacement

    get "/service-requests", DirectDispatchController, :list_service_requests
    post "/urgent-help", DirectDispatchController, :create_urgent_request

    get "/placements", DirectController, :list_placements
    post "/placements", DirectController, :create_placement
    get "/placements/:id", DirectController, :show_placement

    get "/helpers", DirectController, :list_helpers
    get "/contract-letters", DirectAdminContractsController, :my_letters
    post "/helpers", DirectController, :create_helper

    post "/matches/:id/hire", DirectController, :hire_match

    get "/admin/placements", DirectController, :list_admin_placements
    get "/admin/chef-intakes", DirectController, :list_admin_chef_intakes
    get "/admin/candidates", DirectController, :list_admin_candidates
    get "/admin/cleaner-applications", DirectController, :list_admin_cleaner_applications
    get "/admin/cleaner-applications/:id", DirectController, :show_admin_cleaner_application

    post "/admin/cleaner-applications/:id/approve",
         DirectOperationsController,
         :approve_cleaner_application

    post "/admin/cleaner-applications/:id/reject",
         DirectOperationsController,
         :reject_cleaner_application

    post "/admin/cleaner-applications/:id/request-info",
         DirectOperationsController,
         :request_cleaner_application_info

    get "/admin/cleaner-application-drafts",
        DirectController,
        :list_admin_cleaner_application_drafts

    post "/admin/cleaner-application-drafts/completion-offer",
         DirectController,
         :send_account_completion_offers

    get "/admin/cleaner-application-drafts/:id",
        DirectController,
        :show_admin_cleaner_application_draft

    get "/admin/cleaner-health", DirectController, :list_admin_cleaner_health
    get "/admin/cleaner-health/:id", DirectController, :show_admin_cleaner_health_case

    post "/admin/cleaner-health/:id/actions",
         DirectController,
         :record_admin_cleaner_health_action

    get "/admin/customer-trust", DirectController, :list_admin_customer_trust
    get "/admin/customer-trust/:id", DirectController, :show_admin_customer_trust
    post "/admin/customer-trust/:id/notes", DirectController, :add_admin_customer_trust_note

    post "/admin/customer-trust/:id/actions",
         DirectController,
         :record_admin_customer_trust_action

    post "/admin/placements/:id/matches", DirectController, :match_admin_candidate

    get "/admin/customers", DirectDispatchController, :list_admin_customers
    post "/admin/accounts/merge", DirectAdminAccountsController, :merge
    get "/admin/app-update-policy", DirectAdminAppUpdatePolicyController, :index
    post "/admin/app-update-policy", DirectAdminAppUpdatePolicyController, :save
    get "/admin/services", DirectAdminServicesController, :index
    get "/admin/services/:id", DirectAdminServicesController, :show
    post "/admin/services/:id", DirectAdminServicesController, :update
    get "/admin/promotion-codes", DirectAdminPromotionsController, :index
    get "/admin/promotions", DirectAdminPromotionsController, :offers
    get "/admin/reports/summary", DirectAdminReportsController, :summary
    get "/admin/service-areas", DirectAdminServiceAreasController, :index
    get "/admin/payouts", DirectAdminPayoutsController, :index
    get "/admin/payout-name-reviews", DirectAdminPayoutNameReviewsController, :index
    get "/admin/payout-name-reviews/:id", DirectAdminPayoutNameReviewsController, :show

    post "/admin/payout-name-reviews/:id/review",
         DirectAdminPayoutNameReviewsController,
         :review

    get "/admin/reviews", DirectAdminReviewsController, :index
    get "/admin/team", DirectAdminTeamController, :index
    post "/admin/team/grant", DirectAdminTeamController, :grant
    post "/admin/team/revoke", DirectAdminTeamController, :revoke
    post "/admin/team/access", DirectAdminTeamController, :update_access
    get "/admin/notifications", DirectAdminNotificationsController, :index
    get "/admin/notification-targets", DirectAdminNotificationsController, :search

    get "/admin/notification-broadcast/preview",
        DirectAdminNotificationsController,
        :preview_broadcast

    post "/admin/notification-broadcast", DirectAdminNotificationsController, :broadcast
    post "/admin/notifications", DirectAdminNotificationsController, :create
    get "/admin/twilio/messages", DirectAdminTwilioController, :messages
    get "/admin/messenger/threads", DirectAdminMessengerController, :index
    get "/admin/messenger/messages", DirectAdminMessengerController, :messages
    post "/admin/messenger/send", DirectAdminMessengerController, :send
    get "/admin/whatsapp/threads", DirectAdminWhatsAppController, :index
    get "/admin/whatsapp/lines", DirectAdminWhatsAppController, :lines
    post "/admin/whatsapp/coexistence/sync", DirectAdminWhatsAppController, :coexistence_sync
    get "/admin/whatsapp/messages", DirectAdminWhatsAppController, :messages
    post "/admin/whatsapp/send", DirectAdminWhatsAppController, :send
    post "/admin/whatsapp/sms", DirectAdminWhatsAppController, :sms
    post "/admin/whatsapp/customers", DirectAdminWhatsAppController, :create_customer
    post "/admin/whatsapp/booking-offers", DirectAdminWhatsAppController, :booking_offer
    get "/admin/whatsapp/booking-offers", DirectAdminWhatsAppController, :booking_offer_show

    post "/admin/whatsapp/booking-offers/:id/accept",
         DirectAdminWhatsAppController,
         :booking_offer_accept

    post "/admin/whatsapp/booking-offers/:id/schedule",
         DirectAdminWhatsAppController,
         :booking_offer_schedule

    get "/admin/dispatch-map", DirectAdminDispatchMapController, :show
    get "/admin/live-jobs", DirectAdminLiveJobsController, :index
    get "/admin/bookings", DirectAdminBookingsController, :index
    get "/admin/cleaners", DirectOperationsController, :list_admin_cleaners
    get "/admin/cleaners/:id/wallet", DirectAdminWalletsController, :show
    post "/admin/cleaners/:id/wallet-credit", DirectAdminWalletsController, :credit
    get "/admin/letterhead", DirectAdminContractsController, :show_letterhead
    post "/admin/letterhead", DirectAdminContractsController, :save_letterhead
    get "/admin/office-letters", DirectAdminContractsController, :office_letters
    post "/admin/office-letters", DirectAdminContractsController, :create_office_letter
    post "/admin/office-letters/:id", DirectAdminContractsController, :update_office_letter
    get "/admin/contracts", DirectAdminContractsController, :index
    post "/admin/contracts", DirectAdminContractsController, :create
    get "/admin/contracts/workers", DirectAdminContractsController, :workers
    post "/admin/contracts/advances/pay-due", DirectAdminContractsController, :pay_due
    get "/admin/contracts/:id", DirectAdminContractsController, :show
    post "/admin/contracts/:id", DirectAdminContractsController, :update
    post "/admin/contracts/:id/assignments", DirectAdminContractsController, :add_assignment

    post "/admin/contracts/:id/assignments/:assignment_id",
         DirectAdminContractsController,
         :update_assignment

    post "/admin/contracts/:id/assignments/:assignment_id/end",
         DirectAdminContractsController,
         :end_assignment

    post "/admin/contracts/:id/assignments/:assignment_id/remove",
         DirectAdminContractsController,
         :remove_assignment

    post "/admin/contracts/:id/advances", DirectAdminContractsController, :pay_advance
    post "/admin/contracts/:id/payday", DirectAdminContractsController, :payday
    post "/admin/contracts/:id/invoices", DirectAdminContractsController, :send_invoice

    post "/admin/contracts/:id/invoices/:invoice_id/remove",
         DirectAdminContractsController,
         :remove_invoice

    post "/admin/contracts/:id/letters/save", DirectAdminContractsController, :save_letter
    post "/admin/contracts/:id/letters", DirectAdminContractsController, :send_letter
    post "/admin/contracts/:id/google-review", DirectAdminContractsController, :send_google_review
    post "/admin/contracts/:id/worker-rating", DirectAdminContractsController, :send_worker_rating
    post "/admin/contracts/:id/sign", DirectAdminContractsController, :sign

    get "/admin/bookings/:id/payment-diagnostics",
        DirectOperationsController,
        :payment_diagnostics

    get "/admin/bookings/:id", DirectAdminBookingsController, :show
    get "/admin/visit-hours", DirectDispatchController, :admin_visit_hours
    get "/admin/extra-tasks", DirectDispatchController, :list_admin_extra_tasks
    post "/admin/bookings", DirectDispatchController, :create_admin_booking
    post "/admin/bookings/:id/assign", DirectAdminBookingsController, :assign
    post "/admin/bookings/:id/status", DirectAdminBookingsController, :update_status
    post "/admin/bookings/:id/cancel", DirectAdminBookingsController, :cancel
    post "/admin/bookings/:id/reschedule", DirectAdminBookingsController, :reschedule
    post "/admin/bookings/:id/edit", DirectAdminBookingsController, :edit
    post "/admin/bookings/:id/promotion", DirectAdminBookingsController, :apply_promotion
    post "/admin/bookings/:id/reset-hold", DirectAdminBookingsController, :reset_hold
    post "/admin/bookings/:id/cash-payout", DirectAdminBookingsController, :cash_payout
    post "/admin/bookings/:id/notify-cleaner", DirectAdminBookingsController, :notify_cleaner
    post "/admin/bookings/:id/send-receipt", DirectAdminBookingsController, :send_receipt
    post "/admin/bookings/:id/google-review", DirectAdminBookingsController, :send_google_review
    get "/admin/bookings/:id/invoice", DirectAdminInvoicesController, :show
    put "/admin/bookings/:id/invoice", DirectAdminInvoicesController, :upsert
    post "/admin/bookings/:id/invoice/send", DirectAdminInvoicesController, :send
    get "/admin/billing/invoices", DirectAdminBillingController, :index_invoices
    put "/admin/billing/invoices/:id", DirectAdminBillingController, :upsert_invoice
    post "/admin/billing/invoices/:id/messages", DirectAdminBillingController, :send_message
    put "/admin/billing/invoices/:id/team", DirectAdminBillingController, :set_team
    get "/admin/billing/payment-advices", DirectAdminBillingController, :index_advices
    put "/admin/billing/payment-advices/:id", DirectAdminBillingController, :upsert_advice
    get "/admin/billing/payment-requests", DirectPaymentRequestsController, :index
    post "/admin/billing/payment-requests", DirectPaymentRequestsController, :create
    post "/admin/billing/payment-requests/:id/pause", DirectPaymentRequestsController, :pause
    post "/admin/billing/payment-requests/:id/resume", DirectPaymentRequestsController, :resume
    post "/admin/billing/payment-requests/:id/retry", DirectPaymentRequestsController, :retry

    post "/admin/billing/payment-requests/:id/reminders",
         DirectPaymentRequestsController,
         :enable_reminders

    get "/admin/worker-loan-requests", DirectAdminWorkerLoansController, :index
    get "/admin/worker-loan-requests/:id", DirectAdminWorkerLoansController, :show
    post "/admin/worker-loan-requests/:id/review", DirectAdminWorkerLoansController, :review
    get "/worker-loans/summary", DirectWorkerLoansController, :summary
    get "/worker-loans", DirectWorkerLoansController, :index
    post "/worker-loans", DirectWorkerLoansController, :create
    get "/admin/service-requests", DirectDispatchController, :list_admin_service_requests

    post "/admin/service-requests/:id/assign",
         DirectDispatchController,
         :assign_admin_service_request

    post "/admin/service-requests/:id/status",
         DirectDispatchController,
         :update_admin_service_request
  end

  scope "/", MithrilWeb do
    pipe_through :api

    get "/public/worker-ids/:code", WorkerIdController, :show
    post "/internal/worker-ids/sync", WorkerIdController, :sync
  end

  scope "/", MithrilWeb do
    get "/public/worker-ids/:code/pass", WorkerIdController, :download

    post "/wallet/v1/devices/:device_library_id/registrations/:pass_type_id/:serial",
         WalletPassController,
         :register

    delete "/wallet/v1/devices/:device_library_id/registrations/:pass_type_id/:serial",
           WalletPassController,
           :unregister

    get "/wallet/v1/devices/:device_library_id/registrations/:pass_type_id",
        WalletPassController,
        :serials

    get "/wallet/v1/passes/:pass_type_id/:serial", WalletPassController, :show
    post "/wallet/v1/log", WalletPassController, :log
  end

  scope "/mobile", MithrilWeb do
    pipe_through [:mobile_guest]

    # The installed apps call this path before a session exists. It stays off
    # the authenticated RPC router so a missing token is not reported as unauthorized.
    post "/rpc/lookup_sign_in_account", MobileGatewayController, :lookup_sign_in_account
    post "/guest/rpc/:name", MobileGatewayController, :guest_rpc
    post "/guest/functions/*name", MobileGatewayController, :guest_function
    get "/guest/app-update-policy", MobileAppUpdatePolicyController, :show
    MithrilWeb.MobileCallRouter.guest_routes()
  end

  scope "/mobile", MithrilWeb do
    pipe_through [:api, :user_auth]

    post "/voice/booking-calls", MobileVoiceBookingCallController, :create
    post "/rpc/:name", MobileGatewayController, :rpc
    post "/query", MobileGatewayController, :query
    post "/functions/*name", MobileGatewayController, :function
    MithrilWeb.MobileCallRouter.user_routes()
  end
end
