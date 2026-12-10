# WorkOS Ruby Library

The WorkOS Ruby SDK provides convenient access to the WorkOS API from applications written in Ruby.

## Documentation

- [Ruby SDK documentation](https://docs.workos.com/sdk/ruby)
- [API reference](https://workos.com/docs/reference/client-libraries)

## Installation

Install the package with:

```sh
gem install workos
```

If you're using Bundler to manage your application's gems, add the WorkOS gem to your Gemfile:

```ruby
source "https://rubygems.org"

gem "workos"
```

## Configuration

Store your WorkOS API key (and, for AuthKit and SSO flows, your client ID) in environment variables such as `WORKOS_API_KEY` and `WORKOS_CLIENT_ID`, then pass them to the SDK explicitly. The SDK does not read these environment variables automatically — configure it in an initializer:

```ruby
# /config/initializers/workos.rb

require "workos"

WorkOS.configure do |config|
  config.api_key = ENV.fetch("WORKOS_API_KEY")
  config.client_id = ENV["WORKOS_CLIENT_ID"]
  config.timeout = 120
  config.logger = Logger.new($stdout)
  config.log_level = :info
end

client = WorkOS.client
```

### Proxy

By default the SDK uses the proxy from the `http_proxy` environment variable, which applies to every `Net::HTTP` client in the process. To route only WorkOS requests through a proxy, or only some clients, pass `proxy`:

```ruby
WorkOS.configure do |config|
  config.api_key = ENV.fetch("WORKOS_API_KEY")
  config.proxy = "http://user:pass@proxy.example.com:8080"
end

# Or per client
proxied = WorkOS::Client.new(api_key: "sk_...", proxy: "http://proxy.example.com:8080")
```

Only `http://` proxy URLs are supported, and any other value raises `ArgumentError` when it is set. Requests to the WorkOS API stay encrypted end to end through the proxy. When `proxy` is set it is always used, so `no_proxy` does not apply to it. When it is not set, the environment variables behave as before.

If the proxy refuses the connection, for example with a 407 for bad credentials, the SDK raises `WorkOS::APIConnectionError`. A response that may clear up, such as a 503, is retried first.

This `proxy` applies to the requests the client sends to the WorkOS API. [Workload identity](#workload-identity) credentials make the token exchange themselves and take a `proxy` of their own.

## Client patterns

### Singleton (recommended for most apps)

```ruby
WorkOS.configure do |config|
  config.api_key = ENV.fetch("WORKOS_API_KEY")
  config.client_id = ENV["WORKOS_CLIENT_ID"]
end

WorkOS.client.organizations.list_organizations
```

### Multi-tenant (one client per API key)

```ruby
tenant_a = WorkOS::Client.new(api_key: "sk_tenant_a", client_id: "client_a")
tenant_b = WorkOS::Client.new(api_key: "sk_tenant_b", client_id: "client_b")

tenant_a.organizations.list_organizations
tenant_b.organizations.list_organizations
```

### Public / PKCE (browser, mobile, CLI)

```ruby
public_client = WorkOS::PublicClient.create(client_id: "client_123")
url, verifier, state = public_client.user_management.get_authorization_url_with_pkce(
  provider: "authkit",
  redirect_uri: "https://example.com/callback"
)
```

### Fork safety (Puma / Unicorn)

The SDK caches persistent connections per fiber. After forking, call
`WorkOS.reset_client` (or `client.shutdown`) to close inherited sockets:

```ruby
# config/puma.rb
on_worker_boot { WorkOS.reset_client }
```

## Workload identity

Workload identity federation lets code running on GitHub Actions, Google Cloud or AWS call the WorkOS API without a stored API key. The SDK exchanges the platform's short-lived identity token for a WorkOS access token, caches it, and refreshes it before it expires.

Install the provider gem for your platform next to `workos`:

```ruby
gem "workos"
gem "workos-workload-identity-github-actions" # or workos-workload-identity-gcp, or workos-workload-identity-aws
```

Build credentials around a provider and pass them to the client in place of an API key:

```ruby
require "workos"
require "workos-workload-identity-github-actions"

credentials = WorkOS::WorkloadIdentity::Credentials.new(
  client_id: "client_...",           # required
  environment_id: "environment_...", # optional
  identity_token_provider: WorkOS::WorkloadIdentity::GitHubActions.github_actions
)

client = WorkOS::Client.new(credentials: credentials)
client.organizations.list_organizations

# Or, for the singleton client:
WorkOS.configure { |config| config.credentials = credentials }
```

`client_id` is required. The credentials read no environment variable: every setting is passed in code. `token_url` defaults to `https://signin.workos.com/oauth2/token`, which serves every environment. `scope`, `resource` (default `https://api.workos.com`), `environment_id` and `proxy` are optional. Passing both `api_key` and `credentials` raises `ArgumentError`, and credentials that fail never fall back to an API key.

The credentials make the audience of the identity token from the client ID: `urn:workos:client:<client_id>`. They pass it to the provider on each call, so you do not set it. `credentials.audience` returns it.

A `token_url` that you set must be an absolute `https` URL. The request to it carries the workload's identity token and the response carries the access token, so any other URL, including an `http` URL for `localhost` or a loopback address, raises `WorkOS::WorkloadIdentityError` with the code `invalid_configuration` when the credentials are built. A URL that carries a user name or a password raises the same error.

`proxy` sends the token exchange through an HTTP proxy. The credentials make the exchange themselves, so the `proxy` of the client does not apply to it. To send both through a proxy, pass `proxy` to the client and to the credentials:

```ruby
credentials = WorkOS::WorkloadIdentity::Credentials.new(
  client_id: "client_...",
  proxy: "http://user:pass@proxy.example.com:8080",
  identity_token_provider: WorkOS::WorkloadIdentity::GitHubActions.github_actions
)

client = WorkOS::Client.new(credentials: credentials, proxy: "http://user:pass@proxy.example.com:8080")
```

The rules are those of the client's [`proxy`](#proxy). Only `http://` proxy URLs are supported, and any other value raises `WorkOS::WorkloadIdentityError` with the code `invalid_configuration`. When `proxy` is set the exchange always uses it, so `no_proxy` does not apply to it. When it is not set, the exchange uses the proxy from the `http_proxy` environment variable, if there is one. The platform providers do not use this setting: they make their own requests.

`environment_id` is optional because WorkOS binds a workload identity application to exactly one environment and takes the environment from that binding, so the ID selects nothing. Setting it is a safety check: the SDK sends it as the `x-url-environment-id` header on every API request, and a value that names a different environment gets `403 environment_mismatch`. When it is not set, the header is not sent. It is set only in code: no environment variable fills it.

A client built with `credentials` has no API key, so the calls that send the key in the request body as the client secret still need a client built with `api_key`: `sso.get_profile_and_token` and the `user_management.authenticate_with_*` sign-in methods, other than `authenticate_with_code_pkce` and `authenticate_with_device_code`, which send no secret.

### Providers

Each platform provider is its own gem. A provider takes no audience. The credentials pass the audience of the client, `urn:workos:client:<client_id>`, to the provider on each call. WorkOS accepts no other audience for the client. The audience is not the `resource`, which stays `https://api.workos.com`.

```ruby
# GitHub Actions. The job needs `permissions: id-token: write`.
require "workos-workload-identity-github-actions"
WorkOS::WorkloadIdentity::GitHubActions.github_actions

# Google Cloud: Compute Engine, GKE, Cloud Run, Cloud Functions.
require "workos-workload-identity-gcp"
WorkOS::WorkloadIdentity::GCP.gcp_metadata

# AWS. The region is optional when the AWS SDK can resolve one (AWS_REGION).
require "workos-workload-identity-aws"
WorkOS::WorkloadIdentity::AWS.aws_sts("us-east-1")
```

### Custom providers

A provider is anything that responds to `call` and returns the identity token (a JWT) as a string. The SDK calls it once per exchange attempt, so it can return a fresh token each time.

If `call` takes an `audience:` keyword, the SDK passes the audience of the client, `urn:workos:client:<client_id>`. Request the token for that audience: WorkOS refuses a token that has a different one. A provider that takes no such keyword is called with no arguments.

```ruby
# A callable that takes the audience
identity_token_provider: ->(audience:) { MyPlatform.fetch_identity_token(audience: audience) }

# A callable that takes no arguments
identity_token_provider: -> { MyPlatform.fetch_identity_token }

# A file that another process writes, such as a sidecar or an earlier CI step that fetches a new token.
# It is read again on every exchange.
identity_token_provider: WorkOS::WorkloadIdentity.token_file("/run/workos/identity-token")

# An environment variable, read again on every exchange
identity_token_provider: WorkOS::WorkloadIdentity.token_env("MY_IDENTITY_TOKEN")
```

The server accepts an identity token for one exchange. The SDK exchanges again about every four minutes, and if the file or variable still holds the same token then, that exchange fails with `invalid_grant`. So use `token_file` and `token_env` for a source that something rewrites before each exchange, or for a job shorter than four minutes. The platform providers (GitHub Actions, GCP, AWS) fetch a new token every time.

### Errors

A failed exchange raises `WorkOS::WorkloadIdentityError`. Its `code` is the OAuth error code from the token endpoint (such as `invalid_grant`) or one of `exchange_failed`, `invalid_response`, `provider_failed` and `invalid_configuration`; `description` carries the server's detail; and `hint` says what to check.

```ruby
begin
  client.organizations.list_organizations
rescue WorkOS::WorkloadIdentityError => e
  warn "#{e.code}: #{e.hint}"
end
```

## Per-request options

Every method that makes an HTTP request accepts `request_options:` for per-call overrides (local URL-building helpers such as `get_authorization_url` and `get_logout_url` do not):

```ruby
organization = WorkOS.client.organizations.get_organization(
  id: "org_123",
  request_options: {
    timeout: 10,
    extra_headers: {"X-Request-Source" => "admin"}
  }
)
```

`Idempotency-Key` is only sent on `POST`, `PUT`, and `PATCH` requests, and never on `GET` or `DELETE`. Every `POST` carries one: the key you provide in `request_options[:idempotency_key]`, or one the SDK generates before the first attempt and reuses on every retry. `PUT` and `PATCH` requests carry one when you provide it, or when the SDK retries them after a transient failure.

> [!NOTE]
> The WorkOS API currently honors `Idempotency-Key` only on the [Create Audit Log Event](https://workos.com/docs/reference/audit-logs/event) endpoint (`audit_logs.create_event`) and on Pipes explicit adds (`pipes.create_data_integration_api_key`, `pipes.create_data_integration_client_credential`, and `pipes.create_user_connected_account` / `pipes.create_organization_connected_account` with `connection_intent: "add"`). Other endpoints accept the header but do not deduplicate requests, so a retried mutation elsewhere can still create a duplicate.

## Usage Examples

### List organizations

```ruby
organizations = WorkOS.client.organizations.list_organizations(limit: 10)

organizations.data.each do |organization|
  puts "#{organization.id}: #{organization.name}"
end
```

### Get an organization

```ruby
organization = WorkOS.client.organizations.get_organization(id: "org_123")
puts organization.name
```

### Create a user

```ruby
user = WorkOS.client.user_management.create_user(
  email: "marceline@example.com",
  first_name: "Marceline",
  last_name: "Abadeer"
)

puts user.id
```

### Sealed sessions (cookie_password requirements)

When you use `client.session_manager` to seal session cookies, the
`cookie_password` you supply must be **at least 32 bytes** of high-entropy
secret material (typically 32 random bytes encoded as base64 or a 64-char
hex string). The SDK derives the AES-256-GCM key from this password via
SHA-256, and a passphrase shorter than 32 bytes makes the resulting key
materially easier to brute-force offline.

Generate a suitable secret once and store it as an environment variable:

```sh
ruby -rsecurerandom -e 'puts SecureRandom.base64(32)'
```

Anything shorter than 32 bytes (including `nil` or `""`) raises
`ArgumentError` as soon as you load, seal, or unseal a session — sealing or
unsealing will not silently proceed with a weakened key.

### Sealed sessions in more than one cookie

A browser does not store a cookie that is larger than 4096 bytes. A sealed
session with a large access token (for example a token with many claims) can
be larger. `WorkOS::SessionCookie` has three functions that keep one sealed
session in more than one cookie. The functions need no client. They do not
read or write cookies: the application does that.

```ruby
# Write the session (Rails controller).
sealed = client.session_manager.seal_session_from_auth_response(
  access_token: response.access_token,
  refresh_token: response.refresh_token,
  cookie_password: ENV["COOKIE_PASSWORD"]
)
begin
  result = WorkOS::SessionCookie.split_session_cookie("wos-session", sealed, cookies, MAX_TOTAL_SIZE)
rescue ArgumentError
  # Write no session cookie. This is a new sign-in, so delete the cookies of
  # the earlier session.
  WorkOS::SessionCookie.session_cookie_names("wos-session", cookies).each do |cookie_name|
    cookies.delete(cookie_name, secure: true)
  end
  return head(:internal_server_error)
end
result.stale_names.each { |stale_name| cookies.delete(stale_name, secure: true) }
result.cookies.each do |cookie_name, cookie_value|
  cookies[cookie_name] = {value: cookie_value, httponly: true, secure: true, same_site: :lax}
end

# Read the session. `authenticate` unseals the result and verifies the
# signature and the expiration of the access token.
sealed = WorkOS::SessionCookie.join_session_cookie("wos-session", cookies)
session = client.session_manager.load(seal_data: sealed, cookie_password: ENV["COOKIE_PASSWORD"])
result = session.authenticate

# Delete the session (logout).
WorkOS::SessionCookie.session_cookie_names("wos-session", cookies).each do |cookie_name|
  cookies.delete(cookie_name, secure: true)
end
```

- `MAX_TOTAL_SIZE` is the largest size, in bytes, that all cookies of the
  session can have together. Calculate it from the header limits of the server
  and of each proxy. The functions do not make the session smaller.
- If the cookies are larger than `MAX_TOTAL_SIZE`, `split_session_cookie`
  raises `ArgumentError`. Then write no session cookie. After a new sign-in,
  also delete the session cookies. The earlier session can be the session of a
  different user.
- Delete each cookie of `stale_names` in the same response that writes
  `cookies`.
- First deploy a version that reads the session with `join_session_cookie` and
  writes one cookie. When that version writes or deletes the session cookie,
  it also deletes each other name that `session_cookie_names` gives. Then
  deploy the version that writes the session with `split_session_cookie`.

The documentation of `WorkOS::SessionCookie` in `lib/workos/session_cookie.rb`
has the full rules. It tells how to find `MAX_TOTAL_SIZE` and what to do after
an error. It gives the deploy sequence and the rollback hazard.

### Validating the access token issuer

By default the SDK verifies the signature and expiry of session access tokens
but does not check the `iss` claim. To also require a specific issuer (or one
of several), set `jwt_issuer` on the client — either a single string or an
array of accepted issuers:

```ruby
WorkOS.configure do |config|
  config.jwt_issuer = "https://api.workos.com/user_management/#{ENV["WORKOS_CLIENT_ID"]}"
end

# or per client
client = WorkOS::Client.new(
  api_key: ENV.fetch("WORKOS_API_KEY"),
  client_id: ENV["WORKOS_CLIENT_ID"],
  jwt_issuer: ["https://api.workos.com", "https://auth.example.com"]
)
```

Tokens whose `iss` is not in the configured set fail authentication with
reason `WorkOS::SessionManager::INVALID_JWT`.

### Verify a webhook

```ruby
payload = request.body.read
signature = request.env.fetch("HTTP_WORKOS_SIGNATURE")
secret = ENV.fetch("WORKOS_WEBHOOK_SECRET")

event = WorkOS.client.webhooks.construct_event(
  payload: payload,
  sig_header: signature,
  secret: secret
)

puts event.event
```

## Pagination

List endpoints return `WorkOS::Types::ListStruct`, which supports inspecting pagination metadata or iterating through every record automatically.

```ruby
users = WorkOS.client.user_management.list_users(limit: 100)

users.auto_paging_each do |user|
  puts user.email
end
```

You can also iterate page by page:

```ruby
users.each_page do |page|
  puts page.list_metadata
end
```

## Error Handling

The SDK raises typed errors for API failures (`WorkOS::APIError` and
subclasses) and transport failures (`WorkOS::APIConnectionError`). Both
inherit from `WorkOS::Error`.

```ruby
begin
  WorkOS.client.organizations.get_organization(id: "org_123")
rescue WorkOS::APIError => e
  warn "#{e.class}: #{e.message}"
  warn "status=#{e.http_status} request_id=#{e.request_id} code=#{e.code}"
rescue WorkOS::APIConnectionError => e
  warn "connection failure: #{e.message}"
end
```

## SDK Versioning

For our SDKs WorkOS follows a Semantic Versioning ([SemVer](https://semver.org/)) process where all releases will have a version X.Y.Z (like 1.0.0) pattern wherein Z would be a bug fix (e.g., 1.0.1), Y would be a minor release (1.1.0) and X would be a major release (2.0.0). We permit any breaking changes to only be released in major versions and strongly recommend reading changelogs before making any major version upgrades.

A migration guide shows how to update your code for a major version:

- [Version 11](docs/V11_MIGRATION_GUIDE.md)
- [Version 7](docs/V7_MIGRATION_GUIDE.md)

## Beta Releases

WorkOS has features in Beta that can be accessed via Beta releases. We would love for you to try these
and share feedback with us before these features reach general availability (GA). To install a Beta version,
please follow the [installation steps](#installation) above using the Beta release version.

> Note: there can be breaking changes between Beta versions. Therefore, we recommend pinning the package version to a
> specific version. This way you can install the same version each time without breaking changes unless you are
> intentionally looking for the latest Beta version.

We highly recommend keeping an eye on when the Beta feature you are interested in goes from Beta to stable so that you
can move to using the stable version.

## More Information

- [Ruby SDK documentation](https://docs.workos.com/sdk/ruby)
- [Single Sign-On Guide](https://workos.com/docs/sso/guide)
- [Directory Sync Guide](https://workos.com/docs/directory-sync/guide)
- [Admin Portal Guide](https://workos.com/docs/admin-portal/guide)
