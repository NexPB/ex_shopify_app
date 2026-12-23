defmodule ExShopifyApp.Plugs.Hmac do
  @moduledoc """
  A plug to verify that Shopify signed a request.

  Responds `401`, halts and logs a warning with the reason when the signature is
  missing or matches none of `ExShopifyApp.verifying_secrets/0`. On success it stores
  the verified scheme in `conn.private[:ex_shopify_app_hmac]`.

  ## Options

    * `:scheme` (required) - the signature the route accepts:
      * `:webhook` - the `x-shopify-hmac-sha256` header over the raw body, which
        `ExShopifyApp.Web.CacheBodyReader` must cache. The body must be a JSON object that
        starts with `{`.
      * `:event` - the `shopify-hmac-sha256` header of an
        [Events](https://shopify.dev/docs/apps/build/events) delivery over the raw body,
        which `ExShopifyApp.Web.CacheBodyReader` must cache. The body must be a JSON
        object that starts with `{`.
      * `:app_proxy` - the `signature` query parameter over the other query parameters.
        Read a verified parameter with `fetch_signed_param/2`. A query whose signed
        message can be read in more than one way is rejected, as is one without a
        `{shop}.myshopify.com` `shop` or with a `logged_in_customer_id` that is not
        empty or digits. A query with `&timestamp=` in a decoded parameter value, such as
        a return URL, is also rejected.
    * `:max_age` - for `:app_proxy`, the maximum difference in seconds between the
      `timestamp` query parameter and now. Defaults to `90`.

  ## Example

      plug ExShopifyApp.Plugs.Hmac, scheme: :webhook

  A webhook or event signature covers only the body. Read the payload from
  `conn.body_params`: `conn.params` also has the unsigned query parameters.
  """
  alias ExShopifyApp.Shop
  alias Plug.Conn

  import ExShopifyApp, only: [verifying_secrets: 0]

  require Logger

  @schemes [:webhook, :event, :app_proxy]

  @signature_headers [webhook: "x-shopify-hmac-sha256", event: "shopify-hmac-sha256"]

  # The parameters Shopify adds to an app proxy request, in the order it signs them.
  @shopify_params ~w(logged_in_customer_id path_prefix shop timestamp)

  @type scheme :: :webhook | :event | :app_proxy

  @type reason ::
          :missing_signature
          | :repeated_signature
          | :body_not_cached
          | :invalid_body
          | :invalid_timestamp
          | :ambiguous_params
          | :invalid_shop
          | :invalid_customer_id
          | :invalid_signature

  def init(opts) do
    case Keyword.get(opts, :scheme) do
      scheme when scheme in @schemes ->
        Keyword.put_new(opts, :max_age, 90)

      scheme ->
        raise ArgumentError,
              "Plug requires a :scheme option, one of #{inspect(@schemes)}, " <>
                "got: #{inspect(scheme)}"
    end
  end

  def call(%Conn{} = conn, opts) do
    scheme = Keyword.fetch!(opts, :scheme)

    case verify(conn, scheme, opts) do
      :ok ->
        Conn.put_private(conn, :ex_shopify_app_hmac, scheme)

      {:error, reason} ->
        Logger.warning(
          "ex_shopify_app: Hmac rejected #{conn.method} #{conn.request_path} " <>
            "(scheme: #{scheme}): #{reason}",
          hmac_scheme: scheme,
          hmac_reason: reason
        )

        conn
        |> Conn.put_status(:unauthorized)
        |> Conn.send_resp(401, "Unauthorized")
        |> Conn.halt()
    end
  end

  @doc """
  Returns the request headers that carry the signature of a raw body.

  ## Example

      iex> ExShopifyApp.Plugs.Hmac.signature_headers()
      ["x-shopify-hmac-sha256", "shopify-hmac-sha256"]

  """
  @spec signature_headers() :: [String.t()]
  def signature_headers, do: Keyword.values(@signature_headers)

  @doc """
  Returns the scheme this plug verified the request with, or `nil` if it did not.

  ## Example

      iex> ExShopifyApp.Plugs.Hmac.verified_scheme(Plug.Test.conn(:get, "/proxy"))
      nil

  """
  @spec verified_scheme(Conn.t()) :: scheme() | nil
  def verified_scheme(%Conn{} = conn), do: conn.private[:ex_shopify_app_hmac]

  @doc """
  Fetches a query parameter of a request this plug verified with `scheme: :app_proxy`.

  Returns `:error` when `key` is missing or repeated. Shopify sends
  `logged_in_customer_id` with an empty value when no customer is logged in.

  A client that reads the signed query string can send it again until `:max_age`, and can
  change values other than `shop` and `logged_in_customer_id`. Never send that query string
  back in a response, a redirect or a log the client can read.

  Raises `ArgumentError` when this plug did not verify the request with
  `scheme: :app_proxy`, or when `key` is `"signature"`. A plug that also runs on
  other routes checks `verified_scheme/1` first.

  ## Example

      plug ExShopifyApp.Plugs.Hmac, scheme: :app_proxy

      case Hmac.fetch_signed_param(conn, "logged_in_customer_id") do
        {:ok, id} when id != "" -> assign(conn, :customer_id, id)
        _ -> conn
      end

  """
  @spec fetch_signed_param(Conn.t(), String.t()) :: {:ok, String.t()} | :error
  def fetch_signed_param(%Conn{}, "signature") do
    raise ArgumentError, ~s(the app proxy signature does not sign the "signature" parameter)
  end

  def fetch_signed_param(%Conn{} = conn, key) when is_binary(key) do
    case verified_scheme(conn) do
      :app_proxy ->
        # Not `conn.params`: a body or path param overrides a query param there. Shopify
        # signs `a=1&a=2` as `a=1,2`, so neither value of a repeated key is signed alone.
        conn.query_string
        |> URI.query_decoder()
        |> Enum.filter(&(elem(&1, 0) == key))
        |> case do
          [{^key, value}] -> {:ok, value}
          _ -> :error
        end

      scheme ->
        raise ArgumentError,
              "fetch_signed_param/2 requires a request that ExShopifyApp.Plugs.Hmac " <>
                "verified with scheme: :app_proxy, got scheme: #{inspect(scheme)}"
    end
  end

  @spec verify(Conn.t(), scheme(), keyword()) :: :ok | {:error, reason()}
  defp verify(%Conn{} = conn, :webhook, _opts) do
    verify_body(conn, @signature_headers[:webhook])
  end

  defp verify(%Conn{} = conn, :event, _opts) do
    verify_body(conn, @signature_headers[:event])
  end

  defp verify(%Conn{} = conn, :app_proxy, opts) do
    # Shopify signs the raw query: a repeated key is joined with "," and a key such as
    # `a[b]` stays flat, so Plug's parsed `query_params` can't rebuild the message.
    params =
      conn.query_string
      |> URI.query_decoder()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    case Map.pop(params, "signature") do
      {[signature], params} ->
        message =
          params
          |> Enum.map(fn {key, values} -> "#{key}=#{Enum.join(values, ",")}" end)
          |> Enum.sort()
          |> Enum.join()

        max_age = Keyword.fetch!(opts, :max_age)

        fresh? =
          case params do
            %{"timestamp" => [timestamp]} ->
              Regex.match?(~r/\A[0-9]+\z/, timestamp) and
                abs(System.system_time(:second) - String.to_integer(timestamp)) <= max_age

            _ ->
              false
          end

        [shop | _] = Map.get(params, "shop", [nil])
        [customer_id | _] = Map.get(params, "logged_in_customer_id", [""])

        # The message does not mark where a value ends, so a signed value can run into
        # the next parameter. The shop and the customer ID must have Shopify's format.
        cond do
          not fresh? -> {:error, :invalid_timestamp}
          not unambiguous?(message, params, shop) -> {:error, :ambiguous_params}
          not Shop.valid_domain?(shop) -> {:error, :invalid_shop}
          not Regex.match?(~r/\A[0-9]*\z/, customer_id) -> {:error, :invalid_customer_id}
          true -> check(message, signature, &Base.encode16(&1, case: :lower))
        end

      {nil, _params} ->
        {:error, :missing_signature}

      {_signatures, _params} ->
        {:error, :repeated_signature}
    end
  end

  @spec verify_body(Conn.t(), String.t()) :: :ok | {:error, reason()}
  defp verify_body(%Conn{} = conn, header) do
    case Conn.get_req_header(conn, header) do
      [signature] ->
        case Map.fetch(conn.assigns, :raw_body) do
          {:ok, body} ->
            body = IO.iodata_to_binary(body)

            # The same secret signs app URLs and app proxy queries. Their messages can't
            # start with "{", but one that starts with a space can be valid JSON.
            with true <- String.starts_with?(body, "{"),
                 :ok <- check(body, signature, &Base.encode64/1),
                 {:ok, _object} <- JSON.decode(body) do
              :ok
            else
              {:error, :invalid_signature} = error -> error
              _ -> {:error, :invalid_body}
            end

          # Plug.Parsers calls the body reader only for a content type that a parser
          # accepts, so a request without one never caches its body.
          :error ->
            {:error, :body_not_cached}
        end

      [] ->
        {:error, :missing_signature}

      _signatures ->
        {:error, :repeated_signature}
    end
  end

  # The message has no separators, so the text of one parameter can pass for another.
  # https://shopify.dev/docs/apps/build/online-store/app-proxies/authenticate-app-proxies#reject-ambiguous-signed-strings
  defp unambiguous?(message, params, shop) do
    {present, missing} = Enum.split_with(@shopify_params, &is_map_key(params, &1))
    valid_shop? = Shop.valid_domain?(shop)

    names =
      Enum.map_join(present, "|", fn
        "shop" when valid_shop? -> "shop(?==[a-zA-Z0-9][a-zA-Z0-9-]*\\.myshopify\\.com)"
        name -> name <> "(?==)"
      end)

    # Maps a count of `present` names to the number of ways to find them in order.
    readings =
      ~r/#{names}/
      |> Regex.scan(message)
      |> Enum.reduce(%{0 => 1}, fn [name], readings ->
        position = Enum.find_index(present, &(&1 == name)) + 1
        added = Map.get(readings, position - 1, 0)
        Map.update(readings, position, added, &(&1 + added))
      end)

    # The same secret signs app URLs, joined with "&". They always contain "&timestamp=".
    Enum.all?(present, &match?([_value], params[&1])) and
      not Enum.any?(missing, &String.contains?(message, &1 <> "=")) and
      readings[length(present)] == 1 and
      not String.contains?(message, "&timestamp=")
  end

  @spec check(iodata(), String.t(), (binary() -> String.t())) ::
          :ok | {:error, :invalid_signature}
  defp check(content, signature, encode) do
    signed? =
      Enum.any?(verifying_secrets(), fn secret ->
        :hmac
        |> :crypto.mac(:sha256, secret, content)
        |> encode.()
        |> Plug.Crypto.secure_compare(signature)
      end)

    if signed? do
      :ok
    else
      {:error, :invalid_signature}
    end
  end
end
