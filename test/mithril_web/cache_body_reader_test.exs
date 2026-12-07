defmodule MithrilWeb.CacheBodyReaderTest do
  use ExUnit.Case, async: true

  alias MithrilWeb.CacheBodyReader

  test "forwards read errors instead of raising MatchError" do
    conn = %Plug.Conn{
      adapter: {__MODULE__.ErrorAdapter, :timeout},
      path_info: ["webhooks", "paystack"]
    }

    assert {:error, :timeout} = CacheBodyReader.read_body(conn, [])
  end

  test "only caches raw bodies for signed webhook paths" do
    body = ~s({"ok":true})

    paystack = %Plug.Conn{
      adapter: {__MODULE__.OkAdapter, body},
      path_info: ["webhooks", "paystack"]
    }

    sumsub = %Plug.Conn{
      adapter: {__MODULE__.OkAdapter, body},
      path_info: ["webhooks", "sumsub"]
    }

    stripe = %Plug.Conn{
      adapter: {__MODULE__.OkAdapter, body},
      path_info: ["webhooks", "stripe"]
    }

    messenger = %Plug.Conn{
      adapter: {__MODULE__.OkAdapter, body},
      path_info: ["webhooks", "meta", "messenger"]
    }

    whatsapp = %Plug.Conn{
      adapter: {__MODULE__.OkAdapter, body},
      path_info: ["webhooks", "meta", "whatsapp"]
    }

    other = %Plug.Conn{adapter: {__MODULE__.OkAdapter, body}, path_info: ["health"]}

    assert {:ok, ^body, cached_paystack} = CacheBodyReader.read_body(paystack, [])
    assert CacheBodyReader.body(cached_paystack) == body

    assert {:ok, ^body, cached_sumsub} = CacheBodyReader.read_body(sumsub, [])
    assert CacheBodyReader.body(cached_sumsub) == body

    assert {:ok, ^body, cached_stripe} = CacheBodyReader.read_body(stripe, [])
    assert CacheBodyReader.body(cached_stripe) == body

    assert {:ok, ^body, cached_messenger} = CacheBodyReader.read_body(messenger, [])
    assert CacheBodyReader.body(cached_messenger) == body

    assert {:ok, ^body, cached_whatsapp} = CacheBodyReader.read_body(whatsapp, [])
    assert CacheBodyReader.body(cached_whatsapp) == body

    assert {:ok, ^body, uncached} = CacheBodyReader.read_body(other, [])
    assert CacheBodyReader.body(uncached) == ""
  end

  defmodule OkAdapter do
    def read_req_body(body, _opts), do: {:ok, body, body}
  end

  defmodule ErrorAdapter do
    def read_req_body(reason, _opts), do: {:error, reason}
  end
end
