defmodule Mithril.DbUuidTest do
  use ExUnit.Case, async: true

  alias Mithril.DbUuid

  test "encode/1 turns a raw 16-byte database uuid into a JSON-safe string" do
    uuid = "7c5a79b2-4371-4820-9b93-14750c9f259a"
    raw = Ecto.UUID.dump!(uuid)

    assert byte_size(raw) == 16
    assert DbUuid.encode(raw) == uuid
    assert Jason.encode!(%{"booking_id" => DbUuid.encode(raw)}) =~ uuid
  end

  test "encode/1 passes through string uuids and nil" do
    uuid = "7c5a79b2-4371-4820-9b93-14750c9f259a"

    assert DbUuid.encode(uuid) == uuid
    assert DbUuid.encode(nil) == nil
  end

  test "dump!/1 accepts both raw and string uuids" do
    uuid = "7c5a79b2-4371-4820-9b93-14750c9f259a"
    raw = Ecto.UUID.dump!(uuid)

    assert DbUuid.dump!(raw) == raw
    assert DbUuid.dump!(uuid) == raw
    assert DbUuid.dump!(nil) == nil
  end
end
