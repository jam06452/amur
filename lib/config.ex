defmodule Amur.Config do
  @moduledoc false

  # Resolves provider names into the modules and configuration used by Amur.
  #
  # Provider configuration is read from the `:amur` application environment:
  #
  #   * `:providers` maps provider names to credential keyword lists or custom
  #     provider modules.
  #   * `:base_url` supplies the base used to build a provider's callback URI.
  #
  # Built-in provider modules are registered in `@built_ins`. Custom modules
  # take precedence when the same provider name is configured explicitly. The
  # returned configuration combines the provider's defaults with application
  # credentials and includes the strategy and redirect URI required by
  # `Amur.Controller`.

  @built_ins %{
    apple: Amur.Providers.Apple,
    auth0: Amur.Providers.Auth0,
    azure_ad: Amur.Providers.AzureAD,
    basecamp: Amur.Providers.Basecamp,
    bitbucket: Amur.Providers.Bitbucket,
    digital_ocean: Amur.Providers.DigitalOcean,
    discord: Amur.Providers.Discord,
    facebook: Amur.Providers.Facebook,
    github: Amur.Providers.GitHub,
    gitlab: Amur.Providers.Gitlab,
    google: Amur.Providers.Google,
    hackclub: Amur.Providers.HackClub,
    line: Amur.Providers.LINE,
    linkedin: Amur.Providers.Linkedin,
    slack: Amur.Providers.Slack,
    spotify: Amur.Providers.Spotify,
    strava: Amur.Providers.Strava,
    stripe: Amur.Providers.Stripe,
    telegram: Amur.Providers.Telegram,
    twitch: Amur.Providers.Twitch,
    twitter: Amur.Providers.Twitter,
    vk: Amur.Providers.VK,
    zitadel: Amur.Providers.Zitadel
  }

  # Returns the atoms of all built-in providers, sorted alphabetically.
  def built_in_providers do
    @built_ins
    |> Map.keys()
    |> Enum.sort()
  end

  # Returns the provider names configured for the application, in the order
  # they were declared. Only names that resolve to a usable provider are
  # returned, so the sign-in page never links to a provider that would fail.
  def configured_providers do
    :amur
    |> Application.get_env(:providers, [])
    |> Keyword.keys()
    |> Enum.filter(&resolvable?/1)
  end

  # Reports whether a provider name is configured and maps to a usable module,
  # without building its configuration.
  #
  # `resolve/1` calls `module.base_config/0`, which is provider code and may be
  # expensive or raise. This predicate answers the same question as `resolve/1`
  # for a *configured* name - is there a module to dispatch to - using only the
  # shape of the configured value, so it is safe to call before a span opens to
  # label telemetry. A provider whose `base_config/0` raises is still resolvable:
  # the name is valid and the failure belongs to the provider, not the lookup.
  #
  # It shares `provider_module/1` with `resolve/1`, so the two can never disagree
  # about which names resolve. In particular a `providers: [foo: nil]` entry is
  # reported as unresolvable here and as `{:error, :unknown_provider}` there,
  # rather than being labelled as a provider and then crashing on
  # `nil.base_config/0`. Boolean values are rejected in the same way.
  #
  # Public only because `Amur.Controller` calls it; not part of the documented
  # API (the module is `@moduledoc false`).
  def resolvable?(provider) do
    match?({:ok, _module}, provider_module(provider))
  end

  # Resolves a provider name supplied by a router or application.
  #
  # Binary names are converted only to existing atoms, preventing arbitrary
  # request parameters from growing the VM atom table. Atom names are resolved
  # against configured custom modules and built-in providers. Unknown names
  # return `{:error, :unknown_provider}`.
  #
  # `mount` is the path `Amur.Router` is mounted at, used to build the default
  # `:redirect_uri`. It defaults to `/auth`, the documented mount point.
  def resolve(provider, mount \\ "/auth")

  def resolve(provider, mount) when is_binary(provider) do
    # Only the atom conversion is guarded: `String.to_existing_atom/1` raises
    # `ArgumentError` for a name that is not already an atom, which is the
    # unknown-provider case. Rescuing the whole pipeline would also swallow an
    # `ArgumentError` raised by the provider's own `base_config/0`, turning a
    # provider bug into a misleading `:unknown_provider` and hiding it from
    # telemetry. The atom clause below is the single source of truth for
    # resolution, so a provider behaves the same whether it is named by a
    # binary or an atom.
    case to_existing_atom(provider) do
      {:ok, atom} -> resolve(atom, mount)
      :error -> {:error, :unknown_provider}
    end
  end

  def resolve(provider, mount) when is_atom(provider) do
    case provider_module(provider) do
      {:ok, module} -> build_config(module, provider, mount)
      :error -> {:error, :unknown_provider}
    end
  end

  # A malformed request parameter (for example `?provider[]=x`, which Plug parses
  # as a list) is not a provider name, so it fails cleanly rather than raising a
  # `FunctionClauseError` from the guards above.
  def resolve(_provider, _mount), do: {:error, :unknown_provider}

  # The single source of truth for "which module serves this provider name".
  #
  # A configured value that is a module wins, so a custom provider overrides a
  # built-in of the same name. Any other configured value (credentials, or a
  # malformed one) falls back to the built-in of that name. `nil` and booleans
  # are atoms but not module values, so they are rejected explicitly. Both
  # callers share this function, so they cannot drift apart. Other module atoms
  # are kept without loading provider code before the telemetry span starts.
  defp provider_module(provider) when is_atom(provider) and not is_nil(provider) do
    case Keyword.fetch(Application.get_env(:amur, :providers, []), provider) do
      {:ok, module} when is_atom(module) and module not in [nil, true, false] ->
        {:ok, module}

      {:ok, _credentials} ->
        Map.fetch(@built_ins, provider)

      :error ->
        :error
    end
  end

  defp provider_module(_provider), do: :error

  defp to_existing_atom(provider) do
    {:ok, String.to_existing_atom(provider)}
  rescue
    ArgumentError -> :error
  end

  defp build_config(module, provider, mount) do
    configured_providers = Application.get_env(:amur, :providers, [])
    base_url = Application.get_env(:amur, :base_url, "")
    credentials = Keyword.get(configured_providers, provider, [])

    {scopes, credentials} =
      if is_list(credentials),
        do: Keyword.pop(credentials, :scopes),
        else: {nil, []}

    config =
      module.base_config()
      |> Keyword.merge(credentials)
      |> Keyword.put(:strategy, module.strategy())
      |> Keyword.put_new(:redirect_uri, "#{base_url}#{mount}/#{provider}/callback")
      |> merge_scopes(scopes)

    {:ok, {module, config}}
  end

  defp merge_scopes(config, nil), do: config

  defp merge_scopes(config, scopes) do
    Keyword.update(config, :authorization_params, [scope: scopes], fn params ->
      Keyword.put(params, :scope, scopes)
    end)
  end
end
