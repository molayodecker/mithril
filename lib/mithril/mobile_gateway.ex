defmodule Mithril.MobileGateway do
  @moduledoc false

  require Logger

  alias Mithril.DbUuid
  alias Mithril.MobileFunctions
  alias Mithril.MobileQuery
  alias Mithril.MobileRpc
  alias Mithril.Repo
  alias Mithril.SqlTime

  @functions MapSet.new(~w(
    booking-checkout-options
    cancel-subscription
    connect-property-calendar
    claim-job
    create-job-and-notify
    delete-property-media
    initialize-stripe-booking-payment
    upload-job-photo
    upload-profile-avatar
    get-profile-avatar-url
    delete-profile-avatar
    get-job-photo-url
    delete-job-photo
    stripe-verify-payment-intent
    notify-booking-rescheduled
    notify-payment-failure-ops
    paystack-create-transfer-recipient
    paystack-fetch-banks
    paystack-initiate-transfer
    paystack-resolve-bank-account
    rank-cleaners-with-ai
    replace-cleaner-weekly-availability
    request-data-export
    list-my-training
    complete-my-training
    recommend-worker-training
    my-worker-id
    worker-id-pass
    send-notification
    send-app-notification
    sumsub-config/token
    sync-sumsub-review
    timezone
    uber-transportation-release-gate
    uber-trip-estimate
  ))

  @migrated_functions @functions

  @safe_embedded_user_columns MapSet.new(~w(id))
  @safe_embedded_profile_columns MapSet.new(~w(id firstname lastname fullname avatar_url))

  def call_rpc(user_id, name, args) do
    with {:ok, compiled} <- MobileRpc.compile(name, args || %{}) do
      transact(user_id, fn ->
        with {:ok, signature} <- resolve_signature(compiled.name, compiled.arg_names),
             {:ok, params} <- normalize_rpc_params(compiled, signature) do
          query(
            MobileRpc.sql(compiled, signature.kind),
            params,
            signature.kind != :void
          )
        end
      end)
    end
  end

  # Reads the booking form needs before an account exists. Writes and
  # customer-scoped functions stay on the authenticated RPC route.
  @guest_rpcs MapSet.new(~w(
    compute_booking_pricing
    compute_family_care_pricing
    compute_pet_care_pricing
    compute_housekeeper_pricing
    compute_extra_task_labor_quotes
    get_active_pricing_rule
    get_ai_match_settings
    get_available_timeslots
    get_location_current_time
    get_service_categories
    is_location_in_active_service_area
    manage_extra_tasks
    validate_booking_timeslot
  ))

  # Booking-prep mobile functions that do not need a customer id (e.g. map pin timezone).
  @guest_functions MapSet.new(~w(timezone))

  def call_guest_rpc(name, args) when is_binary(name) do
    args = args || %{}

    cond do
      not MapSet.member?(@guest_rpcs, name) ->
        {:error, :unknown_function}

      not guest_args_allowed?(name, args) ->
        {:error, :forbidden}

      true ->
        with {:ok, compiled} <- MobileRpc.compile(name, args) do
          transact_anonymous(fn ->
            with {:ok, signature} <- resolve_signature(compiled.name, compiled.arg_names),
                 {:ok, params} <- normalize_rpc_params(compiled, signature) do
              query(
                MobileRpc.sql(compiled, signature.kind),
                params,
                signature.kind != :void
              )
            end
          end)
          |> sanitize_guest_rpc_result(name)
        end
    end
  end

  def call_guest_rpc(_name, _args), do: {:error, :unknown_function}

  def guest_rpc_names, do: @guest_rpcs |> MapSet.to_list() |> Enum.sort()

  def function_names, do: @functions |> MapSet.to_list() |> Enum.sort()

  def guest_function_names, do: @guest_functions |> MapSet.to_list() |> Enum.sort()

  def call_guest_function(name, body) when is_binary(name) and is_map(body) do
    if MapSet.member?(@guest_functions, name) do
      MobileFunctions.invoke(nil, name, body)
    else
      {:error, :unknown_function}
    end
  end

  def call_guest_function(_name, _body), do: {:error, :bad_request}

  @doc false
  def sanitize_guest_rpc_result({:ok, result}, name)
      when name in [
             "compute_booking_pricing",
             "compute_family_care_pricing",
             "compute_pet_care_pricing",
             "compute_housekeeper_pricing"
           ] do
    {:ok, strip_private_pricing_fields(result)}
  end

  def sanitize_guest_rpc_result(result, _name), do: result

  defp strip_private_pricing_fields(rows) when is_list(rows),
    do: Enum.map(rows, &strip_private_pricing_fields/1)

  defp strip_private_pricing_fields(row) when is_map(row) do
    row
    |> Enum.reject(fn {key, _value} ->
      normalized = key |> to_string() |> Macro.underscore()

      String.contains?(normalized, "earnings") or
        String.contains?(normalized, "margin") or
        String.contains?(normalized, "profit") or
        String.contains?(normalized, "payout")
    end)
    |> Map.new(fn {key, value} -> {key, strip_private_pricing_fields(value)} end)
  end

  defp strip_private_pricing_fields(value), do: value

  defp guest_args_allowed?("manage_extra_tasks", args) when is_map(args) do
    action = args["action"] || args[:action]
    action in [nil, "get_all"]
  end

  defp guest_args_allowed?("compute_booking_pricing", args) when is_map(args) do
    scan_id = args["p_cleaning_scan_id"] || args[:p_cleaning_scan_id]
    scan_id in [nil, ""]
  end

  defp guest_args_allowed?(_name, args) when is_map(args), do: true
  defp guest_args_allowed?(_name, _args), do: false

  def run_query(user_id, query) do
    with :ok <- validate_query_boundary(query),
         {:ok, compiled} <- MobileQuery.compile(user_id, query) do
      transact(user_id, fn -> query(compiled.sql, compiled.params, true) end)
    end
  end

  def invoke_function(user_id, name, body) when is_binary(name) and is_map(body) do
    cond do
      MapSet.member?(@migrated_functions, name) ->
        MobileFunctions.invoke(user_id, name, body)

      MapSet.member?(@functions, name) ->
        {:error, :function_not_migrated}

      true ->
        {:error, :unknown_function}
    end
  end

  def invoke_function(_user_id, _name, _body), do: {:error, :bad_request}

  def with_user_transaction(user_id, fun) when is_function(fun, 0) do
    transact(user_id, fun)
  end

  def function_route(name) when is_binary(name) do
    if MapSet.member?(@functions, name) do
      {:error, :function_not_migrated}
    else
      {:error, :unknown_function}
    end
  end

  def function_route(_), do: {:error, :unknown_function}

  defp validate_query_boundary(%{"table" => "property_calendar_feeds"} = query) do
    columns = query["columns"] || ["*"]
    returning = query["returning"] || []

    cond do
      "feed_url_encrypted" in columns -> {:error, :forbidden}
      "feed_url_encrypted" in returning -> {:error, :forbidden}
      query["action"] != "select" and "*" in returning -> {:error, :forbidden}
      true -> validate_embeds(query["embeds"] || [])
    end
  end

  defp validate_query_boundary(query) when is_map(query) do
    validate_embeds(query["embeds"] || [])
  end

  defp validate_query_boundary(_), do: {:error, :invalid_query}

  defp validate_embeds(embeds) when is_list(embeds) do
    Enum.reduce_while(embeds, :ok, fn embed, :ok ->
      columns = embed["columns"] || ["*"]

      result =
        cond do
          embed["table"] == "users" and
              unsafe_embed_columns?(columns, @safe_embedded_user_columns) ->
            {:error, :forbidden}

          embed["table"] == "profiles" and
              unsafe_embed_columns?(columns, @safe_embedded_profile_columns) ->
            {:error, :forbidden}

          true ->
            validate_embeds(embed["embeds"] || [])
        end

      case result do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp validate_embeds(_), do: {:error, :invalid_query}

  defp unsafe_embed_columns?(columns, allowed) do
    "*" in columns or Enum.any?(columns, &(not MapSet.member?(allowed, &1)))
  end

  defp transact(user_id, fun) do
    case Repo.transaction(fn ->
           with :ok <- assume_user(user_id),
                {:ok, value} <- fun.() do
             value
           else
             {:error, reason} -> Repo.rollback(reason)
           end
         end) do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, reason}
    end
  end

  defp transact_anonymous(fun) do
    case Repo.transaction(fn ->
           case fun.() do
             {:ok, value} -> value
             {:error, reason} -> Repo.rollback(reason)
           end
         end) do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, reason}
    end
  end

  defp assume_user(user_id) do
    claims = Jason.encode!(%{"sub" => user_id})

    with {:ok, _} <- Repo.query("SELECT set_config('request.jwt.claim.sub', $1, true)", [user_id]),
         {:ok, _} <- Repo.query("SELECT set_config('request.jwt.claims', $1, true)", [claims]) do
      :ok
    else
      {:error, %Postgrex.Error{} = error} -> {:error, error}
    end
  end

  defp resolve_signature(name, supplied_names) do
    sql = """
    SELECT p.proretset,
           pg_catalog.format_type(p.prorettype, NULL),
           p.pronargdefaults,
           COALESCE(
             jsonb_agg(
               jsonb_build_object(
                 'name', COALESCE(p.proargnames[arg.ord::int], ''),
                 'type', pg_catalog.format_type(arg.type_oid, NULL),
                 'ord', arg.ord
               )
               ORDER BY arg.ord
             ) FILTER (WHERE arg.ord IS NOT NULL),
             '[]'::jsonb
           )
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    LEFT JOIN LATERAL
      unnest(p.proargtypes::oid[]) WITH ORDINALITY AS arg(type_oid, ord)
      ON true
    WHERE n.nspname = 'public'
      AND p.proname = $1
    GROUP BY p.oid, p.proretset, p.prorettype, p.pronargdefaults
    """

    case Repo.query(sql, [name]) do
      {:ok, %{rows: rows}} ->
        candidates =
          rows
          |> Enum.map(&signature_from_row/1)
          |> Enum.filter(&signature_accepts?(&1, supplied_names))

        case candidates do
          [signature] -> {:ok, signature}
          [] -> {:error, :unknown_function}
          _ -> {:error, :ambiguous_function}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  defp signature_from_row([set?, return_type, default_count, args]) do
    kind =
      cond do
        set? -> :set
        return_type == "void" -> :void
        true -> :scalar
      end

    %{
      kind: kind,
      default_count: default_count || 0,
      args: args || []
    }
  end

  defp signature_accepts?(signature, supplied_names) do
    names = Enum.map(signature.args, &Map.get(&1, "name", ""))
    supplied = MapSet.new(supplied_names)
    accepted = MapSet.new(names)
    required_count = max(length(names) - signature.default_count, 0)
    required = names |> Enum.take(required_count) |> MapSet.new()

    MapSet.subset?(supplied, accepted) and MapSet.subset?(required, supplied)
  end

  defp normalize_rpc_params(compiled, signature) do
    types =
      Map.new(signature.args, fn arg ->
        {Map.get(arg, "name"), Map.get(arg, "type")}
      end)

    compiled.arg_names
    |> Enum.zip(compiled.params)
    |> Enum.reduce_while({:ok, []}, fn {name, value}, {:ok, acc} ->
      case normalize_rpc_value(Map.get(types, name), value) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  defp normalize_rpc_value("uuid", value) when is_binary(value) do
    cond do
      byte_size(value) == 16 ->
        {:ok, value}

      true ->
        case Ecto.UUID.cast(value) do
          {:ok, uuid} -> {:ok, DbUuid.dump!(uuid)}
          :error -> {:error, :invalid_args}
        end
    end
  end

  defp normalize_rpc_value("uuid[]", values) when is_list(values) do
    try do
      {:ok, DbUuid.dump_all!(values)}
    rescue
      ArgumentError -> {:error, :invalid_args}
    end
  end

  defp normalize_rpc_value("date", value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> {:ok, date}
      _ -> {:error, :invalid_args}
    end
  end

  defp normalize_rpc_value(type, value)
       when type in ["time", "time without time zone"] and is_binary(value) do
    case SqlTime.parse(value) do
      {:ok, time} -> {:ok, time}
      _ -> {:error, :invalid_args}
    end
  end

  defp normalize_rpc_value("timestamp without time zone", value) when is_binary(value) do
    case NaiveDateTime.from_iso8601(value) do
      {:ok, datetime} -> {:ok, datetime}
      _ -> {:error, :invalid_args}
    end
  end

  defp normalize_rpc_value("timestamp with time zone", value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, datetime}
      _ -> {:error, :invalid_args}
    end
  end

  defp normalize_rpc_value("numeric", %Decimal{} = value), do: {:ok, value}
  defp normalize_rpc_value("numeric", value) when is_integer(value), do: {:ok, Decimal.new(value)}

  defp normalize_rpc_value("numeric", value) when is_float(value),
    do: {:ok, Decimal.from_float(value)}

  defp normalize_rpc_value("numeric", value) when is_binary(value) do
    case Decimal.parse(value) do
      {decimal, ""} -> {:ok, decimal}
      _ -> {:error, :invalid_args}
    end
  end

  defp normalize_rpc_value(nil, _value), do: {:error, :invalid_args}
  defp normalize_rpc_value(_type, value), do: {:ok, value}

  defp query(sql, params, decode?) do
    case Repo.query(sql, params) do
      {:ok, %{rows: rows}} when decode? ->
        {:ok, decode_rows(rows)}

      {:ok, _result} ->
        {:ok, nil}

      {:error, %Postgrex.Error{} = error} ->
        Logger.warning(
          "mobile_rpc_database_error code=#{inspect(error.postgres[:code])} message=#{error.postgres[:message]}"
        )

        {:error, error}

      {:error, error} ->
        {:error, error}
    end
  end

  # Postgrex sets rows to nil for INSERT/UPDATE/DELETE without RETURNING.
  # nil is an atom, so Enum.map/2 raises Protocol.UndefinedError.
  @doc false
  def decode_rows(nil), do: []
  def decode_rows([]), do: []
  def decode_rows([[value]]), do: value
  def decode_rows(rows) when is_list(rows), do: Enum.map(rows, fn [value] -> value end)
end
