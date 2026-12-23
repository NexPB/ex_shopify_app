defmodule ExShopifyApp.Web.CacheBodyReaderTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias ExShopifyApp.Web.CacheBodyReader

  defp webhook(body) do
    conn(:post, "/webhooks", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-shopify-hmac-sha256", "hmac")
  end

  defp parse(conn, opts \\ []) do
    defaults = [
      parsers: [:json],
      json_decoder: JSON,
      body_reader: {CacheBodyReader, :read_body, []}
    ]

    opts = defaults |> Keyword.merge(opts) |> Plug.Parsers.init()

    Plug.Parsers.call(conn, opts)
  end

  test "caches the raw webhook body" do
    conn = parse(webhook(~s({"id":1})))

    assert conn.body_params == %{"id" => 1}
    assert conn.assigns.raw_body == [~s({"id":1})]
  end

  test "caches the raw event body" do
    conn =
      conn(:post, "/events", ~s({"topic":"Customer"}))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("shopify-hmac-sha256", "hmac")
      |> parse()

    assert conn.assigns.raw_body == [~s({"topic":"Customer"})]
  end

  test "caches a 5 MB event with the documented parser options" do
    variant = JSON.encode!(%{id: 1, title: "Small / Blue", price: "29.99", option3: nil})
    variants = List.duplicate(variant, div(5_000_000, byte_size(variant) + 1))
    body = ~s({"variants":[#{Enum.join(variants, ",")}]})

    conn =
      conn(:post, "/events", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("shopify-hmac-sha256", "hmac")
      |> parse(parsers: [{:json, length: 5_242_880, max_parse_heap_size: 16_000_000}])

    assert IO.iodata_to_binary(conn.assigns.raw_body) == body
  end

  test "applies the default limit of Plug.Parsers to a webhook body" do
    body = JSON.encode!(%{title: String.duplicate("a", 9_000_000)})

    assert_raise Plug.Parsers.RequestTooLargeError, fn -> parse(webhook(body)) end
  end

  test "raises RequestTooLargeError for a webhook body over the limit" do
    error =
      assert_raise Plug.Parsers.RequestTooLargeError, fn ->
        parse(webhook(~s({"id":1234567890})), length: 4)
      end

    assert Plug.Exception.status(error) == 413
  end

  test "applies the Plug.Parsers :length to a non-webhook body" do
    conn =
      conn(:post, "/", ~s({"id":1234567890}))
      |> put_req_header("content-type", "application/json")

    assert_raise Plug.Parsers.RequestTooLargeError, fn -> parse(conn, length: 4) end
  end
end
