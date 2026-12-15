[package] = System.argv()

Mix.install([{:amur, path: Path.expand(package)}], lockfile: Path.expand("mix.lock"))

import ExUnit.Assertions

refute Code.ensure_loaded?(Igniter)
Application.put_env(:amur, :providers, github: [])

page = Amur.Page.render(%{Plug.Test.conn(:get, "/auth") | script_name: ["auth"]})
assert page.status == 200
assert page.resp_body =~ ~s(href="/auth/github")

for asset <- ["amur.css", "github.svg"] do
  path = Application.app_dir(:amur, "priv/static/#{asset}")
  assert File.read!(path) != ""
end
