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

  test "caches a 5 MB event and a 10 MB webhook with the documented parser options" do
    opts = [parsers: [{:json, length: 10_485_760, max_parse_heap_size: 16_000_000}]]
    variant = JSON.encode!(%{id: 1, title: "Small / Blue", price: "29.99", option3: nil})

    payload = fn size ->
      variants = List.duplicate(variant, div(size, byte_size(variant) + 1) - 1)
      ~s({"variants":[#{Enum.join(variants, ",")}]})
    end

    event_body = payload.(5_000_000)
    webhook_body = payload.(10_000_000)

    event =
      conn(:post, "/events", event_body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("shopify-hmac-sha256", "hmac")
      |> parse(opts)

    webhook = webhook_body |> webhook() |> parse(opts)

    assert IO.iodata_to_binary(event.assigns.raw_body) == event_body
    assert IO.iodata_to_binary(webhook.assigns.raw_body) == webhook_body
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
