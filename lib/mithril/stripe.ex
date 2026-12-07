defmodule Mithril.Stripe do
  @moduledoc false

  @callback create_payment_intent(map()) :: {:ok, map()} | {:error, term()}
  @callback fetch_payment_intent(String.t()) :: {:ok, map()} | {:error, term()}
  @callback cancel_payment_intent(String.t()) :: :ok | {:error, term()}
  @callback refund_payment_intent(String.t()) :: :ok | {:error, term()}
  @callback refund_payment(map()) :: {:ok, map()} | {:error, term()}
  @callback create_checkout_session(map()) :: {:ok, map()} | {:error, term()}
  @callback fetch_checkout_session(String.t()) :: {:ok, map()} | {:error, term()}

  def create_payment_intent(attrs) when is_map(attrs), do: adapter().create_payment_intent(attrs)
  def fetch_payment_intent(id) when is_binary(id), do: adapter().fetch_payment_intent(id)
  def cancel_payment_intent(id) when is_binary(id), do: adapter().cancel_payment_intent(id)
  def refund_payment_intent(id) when is_binary(id), do: adapter().refund_payment_intent(id)
  def refund_payment(attrs) when is_map(attrs), do: adapter().refund_payment(attrs)

  def create_checkout_session(attrs) when is_map(attrs),
    do: adapter().create_checkout_session(attrs)

  def fetch_checkout_session(id) when is_binary(id), do: adapter().fetch_checkout_session(id)

  def configured? do
    adapter() != Mithril.Stripe.Disabled and adapter().configured?()
  end

  def adapter do
    Application.get_env(:mithril, :stripe_adapter, Mithril.Stripe.Disabled)
  end
end

defmodule Mithril.Stripe.Disabled do
  @moduledoc false
  @behaviour Mithril.Stripe

  @impl true
  def create_payment_intent(_attrs), do: {:error, :payment_not_configured}

  @impl true
  def fetch_payment_intent(_id), do: {:error, :payment_not_configured}

  @impl true
  def cancel_payment_intent(_id), do: {:error, :payment_not_configured}

  @impl true
  def refund_payment_intent(_id), do: {:error, :payment_not_configured}

  @impl true
  def refund_payment(_attrs), do: {:error, :payment_not_configured}

  @impl true
  def create_checkout_session(_attrs), do: {:error, :payment_not_configured}

  @impl true
  def fetch_checkout_session(_id), do: {:error, :payment_not_configured}

  def configured?, do: false
end

defmodule Mithril.Stripe.Test do
  @moduledoc false
  @behaviour Mithril.Stripe

  @impl true
  def create_payment_intent(attrs) do
    reference = Map.fetch!(attrs, :reference)

    form_params = Map.get(attrs, :form_params, %{})

    record = %{
      id: "pi_test_#{reference}",
      client_secret: "pi_test_secret_#{reference}",
      amount: Map.get(form_params, :amount) || Map.get(form_params, "amount"),
      currency: Map.get(form_params, :currency) || Map.get(form_params, "currency"),
      status: "requires_payment_method"
    }

    put_intent(record.id, record)
    {:ok, record}
  end

  @impl true
  def fetch_payment_intent(id) do
    case get_intent(id) do
      nil -> {:error, :not_found}
      record -> {:ok, record}
    end
  end

  @impl true
  def cancel_payment_intent(_id), do: :ok

  @impl true
  def refund_payment_intent(payment_intent_id) do
    case refund_payment(%{
           payment_intent_id: payment_intent_id,
           idempotency_key: "stale-intent-refund-#{payment_intent_id}"
         }) do
      {:ok, _} -> :ok
      other -> other
    end
  end

  @impl true
  def refund_payment(attrs) do
    case Application.get_env(:mithril, :stripe_test_refund_result, :ok) do
      :ok ->
        status = Application.get_env(:mithril, :stripe_test_refund_status, "succeeded")

        record = %{
          id: "re_#{attrs.idempotency_key}",
          amount: attrs[:amount_minor],
          status: status,
          payment_intent: attrs.payment_intent_id,
          idempotency_key: attrs.idempotency_key
        }

        refunds = Application.get_env(:mithril, :stripe_test_refunds, [])
        Application.put_env(:mithril, :stripe_test_refunds, [record | refunds])
        {:ok, record}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def create_checkout_session(attrs) do
    reference =
      attrs
      |> Map.fetch!(:client_reference_id)
      |> to_string()
      |> String.replace("-", "")

    id = "cs_test_#{reference}"

    record = %{
      id: id,
      url: "https://checkout.stripe.com/c/pay/#{id}",
      payment_intent: "pi_test_#{reference}",
      status: "open",
      payment_status: "unpaid",
      amount_total: attrs.amount_minor,
      currency: attrs.currency,
      metadata: attrs.metadata
    }

    put_session(id, record)
    {:ok, record}
  end

  @impl true
  def fetch_checkout_session(id) do
    case get_session(id) do
      nil -> {:error, :not_found}
      record -> {:ok, record}
    end
  end

  def mark_checkout_paid(id) when is_binary(id) do
    case get_session(id) do
      nil ->
        :error

      record ->
        put_session(id, %{record | status: "complete", url: nil, payment_status: "paid"})
        :ok
    end
  end

  def configured?, do: true

  defp put_session(id, record) do
    sessions = Application.get_env(:mithril, :stripe_test_sessions, %{})
    Application.put_env(:mithril, :stripe_test_sessions, Map.put(sessions, id, record))
  end

  defp get_session(id) do
    Application.get_env(:mithril, :stripe_test_sessions, %{})[id]
  end

  defp put_intent(id, record) do
    intents = Application.get_env(:mithril, :stripe_test_intents, %{})
    Application.put_env(:mithril, :stripe_test_intents, Map.put(intents, id, record))
  end

  defp get_intent(id) do
    Application.get_env(:mithril, :stripe_test_intents, %{})[id]
  end
end

defmodule Mithril.Stripe.HTTP do
  @moduledoc false
  @behaviour Mithril.Stripe

  @api_url "https://api.stripe.com/v1"

  @impl true
  def create_payment_intent(attrs) do
    with {:ok, secret} <- secret_key() do
      body = encode_form(attrs[:form_params] || %{})
      idempotency_key = attrs[:reference]

      case Req.post("#{@api_url}/payment_intents",
             auth: {:bearer, secret},
             body: body,
             headers: form_headers(idempotency_key),
             receive_timeout: 15_000
           ) do
        {:ok, %{status: status, body: body}} when status in 200..299 and is_map(body) ->
          {:ok,
           %{
             id: body["id"],
             client_secret: body["client_secret"],
             amount: body["amount"],
             currency: body["currency"],
             status: body["status"]
           }}

        {:ok, %{status: status, body: body}} ->
          {:error, {:provider, status, stripe_message(body)}}

        {:error, _} ->
          {:error, :provider_unavailable}
      end
    end
  end

  @impl true
  def fetch_payment_intent(payment_intent_id) do
    with {:ok, secret} <- secret_key() do
      url = "#{@api_url}/payment_intents/#{URI.encode(payment_intent_id)}"

      case Req.get(url, auth: {:bearer, secret}, receive_timeout: 8_000) do
        {:ok, %{status: status, body: body}} when status in 200..299 and is_map(body) ->
          {:ok,
           %{
             id: body["id"],
             client_secret: body["client_secret"],
             amount: body["amount"],
             amount_received: body["amount_received"],
             currency: body["currency"],
             status: body["status"],
             metadata: if(is_map(body["metadata"]), do: body["metadata"], else: %{})
           }}

        {:ok, %{status: 404}} ->
          {:error, :not_found}

        {:ok, %{status: status, body: body}} ->
          {:error, {:provider, status, stripe_message(body)}}

        {:error, _} ->
          {:error, :provider_unavailable}
      end
    end
  end

  @impl true
  def cancel_payment_intent(payment_intent_id) do
    with {:ok, secret} <- secret_key() do
      url = "#{@api_url}/payment_intents/#{URI.encode(payment_intent_id)}/cancel"

      case Req.post(url, auth: {:bearer, secret}, receive_timeout: 8_000) do
        {:ok, %{status: status}} when status in 200..299 -> :ok
        _ -> {:error, :provider_unavailable}
      end
    end
  end

  @impl true
  def refund_payment_intent(payment_intent_id) do
    case refund_payment(%{
           payment_intent_id: payment_intent_id,
           idempotency_key: "stale-intent-refund-#{payment_intent_id}"
         }) do
      {:ok, _} -> :ok
      other -> other
    end
  end

  @impl true
  def refund_payment(attrs) do
    with {:ok, secret} <- secret_key() do
      form =
        %{"payment_intent" => attrs.payment_intent_id}
        |> maybe_put_amount(attrs[:amount_minor])
        |> Map.put("metadata", %{
          "booking_refund_id" => attrs.idempotency_key,
          "source" => "booking_cancellation"
        })

      case Req.post("#{@api_url}/refunds",
             auth: {:bearer, secret},
             body: encode_form(form),
             headers: form_headers(attrs[:idempotency_key]),
             receive_timeout: 15_000
           ) do
        {:ok, %{status: status, body: body}} when status in 200..299 and is_map(body) ->
          {:ok,
           %{
             id: body["id"],
             amount: body["amount"],
             status: body["status"],
             payment_intent: attrs.payment_intent_id
           }}

        {:ok, %{status: status, body: body}} ->
          {:error, {:provider, status, stripe_message(body)}}

        {:error, _} ->
          {:error, :provider_unavailable}
      end
    end
  end

  @impl true
  def create_checkout_session(attrs) do
    with {:ok, secret} <- secret_key() do
      body = encode_form(checkout_form(attrs))

      case Req.post("#{@api_url}/checkout/sessions",
             auth: {:bearer, secret},
             body: body,
             headers: form_headers(attrs[:idempotency_key]),
             receive_timeout: 15_000
           ) do
        {:ok, %{status: status, body: body}} when status in 200..299 and is_map(body) ->
          {:ok, checkout_record(body)}

        {:ok, %{status: status, body: body}} ->
          {:error, {:provider, status, stripe_message(body)}}

        {:error, _} ->
          {:error, :provider_unavailable}
      end
    end
  end

  @impl true
  def fetch_checkout_session(session_id) do
    with {:ok, secret} <- secret_key() do
      url = "#{@api_url}/checkout/sessions/#{URI.encode(session_id)}"

      case Req.get(url, auth: {:bearer, secret}, receive_timeout: 8_000) do
        {:ok, %{status: status, body: body}} when status in 200..299 and is_map(body) ->
          {:ok, checkout_record(body)}

        {:ok, %{status: 404}} ->
          {:error, :not_found}

        {:ok, %{status: status, body: body}} ->
          {:error, {:provider, status, stripe_message(body)}}

        {:error, _} ->
          {:error, :provider_unavailable}
      end
    end
  end

  def configured? do
    match?({:ok, _}, secret_key())
  end

  defp maybe_put_amount(form, amount) when is_integer(amount) and amount > 0 do
    Map.put(form, "amount", amount)
  end

  defp maybe_put_amount(form, _), do: form

  defp checkout_form(attrs) do
    form = %{
      "mode" => "payment",
      "payment_method_types" => %{"0" => "card"},
      "success_url" => attrs.success_url,
      "cancel_url" => attrs.cancel_url,
      "client_reference_id" => attrs.client_reference_id,
      "line_items" => %{
        "0" => %{
          "quantity" => 1,
          "price_data" => %{
            "currency" => attrs.currency,
            "unit_amount" => attrs.amount_minor,
            "product_data" => %{"name" => attrs.product_name}
          }
        }
      },
      "metadata" => attrs.metadata,
      "payment_intent_data" => %{"metadata" => attrs.metadata}
    }

    case attrs[:customer_email] do
      email when is_binary(email) and email != "" -> Map.put(form, "customer_email", email)
      _ -> form
    end
  end

  defp checkout_record(body) do
    %{
      id: body["id"],
      url: body["url"],
      payment_intent: payment_intent_id(body),
      status: body["status"],
      payment_status: body["payment_status"],
      amount_total: body["amount_total"],
      currency: body["currency"],
      metadata: if(is_map(body["metadata"]), do: body["metadata"], else: %{})
    }
  end

  defp payment_intent_id(%{"payment_intent" => %{"id" => id}}) when is_binary(id), do: id
  defp payment_intent_id(%{"payment_intent" => id}) when is_binary(id), do: id
  defp payment_intent_id(_), do: nil

  defp encode_form(params) when is_map(params) do
    params
    |> Enum.flat_map(fn entry -> flatten_form(entry, "") end)
    |> URI.encode_query()
  end

  defp flatten_form({key, value}, prefix) when is_map(value) do
    nested_prefix = if prefix == "", do: to_string(key), else: "#{prefix}[#{key}]"

    Enum.flat_map(value, fn entry ->
      flatten_form(entry, nested_prefix)
    end)
  end

  defp flatten_form({key, value}, prefix) do
    encoded_key = if prefix == "", do: to_string(key), else: "#{prefix}[#{key}]"
    [{encoded_key, to_string(value)}]
  end

  defp form_headers(idempotency_key) do
    headers = [{"content-type", "application/x-www-form-urlencoded"}]

    if is_binary(idempotency_key) and idempotency_key != "" do
      [{"idempotency-key", idempotency_key} | headers]
    else
      headers
    end
  end

  defp stripe_message(%{"error" => %{"message" => message}}) when is_binary(message), do: message
  defp stripe_message(_), do: "Stripe request failed"

  defp secret_key do
    case Application.get_env(:mithril, :stripe_secret_key) do
      secret when is_binary(secret) and secret != "" -> {:ok, secret}
      _ -> {:error, :payment_not_configured}
    end
  end
end
