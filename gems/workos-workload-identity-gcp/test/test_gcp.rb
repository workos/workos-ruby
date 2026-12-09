# frozen_string_literal: true

# @oagen-ignore-file
require "test_helper"

class GCPTest < Minitest::Test
  GCP = WorkOS::WorkloadIdentity::GCP
  AUDIENCE = "urn:workos:client:client_123"
  IDENTITY_PATH = "/computeMetadata/v1/instance/service-accounts/default/identity"

  def setup
    @servers = []
  end

  def teardown
    @servers.each(&:close)
  end

  def mock(&responder)
    server = MockServer.new(&responder)
    @servers << server
    server
  end

  # The factory takes no arguments. The metadata base URL is pointed at the
  # mock through the provider's internal setting.
  def provider_for(server)
    GCP.const_get(:Provider).new(base_url: server.url)
  end

  # One call, with the audience that the credentials of the WorkOS SDK pass.
  def fetch(server, audience = AUDIENCE)
    provider_for(server).call(audience: audience)
  end

  def test_WIF_GCP_01_gets_the_metadata_identity_url_and_returns_the_body
    server = mock { [200, {"Content-Type" => "application/text"}, "gcp-jwt\n"] }

    token = fetch(server)

    assert_equal "gcp-jwt", token
    assert_equal 1, server.requests.size
    request = server.requests.first
    assert_equal "GET", request.method
    assert_equal "#{IDENTITY_PATH}?audience=urn%3Aworkos%3Aclient%3Aclient_123&format=full", request.target
    assert_equal "Google", request.headers["metadata-flavor"]
  end

  def test_WIF_GCP_02_a_non_200_or_an_empty_body_is_an_error_and_no_redirect_is_followed
    not_found = mock { [404, {}, "not found"] }
    error = assert_raises(GCP::Error) { fetch(not_found) }
    assert_includes error.message, "404"

    empty = mock { [200, {}, " \n"] }
    assert_raises(GCP::Error) { fetch(empty) }

    elsewhere = mock { [200, {}, "stolen-jwt"] }
    redirect = mock { [302, {"Location" => "#{elsewhere.url}#{IDENTITY_PATH}"}, ""] }
    error = assert_raises(GCP::Error) { fetch(redirect) }
    assert_includes error.message, "302"
    assert_equal 1, redirect.requests.size
    assert_empty elsewhere.requests
  end

  def test_the_factory_targets_the_metadata_server_and_takes_no_arguments
    provider = GCP.gcp_metadata

    assert_respond_to provider, :call
    assert_equal "http://metadata.google.internal", provider.instance_variable_get(:@base_url)
    assert_equal 0, GCP.method(:gcp_metadata).arity
  end

  def test_the_audience_is_percent_encoded
    server = mock { [200, {}, "gcp-jwt"] }

    fetch(server, "api://workos/a b&c=d")

    assert_equal "#{IDENTITY_PATH}?audience=api%3A%2F%2Fworkos%2Fa+b%26c%3Dd&format=full", server.requests.first.target
  end

  # The factory takes no audience. The credentials of the WorkOS SDK know the
  # client ID, so they pass the audience of the client on each call. They pass
  # it to a provider whose `call` takes an `audience:` keyword, which is what
  # the first assertion fixes.
  def test_the_audience_comes_with_each_call_as_a_keyword
    server = mock { [200, {}, "gcp-jwt"] }
    provider = provider_for(server)

    assert_equal [[:keyreq, :audience]], provider.method(:call).parameters

    provider.call(audience: "urn:workos:client:client_a")
    provider.call(audience: "urn:workos:client:client_b")

    assert_equal(
      ["#{IDENTITY_PATH}?audience=urn%3Aworkos%3Aclient%3Aclient_a&format=full", "#{IDENTITY_PATH}?audience=urn%3Aworkos%3Aclient%3Aclient_b&format=full"],
      server.requests.map(&:target)
    )
  end

  def test_an_unreachable_metadata_server_is_an_error_without_the_token
    closed = mock { [200, {}, "gcp-jwt"] }
    url = closed.url
    closed.close
    @servers.delete(closed)

    error = assert_raises(GCP::Error) { GCP.const_get(:Provider).new(base_url: url).call(audience: AUDIENCE) }

    assert_includes error.message, "could not be reached"
  end

  # The mock is on 127.0.0.1, and Ruby never sends a request for a loopback
  # address to a proxy from the environment. So this test shows that the call
  # works when a proxy is set, and no more: it passes with or without the
  # bypass. The test after it checks the bypass.
  def test_WIF_GCP_03_a_configured_proxy_is_never_used
    server = mock { [200, {}, "gcp-jwt"] }
    ENV["http_proxy"] = "http://127.0.0.1:1"

    assert_equal "gcp-jwt", fetch(server)
  ensure
    ENV.delete("http_proxy")
  end

  # The connection to the real metadata host, which is not a loopback address.
  # With a proxy in the environment, a connection that reads its proxy from
  # there goes to the proxy. This one must not read it.
  def test_WIF_GCP_03_the_connection_to_the_metadata_server_ignores_the_environment_proxy
    ENV["http_proxy"] = "http://proxy.example.test:3128"

    connections = NoNetwork.record do
      error = assert_raises(GCP::Error) { GCP.gcp_metadata.call(audience: AUDIENCE) }
      assert_includes error.message, "could not be reached"
    end

    assert_equal 1, connections.size
    connection = connections.first
    assert_equal "metadata.google.internal", connection.address
    refute connection.proxy_from_env?, "the connection reads its proxy from the environment"
    refute connection.proxy?, "the connection goes through a proxy"
    assert_nil connection.proxy_address
  ensure
    ENV.delete("http_proxy")
  end

  def test_an_audience_is_required_and_no_request_is_made_without_one
    server = mock { [200, {}, "gcp-jwt"] }
    provider = provider_for(server)

    assert_raises(ArgumentError) { provider.call }
    [nil, "", " "].each do |audience|
      error = assert_raises(ArgumentError, audience.inspect) { provider.call(audience: audience) }

      assert_equal "audience is required", error.message
    end
    assert_empty server.requests
  end

  # A provider is anything that responds to `call`; nothing here needs the
  # WorkOS SDK gem, and the SDK is not installed for these tests.
  def test_loads_and_works_without_the_workos_sdk
    refute defined?(WorkOS::BaseClient)
    refute defined?(WorkOS::Client)
    assert_match(/\A\d+\.\d+\.\d+\z/, GCP::VERSION)
  end
end
