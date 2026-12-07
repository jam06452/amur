defmodule Amur.RouterTest do
  use ExUnit.Case, async: false

  setup do
    previous = %{
      providers: Application.get_env(:amur, :providers),
      on_success: Application.get_env(:amur, :on_success),
      on_failure: Application.get_env(:amur, :on_failure)
    }

    Application.put_env(:amur, :providers, router: Amur.RouterTest.Provider)
    Application.put_env(:amur, :on_success, fn conn, _context -> conn end)
    Application.put_env(:amur, :on_failure, fn conn, _reason -> conn end)

    on_exit(fn ->
      for {key, value} <- previous do
        if is_nil(value),
          do: Application.delete_env(:amur, key),
          else: Application.put_env(:amur, key, value)
      end
    end)

    :ok
  end

  test "init returns options unchanged" do
    assert Amur.Router.init(foo: :bar) == [foo: :bar]
  end

  test "GET provider route fetches query params and session and starts request" do
    conn =
      Plug.Test.conn(:get, "/auth/router?return_to=%2Fhome")
      |> Plug.Test.init_test_session(%{})

    conn = Amur.Router.call(%{conn | path_info: ["router"]}, [])

    assert conn.status == 302
    assert Plug.Conn.get_resp_header(conn, "location") == ["https://provider.example/authorize"]
    assert Plug.Conn.get_session(conn, :amur_session_params) == %{state: "router-state"}
    assert conn.query_params == %{"return_to" => "/home"}
  end

  test "builds the redirect URI from the mount point" do
    previous_base_url = Application.get_env(:amur, :base_url)
    Application.put_env(:amur, :base_url, "https://app.test")
    Application.put_env(:amur, :providers, github: [client_id: "id", client_secret: "secret"])

    on_exit(fn ->
      if is_nil(previous_base_url),
        do: Application.delete_env(:amur, :base_url),
        else: Application.put_env(:amur, :base_url, previous_base_url)
    end)

    redirect_uri = fn script_name ->
      conn =
        Plug.Test.conn(:get, "/github")
        |> Plug.Test.init_test_session(%{})
        |> Map.merge(%{script_name: script_name, path_info: ["github"]})
        |> Amur.Router.call([])

      [location] = Plug.Conn.get_resp_header(conn, "location")
      URI.decode_query(URI.parse(location).query)["redirect_uri"]
    end

    assert redirect_uri.(["login"]) == "https://app.test/login/github/callback"
    assert redirect_uri.(["auth"]) == "https://app.test/auth/github/callback"
    assert redirect_uri.([]) == "https://app.test/auth/github/callback"
  end

  test "GET callback route passes query params and clears session" do
    conn =
      Plug.Test.conn(:get, "/auth/router/callback?code=abc")
      |> Plug.Test.init_test_session(%{amur_session_params: %{state: "router-state"}})

    conn = Amur.Router.call(%{conn | path_info: ["router", "callback"]}, [])

    assert_receive {:callback_params, %{"provider" => "router", "code" => "abc"}}
    assert Plug.Conn.get_session(conn, :amur_session_params) == nil
  end

  test "POST callback route parses form data and uses the provider from the path" do
    conn =
      Plug.Test.conn(
        :post,
        "/auth/router/callback?source=apple",
        "code=abc&state=router-state&provider=other"
      )
      |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
      |> Plug.Test.init_test_session(%{amur_session_params: %{state: "router-state"}})

    conn = Amur.Router.call(%{conn | path_info: ["router", "callback"]}, [])

    assert_receive {:callback_params,
                    %{
                      "provider" => "router",
                      "code" => "abc",
                      "state" => "router-state",
                      "source" => "apple"
                    }}

    assert conn.body_params["code"] == "abc"
    assert Plug.Conn.get_session(conn, :amur_session_params) == nil
  end

  test "POST callback preserves form data already parsed by the host pipeline" do
    conn =
      Plug.Test.conn(:post, "/auth/router/callback", "code=abc&state=router-state")
      |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
      |> Plug.Parsers.call(Plug.Parsers.init(parsers: [:urlencoded]))
      |> Plug.Test.init_test_session(%{amur_session_params: %{state: "router-state"}})

    conn = Amur.Router.call(%{conn | path_info: ["router", "callback"]}, [])

    assert_receive {:callback_params,
                    %{"provider" => "router", "code" => "abc", "state" => "router-state"}}

    assert Plug.Conn.get_session(conn, :amur_session_params) == nil
  end

  test "unsupported method and path pass through unchanged" do
    post =
      Plug.Test.conn(:post, "/auth/router")
      |> Plug.Test.init_test_session(%{})
      |> Amur.Router.call([])

    unknown =
      Plug.Test.conn(:get, "/auth/router/extra/path")
      |> Plug.Test.init_test_session(%{})
      |> Amur.Router.call([])

    assert post.status == nil
    assert unknown.status == nil
  end

  defmodule Strategy do
    def authorize_url(_config),
      do:
        {:ok,
         %{url: "https://provider.example/authorize", session_params: %{state: "router-state"}}}

    def callback(_config, %{"provider" => "router", "code" => "abc"} = params) do
      send(self(), {:callback_params, params})
      {:ok, %{user: %{"id" => "1"}, token: %{access_token: "token"}}}
    end
  end

  defmodule Provider do
    use Amur.Provider
    def strategy, do: Amur.RouterTest.Strategy
    def base_config, do: []
    def normalize_user(user), do: %{uid: user["id"]}
  end
end
