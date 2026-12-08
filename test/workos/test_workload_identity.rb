# frozen_string_literal: true

# @oagen-ignore-file — hand-maintained: workload identity conformance cases
# WIF-01 to WIF-24 (docs: conformance-cases.md in the WIF plan), plus the
# Ruby-specific behavior around them.

require "test_helper"
require "logger"
require "open3"
require "pp"
require "socket"
require "stringio"
require "tempfile"
require "timeout"

class WorkloadIdentityTest < Minitest::Test
  API = "https://api.workos.com"
  TOKEN_URL = "https://auth.workos.test/oauth2/token"
  CLIENT_ID = "client_wif_test"
  ENVIRONMENT_ID = "environment_wif_test"
  WIF_ENV = %w[WORKOS_API_KEY].freeze
  EXCHANGE_THREAD = "workos-workload-identity-exchange"

  class FakeClock
    attr_accessor :now

    def initialize
      @now = 0.0
    end

    def call
      @now
    end
  end

  def setup
    @lock = Mutex.new
    @clock = FakeClock.new
    @sleeps = []
    @provider_calls = 0
    @issued = 0
    @token_requests = []
    @api_requests = []
    @clients = []
    @saved_env = WIF_ENV.to_h { |name| [name, ENV[name]] }
    WIF_ENV.each { |name| ENV.delete(name) }
  end

  def teardown
    super
    Thread.list.select { |thread| thread.name == EXCHANGE_THREAD }.each { |thread| thread.join(5) }
    @clients.each(&:shutdown)
    Thread.current[:workos_connections] = nil
    @saved_env.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
  end

  # -- Mocks ---------------------------------------------------------------

  # The mock token endpoint. With no block every POST succeeds with the next
  # access token. A block receives the 1-based POST count and the request and
  # returns a response hash, or raises to simulate a transport failure.
  def stub_token_endpoint(url: TOKEN_URL, expires_in: 300, &script)
    stub_request(:post, url).to_return do |request|
      count = @lock.synchronize do
        @token_requests << request
        @token_requests.size
      end
      script ? script.call(count, request) : issue_token(expires_in: expires_in)
    end
  end

  def issue_token(expires_in: 300, access_token: nil)
    number = @lock.synchronize { @issued += 1 }
    body = {access_token: access_token || "access-#{number}", token_type: "Bearer"}
    body[:expires_in] = expires_in unless expires_in.nil?
    {status: 200, headers: {"Content-Type" => "application/json"}, body: JSON.generate(body)}
  end

  def oauth_error(code, description = "rejected by the mock")
    {status: 400, headers: {"Content-Type" => "application/json"}, body: JSON.generate(error: code, error_description: description)}
  end

  # The mock WorkOS API. Same contract as stub_token_endpoint.
  def stub_api(method = :get, path = "/widgets", &script)
    stub_request(method, "#{API}#{path}").to_return do |request|
      count = @lock.synchronize do
        @api_requests << request
        @api_requests.size
      end
      script ? script.call(count, request) : {status: 200, body: "{}"}
    end
  end

  def unauthorized
    {status: 401, body: '{"message":"Unauthorized"}'}
  end

  def reset_mocks
    Thread.list.select { |thread| thread.name == EXCHANGE_THREAD }.each { |thread| thread.join(5) }
    WebMock.reset!
    @lock.synchronize do
      @token_requests = []
      @api_requests = []
      @issued = 0
      @provider_calls = 0
      @sleeps = []
    end
  end

  # -- Subjects ------------------------------------------------------------

  def counting_provider(*assertions)
    lambda do
      call = @lock.synchronize { @provider_calls += 1 }
      assertions[[call, assertions.size].min - 1]
    end
  end

  def credentials(**overrides)
    WorkOS::WorkloadIdentity::Credentials.new(
      client_id: CLIENT_ID,
      token_url: TOKEN_URL,
      environment_id: ENVIRONMENT_ID,
      identity_token_provider: counting_provider("assertion-1"),
      clock: @clock,
      sleeper: ->(seconds) { @lock.synchronize { @sleeps << seconds } },
      **overrides
    )
  end

  def client_for(creds = credentials, **options)
    track(WorkOS::Client.new(credentials: creds, **options))
  end

  def track(client)
    # Transport-retry backoff is not under test; keep the suite fast.
    client.singleton_class.define_method(:sleep) { |_duration| nil }
    @clients << client
    client
  end

  def get_widgets(client, **request_options)
    client.request(method: :get, path: "/widgets", request_options: request_options)
  end

  def form_of(request)
    URI.decode_www_form(request.body).to_h
  end

  def header(request, name)
    request.headers.find { |key, _value| key.casecmp?(name) }&.last
  end

  def bearers
    @api_requests.map { |request| header(request, "Authorization") }
  end

  def with_env(values)
    saved = values.to_h { |name, _value| [name, ENV[name]] }
    values.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
    yield
  ensure
    saved.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
  end

  def wait_until(seconds = 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until yield
      flunk "condition not reached within #{seconds}s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.005
    end
  end

  def with_exchange_deadline(seconds)
    namespace = WorkOS::WorkloadIdentity
    original = namespace::EXCHANGE_DEADLINE
    namespace.send(:remove_const, :EXCHANGE_DEADLINE)
    namespace.const_set(:EXCHANGE_DEADLINE, seconds)
    yield
  ensure
    namespace.send(:remove_const, :EXCHANGE_DEADLINE)
    namespace.const_set(:EXCHANGE_DEADLINE, original)
  end

  # Every string a user or a log aggregator could see for this error.
  def renderings(error)
    chain = []
    while error
      chain << error
      error = error.cause
    end
    chain.flat_map { |e| [e.message, e.to_s, e.inspect, e.full_message(highlight: false), e.detailed_message] }
  end

  # -- Conformance: exchange and cache ---------------------------------------

  def test_WIF_01_first_request_sends_one_exchange_post_with_the_right_shape
    stub_token_endpoint
    stub_api

    get_widgets(client_for)

    assert_equal 1, @token_requests.size
    post = @token_requests.first
    assert_equal "application/x-www-form-urlencoded", header(post, "Content-Type")
    assert_nil header(post, "Authorization")
    assert_equal(
      {
        "grant_type" => "urn:ietf:params:oauth:grant-type:jwt-bearer",
        "assertion" => "assertion-1",
        "client_id" => "client_wif_test",
        "resource" => "https://api.workos.com"
      },
      form_of(post)
    )
    refute_includes post.body, "client_secret"
    refute_includes post.body, "scope"

    get_widgets(client_for(credentials(scope: "orgs:write")))

    assert_equal 2, @token_requests.size
    scoped = @token_requests.last
    assert_equal "orgs:write", form_of(scoped)["scope"]
    refute form_of(scoped).key?("client_secret")
    assert_nil header(scoped, "Authorization")
  end

  # WIF-02 (a): with an environment ID.
  def test_WIF_02_api_request_carries_the_access_token_and_environment_header
    stub_token_endpoint
    stub_api

    get_widgets(client_for)

    request = @api_requests.first
    assert_equal "Bearer access-1", header(request, "Authorization")
    assert_equal "environment_wif_test", header(request, "x-url-environment-id")
  end

  # WIF-02 (b): without one. The server takes the environment from the
  # application's binding, so the header is optional and is left out. The
  # environment ID comes only from the caller's code: the variable set here
  # is not read.
  def test_WIF_02_api_request_without_an_environment_id_sends_no_environment_header
    stub_token_endpoint
    stub_api

    with_env("WORKOS_ENVIRONMENT_ID" => "environment_env") do
      creds = credentials(environment_id: nil)
      assert_nil creds.environment_id

      get_widgets(client_for(creds))
    end

    request = @api_requests.first
    assert_equal "Bearer access-1", header(request, "Authorization")
    refute(request.headers.keys.any? { |name| name.casecmp?("x-url-environment-id") }, "the environment header was sent")
  end

  def test_WIF_03_second_request_within_the_lifetime_reuses_the_cached_token
    stub_token_endpoint(expires_in: 300)
    stub_api
    client = client_for

    2.times { get_widgets(client) }

    assert_equal 1, @token_requests.size
    assert_equal ["Bearer access-1", "Bearer access-1"], bearers
  end

  def test_WIF_04_token_with_300s_lifetime_refreshes_when_less_than_60s_remain
    stub_token_endpoint(expires_in: 300)
    stub_api
    client = client_for

    get_widgets(client)
    @clock.now = 239
    get_widgets(client)
    assert_equal 1, @token_requests.size

    @clock.now = 241
    get_widgets(client)
    assert_equal 2, @token_requests.size
    assert_equal "Bearer access-2", bearers.last
  end

  def test_WIF_05_token_with_100s_lifetime_refreshes_at_20_percent_not_60s
    stub_token_endpoint(expires_in: 100)
    stub_api
    client = client_for

    get_widgets(client)
    @clock.now = 79
    get_widgets(client)
    assert_equal 1, @token_requests.size

    @clock.now = 81
    get_widgets(client)
    assert_equal 2, @token_requests.size
  end

  def test_WIF_06_response_without_expires_in_is_treated_as_300s
    stub_token_endpoint(expires_in: nil)
    stub_api
    client = client_for

    get_widgets(client)
    refute_includes @token_requests.first.body, "expires_in"
    @clock.now = 239
    get_widgets(client)
    assert_equal 1, @token_requests.size

    @clock.now = 241
    get_widgets(client)
    assert_equal 2, @token_requests.size
  end

  def test_WIF_07_two_credentials_instances_never_share_a_cached_token
    stub_token_endpoint
    stub_api

    get_widgets(client_for(credentials))
    get_widgets(client_for(credentials))

    assert_equal 2, @token_requests.size
    assert_equal ["Bearer access-1", "Bearer access-2"], bearers
  end

  def test_WIF_08_twenty_concurrent_first_requests_produce_exactly_one_exchange
    release = Queue.new
    stub_token_endpoint do
      release.pop
      issue_token
    end
    stub_api
    client = client_for

    callers = Array.new(20) { Thread.new { get_widgets(client) } }
    # The endpoint holds its response until every caller is parked on the
    # one shared exchange.
    wait_until { @token_requests.size == 1 && callers.all? { |thread| thread.status == "sleep" } }
    release << :respond
    callers.each { |thread| thread.join(10) }

    assert(callers.all? { |thread| thread.value.is_a?(Net::HTTPSuccess) })
    assert_equal 1, @token_requests.size
    assert_equal 1, @provider_calls
    assert_equal ["Bearer access-1"] * 20, bearers
  end

  # -- Conformance: 401 recovery -------------------------------------------

  def test_WIF_09_a_401_invalidates_that_generation_exchanges_again_and_retries_once
    stub_token_endpoint
    stub_api { |count| (count == 1) ? unauthorized : {status: 200, body: "{}"} }

    response = get_widgets(client_for)

    assert_kind_of Net::HTTPSuccess, response
    assert_equal 2, @token_requests.size
    assert_equal ["Bearer access-1", "Bearer access-2"], bearers
  end

  def test_WIF_10_a_second_401_after_recovery_is_returned_to_the_caller
    stub_token_endpoint
    stub_api { unauthorized }

    assert_raises(WorkOS::AuthenticationError) { get_widgets(client_for) }

    assert_equal 2, @token_requests.size
    assert_equal 2, @api_requests.size
  end

  def test_WIF_11_a_late_401_for_an_old_generation_does_not_discard_a_newer_token
    stub_token_endpoint
    stub_api
    creds = credentials

    first = creds.resolve
    assert_equal "Bearer access-1", first.headers["Authorization"]
    creds.invalidate(first.generation)
    second = creds.resolve
    assert_equal "Bearer access-2", second.headers["Authorization"]
    refute_equal first.generation, second.generation

    # The late 401: it names the old generation.
    creds.invalidate(first.generation)

    assert_equal second.generation, creds.resolve.generation
    get_widgets(client_for(creds))
    assert_equal 2, @token_requests.size
    assert_equal ["Bearer access-2"], bearers
  end

  def test_WIF_12_transport_retries_do_not_reset_the_single_401_recovery
    stub_token_endpoint
    stub_api do |count|
      case count
      when 1, 3 then unauthorized
      when 2 then {status: 503, headers: {"Retry-After" => "0"}, body: '{"message":"unavailable"}'}
      else {status: 200, body: "{}"}
      end
    end

    assert_raises(WorkOS::AuthenticationError) { get_widgets(client_for) }

    assert_equal 2, @token_requests.size
    assert_equal 3, @api_requests.size
    assert_equal ["Bearer access-1", "Bearer access-2", "Bearer access-2"], bearers
  end

  def test_WIF_13_the_401_retry_sends_the_same_body_and_idempotency_key
    stub_token_endpoint
    stub_api(:post) { |count| (count == 1) ? unauthorized : {status: 200, body: "{}"} }

    client_for.request(method: :post, path: "/widgets", body: {name: "widget", tags: ["a", "b"]})

    assert_equal 2, @api_requests.size
    first, second = @api_requests
    assert_equal first.body, second.body
    assert_equal '{"name":"widget","tags":["a","b"]}', second.body
    key = header(first, "Idempotency-Key")
    refute_nil key
    refute_empty key
    assert_equal key, header(second, "Idempotency-Key")
    assert_equal ["Bearer access-1", "Bearer access-2"], bearers
  end

  # -- Conformance: exchange retries and errors ------------------------------

  def test_WIF_14_exchange_retries_503_then_429_and_asks_the_provider_each_time
    stub_token_endpoint do |count|
      case count
      when 1 then {status: 503, body: "unavailable"}
      when 2 then {status: 429, headers: {"Retry-After" => "0"}, body: "slow down"}
      else issue_token
      end
    end
    stub_api

    get_widgets(client_for)

    assert_equal 3, @token_requests.size
    assert_equal 3, @provider_calls
    assert_equal ["Bearer access-1"], bearers
  end

  def test_WIF_14_exchange_retries_a_connection_failure
    stub_token_endpoint do |count|
      raise Errno::ECONNREFUSED if count == 1

      issue_token
    end
    stub_api

    get_widgets(client_for)

    assert_equal 2, @provider_calls
    assert_equal ["Bearer access-1"], bearers
  end

  def test_WIF_14_exchange_retries_a_failing_provider
    stub_token_endpoint
    stub_api
    provider = lambda do
      call = @lock.synchronize { @provider_calls += 1 }
      raise "metadata server not ready" if call == 1

      "assertion-#{call}"
    end

    get_widgets(client_for(credentials(identity_token_provider: provider)))

    assert_equal 2, @provider_calls
    assert_equal 1, @token_requests.size
    assert_equal "assertion-2", form_of(@token_requests.first)["assertion"]
    assert_equal ["Bearer access-1"], bearers
  end

  def test_WIF_14_exchange_honors_retry_after
    stub_token_endpoint do |count|
      (count == 1) ? {status: 429, headers: {"Retry-After" => "1"}, body: ""} : issue_token
    end
    stub_api

    get_widgets(client_for)

    assert_equal 2, @token_requests.size
    assert_equal 1, @sleeps.size
    assert_operator @sleeps.first, :>=, 1
  end

  def test_WIF_15_an_oauth_error_is_not_retried_and_surfaces_as_a_typed_error
    %w[invalid_grant invalid_target invalid_client unauthorized_client invalid_scope invalid_request].each do |code|
      reset_mocks
      stub_token_endpoint { oauth_error(code, "the server said #{code}") }
      stub_api

      error = assert_raises(WorkOS::WorkloadIdentityError) { get_widgets(client_for) }

      assert_equal code, error.code
      assert_equal "the server said #{code}", error.description
      refute_empty error.hint
      refute_equal WorkOS::WorkloadIdentityError::DEFAULT_HINT, error.hint
      assert_equal "#{code}: #{error.hint} the server said #{code}", error.message
      assert_equal 1, @token_requests.size, "#{code} was retried"
      assert_empty @api_requests
    end
  end

  def test_WIF_16_after_a_failed_exchange_the_next_request_exchanges_afresh
    stub_token_endpoint { |count| (count == 1) ? oauth_error("invalid_grant") : issue_token }
    stub_api
    client = client_for

    assert_raises(WorkOS::WorkloadIdentityError) { get_widgets(client) }
    response = get_widgets(client)

    assert_kind_of Net::HTTPSuccess, response
    assert_equal ["Bearer access-1"], bearers
    assert_equal 2, @token_requests.size
  end

  def test_WIF_17_neither_token_appears_in_any_error_or_log_line
    assertion = "SECRET-ASSERTION-VALUE"
    access_token = "SECRET-ACCESS-VALUE"
    log = StringIO.new
    logger = Logger.new(log)
    logger.level = Logger::DEBUG
    errors = []
    build = lambda do |**overrides|
      client_for(
        credentials(identity_token_provider: -> { assertion }, **overrides),
        logger: logger, log_level: :debug
      )
    end

    # An invalid_grant exchange, from a server that echoes the assertion.
    stub_token_endpoint { oauth_error("invalid_grant", "assertion #{assertion} matched no trust rule") }
    stub_api
    errors << assert_raises(WorkOS::WorkloadIdentityError) { get_widgets(build.call) }

    # A 500 from the token endpoint until retries run out.
    reset_mocks
    stub_token_endpoint { {status: 500, body: JSON.generate(error: "server_error", error_description: "boom #{assertion}")} }
    stub_api
    errors << assert_raises(WorkOS::WorkloadIdentityError) { get_widgets(build.call) }
    assert_equal 1 + WorkOS::BaseClient::DEFAULT_MAX_RETRIES, @token_requests.size

    # A provider that raises.
    reset_mocks
    stub_token_endpoint
    stub_api
    errors << assert_raises(WorkOS::WorkloadIdentityError) do
      get_widgets(build.call(identity_token_provider: -> { raise IOError, "no token source" }))
    end
    assert_equal "provider_failed", errors.last.code

    # A 400 whose description repeats the assertion.
    repeated = JSON.generate(error: "invalid_grant", error_description: "JWT #{assertion} failed validation")
    assert_equal '{"error":"invalid_grant","error_description":"JWT SECRET-ASSERTION-VALUE failed validation"}', repeated
    reset_mocks
    stub_token_endpoint { {status: 400, headers: {"Content-Type" => "application/json"}, body: repeated} }
    stub_api
    errors << assert_raises(WorkOS::WorkloadIdentityError) { get_widgets(build.call) }
    assert_equal "invalid_grant", errors.last.code
    assert_equal "JWT [redacted] failed validation", errors.last.description
    assert_equal "invalid_grant: #{errors.last.hint} JWT [redacted] failed validation", errors.last.message
    assert_equal 1, @token_requests.size

    # A 503 with the same body until retries run out. The last failure keeps
    # the server's text, with the assertion taken out the same way.
    reset_mocks
    stub_token_endpoint { {status: 503, headers: {"Content-Type" => "application/json"}, body: repeated} }
    stub_api
    errors << assert_raises(WorkOS::WorkloadIdentityError) { get_widgets(build.call) }
    assert_equal "invalid_grant", errors.last.code
    assert_equal "JWT [redacted] failed validation", errors.last.description
    assert_equal 1 + WorkOS::BaseClient::DEFAULT_MAX_RETRIES, @token_requests.size

    # A second 401 from the API, with a real access token in play.
    reset_mocks
    stub_token_endpoint { issue_token(access_token: access_token) }
    stub_api { unauthorized }
    creds = credentials(identity_token_provider: -> { assertion })
    errors << assert_raises(WorkOS::AuthenticationError) do
      get_widgets(client_for(creds, logger: logger, log_level: :debug))
    end
    assert_equal ["Bearer #{access_token}"] * 2, bearers

    assert_equal 6, errors.size
    snapshot = creds.resolve
    seen = errors.flat_map { |error| renderings(error) } +
      [log.string, creds.inspect, PP.pp(creds, +""), snapshot.inspect, snapshot.to_s, PP.pp(snapshot, +"")]
    refute_empty log.string
    seen.each do |text|
      refute_includes text, assertion
      refute_includes text, access_token
    end
  end

  def test_WIF_18_the_exchange_does_not_follow_redirects
    elsewhere = "https://elsewhere.workos.test/oauth2/token"
    stub_token_endpoint { {status: 307, headers: {"Location" => elsewhere}, body: ""} }
    stub_request(:any, elsewhere).to_return(status: 200, body: JSON.generate(access_token: "access-stolen", expires_in: 300))
    stub_api

    error = assert_raises(WorkOS::WorkloadIdentityError) { get_widgets(client_for) }

    assert_equal "exchange_failed", error.code
    assert_equal 1, @token_requests.size
    assert_not_requested :any, elsewhere
    assert_empty @api_requests
  end

  # -- Conformance: precedence ---------------------------------------------

  def test_WIF_19_an_api_key_together_with_credentials_is_a_configuration_error
    stub_token_endpoint
    stub_api

    error = assert_raises(ArgumentError) do
      WorkOS::Client.new(api_key: "sk_test_123", credentials: credentials)
    end

    assert_equal "api_key and credentials were both given; pass one or the other", error.message
    assert_empty @token_requests
    assert_empty @api_requests
    assert_not_requested :any, /.*/
  end

  def test_WIF_20_credentials_win_over_the_environment_key_and_never_fall_back_to_it
    with_env("WORKOS_API_KEY" => "sk_test_env") do
      # (a) Valid credentials.
      stub_token_endpoint
      stub_api
      get_widgets(client_for)
      assert_equal ["Bearer access-1"], bearers

      # (b) A token URL that is not https. The conformance case had no token
      # URL here. The token URL now has a default, so a missing URL is not an
      # error.
      error = assert_raises(WorkOS::WorkloadIdentityError) { credentials(token_url: "http://auth.workos.test/oauth2/token") }
      assert_equal "invalid_configuration", error.code
      assert_equal "token_url must be an absolute https URL", error.description

      # (c) Valid credentials whose exchange fails.
      reset_mocks
      stub_token_endpoint { oauth_error("invalid_client") }
      stub_api
      failed = assert_raises(WorkOS::WorkloadIdentityError) { get_widgets(client_for) }
      assert_equal "invalid_client", failed.code
      assert_empty @api_requests

      assert_not_requested :any, /.*/, headers: {"Authorization" => "Bearer sk_test_env"}
      (@token_requests + @api_requests).each { |request| refute_includes request.headers.values.join(" "), "sk_test_env" }
    end
  end

  def test_WIF_24_static_api_key_clients_are_unchanged
    stub_token_endpoint
    stub_api { |count| (count == 1) ? {status: 200, body: "{}"} : unauthorized }
    client = track(WorkOS::Client.new(api_key: "sk_test_123"))

    get_widgets(client)

    request = @api_requests.first
    assert_equal "Bearer sk_test_123", header(request, "Authorization")
    assert_nil header(request, "x-url-environment-id")
    # The whole header set an API-key request has always sent.
    assert_equal(
      {
        "Accept" => "*/*",
        "Accept-Encoding" => "gzip;q=1.0,deflate;q=0.6,identity;q=0.3",
        "Authorization" => "Bearer sk_test_123",
        "User-Agent" => WorkOS::BaseClient::USER_AGENT
      },
      request.headers.to_h
    )

    assert_raises(WorkOS::AuthenticationError) { get_widgets(client) }

    assert_equal 2, @api_requests.size, "the 401 was retried"
    assert_empty @token_requests
    refute client.credentials.resolve.recoverable
    assert_equal "sk_test_123", client.api_key
  end

  # -- Conformance: custom providers -----------------------------------------

  def test_WIF_21_token_file_is_read_again_on_every_exchange
    stub_token_endpoint(expires_in: 300)
    stub_api
    Tempfile.create("workos-wif-token") do |file|
      file.write("assertion-1\n")
      file.flush
      client = client_for(credentials(identity_token_provider: WorkOS::WorkloadIdentity.token_file(file.path)))

      get_widgets(client)
      File.write(file.path, "  assertion-2\n\n")
      @clock.now = 300
      get_widgets(client)
    end

    assert_equal %w[assertion-1 assertion-2], @token_requests.map { |request| form_of(request)["assertion"] }
    assert_equal ["Bearer access-1", "Bearer access-2"], bearers
  end

  def test_WIF_22_token_env_and_callback_supply_the_assertion
    stub_token_endpoint
    stub_api

    with_env("MY_JWT" => "assertion-env") do
      get_widgets(client_for(credentials(identity_token_provider: WorkOS::WorkloadIdentity.token_env("MY_JWT"))))
    end
    get_widgets(client_for(credentials(identity_token_provider: -> { "assertion-cb" })))

    assert_equal %w[assertion-env assertion-cb], @token_requests.map { |request| form_of(request)["assertion"] }
  end

  def test_WIF_22_no_setting_defaults_from_the_environment
    ignored_token_url = "https://ignored.example.test/oauth2/token"
    environment = {
      "WORKOS_CLIENT_ID" => "client_env",
      "WORKOS_WIF_TOKEN_URL" => ignored_token_url,
      "WORKOS_WIF_SCOPE" => "scope_env"
    }
    stub_token_endpoint
    stub_api

    with_env(environment) do
      # (c) A provider, the token URL and the client ID. None of the three
      # variables set above is read.
      explicit = WorkOS::WorkloadIdentity::Credentials.new(
        identity_token_provider: -> { "assertion-1" },
        token_url: TOKEN_URL,
        client_id: "client_explicit"
      )
      get_widgets(client_for(explicit))

      assert_equal 1, @token_requests.size, "the POST did not go to the mock"
      form = form_of(@token_requests.last)
      assert_equal "client_explicit", form["client_id"]
      refute form.key?("scope")
      assert_equal "https://api.workos.com", form["resource"]
      assert_not_requested :any, ignored_token_url

      # (d) Same environment, no client ID.
      error = assert_raises(WorkOS::WorkloadIdentityError) do
        WorkOS::WorkloadIdentity::Credentials.new(
          identity_token_provider: -> { "assertion-1" },
          token_url: TOKEN_URL
        )
      end
      assert_equal "invalid_configuration", error.code
      assert_equal "client_id is required", error.description

      # (e) Same environment, no token URL. The credentials use the built-in
      # default. They do not read the variable. The conformance case had an
      # error here before the token URL got a default.
      defaulted = WorkOS::WorkloadIdentity::Credentials.new(
        identity_token_provider: -> { "assertion-1" },
        client_id: "client_explicit"
      )
      assert_equal "https://signin.workos.com/oauth2/token", defaulted.token_url
    end
  end

  # -- Conformance: a caller that gives up -----------------------------------

  # Ruby has no cancellation primitive. The case here: caller A's request
  # times out during a slow exchange; caller B then succeeds, and nothing A
  # left behind reaches B.
  def test_WIF_23_a_caller_that_times_out_does_not_cancel_or_poison_the_shared_exchange
    release = Queue.new
    stub_token_endpoint do
      release.pop
      issue_token
    end
    stub_api
    client = client_for

    error = assert_raises(WorkOS::APIConnectionError) { get_widgets(client, timeout: 0.05) }
    assert_match(/Timed out/, error.message)
    assert_empty @api_requests

    # The endpoint is fast from here on. The exchange A gave up on is still
    # the one in flight; B gets its token.
    release << :respond
    response = get_widgets(client)

    assert_kind_of Net::HTTPSuccess, response
    assert_equal ["Bearer access-1"], bearers
    assert_equal 1, @token_requests.size
    assert_equal 1, @provider_calls
  end

  def test_WIF_23_a_caller_interrupted_mid_wait_does_not_cancel_or_poison_the_shared_exchange
    release = Queue.new
    stub_token_endpoint do
      release.pop
      issue_token
    end
    stub_api
    client = client_for

    # An application-level timeout unwinds A from outside while it waits.
    assert_raises(Timeout::Error) { Timeout.timeout(0.05) { get_widgets(client) } }
    assert_empty @api_requests

    release << :respond
    2.times { assert_kind_of Net::HTTPSuccess, get_widgets(client) }

    assert_equal ["Bearer access-1", "Bearer access-1"], bearers
    assert_equal 1, @token_requests.size
  end

  # -- Ruby-specific behavior ------------------------------------------------

  def test_per_request_api_key_keeps_precedence_and_is_not_recoverable
    stub_token_endpoint
    stub_api { unauthorized }

    assert_raises(WorkOS::AuthenticationError) { get_widgets(client_for, api_key: "sk_override") }

    assert_equal ["Bearer sk_override"], bearers
    assert_nil header(@api_requests.first, "x-url-environment-id")
    assert_empty @token_requests
  end

  def test_caller_supplied_authorization_header_keeps_precedence
    stub_token_endpoint
    stub_api
    extra = {extra_headers: {"authorization" => "Bearer user_token"}}

    get_widgets(client_for, **extra)
    get_widgets(track(WorkOS::Client.new(api_key: "sk_test_123")), **extra)

    assert_equal ["Bearer user_token", "Bearer user_token"], bearers
    assert_empty @token_requests
  end

  def test_an_api_key_request_edited_between_build_and_execute_is_sent_as_edited
    stub_api
    client = track(WorkOS::Client.new(api_key: "sk_test_123"))
    request = client.get_request(path: "/widgets", auth: true)
    request["Authorization"] = "Bearer edited_by_caller"

    client.execute_request(request: request)

    assert_equal ["Bearer edited_by_caller"], bearers
  end

  def test_unauthenticated_requests_do_not_exchange
    stub_token_endpoint
    stub_api
    client = client_for

    client.execute_request(request: client.get_request(path: "/widgets", auth: false))

    assert_nil header(@api_requests.first, "Authorization")
    assert_nil header(@api_requests.first, "x-url-environment-id")
    assert_empty @token_requests
  end

  def test_building_a_request_does_not_exchange
    stub_token_endpoint
    client = client_for

    request = client.get_request(path: "/widgets", auth: true)

    assert_nil request["Authorization"]
    assert_empty @token_requests
    assert_equal "Bearer sk_test_123", WorkOS::Client.new(api_key: "sk_test_123").get_request(path: "/widgets", auth: true)["Authorization"]
  end

  def test_a_401_on_a_streamed_body_is_returned_without_recovery
    stub_token_endpoint
    stub_api(:post) { unauthorized }
    client = client_for
    request = client.post_request(path: "/widgets", auth: true, body: nil)
    request.body = nil
    request.body_stream = StringIO.new("{}")
    request["Content-Length"] = "2"

    assert_raises(WorkOS::AuthenticationError) { client.execute_request(request: request) }

    assert_equal 1, @api_requests.size
    assert_equal 1, @token_requests.size
  end

  def test_credentials_that_do_not_quack_are_rejected
    assert_raises(ArgumentError) { WorkOS::Client.new(credentials: Object.new) }
  end

  def test_configuration_passes_credentials_to_the_global_client
    stub_token_endpoint
    stub_api
    saved_key = WorkOS.configuration.api_key
    WorkOS.reset_client
    WorkOS.configure do |config|
      config.api_key = nil
      config.credentials = credentials
    end

    get_widgets(track(WorkOS.client))

    assert_equal ["Bearer access-1"], bearers
  ensure
    WorkOS.reset_client
    WorkOS.configuration.credentials = nil
    WorkOS.configuration.api_key = saved_key
  end

  def test_missing_settings_are_configuration_errors_naming_the_field
    {
      client_id: "client_id is required",
      identity_token_provider: "identity_token_provider is required and must respond to call"
    }.each do |field, description|
      error = assert_raises(WorkOS::WorkloadIdentityError) { credentials(field => nil) }

      assert_equal "invalid_configuration", error.code
      assert_equal description, error.description
      assert_equal "invalid_configuration: Workload identity credentials are missing a required setting. #{description}", error.message
    end

    error = assert_raises(WorkOS::WorkloadIdentityError) { credentials(token_url: "not a url") }
    assert_equal "token_url must be an absolute https URL", error.description
  end

  # -- The token URL has a default --------------------------------------------
  #
  # One WorkOS token endpoint serves every environment, so a caller does not
  # have to set the URL.

  DEFAULT_TOKEN_URL = "https://signin.workos.com/oauth2/token"

  def test_the_token_url_defaults_to_the_workos_token_endpoint
    assert_equal DEFAULT_TOKEN_URL, WorkOS::WorkloadIdentity::DEFAULT_TOKEN_URL

    [{}, {token_url: nil}, {token_url: ""}].each do |setting|
      defaulted = WorkOS::WorkloadIdentity::Credentials.new(
        client_id: CLIENT_ID,
        identity_token_provider: -> { "assertion-1" },
        **setting
      )

      assert_equal DEFAULT_TOKEN_URL, defaulted.token_url, setting.inspect
      assert_includes defaulted.inspect, DEFAULT_TOKEN_URL
    end
  end

  # Only nil and an empty string count as not set. A value of only whitespace
  # is a value that the caller set, such as a template that gave no URL. The
  # default does not hide it.
  def test_a_token_url_of_only_whitespace_is_a_configuration_error
    stub_token_endpoint(url: DEFAULT_TOKEN_URL)

    [" ", "  ", "\t", " \n"].each { |blank| assert_token_url_rejected(blank) }

    assert_not_requested :any, DEFAULT_TOKEN_URL
  end

  def test_the_exchange_goes_to_the_default_token_url_when_none_is_set
    stub_token_endpoint(url: DEFAULT_TOKEN_URL)
    stub_api

    get_widgets(client_for(credentials(token_url: nil)))

    assert_equal 1, @token_requests.size, "the POST did not go to the default token URL"
    assert_equal ["Bearer access-1"], bearers
  end

  def test_a_token_url_that_is_set_replaces_the_default
    stub_token_endpoint
    stub_api

    get_widgets(client_for)

    assert_equal 1, @token_requests.size, "the POST did not go to the token URL that was set"
    assert_not_requested :any, DEFAULT_TOKEN_URL
  end

  # -- The audience comes from the client ID ----------------------------------
  #
  # The token endpoint accepts an identity token only for the audience of the
  # client, `urn:workos:client:<client_id>`. The credentials know the client
  # ID, so they give that audience to each provider that takes one.

  AUDIENCE = "urn:workos:client:client_wif_test"

  # A stand-in for a platform provider: an object whose `call` takes the
  # audience as a keyword.
  class AudienceProvider
    def initialize(seen)
      @seen = seen
    end

    def call(audience:)
      @seen << audience
      "assertion-1"
    end
  end

  class PlainProvider
    def call
      "assertion-1"
    end
  end

  # An object that answers `call` but gives no Method object for it:
  # `method(:call)` asks with `include_private` set, and raises NameError.
  class UndescribedProvider
    def respond_to_missing?(name, include_private = false)
      (name == :call && !include_private) || super
    end

    def method_missing(name, *arguments)
      (name == :call && arguments.empty?) ? "assertion-1" : super
    end
  end

  def recording_provider(audience:)
    @seen_audiences << audience
    "assertion-1"
  end

  def plain_provider
    "assertion-1"
  end

  def test_the_audience_is_the_client_id_after_the_workos_prefix
    assert_equal "urn:workos:client:", WorkOS::WorkloadIdentity::AUDIENCE_PREFIX
    assert_equal AUDIENCE, credentials.audience
    assert_equal "urn:workos:client:client_abc", credentials(client_id: " client_abc ").audience
    assert_predicate credentials.audience, :frozen?
  end

  def test_a_provider_that_takes_an_audience_gets_the_audience_of_the_client
    stub_token_endpoint
    stub_api
    seen = @seen_audiences = []
    providers = {
      "an object" => AudienceProvider.new(seen),
      "a lambda" => ->(audience:) { (seen << audience) && "assertion-1" },
      "a lambda with a default" => ->(audience: nil) { (seen << audience) && "assertion-1" },
      "a lambda that takes any keyword" => ->(**options) { (seen << options[:audience]) && "assertion-1" },
      "a proc" => proc { |audience:| (seen << audience) && "assertion-1" },
      "a Method object" => method(:recording_provider)
    }

    providers.each do |name, provider|
      seen.clear

      get_widgets(client_for(credentials(identity_token_provider: provider)))

      assert_equal [AUDIENCE], seen, name
    end
    assert_equal providers.size, @token_requests.size
  end

  def test_a_provider_that_takes_no_audience_is_called_with_no_arguments
    stub_token_endpoint
    stub_api
    providers = {
      "a lambda" => -> { "assertion-1" },
      "a proc" => proc { "assertion-1" },
      "an object" => PlainProvider.new,
      "a Method object" => method(:plain_provider),
      "a lambda with another keyword" => ->(region: "us-east-1") { "assertion-#{region.empty? ? 0 : 1}" },
      "a lambda that takes any positional argument" => ->(*arguments) { "assertion-#{arguments.size + 1}" },
      "an object with no call method to describe" => UndescribedProvider.new,
      "token_env" => WorkOS::WorkloadIdentity.token_env("WORKOS_TEST_IDENTITY_TOKEN")
    }

    with_env("WORKOS_TEST_IDENTITY_TOKEN" => "assertion-1") do
      providers.each do |name, provider|
        count = @token_requests.size

        get_widgets(client_for(credentials(identity_token_provider: provider)))

        assert_equal count + 1, @token_requests.size, name
        assert_equal "assertion-1", form_of(@token_requests.last)["assertion"], name
      end
    end
  end

  def test_the_audience_is_passed_again_on_every_attempt
    stub_token_endpoint { |count| (count < 3) ? {status: 503, body: "{}"} : issue_token }
    stub_api
    seen = []
    provider = ->(audience:) { (seen << audience) && "assertion-#{seen.size}" }

    get_widgets(client_for(credentials(identity_token_provider: provider)))

    assert_equal [AUDIENCE] * 3, seen
    assert_equal %w[assertion-1 assertion-2 assertion-3], @token_requests.map { |request| form_of(request)["assertion"] }
  end

  def test_the_audience_never_goes_to_the_token_endpoint_as_a_form_field
    stub_token_endpoint
    stub_api

    get_widgets(client_for(credentials(identity_token_provider: ->(audience:) { "assertion-for-#{audience.size}" })))

    form = form_of(@token_requests.last)
    refute form.key?("audience")
    assert_equal "https://api.workos.com", form["resource"]
    assert_equal CLIENT_ID, form["client_id"]
  end

  # -- The token URL is https only -----------------------------------------
  #
  # The POST carries the workload's identity token and the response carries
  # the access token, so nothing but https is accepted, on any host.

  def assert_token_url_rejected(token_url, description = "token_url must be an absolute https URL")
    error = assert_raises(WorkOS::WorkloadIdentityError, "#{token_url.inspect} was accepted") do
      credentials(token_url: token_url)
    end

    assert_equal "invalid_configuration", error.code, token_url
    assert_equal description, error.description, token_url
    assert_equal "invalid_configuration: Workload identity credentials are missing a required setting. #{description}", error.message, token_url
  end

  # Net::HTTP never sends the user name or the password of a URL, so they do
  # nothing for the exchange, and #inspect prints the token URL as it was
  # given. The error does not repeat the URL.
  def test_a_token_url_with_a_user_name_or_a_password_is_a_configuration_error
    description = "token_url must not contain a user name or password"

    assert_token_url_rejected("https://user:s3cret@auth.example.com/oauth2/token", description)
    assert_token_url_rejected("https://user@auth.example.com/oauth2/token", description)
    assert_token_url_rejected("https://:s3cret@auth.example.com/oauth2/token", description)
    assert_token_url_rejected("HTTPS://user:s3cret@AUTH.EXAMPLE.COM/oauth2/token", description)
  end

  def test_an_at_sign_outside_the_authority_of_a_token_url_is_accepted
    [
      "https://auth.example.com/oauth2/token?hint=a@b",
      "https://auth.example.com/tenants/a@b/oauth2/token"
    ].each do |token_url|
      assert_equal token_url, credentials(token_url: token_url).token_url
    end
  end

  def test_an_http_token_url_is_a_configuration_error
    assert_token_url_rejected("http://example.com/oauth2/token")
    assert_token_url_rejected("HTTP://example.com/oauth2/token")
  end

  def test_an_http_token_url_is_refused_for_localhost_too
    assert_token_url_rejected("http://localhost:8080/oauth2/token")
  end

  def test_an_http_token_url_is_refused_for_loopback_addresses_too
    assert_token_url_rejected("http://127.0.0.1/oauth2/token")
    assert_token_url_rejected("http://127.0.0.1:8080/oauth2/token")
    assert_token_url_rejected("http://[::1]/oauth2/token")
  end

  def test_a_token_url_with_no_host_is_a_configuration_error
    assert_token_url_rejected("https:///oauth2/token")
    assert_token_url_rejected("https://:443/oauth2/token")
    assert_token_url_rejected("https:/oauth2/token")
    assert_token_url_rejected("https:example.com/oauth2/token")
  end

  def test_a_token_url_with_no_scheme_or_another_scheme_is_a_configuration_error
    assert_token_url_rejected("example.com/oauth2/token")
    assert_token_url_rejected("//example.com/oauth2/token")
    assert_token_url_rejected("/oauth2/token")
    assert_token_url_rejected("ftp://example.com/oauth2/token")
    assert_token_url_rejected("wss://example.com/oauth2/token")
  end

  def test_an_https_token_url_in_upper_case_is_accepted
    stub_token_endpoint
    stub_api
    creds = credentials(token_url: "HTTPS://AUTH.WORKOS.TEST/oauth2/token")

    get_widgets(client_for(creds))

    assert_equal "HTTPS://AUTH.WORKOS.TEST/oauth2/token", creds.token_url
    assert_equal 1, @token_requests.size
    assert_equal "https", @token_requests.first.uri.scheme
    assert_equal ["Bearer access-1"], bearers
  end

  # -- The proxy of the exchange -------------------------------------------
  #
  # The credentials make the exchange themselves, so they take a proxy of
  # their own. These tests switch WebMock off and send the exchange to a host
  # that does not exist, through a local proxy. An exchange that skipped the
  # proxy fails with no CONNECT, and never leaves the machine.

  UNREACHABLE_TOKEN_URL = "https://workos.invalid/oauth2/token"

  # Runs a local stand-in for an HTTP proxy that answers every CONNECT with
  # +status+ and tunnels nothing. Yields the proxy's URL, which carries a
  # password, and the head of each request the proxy received.
  def with_rejecting_proxy(status)
    WebMock.disable!
    server = TCPServer.new("127.0.0.1", 0)
    heads = []
    server_thread = Thread.new do
      loop do
        socket = server.accept
        head = +""
        while (line = socket.gets) && line != "\r\n"
          head << line
        end
        @lock.synchronize { heads << head }
        socket.write("HTTP/1.1 #{status}\r\nContent-Length: 0\r\n\r\n")
        socket.close
      end
    end

    yield "http://user:s3cret@127.0.0.1:#{server.addr[1]}", heads
  ensure
    server_thread&.kill
    server&.close
    WebMock.enable!
  end

  def test_the_exchange_goes_through_the_proxy_of_the_credentials
    with_rejecting_proxy("407 Proxy Authentication Required") do |proxy_url, heads|
      # An explicit proxy is always used: the environment does not replace it
      # and `no_proxy` does not turn it off.
      with_env("http_proxy" => "http://127.0.0.1:1", "no_proxy" => "workos.invalid", "NO_PROXY" => nil) do
        creds = credentials(token_url: UNREACHABLE_TOKEN_URL, proxy: proxy_url)

        error = assert_raises(WorkOS::WorkloadIdentityError) { creds.resolve }

        assert_equal "exchange_failed", error.code
        assert_equal 'Net::HTTPClientException: 407 "Proxy Authentication Required"', error.description
        assert_kind_of Net::HTTPClientException, error.cause
        assert_equal 1 + WorkOS::BaseClient::DEFAULT_MAX_RETRIES, heads.size
        heads.each do |head|
          assert head.start_with?("CONNECT workos.invalid:443 HTTP/1.1\r\n"), head
          assert_includes head, "Proxy-Authorization: Basic #{["user:s3cret"].pack("m0")}\r\n"
        end
        (renderings(error) + [creds.inspect, PP.pp(creds, +"")]).each { |text| refute_includes text, "s3cret" }
      end
    end
  end

  # With no proxy of their own the credentials leave the lookup to Net::HTTP,
  # which reads the `http_proxy` environment variable.
  def test_the_exchange_keeps_the_environment_proxy_when_the_credentials_have_none
    with_rejecting_proxy("403 Forbidden") do |proxy_url, heads|
      with_env("http_proxy" => proxy_url, "no_proxy" => nil, "NO_PROXY" => nil) do
        error = assert_raises(WorkOS::WorkloadIdentityError) { credentials(token_url: UNREACHABLE_TOKEN_URL).resolve }

        assert_equal "exchange_failed", error.code
        assert_equal 'Net::HTTPClientException: 403 "Forbidden"', error.description
        assert_equal 1 + WorkOS::BaseClient::DEFAULT_MAX_RETRIES, heads.size
        heads.each { |head| assert head.start_with?("CONNECT workos.invalid:443 HTTP/1.1\r\n"), head }
      end
    end
  end

  # The same rule as the client's `proxy` option. The error does not repeat
  # the proxy URL, because it can hold a password.
  def test_a_proxy_that_is_not_an_http_url_is_a_configuration_error
    [
      "https://user:s3cret@proxy.example.com:8080",
      "socks5://user:s3cret@proxy.example.com",
      "proxy.example.com:8080",
      "http://",
      ""
    ].each do |proxy|
      error = assert_raises(WorkOS::WorkloadIdentityError, "#{proxy.inspect} was accepted") { credentials(proxy: proxy) }

      assert_equal "invalid_configuration", error.code, proxy
      assert_equal "proxy must be an http:// URL", error.description, proxy
      renderings(error).each { |text| refute_includes text, "s3cret" }
    end

    credentials(proxy: "http://user:s3cret@proxy.example.com:8080")
    credentials(proxy: URI("http://proxy.example.com"))
  end

  def test_an_empty_environment_id_counts_as_not_set
    stub_token_endpoint
    stub_api
    creds = credentials(environment_id: "")

    get_widgets(client_for(creds))

    assert_nil creds.environment_id
    assert_equal ["Bearer access-1"], bearers
    refute(@api_requests.first.headers.keys.any? { |name| name.casecmp?("x-url-environment-id") }, "the environment header was sent")
  end

  def test_an_empty_scope_counts_as_not_set
    stub_token_endpoint
    stub_api
    creds = credentials(scope: "")

    get_widgets(client_for(creds))

    assert_nil creds.scope
    refute form_of(@token_requests.first).key?("scope")
  end

  def test_unusable_expires_in_falls_back_to_300s
    ["300", 0, -5, nil, true].each do |expires_in|
      reset_mocks
      @clock.now = 0
      stub_token_endpoint do
        {status: 200, body: JSON.generate(access_token: "access-x", expires_in: expires_in)}
      end
      creds = credentials

      creds.resolve
      @clock.now = 239
      creds.resolve
      assert_equal 1, @token_requests.size, "expires_in #{expires_in.inspect} at t=239"

      @clock.now = 241
      creds.resolve
      assert_equal 2, @token_requests.size, "expires_in #{expires_in.inspect} at t=241"
    end
  end

  def test_unreadable_token_responses_are_invalid_response_and_not_retried
    [
      {status: 200, body: "<html>not json</html>"},
      {status: 200, body: "[]"},
      {status: 200, body: JSON.generate(token_type: "Bearer", expires_in: 300)},
      {status: 200, body: JSON.generate(access_token: "", expires_in: 300)},
      {status: 404, body: "not found"}
    ].each do |response|
      reset_mocks
      stub_token_endpoint { response }

      error = assert_raises(WorkOS::WorkloadIdentityError) { credentials.resolve }

      assert_equal "invalid_response", error.code, response.inspect
      assert_equal 1, @token_requests.size
    end
  end

  # The exchange waits the way an API request does: BaseClient.retry_delay
  # serves both, so a Retry-After given as an HTTP-date is honored here too.
  def test_the_exchange_honors_a_retry_after_given_as_an_http_date
    stub_token_endpoint do |count|
      (count == 1) ? {status: 503, headers: {"Retry-After" => (Time.now + 20).httpdate}, body: ""} : issue_token
    end

    credentials.resolve

    assert_equal 2, @token_requests.size
    assert_equal 1, @sleeps.size
    assert_in_delta 20, @sleeps.first, 2
  end

  def test_exhausted_retries_report_the_oauth_code_when_the_body_has_one
    stub_token_endpoint { {status: 503, body: JSON.generate(error: "server_error", error_description: "try later")} }

    error = assert_raises(WorkOS::WorkloadIdentityError) { credentials.resolve }

    assert_equal "server_error", error.code
    assert_equal "try later", error.description
    assert_equal WorkOS::WorkloadIdentityError::DEFAULT_HINT, error.hint
    assert_equal 1 + WorkOS::BaseClient::DEFAULT_MAX_RETRIES, @token_requests.size
    assert_equal WorkOS::BaseClient::DEFAULT_MAX_RETRIES, @sleeps.size
  end

  # The server answers 503 `temporarily_unavailable` when it cannot reach the
  # store of used identity tokens, or the issuer's keys. The token that was
  # sent may already be recorded as used, so each retry must carry a new one.
  def test_a_503_temporarily_unavailable_is_retried_with_a_new_identity_token_and_has_its_own_hint
    stub_token_endpoint { {status: 503, body: JSON.generate(error: "temporarily_unavailable", error_description: "try later")} }
    provider = -> { "assertion-#{@lock.synchronize { @provider_calls += 1 }}" }

    error = assert_raises(WorkOS::WorkloadIdentityError) { credentials(identity_token_provider: provider).resolve }

    assert_equal "temporarily_unavailable", error.code
    assert_equal "try later", error.description
    assert_equal(
      "The token endpoint could not reach a service it depends on. The request itself was not at fault, " \
      "and each retry sent a new identity token. Try again later.",
      error.hint
    )
    assert_equal "temporarily_unavailable: #{error.hint} try later", error.message
    assert_equal %w[assertion-1 assertion-2 assertion-3], @token_requests.map { |request| form_of(request)["assertion"] }
    assert_equal WorkOS::BaseClient::DEFAULT_MAX_RETRIES, @sleeps.size
  end

  def test_a_503_temporarily_unavailable_that_clears_up_gives_a_token
    stub_token_endpoint do |count|
      (count == 1) ? {status: 503, body: JSON.generate(error: "temporarily_unavailable")} : issue_token
    end

    assert_equal "Bearer access-1", credentials.resolve.headers["Authorization"]
    assert_equal 2, @token_requests.size
    assert_equal 2, @provider_calls
  end

  # The audience of a client is `urn:workos:client:<client_id>`. A token for
  # another audience is refused as `invalid_grant`, so its hint names the one
  # the server expects.
  def test_the_invalid_grant_hint_names_the_audience_of_the_client
    hint = WorkOS::WorkloadIdentityError.new(code: "invalid_grant").hint

    assert_includes hint, "urn:workos:client:<client_id>"
    refute_includes hint, "https://api.workos.com"
  end

  def test_exhausted_transport_failures_are_exchange_failed_with_the_cause
    stub_token_endpoint { raise Errno::ECONNREFUSED }

    error = assert_raises(WorkOS::WorkloadIdentityError) { credentials.resolve }

    assert_equal "exchange_failed", error.code
    assert_kind_of Errno::ECONNREFUSED, error.cause
    assert_equal 1 + WorkOS::BaseClient::DEFAULT_MAX_RETRIES, @provider_calls
  end

  def test_description_is_cut_to_500_characters
    stub_token_endpoint { oauth_error("invalid_grant", "x" * 2_000) }

    error = assert_raises(WorkOS::WorkloadIdentityError) { credentials.resolve }

    assert_equal 500, error.description.size
  end

  # The provider is asked again on every attempt, so what a server repeats is
  # the assertion of that attempt. Every occurrence is taken out, of `error`
  # too, and before the description is cut: a cut made first could leave the
  # start of a token behind.
  def test_a_repeated_assertion_is_taken_out_of_each_attempt_before_the_description_is_cut
    assertions = %w[SECRET-ASSERTION-AAA SECRET-ASSERTION-BBB SECRET-ASSERTION-CCC]
    stub_token_endpoint do |_count, request|
      sent = form_of(request)["assertion"]
      # Three copies. The third starts at character 490, across the limit.
      {status: 503, body: JSON.generate(error: "busy #{sent}", error_description: "#{sent} and #{sent} #{"x" * 444}#{sent}")}
    end
    creds = credentials(identity_token_provider: counting_provider(*assertions))

    error = assert_raises(WorkOS::WorkloadIdentityError) { creds.resolve }

    assert_equal assertions, @token_requests.map { |request| form_of(request)["assertion"] }
    assert_equal "busy [redacted]", error.code
    assert_equal "[redacted] and [redacted] #{"x" * 444}[redacted]", error.description
    renderings(error).each { |text| refute_includes text, "SECRET-ASS" }
  end

  def test_token_file_and_token_env_fail_as_provider_errors
    missing = File.join(Dir.tmpdir, "workos-wif-missing-#{Process.pid}")
    error = assert_raises(WorkOS::WorkloadIdentityError) { WorkOS::WorkloadIdentity.token_file(missing).call }
    assert_equal "provider_failed", error.code
    assert_includes error.description, missing

    Tempfile.create("workos-wif-empty") do |file|
      file.write(" \n")
      file.flush
      error = assert_raises(WorkOS::WorkloadIdentityError) { WorkOS::WorkloadIdentity.token_file(file.path).call }
      assert_includes error.description, "is empty"
    end

    with_env("MY_JWT" => nil) do
      error = assert_raises(WorkOS::WorkloadIdentityError) { WorkOS::WorkloadIdentity.token_env("MY_JWT").call }
      assert_includes error.description, "MY_JWT"
    end

    stub_token_endpoint
    failed = assert_raises(WorkOS::WorkloadIdentityError) do
      credentials(identity_token_provider: WorkOS::WorkloadIdentity.token_file(missing)).resolve
    end
    assert_equal "provider_failed", failed.code
    assert_includes failed.description, missing
    assert_empty @token_requests
  end

  def test_a_provider_that_returns_nothing_is_a_provider_error
    stub_token_endpoint

    [nil, "", "  \n", 42].each do |value|
      error = assert_raises(WorkOS::WorkloadIdentityError) { credentials(identity_token_provider: -> { value }).resolve }
      assert_equal "provider_failed", error.code
    end
    assert_empty @token_requests
  end

  def test_an_exchange_that_overruns_its_deadline_fails_and_frees_the_slot
    stub_token_endpoint
    hang = Queue.new
    calls = 0
    provider = lambda do
      calls += 1
      hang.pop if calls == 1
      "assertion-1"
    end
    creds = credentials(identity_token_provider: provider)

    with_exchange_deadline(0.1) do
      error = assert_raises(WorkOS::WorkloadIdentityError) { creds.resolve }
      assert_equal "exchange_failed", error.code
      assert_includes error.description, "did not finish"
    end

    assert_equal "Bearer access-1", creds.resolve.headers["Authorization"]
  end

  def test_an_exchange_lost_to_a_fork_is_replaced_in_the_child
    return unless Process.respond_to?(:fork)

    release = Queue.new
    stub_token_endpoint do
      release.pop
      issue_token
    end
    creds = credentials
    parent_caller = Thread.new { creds.resolve.headers["Authorization"] }
    wait_until { @token_requests.size == 1 }

    reader, writer = IO.pipe
    pid = fork do
      reader.close
      # Only the forking thread exists here; the exchange thread is gone.
      release << :respond
      writer.write(creds.resolve(timeout: 5).headers["Authorization"])
      writer.close
      exit!(0)
    end
    writer.close
    child_result = reader.read
    Process.wait(pid)
    release << :respond

    assert_equal "Bearer access-1", child_result
    assert_equal "Bearer access-1", parent_caller.value
  end

  # The provider gems define constants under WorkOS::WorkloadIdentity without
  # depending on this gem. Either load order must leave both usable. Checked
  # in a fresh interpreter, with a stand-in provider and with a real one.
  def test_namespace_survives_a_provider_gem_loaded_first_or_second
    lib = File.expand_path("../../lib", __dir__)
    provider_lib = File.expand_path("../../gems/workos-workload-identity-github-actions/lib", __dir__)
    providers = {
      "stand-in" => [
        "module WorkOS; module WorkloadIdentity; module Fake; def self.provider = -> { 'jwt' }; end; end; end",
        "WorkOS::WorkloadIdentity::Fake.provider"
      ],
      "github-actions gem" => [
        "require 'workos-workload-identity-github-actions'",
        "WorkOS::WorkloadIdentity::GitHubActions.github_actions"
      ]
    }
    assert File.directory?(provider_lib), "expected the provider gem at #{provider_lib}"

    providers.each do |name, (load_provider, build_provider)|
      check = <<~RUBY
        abort "token_file missing" unless WorkOS::WorkloadIdentity.respond_to?(:token_file)
        abort "constants missing" unless WorkOS::WorkloadIdentity::ENVIRONMENT_HEADER == "x-url-environment-id"
        build = -> { #{build_provider} }
        credentials = WorkOS::WorkloadIdentity::Credentials.new(
          client_id: "c", token_url: "https://t.test/oauth2/token", environment_id: "e",
          identity_token_provider: build.call
        )
        WorkOS::Client.new(credentials: credentials)
        Zeitwerk::Loader.eager_load_all
        abort "provider lost after eager load" unless build.call.respond_to?(:call)
        print "ok"
      RUBY

      {
        "provider first" => "#{load_provider}\nrequire 'workos'\n#{check}",
        "provider second" => "require 'workos'\n#{load_provider}\n#{check}"
      }.each do |order, script|
        output, status = Open3.capture2e(RbConfig.ruby, "-I", lib, "-I", provider_lib, "-e", script)

        assert status.success?, "#{name}, #{order}: #{output}"
        assert_equal "ok", output, "#{name}, #{order}"
      end
    end
  end

  # The one place where the SDK and a real provider gem run together. The
  # credentials must find the `audience:` keyword of the provider and pass the
  # audience of the client, and the provider must request the token for that
  # audience. Checked in a fresh interpreter, against a local stand-in for the
  # GitHub Actions token endpoint.
  def test_the_credentials_pass_the_audience_of_the_client_to_a_provider_gem
    lib = File.expand_path("../../lib", __dir__)
    provider_lib = File.expand_path("../../gems/workos-workload-identity-github-actions/lib", __dir__)
    script = <<~RUBY
      require "workos"
      require "workos-workload-identity-github-actions"
      credentials = WorkOS::WorkloadIdentity::Credentials.new(
        client_id: "client_wif_test",
        identity_token_provider: WorkOS::WorkloadIdentity::GitHubActions.github_actions
      )
      print credentials.send(:identity_token)
    RUBY
    body = '{"value": "gha-jwt"}'
    request_lines = Queue.new
    server = TCPServer.new("127.0.0.1", 0)
    responder = Thread.new do
      socket = server.accept
      request_lines << socket.gets.to_s.chomp
      nil while (line = socket.gets) && line != "\r\n"
      socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
      socket.close
    end
    responder.report_on_exception = false
    environment = {
      "ACTIONS_ID_TOKEN_REQUEST_URL" => "http://127.0.0.1:#{server.addr[1]}/token?api-version=2.0",
      "ACTIONS_ID_TOKEN_REQUEST_TOKEN" => "gha-request-token",
      "http_proxy" => nil,
      "HTTP_PROXY" => nil
    }

    output, status = Open3.capture2e(environment, RbConfig.ruby, "-I", lib, "-I", provider_lib, "-e", script)

    assert status.success?, output
    assert_equal "gha-jwt", output
    assert_equal "GET /token?api-version=2.0&audience=urn%3Aworkos%3Aclient%3Aclient_wif_test HTTP/1.1", request_lines.pop(timeout: 5)
  ensure
    responder&.kill
    server&.close
  end

  # -- The API key as client secret ------------------------------------------

  # The sign-in calls and the SSO token exchange send the API key in the
  # request body as `client_secret`. They get it from
  # BaseClient#client_secret, which refuses a client that has credentials in
  # place of a key.

  def client_secret_refusal(method_name)
    "#{method_name} needs an API key: this request sends it as the client secret. " \
      "A client that authenticates with workload identity has no API key, so use a client built with one for this call."
  end

  def test_client_secret_is_the_api_key_of_a_client_built_with_one
    client = WorkOS::Client.new(api_key: "sk_test_123", client_id: CLIENT_ID)

    assert_equal "sk_test_123", client.client_secret("authenticate_with_password")
  end

  def test_client_secret_of_a_client_with_no_api_key_and_no_credentials_is_left_out
    client = WorkOS::Client.new(client_id: CLIENT_ID)

    assert_nil client.client_secret("authenticate_with_code")
    # nil is what `.compact` drops from a request body.
    body = {"client_secret" => client.client_secret("authenticate_with_code"), "code" => "code_123"}.compact
    assert_equal({"code" => "code_123"}, body)
    # An empty key comes back as it was given, as it always has.
    assert_equal "", WorkOS::Client.new(api_key: "").client_secret("authenticate_with_code")
  end

  def test_client_secret_is_refused_for_a_workload_identity_client_before_any_exchange
    stub_token_endpoint
    stub_api(:post, "/user_management/authenticate")
    client = client_for

    error = assert_raises(ArgumentError) { client.client_secret("authenticate_with_password") }

    assert_equal(
      "authenticate_with_password needs an API key: this request sends it as the client secret. " \
      "A client that authenticates with workload identity has no API key, so use a client built with one for this call.",
      error.message
    )
    assert_equal 0, @provider_calls
    assert_empty @token_requests
    assert_empty @api_requests
    assert_not_requested :any, /.*/

    # An empty key next to credentials is no key.
    empty_key = track(WorkOS::Client.new(api_key: "", credentials: credentials))
    error = assert_raises(ArgumentError) { empty_key.client_secret("get_profile_and_token") }
    assert_equal client_secret_refusal("get_profile_and_token"), error.message
    assert_empty @token_requests
  end

  # The generated sign-in methods and the SSO token exchange get the secret
  # from BaseClient#client_secret, so a workload identity client is refused
  # before the provider, the token endpoint, or the API is called.
  def test_sign_in_methods_are_refused_for_a_workload_identity_client_before_any_request
    stub_token_endpoint
    stub_api(:post, "/user_management/authenticate")
    stub_api(:post, "/sso/token")
    client = client_for

    error = assert_raises(ArgumentError) do
      client.user_management.authenticate_with_password(email: "user@example.com", password: "password")
    end
    assert_equal client_secret_refusal("authenticate_with_password"), error.message

    error = assert_raises(ArgumentError) { client.sso.get_profile_and_token(code: "code_123") }
    assert_equal client_secret_refusal("get_profile_and_token"), error.message

    assert_equal 0, @provider_calls
    assert_empty @token_requests
    assert_empty @api_requests
    assert_not_requested :any, /.*/
  end

  # Not only WorkOS::WorkloadIdentity::Credentials: whatever was passed as
  # `credentials:` stands in for the API key, so there is none to send.
  def test_client_secret_is_refused_for_any_credentials_object_without_resolving_it
    resolved = 0
    custom = Class.new do
      define_method(:resolve) do |timeout: nil|
        resolved += 1
        WorkOS::CredentialSnapshot.new(headers: {"Authorization" => "Bearer custom"}, generation: 1, recoverable: false)
      end
      define_method(:invalidate) { |_generation| nil }
    end.new
    client = track(WorkOS::Client.new(credentials: custom))

    error = assert_raises(ArgumentError) { client.client_secret("authenticate_with_refresh_token") }

    assert_equal client_secret_refusal("authenticate_with_refresh_token"), error.message
    assert_equal 0, resolved
    assert_not_requested :any, /.*/
  end
end
