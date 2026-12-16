defmodule ExShopifyApp.Plugs.HmacTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Plug.Test

  alias ExShopifyApp.Plugs.Hmac
  alias Plug.Conn

  doctest Hmac

  @body ~s({"id":1})

  describe "init/1" do
    test "requires a known :scheme" do
      assert_raise ArgumentError, ~r/:scheme/, fn -> Hmac.init([]) end
      assert_raise ArgumentError, ~r/:scheme/, fn -> Hmac.init(scheme: :any) end
    end
  end

  describe "scheme: :webhook" do
    test "accepts a body signed in the x-shopify-hmac-sha256 header" do
      conn = :post |> webhook_conn(@body, webhook_signature(@body)) |> run(scheme: :webhook)

      refute conn.halted
      assert conn.private.ex_shopify_app_hmac == :webhook
    end

    test "rejects a body the header does not sign" do
      {conn, log} =
        with_log(fn ->
          :post
          |> webhook_conn(~s({"id":2}), webhook_signature(@body))
          |> run(scheme: :webhook)
        end)

      assert_unauthorized(conn)
      assert log =~ "Hmac rejected POST /webhooks (scheme: webhook): invalid_signature"
    end

    test "rejects a signed request whose body was not cached" do
      {conn, log} =
        with_log(fn ->
          :post
          |> conn("/webhooks", @body)
          |> Conn.put_req_header("x-shopify-hmac-sha256", webhook_signature(@body))
          |> run(scheme: :webhook)
        end)

      assert_unauthorized(conn)
      assert log =~ "body_not_cached"
    end

    test "rejects a request without the header" do
      {conn, log} =
        with_log(fn ->
          :post
          |> conn("/webhooks", @body)
          |> Conn.assign(:raw_body, [@body])
          |> run(scheme: :webhook)
        end)

      assert_unauthorized(conn)
      assert log =~ "missing_signature"
    end

    test "rejects a repeated header" do
      signature = webhook_signature(@body)
      conn = webhook_conn(:post, @body, signature)

      conn = %{conn | req_headers: [{"x-shopify-hmac-sha256", signature} | conn.req_headers]}

      assert_unauthorized(run(conn, scheme: :webhook))
    end

    test "rejects a valid app proxy signature" do
      timestamp = now()
      message = "shop=acme.myshopify.comtimestamp=#{timestamp}"
      query = "shop=acme.myshopify.com&timestamp=#{timestamp}&signature=#{hex_hmac(message)}"

      conn =
        conn(:post, "/webhooks?" <> query, @body)
        |> Conn.assign(:raw_body, [@body])
        |> run(scheme: :webhook)

      assert_unauthorized(conn)
    end
  end

  describe "scheme: :event" do
    test "accepts a body signed in the shopify-hmac-sha256 header" do
      conn = @body |> event_conn(webhook_signature(@body)) |> run(scheme: :event)

      refute conn.halted
      assert Hmac.verified_scheme(conn) == :event
    end

    test "rejects a body the header does not sign" do
      {conn, log} =
        with_log(fn ->
          ~s({"id":2}) |> event_conn(webhook_signature(@body)) |> run(scheme: :event)
        end)

      assert_unauthorized(conn)
      assert log =~ "Hmac rejected POST /events (scheme: event): invalid_signature"
    end

    test "rejects a webhook, and scheme: :webhook rejects an event" do
      signature = webhook_signature(@body)

      assert_unauthorized(:post |> webhook_conn(@body, signature) |> run(scheme: :event))
      assert_unauthorized(@body |> event_conn(signature) |> run(scheme: :webhook))
    end
  end

  describe "scheme: :app_proxy" do
    test "accepts a query signed the way Shopify signs it" do
      conn = :get |> conn("/proxy?" <> app_proxy_query(now())) |> run(scheme: :app_proxy)

      refute conn.halted
      assert conn.private.ex_shopify_app_hmac == :app_proxy
    end

    test "rejects a tampered parameter" do
      query = String.replace(app_proxy_query(now()), "shop=acme", "shop=other")

      assert_unauthorized(:get |> conn("/proxy?" <> query) |> run(scheme: :app_proxy))
    end

    test "rejects a timestamp older than :max_age" do
      query = app_proxy_query(now() - 301)

      {conn, log} =
        with_log(fn -> :get |> conn("/proxy?" <> query) |> run(scheme: :app_proxy) end)

      assert_unauthorized(conn)
      assert log =~ "Hmac rejected GET /proxy (scheme: app_proxy): invalid_timestamp"
    end

    test "rejects a repeated signature" do
      query = app_proxy_query(now()) <> "&signature=0"

      {conn, log} =
        with_log(fn -> :get |> conn("/proxy?" <> query) |> run(scheme: :app_proxy) end)

      assert_unauthorized(conn)
      assert log =~ "repeated_signature"
    end

    test "rejects a timestamp further than :max_age in the future" do
      query = app_proxy_query(now() + 301)

      assert_unauthorized(:get |> conn("/proxy?" <> query) |> run(scheme: :app_proxy))
    end

    test "honours :max_age" do
      query = app_proxy_query(now() - 600)
      conn = :get |> conn("/proxy?" <> query) |> run(scheme: :app_proxy, max_age: 900)

      refute conn.halted
    end

    test "rejects a signed query without a timestamp" do
      query = "shop=acme.myshopify.com&signature=" <> hex_hmac("shop=acme.myshopify.com")

      assert_unauthorized(:get |> conn("/proxy?" <> query) |> run(scheme: :app_proxy))
    end

    test "rejects a valid webhook header" do
      conn = :post |> webhook_conn(@body, webhook_signature(@body)) |> run(scheme: :app_proxy)

      assert_unauthorized(conn)
    end
  end

  describe "fetch_signed_param/2" do
    setup do
      conn = :get |> conn("/proxy?" <> app_proxy_query(now())) |> run(scheme: :app_proxy)

      %{conn: conn}
    end

    test "returns a decoded parameter of a verified app proxy request", %{conn: conn} do
      assert Hmac.fetch_signed_param(conn, "shop") == {:ok, "acme.myshopify.com"}
      assert Hmac.fetch_signed_param(conn, "path_prefix") == {:ok, "/apps/awesome_reviews"}
      assert Hmac.fetch_signed_param(conn, "logged_in_customer_id") == {:ok, ""}
    end

    test "returns :error for a repeated or missing key", %{conn: conn} do
      assert Hmac.fetch_signed_param(conn, "extra") == :error
      assert Hmac.fetch_signed_param(conn, "missing") == :error
    end

    test "raises for the signature key", %{conn: conn} do
      assert_raise ArgumentError, ~r/does not sign the "signature" parameter/, fn ->
        Hmac.fetch_signed_param(conn, "signature")
      end
    end

    test "ignores a body parameter with the same key" do
      conn =
        :post
        |> conn("/proxy?" <> app_proxy_query(now()), %{"shop" => "other.myshopify.com"})
        |> run(scheme: :app_proxy)

      assert conn.params["shop"] == "other.myshopify.com"
      assert Hmac.fetch_signed_param(conn, "shop") == {:ok, "acme.myshopify.com"}
    end

    test "raises unless the request was verified with scheme: :app_proxy" do
      unverified = conn(:get, "/proxy?shop=acme.myshopify.com")

      webhook =
        :post
        |> webhook_conn(@body, webhook_signature(@body))
        |> Map.put(:query_string, "shop=acme.myshopify.com")
        |> run(scheme: :webhook)

      refute webhook.halted

      assert_raise ArgumentError, ~r/scheme: :app_proxy, got scheme: nil/, fn ->
        Hmac.fetch_signed_param(unverified, "shop")
      end

      assert_raise ArgumentError, ~r/scheme: :app_proxy, got scheme: :webhook/, fn ->
        Hmac.fetch_signed_param(webhook, "shop")
      end
    end
  end

  describe "verified_scheme/1" do
    test "returns the scheme the plug verified" do
      webhook = :post |> webhook_conn(@body, webhook_signature(@body)) |> run(scheme: :webhook)
      app_proxy = :get |> conn("/proxy?" <> app_proxy_query(now())) |> run(scheme: :app_proxy)

      assert Hmac.verified_scheme(webhook) == :webhook
      assert Hmac.verified_scheme(app_proxy) == :app_proxy
    end

    test "returns nil for a request the plug rejected" do
      conn = :get |> conn("/proxy?" <> app_proxy_query(now() - 301))

      {conn, _log} = with_log(fn -> run(conn, scheme: :app_proxy) end)

      assert conn.halted
      assert Hmac.verified_scheme(conn) == nil
    end
  end

  # Plug.Parsers fills `params` before this plug in a real pipeline.
  defp run(conn, opts), do: conn |> Conn.fetch_query_params() |> Hmac.call(Hmac.init(opts))

  defp webhook_conn(method, body, signature) do
    method
    |> conn("/webhooks", body)
    |> Conn.put_req_header("x-shopify-hmac-sha256", signature)
    |> Conn.assign(:raw_body, [body])
  end

  defp event_conn(body, signature) do
    :post
    |> conn("/events", body)
    |> Conn.put_req_header("shopify-hmac-sha256", signature)
    |> Conn.assign(:raw_body, [body])
  end

  defp webhook_signature(body), do: Base.encode64(hmac(body))

  # The query and message from Shopify's "Authenticate app proxies" example.
  defp app_proxy_query(timestamp) do
    signature =
      hex_hmac(
        "extra=1,2logged_in_customer_id=path_prefix=/apps/awesome_reviews" <>
          "shop=acme.myshopify.comtimestamp=#{timestamp}"
      )

    "extra=1&extra=2&shop=acme.myshopify.com&logged_in_customer_id=" <>
      "&path_prefix=%2Fapps%2Fawesome_reviews&timestamp=#{timestamp}&signature=#{signature}"
  end

  defp hex_hmac(message), do: message |> hmac() |> Base.encode16(case: :lower)

  defp hmac(message), do: :crypto.mac(:hmac, :sha256, ExShopifyApp.api_secret(), message)

  defp now, do: System.system_time(:second)

  defp assert_unauthorized(conn) do
    assert conn.halted
    assert conn.status == 401
    refute Map.has_key?(conn.private, :ex_shopify_app_hmac)
  end
end
