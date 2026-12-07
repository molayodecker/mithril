defmodule Mithril.Auth.AppleIdentityToken do
  @moduledoc false

  @kid "test-apple-key"

  def issue(opts \\ []) do
    jwk = JOSE.JWK.generate_key({:rsa, 2048})
    raw_nonce = Keyword.get(opts, :raw_nonce, "11111111-1111-1111-1111-111111111111")
    nonce = :crypto.hash(:sha256, raw_nonce) |> Base.encode16(case: :lower)

    claims =
      %{
        "iss" => "https://appleid.apple.com",
        "aud" => "com.tryinstaclean.pro",
        "sub" => "apple-sub-1",
        "email" => "Apple@Example.com",
        "email_verified" => true,
        "exp" => System.system_time(:second) + 600,
        "nonce" => nonce
      }
      |> Map.merge(Keyword.get(opts, :claims, %{}))
      |> Map.drop(Keyword.get(opts, :drop, []))

    {_fields, private_key} = JOSE.JWK.to_map(jwk)

    signer =
      Joken.Signer.create("RS256", private_key, %{"kid" => @kid})

    {:ok, token, _claims} = Joken.encode_and_sign(claims, signer)
    {_fields, public_key} = JOSE.JWK.to_public_map(jwk)

    public_key =
      Map.merge(public_key, %{"kid" => @kid, "alg" => "RS256", "use" => "sig"})

    %{token: token, raw_nonce: raw_nonce, jwks: %{"keys" => [public_key]}}
  end
end
