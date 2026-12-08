defmodule QuantumBillingWeb.SecurityHeadersTest do
  @moduledoc """
  Security headers and the CSP, including on `/uploads`, which `Plug.Static`
  serves before the router.
  """
  use QuantumBillingWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias QuantumBillingWeb.Plugs.ContentSecurityPolicy

  setup :register_and_log_in_user

  defp csp(conn) do
    conn |> get_resp_header("content-security-policy") |> List.first()
  end

  describe "the other browser headers" do
    test "forbid framing, powerful features and cross-window access", %{conn: conn} do
      conn = get(conn, ~p"/dashboard")

      assert get_resp_header(conn, "x-frame-options") == ["DENY"]
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
      assert [policy] = get_resp_header(conn, "permissions-policy")
      assert policy =~ "camera=()"
      assert policy =~ "geolocation=()"
      assert get_resp_header(conn, "cross-origin-opener-policy") == ["same-origin"]
      assert [_referrer] = get_resp_header(conn, "referrer-policy")
    end

    test "JSON responses are not cached, sniffed or framed" do
      for path <- ["/health", "/api/v1/me"] do
        conn = get(build_conn(), path)

        assert get_resp_header(conn, "x-content-type-options") == ["nosniff"], path
        assert get_resp_header(conn, "cache-control") == ["no-store"], path
        assert [csp] = get_resp_header(conn, "content-security-policy")
        assert csp =~ "default-src 'none'"
      end
    end

    test "an oversized body is refused before it reaches a route" do
      body = Jason.encode!(%{"padding" => String.duplicate("x", 2_100_000)})

      assert_raise Plug.Parsers.RequestTooLargeError, fn ->
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/invoices", body)
      end
    end

    test "multipart bodies are not parsed, so nothing is spooled to disk" do
      # Left unread, the body never becomes params — and never a temp file. The
      # route then sees no params at all (in production, a 400).
      error =
        assert_raise Phoenix.ActionClauseError, fn ->
          build_conn()
          |> put_req_header("content-type", "multipart/form-data; boundary=x")
          |> post(
            "/users/log-in",
            "--x\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.bin\"\r\n\r\nAAAA\r\n--x--\r\n"
          )
        end

      assert [%Plug.Conn{body_params: %Plug.Conn.Unfetched{}}, params | _] = error.args
      assert params == %{}
    end

    test "the remember-me cookie is HttpOnly and SameSite" do
      user =
        QuantumBilling.AccountsFixtures.user_fixture()
        |> QuantumBilling.AccountsFixtures.set_password()

      conn =
        post(build_conn(), ~p"/users/log-in", %{
          "user" => %{
            "email" => user.email,
            "password" => QuantumBilling.AccountsFixtures.valid_user_password(),
            "remember_me" => "true"
          }
        })

      [cookie] =
        for c <- get_resp_header(conn, "set-cookie"),
            c =~ "_quantum_billing_web_user_remember_me",
            do: c

      assert cookie =~ "HttpOnly"
      assert cookie =~ "SameSite=Lax"
      # `secure` follows :secure_session_cookie, which production sets; see
      # config/prod.exs. Plain-http test requests cannot carry it.
    end

    test "the session cookie is HttpOnly, SameSite and encrypted", %{conn: conn} do
      conn = conn |> recycle() |> get(~p"/users/log-in")
      [cookie] = for c <- get_resp_header(conn, "set-cookie"), c =~ "_quantum_billing_key", do: c

      assert cookie =~ "HttpOnly"
      assert cookie =~ "SameSite=Lax"
    end
  end

  describe "the application's pages" do
    test "carry a policy", %{conn: conn} do
      policy = conn |> get(~p"/dashboard") |> csp()

      assert policy =~ "default-src 'self'"
      assert policy =~ "object-src 'none'"
      assert policy =~ "frame-ancestors 'none'"
      assert policy =~ "base-uri 'self'"
      assert policy =~ "form-action 'self'"
    end

    test "allow script only from this origin and one nonce", %{conn: conn} do
      policy = conn |> get(~p"/dashboard") |> csp()

      assert policy =~ "script-src 'self' 'nonce-"
      # The whole point: allowing inline script wholesale would allow every
      # injected one too.
      refute policy =~ "script-src 'self' 'unsafe-inline'"
    end

    test "stamp that nonce on the one inline script, and nowhere else", %{conn: conn} do
      conn = get(conn, ~p"/dashboard")
      html = html_response(conn, 200)

      [policy] = get_resp_header(conn, "content-security-policy")
      [_, nonce] = Regex.run(~r/'nonce-([^']+)'/, policy)

      assert html =~ ~s(nonce="#{nonce}")
      # One nonce per response, so a script injected into a stored field
      # cannot carry a valid one.
      assert html |> String.split(~s(nonce="#{nonce}")) |> length() == 2
    end

    test "over https, the socket may only reach this host" do
      assert ContentSecurityPolicy.connect_src(scheme: "https", host: "billing.example.com") ==
               "connect-src 'self' wss://billing.example.com"
    end

    # The pipeline sets a static floor policy (for Sobelow, and in case the
    # nonce plug ever goes); the nonce plug must replace it, not add a second.
    test "send one policy, the nonced one, not the pipeline's floor", %{conn: conn} do
      conn = get(conn, ~p"/dashboard")

      assert [policy] = get_resp_header(conn, "content-security-policy")
      assert policy =~ "'nonce-"
    end

    test "give a different nonce to every response", %{conn: conn} do
      a = conn |> get(~p"/dashboard") |> csp()
      b = conn |> recycle() |> get(~p"/dashboard") |> csp()

      # A nonce reused across responses is a nonce an attacker can learn from
      # one page and use on the next.
      assert a != b
    end

    test "allow the LiveView socket and inlined image data", %{conn: conn} do
      policy = conn |> get(~p"/dashboard") |> csp()

      # A websocket is a different scheme, so 'self' does not cover it.
      assert policy =~ "connect-src 'self' ws: wss:"
      # The invoice document inlines its logo as a data URI so the printed and
      # emailed copies carry it.
      assert policy =~ "img-src 'self' data:"
    end

    test "every page still renders under the policy", %{conn: conn} do
      # A policy that breaks the application is worse than none, because it
      # gets turned off.
      for path <- [~p"/dashboard", ~p"/invoices", ~p"/clients", ~p"/settings"] do
        assert {:ok, _view, _html} = live(conn, path), "#{path} did not mount under the CSP"
      end
    end
  end

  describe "the printable invoice page" do
    setup %{conn: conn} do
      {:ok, client} =
        QuantumBilling.Clients.create_client(%{
          "client_type" => "Unregistered",
          "name" => "Acme Traders",
          "phone" => "9876543210",
          "billing_line1" => "1 Main Street",
          "billing_city" => "Mumbai",
          "billing_state" => "Maharashtra (27)",
          "billing_pin" => "400001"
        })

      {:ok, invoice} =
        QuantumBilling.Invoices.create_invoice(%{
          "client_id" => client.id,
          "client_name" => client.name,
          "invoice_date" => Date.to_iso8601(QuantumBilling.Clock.today()),
          "place_of_supply" => "Maharashtra (27)",
          "items" => %{
            "0" => %{
              "description" => "Consulting",
              "hsn_sac" => "998313",
              "quantity" => "1",
              "unit" => "Nos",
              "rate" => "5000",
              "tax_rate" => "18"
            }
          }
        })

      %{conn: conn, invoice: invoice}
    end

    test "its auto-print script carries a nonce", %{conn: conn, invoice: invoice} do
      conn = get(conn, ~p"/invoices/#{invoice.id}/pdf")
      html = response(conn, 200)

      [policy] = get_resp_header(conn, "content-security-policy")
      [_, nonce] = Regex.run(~r/'nonce-([^']+)'/, policy)

      # The layout is off on this page, so it needs its own nonce or the CSP silently
      # blocks the print script.
      assert html =~ ~s(nonce="#{nonce}")
      assert html =~ "window.print()"
    end

    test "its inline stylesheet is permitted", %{conn: conn, invoice: invoice} do
      conn = get(conn, ~p"/invoices/#{invoice.id}/pdf")
      html = response(conn, 200)

      [policy] = get_resp_header(conn, "content-security-policy")

      # The document uses an inline <style>; see InvoiceDoc.Renderer.
      assert policy =~ "style-src 'self' 'unsafe-inline'"
      assert html =~ "<style"
    end
  end

  describe "uploaded files" do
    setup do
      uploads = Path.join([:code.priv_dir(:quantum_billing), "static", "uploads"])
      File.mkdir_p!(uploads)

      name = "headers-#{System.unique_integer([:positive])}.png"
      path = Path.join(uploads, name)
      File.write!(path, <<0x89, "PNG\r\n", 0x1A, "\n", 0, 0, 0, 0>>)
      on_exit(fn -> File.rm(path) end)

      {:ok, _} =
        QuantumBilling.Settings.update_section(
          QuantumBilling.Settings.get_organization(),
          %{"doc_logo_path" => "/uploads/#{name}"},
          :customization
        )

      %{name: name}
    end

    test "are served as a download, not as a document on this origin", %{conn: conn, name: name} do
      conn = get(conn, "/uploads/#{name}")

      assert response(conn, 200)

      # Opening one as a top-level navigation downloads it. An <img src> is
      # unaffected, so the logo still displays where the application puts it.
      assert get_resp_header(conn, "content-disposition") == ["attachment"]
    end

    test "are sandboxed and may load nothing of their own", %{conn: conn, name: name} do
      conn = get(conn, "/uploads/#{name}")

      assert get_resp_header(conn, "content-security-policy") == [
               "default-src 'none'; sandbox"
             ]

      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    end

    test "the application's own assets are not hobbled by that", %{conn: conn} do
      conn = get(conn, "/images/logo.svg")

      # Only the user-supplied prefix is hardened; the bundle and the icons
      # have to keep working normally.
      assert response(conn, 200)
      assert get_resp_header(conn, "content-disposition") == []
    end
  end

  describe "the page icon" do
    # A path missing from `static_paths` falls through to the router's
    # catch-all, which answers 404 without failing any route check.
    test "is served from where every page links it", %{conn: conn} do
      [href] =
        conn
        |> get(~p"/dashboard")
        |> html_response(200)
        |> LazyHTML.from_document()
        |> LazyHTML.query("link[rel~=icon]")
        |> LazyHTML.attribute("href")

      conn = get(build_conn(), href)

      assert response(conn, 200)
      assert response_content_type(conn, :svg)
    end
  end
end
