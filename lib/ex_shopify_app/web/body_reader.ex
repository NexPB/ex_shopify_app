defmodule ExShopifyApp.Web.CacheBodyReader do
  @moduledoc """
  Reads the body and puts the result in the `Conn`.

  ## Example

      plug Plug.Parsers,
        parsers: [
          :urlencoded,
          {:json, length: 10_485_760, max_parse_heap_size: 16_000_000}
        ],
        pass: ["*/*"],
        json_decoder: JSON,
        body_reader: {ExShopifyApp.Web.CacheBodyReader, :read_body, []}

  Set `:length`. From Plug 1.21, `Plug.Parsers.JSON` limits a body to 1 MB by default, and
  Shopify sends [Events deliveries](https://shopify.dev/docs/apps/build/events/delivery-structure)
  of up to 5 MB. Shopify documents no maximum for a webhook.

  `:max_parse_heap_size` limits the memory to decode a body, in words. The default of
  `Plug.Parsers.JSON` can reject a body below `:length`.

  Both options apply to every JSON request that this `Plug.Parsers` reads.
  """

  alias ExShopifyApp.Plugs.Hmac
  alias Plug.Conn

  # Shopify documents no maximum size for a webhook body.
  @ten_mb 10_485_760

  @doc """
  Read and "cache" the body.
  Store the body in the `assigns` under the `:raw_body` key.

  For a webhook or an event, `:length` defaults to 10 MB when `opts` has none. From Plug 1.21,
  `Plug.Parsers` always gives one. Returns `{:more, partial, conn}` without caching it when the body exceeds
  `:length`; `Plug.Parsers` then raises `Plug.Parsers.RequestTooLargeError` (413).
  """
  def read_body(%Conn{} = conn, opts) do
    if signed_body?(conn) do
      # https://hexdocs.pm/plug/1.16.1/Plug.Parsers.html#module-custom-body-reader
      opts = Keyword.merge([length: @ten_mb], opts)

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
