defmodule ExShopifyApp.Plugs.AssignShop do
  @moduledoc """
  A plug to assign a shop identified by a token or header.

  Responds `401` and halts when no `{shop}.myshopify.com` domain is found.

  ## Options

  - `:get_shop_by_domain` - A function that fetches the Shop resource by domain.
  - `:type` - Where to read the shop domain. Defaults to `:token`.
    - `:token` - the session token verified by `ExShopifyApp.Plugs.AdminAuth` or
      `ExShopifyApp.Plugs.ExtensionAuth`.
    - `:header` - the `x-shopify-shop-domain` header of a webhook or the
      `shopify-shop-domain` header of an event. Requires `ExShopifyApp.Plugs.Hmac` with
      `scheme: :webhook` or `scheme: :event` earlier in the pipeline.
    - `:app_proxy` - the `shop` query parameter. Requires `ExShopifyApp.Plugs.Hmac` with
      `scheme: :app_proxy` earlier in the pipeline.
    - `:flow_action` - the `shopify_domain` body parameter of a Shopify Flow action.
      Requires `Plug.Parsers` and `ExShopifyApp.Plugs.Hmac` with `scheme: :webhook`
      earlier in the pipeline.

  ## Example

    plug ExShopifyApp.Pipeline.Shop,
      get_shop_by_domain: &MyApp.get_shop_by_domain/1

  """

  alias ExShopifyApp.Plugs.Hmac
  alias ExShopifyApp.Shop
  alias ExShopifyApp.Token
  alias Plug.Conn

  def init(opts) do
    unless Keyword.has_key?(opts, :get_shop_by_domain) do
      raise ArgumentError, "Plug requires a :get_shop_by_domain function in options"
    end

    opts
  end

  def call(%Conn{} = conn, opts) do
    shopify_domain =
      case Keyword.get(opts, :type, :token) do
        :token ->
          Token.Plug.current_resource(conn)

        :header ->
          # Shopify's HMAC does not cover this header: a verified body rejects forged
          # requests, not a replayed body sent with a different header.
          with {:ok, header} <- shop_domain_header(Hmac.verified_scheme(conn)),
               [shopify_domain] <- Conn.get_req_header(conn, header) do
            shopify_domain
          else
            _ -> nil
          end

        :app_proxy ->
          with :app_proxy <- Hmac.verified_scheme(conn),
               {:ok, shopify_domain} <- Hmac.fetch_signed_param(conn, "shop") do
            shopify_domain
          else
            _ -> nil
          end

        :flow_action ->
          with :webhook <- Hmac.verified_scheme(conn),
               %{"shopify_domain" => shopify_domain} <- conn.body_params do
            shopify_domain
          else
            _ -> nil
          end
      end

    if Shop.valid_domain?(shopify_domain) do
      get_shop = Keyword.fetch!(opts, :get_shop_by_domain)

      conn
      |> Conn.assign(:shopify_domain, shopify_domain)
      |> Conn.assign(:authenticated_shop, get_shop.(shopify_domain))
    else
      conn
      |> Conn.put_status(:unauthorized)
      |> Conn.send_resp(401, "Unauthorized")
      |> Conn.halt()
    end
  end

  defp shop_domain_header(:webhook), do: {:ok, "x-shopify-shop-domain"}
  defp shop_domain_header(:event), do: {:ok, "shopify-shop-domain"}
  defp shop_domain_header(_scheme), do: :error
end
