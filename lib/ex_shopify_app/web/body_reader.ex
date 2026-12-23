defmodule ExShopifyApp.Web.CacheBodyReader do
  @moduledoc """
  Reads the body and puts the result in the `Conn`.

  ## Example

      plug Plug.Parsers,
        parsers: [:urlencoded, :json],
        pass: ["*/*"],
        json_decoder: JSON,
        body_reader: {ExShopifyApp.Web.CacheBodyReader, :read_body, []}

  `Plug.Parsers` sets the maximum body size, which is 1 MB for JSON from Plug 1.21. Shopify
  sends [Events deliveries](https://shopify.dev/docs/apps/build/events/delivery-structure)
  of up to 5 MB. To accept them, raise the limits of the JSON parser:

      parsers: [:urlencoded, {:json, length: 5_242_880, max_parse_heap_size: 16_000_000}]

  `:max_parse_heap_size` limits the memory to decode a body, in words. Its default can
  reject a body below `:length`.

  The larger limits apply to every JSON request that this `Plug.Parsers` reads, before
  `ExShopifyApp.Plugs.Hmac` verifies the signature.
  """

  alias ExShopifyApp.Plugs.Hmac
  alias Plug.Conn

  @doc """
  Read and "cache" the body.
  Store the body in the `assigns` under the `:raw_body` key.

  Returns `{:more, partial, conn}` without caching it when the body exceeds `:length`;
  `Plug.Parsers` then raises `Plug.Parsers.RequestTooLargeError` (413).
  """
  def read_body(%Conn{} = conn, opts) do
    if signed_body?(conn) do
      with {:ok, body, conn} <- Plug.Conn.read_body(conn, opts) do
        conn = update_in(conn.assigns[:raw_body], &[body | &1 || []])
        {:ok, body, conn}
      end
    else
      Plug.Conn.read_body(conn, opts)
    end
  end

  defp signed_body?(%Conn{} = conn) do
    Enum.any?(Hmac.signature_headers(), &match?([_hmac], Conn.get_req_header(conn, &1)))
  end
end
