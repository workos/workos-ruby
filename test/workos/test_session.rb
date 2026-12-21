# frozen_string_literal: true

# @oagen-ignore-file
require "test_helper"
require "json"
require "openssl"
require "jwt"
require "base64"
require "securerandom"

class SessionTest < Minitest::Test
  PASSWORD = "very-long-cookie-password-secret"

  def setup
    @client = WorkOS::Client.new(api_key: "sk_test_session", client_id: "client_001")
    @sm = @client.session_manager
  end

  # --- H06 raw seal/unseal round-trip ---------------------------------------

  def test_seal_then_unseal_round_trip_hash
    sealed = @sm.seal_data({"a" => 1, "b" => "two"}, PASSWORD)
    refute_equal "a", sealed
    assert_equal({"a" => 1, "b" => "two"}, @sm.unseal_data(sealed, PASSWORD))
  end

  def test_unseal_with_wrong_key_raises
    sealed = @sm.seal_data({"x" => 1}, PASSWORD)
    # Wrong key is the same length (>= 32 bytes) so the length guard doesn't
    # short-circuit; we want to assert the underlying cipher rejection.
    assert_raises(OpenSSL::Cipher::CipherError) do
      @sm.unseal_data(sealed, "wrong-cookie-password-32-bytes--")
    end
  end

  def test_unseal_with_short_key_raises_argument_error
    sealed = @sm.seal_data({"x" => 1}, PASSWORD)
    assert_raises(ArgumentError) { @sm.unseal_data(sealed, "too-short") }
  end

  def test_seal_with_short_key_raises_argument_error
    assert_raises(ArgumentError) { @sm.seal_data({"x" => 1}, "too-short") }
  end

  def test_session_load_requires_min_length_cookie_password
    short = "x" * 31
    assert_raises(ArgumentError) { @sm.load(seal_data: "x", cookie_password: short) }
  end

  def test_unseal_rejects_short_payload
    assert_raises(ArgumentError) do
      @sm.unseal_data(Base64.strict_encode64("short"), PASSWORD)
    end
  end

  # --- H07 seal_session_from_auth_response ----------------------------------

  def test_seal_session_from_auth_response_is_unsealable
    sealed = @sm.seal_session_from_auth_response(
      access_token: "access_xyz",
      refresh_token: "refresh_xyz",
      cookie_password: PASSWORD,
      user: {"id" => "u_1", "email" => "a@b.com"}
    )
    payload = @sm.unseal_data(sealed, PASSWORD)
    assert_equal "access_xyz", payload["access_token"]
    assert_equal "refresh_xyz", payload["refresh_token"]
    assert_equal "u_1", payload["user"]["id"]
  end

  # --- H04 Session#authenticate with stubbed JWKS ---------------------------

  def signing_key_pair
    rsa = OpenSSL::PKey::RSA.generate(2048)
    [rsa, rsa.public_key]
  end

  def make_jwt(claims, rsa, kid: "test-key")
    JWT.encode({"auth_time" => Time.now.to_i}.merge(claims), rsa, "RS256", {kid: kid})
  end

  def jwks_payload(public_key, kid: "test-key")
    n = Base64.urlsafe_encode64(public_key.n.to_s(2), padding: false)
    e = Base64.urlsafe_encode64(public_key.e.to_s(2), padding: false)
    {"keys" => [{"kty" => "RSA", "alg" => "RS256", "use" => "sig", "kid" => kid, "n" => n, "e" => e}]}
  end

  def test_authenticate_returns_success_with_decoded_claims
    rsa, pub = signing_key_pair
    access_token = make_jwt({"sid" => "session_42", "org_id" => "org_1", "exp" => Time.now.to_i + 60}, rsa)
    sealed = @sm.seal_data({"access_token" => access_token, "user" => {"id" => "u_1"}}, PASSWORD)

    stub_request(:get, "https://api.workos.com/sso/jwks/client_001")
      .to_return(status: 200, body: jwks_payload(pub).to_json)

    result = @sm.authenticate(seal_data: sealed, cookie_password: PASSWORD)
    assert_kind_of WorkOS::SessionManager::AuthSuccess, result
    assert result.authenticated
    assert_equal "session_42", result.session_id
    assert_equal "org_1", result.organization_id
    assert_equal "u_1", result.user["id"]
  end

  [
    {"sub_profile" => "ai_agent"},
    {"sub_type" => "authkit"},
    {"auth_time" => nil},
    {"auth_time" => "1700000000"},
    {"sid" => nil},
    {"sid" => 123}
  ].each_with_index do |claims, index|
    define_method(:"test_authenticate_rejects_non_user_access_token_#{index}") do
      rsa, pub = signing_key_pair
      access_token = make_jwt({"sid" => "session_42", "exp" => Time.now.to_i + 60}.merge(claims), rsa)
      sealed = @sm.seal_data({"access_token" => access_token}, PASSWORD)
      stub_request(:get, "https://api.workos.com/sso/jwks/client_001")
        .to_return(status: 200, body: jwks_payload(pub).to_json)

      result = @sm.authenticate(seal_data: sealed, cookie_password: PASSWORD)
      assert_kind_of WorkOS::SessionManager::AuthError, result
      assert_equal WorkOS::SessionManager::INVALID_JWT, result.reason
    end
  end

  def test_authenticate_rejects_expired_non_user_access_token_when_include_expired_is_true
    rsa, pub = signing_key_pair
    access_token = make_jwt({"sid" => "session_42", "sub_profile" => "ai_agent", "exp" => Time.now.to_i - 60}, rsa)
    sealed = @sm.seal_data({"access_token" => access_token}, PASSWORD)
    stub_request(:get, "https://api.workos.com/sso/jwks/client_001")
      .to_return(status: 200, body: jwks_payload(pub).to_json)

    result = @sm.authenticate(seal_data: sealed, cookie_password: PASSWORD, include_expired: true)
    assert_kind_of WorkOS::SessionManager::AuthError, result
    assert_equal WorkOS::SessionManager::INVALID_JWT, result.reason
  end

  def test_authenticate_accepts_user_sub_profile
    rsa, pub = signing_key_pair
    access_token = make_jwt({"sid" => "session_42", "sub_profile" => "user", "exp" => Time.now.to_i + 60}, rsa)
    sealed = @sm.seal_data({"access_token" => access_token}, PASSWORD)
    stub_request(:get, "https://api.workos.com/sso/jwks/client_001")
      .to_return(status: 200, body: jwks_payload(pub).to_json)

    result = @sm.authenticate(seal_data: sealed, cookie_password: PASSWORD)
    assert_kind_of WorkOS::SessionManager::AuthSuccess, result
    assert result.authenticated
  end

  def test_authenticate_reads_legacy_v6_sealed_session
    rsa, pub = signing_key_pair
    access_token = make_jwt({"sid" => "session_v6", "org_id" => "org_legacy", "exp" => Time.now.to_i + 60}, rsa)
    sealed = legacy_v6_seal({"access_token" => access_token, "user" => {"id" => "u_legacy"}}, PASSWORD)

    stub_request(:get, "https://api.workos.com/sso/jwks/client_001")
      .to_return(status: 200, body: jwks_payload(pub).to_json)

    result = @sm.authenticate(seal_data: sealed, cookie_password: PASSWORD)
    assert_kind_of WorkOS::SessionManager::AuthSuccess, result
    assert result.authenticated
    assert_equal "session_v6", result.session_id
    assert_equal "org_legacy", result.organization_id
    assert_equal "u_legacy", result.user["id"]
  end

  def test_authenticate_merges_custom_claims_from_block
    rsa, pub = signing_key_pair
    access_token = make_jwt(
      {
        "sid" => "session_custom",
        "org_id" => "org_custom",
        "custom_claim" => "custom_value",
        "another_claim" => 123,
        "exp" => Time.now.to_i + 60
      },
      rsa
    )
    sealed = @sm.seal_data({"access_token" => access_token, "user" => {"id" => "u_2"}}, PASSWORD)

    stub_request(:get, "https://api.workos.com/sso/jwks/client_001")
      .to_return(status: 200, body: jwks_payload(pub).to_json)

    result = @sm.authenticate(seal_data: sealed, cookie_password: PASSWORD) do |jwt|
      {
        my_custom_claim: jwt["custom_claim"],
        my_other_claim: jwt["another_claim"]
      }
    end

    assert_kind_of WorkOS::SessionManager::AuthSuccess, result
    assert_equal "custom_value", result[:my_custom_claim]
    assert_equal 123, result[:my_other_claim]
    assert_equal "custom_value", result.my_custom_claim
    assert_equal "custom_value", result.to_h[:my_custom_claim]
  end

  def test_authenticate_rejects_custom_claims_that_overwrite_reserved_keys
    rsa, pub = signing_key_pair
    access_token = make_jwt({"sid" => "session_reserved", "exp" => Time.now.to_i + 60}, rsa)
    sealed = @sm.seal_data({"access_token" => access_token}, PASSWORD)

    stub_request(:get, "https://api.workos.com/sso/jwks/client_001")
      .to_return(status: 200, body: jwks_payload(pub).to_json)

    error = assert_raises(ArgumentError) do
      @sm.authenticate(seal_data: sealed, cookie_password: PASSWORD) do
        {authenticated: false}
      end
    end

    assert_match(/reserved key/, error.message)
  end

  def test_authenticate_returns_no_session_cookie_when_blank
    result = @sm.authenticate(seal_data: "", cookie_password: PASSWORD)
    assert_kind_of WorkOS::SessionManager::AuthError, result
    refute result.authenticated
    assert_equal WorkOS::SessionManager::NO_SESSION_COOKIE_PROVIDED, result.reason
  end

  def test_authenticate_returns_invalid_session_cookie_on_garbage
    result = @sm.authenticate(seal_data: "garbage", cookie_password: PASSWORD)
    assert_equal WorkOS::SessionManager::INVALID_SESSION_COOKIE, result.reason
  end

  def test_authenticate_returns_invalid_jwt_on_bad_signature
    rsa, _pub = signing_key_pair
    other = OpenSSL::PKey::RSA.generate(2048)
    access_token = make_jwt({"sid" => "s", "exp" => Time.now.to_i + 60}, other)
    sealed = @sm.seal_data({"access_token" => access_token}, PASSWORD)

    stub_request(:get, "https://api.workos.com/sso/jwks/client_001")
      .to_return(status: 200, body: jwks_payload(rsa.public_key).to_json)

    result = @sm.authenticate(seal_data: sealed, cookie_password: PASSWORD)
    assert_equal WorkOS::SessionManager::INVALID_JWT_SIGNATURE, result.reason
  end

  def test_authenticate_returns_expired_jwt_when_expired_and_include_expired_is_false
    rsa, pub = signing_key_pair
    # Token expired 60 seconds ago
    access_token = make_jwt({"sid" => "session_expired", "exp" => Time.now.to_i - 60}, rsa)
    sealed = @sm.seal_data({"access_token" => access_token}, PASSWORD)

    stub_request(:get, "https://api.workos.com/sso/jwks/client_001")
      .to_return(status: 200, body: jwks_payload(pub).to_json)

    result = @sm.authenticate(seal_data: sealed, cookie_password: PASSWORD, include_expired: false)
    assert_equal WorkOS::SessionManager::EXPIRED_JWT, result.reason
    refute result.authenticated
  end

  def test_authenticate_returns_auth_success_with_authenticated_false_when_expired_and_include_expired_is_true
    rsa, pub = signing_key_pair
    # Token expired 60 seconds ago
    access_token = make_jwt({"sid" => "session_expired", "exp" => Time.now.to_i - 60}, rsa)
    sealed = @sm.seal_data({"access_token" => access_token}, PASSWORD)

    stub_request(:get, "https://api.workos.com/sso/jwks/client_001")
      .to_return(status: 200, body: jwks_payload(pub).to_json)

    result = @sm.authenticate(seal_data: sealed, cookie_password: PASSWORD, include_expired: true)
    assert_kind_of WorkOS::SessionManager::AuthSuccess, result
    refute result.authenticated
    assert_equal WorkOS::SessionManager::EXPIRED_JWT, result.reason
    assert_equal "session_expired", result.session_id
  end

  # --- jwt_issuer -----------------------------------------------------------

  def authenticate_with_issuer(jwt_issuer, iss)
    rsa, pub = signing_key_pair
    client = WorkOS::Client.new(api_key: "sk_test_session", client_id: "client_001", jwt_issuer: jwt_issuer)
    sm = client.session_manager
    claims = {"sid" => "session_iss", "exp" => Time.now.to_i + 60}
    claims["iss"] = iss unless iss.nil?
    access_token = make_jwt(claims, rsa)
    sealed = sm.seal_data({"access_token" => access_token}, PASSWORD)

    stub_request(:get, "https://api.workos.com/sso/jwks/client_001")
      .to_return(status: 200, body: jwks_payload(pub).to_json)

    sm.authenticate(seal_data: sealed, cookie_password: PASSWORD)
  end

  def test_authenticate_ignores_issuer_when_jwt_issuer_is_not_configured
    result = authenticate_with_issuer(nil, "https://other.example.com")
    assert_kind_of WorkOS::SessionManager::AuthSuccess, result
    assert result.authenticated
  end

  def test_authenticate_accepts_matching_jwt_issuer
    result = authenticate_with_issuer("https://api.workos.com", "https://api.workos.com")
    assert_kind_of WorkOS::SessionManager::AuthSuccess, result
    assert result.authenticated
  end

  def test_authenticate_rejects_mismatched_jwt_issuer
    result = authenticate_with_issuer("https://api.workos.com", "https://other.example.com")
    assert_kind_of WorkOS::SessionManager::AuthError, result
    assert_equal WorkOS::SessionManager::INVALID_JWT, result.reason
  end

  def test_authenticate_rejects_missing_iss_when_jwt_issuer_is_configured
    result = authenticate_with_issuer("https://api.workos.com", nil)
    assert_kind_of WorkOS::SessionManager::AuthError, result
    assert_equal WorkOS::SessionManager::INVALID_JWT, result.reason
  end

  def test_authenticate_accepts_any_listed_jwt_issuer
    issuers = ["https://api.workos.com", "https://auth.example.com"]
    result = authenticate_with_issuer(issuers, "https://auth.example.com")
    assert_kind_of WorkOS::SessionManager::AuthSuccess, result
    assert result.authenticated
  end

  def test_authenticate_rejects_all_tokens_when_jwt_issuer_list_is_empty
    result = authenticate_with_issuer([], "https://api.workos.com")
    assert_kind_of WorkOS::SessionManager::AuthError, result
    assert_equal WorkOS::SessionManager::INVALID_JWT, result.reason
  end

  def test_global_configuration_passes_jwt_issuer_to_client
    WorkOS.reset_client
    WorkOS.configure { |config| config.jwt_issuer = "https://api.workos.com" }
    assert_equal "https://api.workos.com", WorkOS.client.jwt_issuer
  ensure
    WorkOS.configuration.jwt_issuer = nil
    WorkOS.reset_client
  end

  # --- get_logout_url -------------------------------------------------------

  def test_get_logout_url_includes_session_id_from_authenticate
    rsa, pub = signing_key_pair
    access_token = make_jwt({"sid" => "session_logout", "exp" => Time.now.to_i + 60}, rsa)
    sealed = @sm.seal_data({"access_token" => access_token}, PASSWORD)

    stub_request(:get, "https://api.workos.com/sso/jwks/client_001")
      .to_return(status: 200, body: jwks_payload(pub).to_json)

    session = @sm.load(seal_data: sealed, cookie_password: PASSWORD)
    url = session.get_logout_url(return_to: "https://app/cb")
    parsed = URI.parse(url)
    assert_equal "/user_management/sessions/logout", parsed.path
    params = URI.decode_www_form(parsed.query).to_h
    assert_equal "session_logout", params["session_id"]
    assert_equal "https://app/cb", params["return_to"]
  end

  # --- Session#refresh -------------------------------------------------------

  def test_refresh_seals_session_client_side_and_returns_refresh_success
    rsa, pub = signing_key_pair
    old_access = make_jwt({"sid" => "session_old", "exp" => Time.now.to_i - 60}, rsa)
    sealed = @sm.seal_data({"access_token" => old_access, "refresh_token" => "rt_old", "user" => {"id" => "u_1"}}, PASSWORD)

    new_access = make_jwt({"sid" => "session_new", "org_id" => "org_1", "role" => "admin", "exp" => Time.now.to_i + 300}, rsa)
    api_response = {
      "access_token" => new_access,
      "refresh_token" => "rt_new",
      "user" => {"id" => "u_1", "email" => "a@b.com"},
      "impersonator" => nil
    }

    stub_request(:post, "https://api.workos.com/user_management/authenticate")
      .with(body: hash_including("grant_type" => "refresh_token", "refresh_token" => "rt_old"))
      .to_return(status: 200, body: api_response.to_json)
    stub_request(:get, "https://api.workos.com/sso/jwks/client_001")
      .to_return(status: 200, body: jwks_payload(pub).to_json)

    session = @sm.load(seal_data: sealed, cookie_password: PASSWORD)
    result = session.refresh

    assert_kind_of WorkOS::SessionManager::RefreshSuccess, result
    assert result.authenticated
    assert_equal "session_new", result.session_id
    assert_equal "org_1", result.organization_id
    assert_equal "admin", result.role
    assert_equal "u_1", result.user["id"]

    # sealed_session should be a non-empty string that round-trips
    refute_empty result.sealed_session
    unsealed = @sm.unseal_data(result.sealed_session, PASSWORD)
    assert_equal new_access, unsealed["access_token"]
    assert_equal "rt_new", unsealed["refresh_token"]
  end

  def test_refresh_reads_legacy_v6_sealed_session
    rsa, pub = signing_key_pair
    old_access = make_jwt({"sid" => "session_old_v6", "exp" => Time.now.to_i - 60}, rsa)
    sealed = legacy_v6_seal(
      {"access_token" => old_access, "refresh_token" => "rt_old_v6", "user" => {"id" => "u_v6"}},
      PASSWORD
    )

    new_access = make_jwt({"sid" => "session_new_v6", "org_id" => "org_v6", "role" => "member", "exp" => Time.now.to_i + 300}, rsa)
    api_response = {
      "access_token" => new_access,
      "refresh_token" => "rt_new_v6",
      "user" => {"id" => "u_v6", "email" => "legacy@example.com"},
      "impersonator" => nil
    }

    stub_request(:post, "https://api.workos.com/user_management/authenticate")
      .with(body: hash_including("grant_type" => "refresh_token", "refresh_token" => "rt_old_v6"))
      .to_return(status: 200, body: api_response.to_json)
    stub_request(:get, "https://api.workos.com/sso/jwks/client_001")
      .to_return(status: 200, body: jwks_payload(pub).to_json)

    session = @sm.load(seal_data: sealed, cookie_password: PASSWORD)
    result = session.refresh

    assert_kind_of WorkOS::SessionManager::RefreshSuccess, result
    assert result.authenticated
    assert_equal "session_new_v6", result.session_id
    assert_equal "org_v6", result.organization_id
    assert_equal "member", result.role
    assert_equal "u_v6", result.user["id"]

    refute_empty result.sealed_session
    unsealed = @sm.unseal_data(result.sealed_session, PASSWORD)
    assert_equal new_access, unsealed["access_token"]
    assert_equal "rt_new_v6", unsealed["refresh_token"]
    assert_equal "u_v6", unsealed["user"]["id"]
  end

  def test_refresh_updates_internal_seal_data_for_subsequent_authenticate
    rsa, pub = signing_key_pair
    old_access = make_jwt({"sid" => "session_old", "exp" => Time.now.to_i - 60}, rsa)
    sealed = @sm.seal_data({"access_token" => old_access, "refresh_token" => "rt_old", "user" => {"id" => "u_1"}}, PASSWORD)

    new_access = make_jwt({"sid" => "session_refreshed", "org_id" => "org_2", "exp" => Time.now.to_i + 300}, rsa)
    api_response = {
      "access_token" => new_access,
      "refresh_token" => "rt_new",
      "user" => {"id" => "u_1"}
    }

    stub_request(:post, "https://api.workos.com/user_management/authenticate")
      .to_return(status: 200, body: api_response.to_json)
    stub_request(:get, "https://api.workos.com/sso/jwks/client_001")
      .to_return(status: 200, body: jwks_payload(pub).to_json)

    session = @sm.load(seal_data: sealed, cookie_password: PASSWORD)
    session.refresh

    # A subsequent authenticate should use the refreshed token
    auth = session.authenticate
    assert_kind_of WorkOS::SessionManager::AuthSuccess, auth
    assert auth.authenticated
    assert_equal "session_refreshed", auth.session_id
  end

  def test_refresh_returns_error_on_invalid_cookie
    result = @sm.refresh(seal_data: "garbage", cookie_password: PASSWORD)
    assert_kind_of WorkOS::SessionManager::RefreshError, result
    refute result.authenticated
    assert_equal WorkOS::SessionManager::INVALID_SESSION_COOKIE, result.reason
  end

  def test_refresh_raises_argument_error_for_short_cookie_password_override
    sealed = @sm.seal_data({"access_token" => "at", "refresh_token" => "rt"}, PASSWORD)
    session = @sm.load(seal_data: sealed, cookie_password: PASSWORD)
    err = assert_raises(ArgumentError) { session.refresh(cookie_password: "x" * 31) }
    assert_match(/at least 32 bytes/, err.message)
  end

  def test_refresh_raises_argument_error_for_empty_cookie_password_override
    sealed = @sm.seal_data({"access_token" => "at", "refresh_token" => "rt"}, PASSWORD)
    session = @sm.load(seal_data: sealed, cookie_password: PASSWORD)
    assert_raises(ArgumentError) { session.refresh(cookie_password: "") }
  end

  def test_refresh_returns_error_when_no_refresh_token
    sealed = @sm.seal_data({"access_token" => "at_only"}, PASSWORD)
    result = @sm.refresh(seal_data: sealed, cookie_password: PASSWORD)
    assert_kind_of WorkOS::SessionManager::RefreshError, result
    assert_equal WorkOS::SessionManager::INVALID_SESSION_COOKIE, result.reason
  end

  def test_refresh_does_not_send_session_param_to_api
    rsa, pub = signing_key_pair
    old_access = make_jwt({"sid" => "s", "exp" => Time.now.to_i - 60}, rsa)
    sealed = @sm.seal_data({"access_token" => old_access, "refresh_token" => "rt_x", "user" => {"id" => "u"}}, PASSWORD)

    new_access = make_jwt({"sid" => "s2", "exp" => Time.now.to_i + 300}, rsa)
    api_response = {"access_token" => new_access, "refresh_token" => "rt_y", "user" => {"id" => "u"}}

    stub = stub_request(:post, "https://api.workos.com/user_management/authenticate")
      .with { |req| !req.body.include?("seal_session") }
      .to_return(status: 200, body: api_response.to_json)
    stub_request(:get, "https://api.workos.com/sso/jwks/client_001")
      .to_return(status: 200, body: jwks_payload(pub).to_json)

    session = @sm.load(seal_data: sealed, cookie_password: PASSWORD)
    session.refresh

    assert_requested(stub)
  end

  def test_refresh_persists_seal_data_even_when_access_token_decode_fails
    rsa, pub = signing_key_pair
    old_access = make_jwt({"sid" => "session_old", "exp" => Time.now.to_i - 60}, rsa)
    sealed = @sm.seal_data({"access_token" => old_access, "refresh_token" => "rt_old", "user" => {"id" => "u_1"}}, PASSWORD)

    api_response = {
      "access_token" => "not-a-valid-jwt",
      "refresh_token" => "rt_new",
      "user" => {"id" => "u_1"}
    }

    stub_request(:post, "https://api.workos.com/user_management/authenticate")
      .to_return(status: 200, body: api_response.to_json)
    stub_request(:get, "https://api.workos.com/sso/jwks/client_001")
      .to_return(status: 200, body: jwks_payload(pub).to_json)

    session = @sm.load(seal_data: sealed, cookie_password: PASSWORD)
    result = session.refresh

    assert_kind_of WorkOS::SessionManager::RefreshError, result
    refute result.authenticated

    # Session state IS updated to the freshly-sealed cookie before decode runs,
    # so a transient JWT/JWKS failure leaves a usable seal the caller can
    # re-#authenticate against rather than half-updated state pinned to the
    # stale (already-rotated) refresh token.
    refute_equal sealed, session.seal_data
    refute_nil session.seal_data

    # The rotated cookie is also reachable through the RefreshError result, so a
    # caller that doesn't retain the Session object across requests (typical in
    # a Rails request cycle) can still write the new cookie back to the browser
    # rather than re-sending the now-revoked refresh token on the next request.
    assert_equal session.seal_data, result.sealed_session
  end

  # --- JWT algorithms and JWKS keys -----------------------------------------
  #
  # The SDK has no list of permitted algorithms. The `kid` header selects the
  # JWKS key, and that key selects the algorithm. The SDK ignores the keys
  # that it cannot use.

  JWKS_URL = "https://api.workos.com/sso/jwks/client_001"

  # The algorithms that ruby-jwt has for an RSA key.
  RSA_ALGORITHMS = ["RS256", "RS384", "RS512", "PS256", "PS384", "PS512"].freeze

  # The algorithm that ruby-jwt has for each EC curve: the name of the test
  # key, the `crv` member, and the byte length of r and of s.
  EC_ALGORITHMS = {
    "ES256" => [:ec, "P-256", 32],
    "ES384" => [:p384, "P-384", 48],
    "ES512" => [:p521, "P-521", 66],
    "ES256K" => [:k256, "secp256k1", 32]
  }.freeze

  INVALID_TOKEN_REASONS = [
    WorkOS::SessionManager::INVALID_JWT,
    WorkOS::SessionManager::INVALID_JWT_ALGORITHM,
    WorkOS::SessionManager::INVALID_JWT_SIGNATURE
  ].freeze

  # Throwaway keys for the tests below. The test run makes them one time.
  def self.jwks_keys
    @jwks_keys ||= {
      rsa: OpenSSL::PKey::RSA.generate(2048),
      other_rsa: OpenSSL::PKey::RSA.generate(2048),
      ec: OpenSSL::PKey::EC.generate("prime256v1"),
      other_ec: OpenSSL::PKey::EC.generate("prime256v1"),
      p384: OpenSSL::PKey::EC.generate("secp384r1"),
      p521: OpenSSL::PKey::EC.generate("secp521r1"),
      k256: OpenSSL::PKey::EC.generate("secp256k1")
    }.freeze
  end

  # RSA keys of 3072 and 4096 bits. Only one test uses them, because OpenSSL needs some seconds to make them.
  def self.large_rsa_keys
    @large_rsa_keys ||= [3072, 4096].to_h { |bits| [bits, OpenSSL::PKey::RSA.generate(bits)] }.freeze
  end

  def jwks_key(name)
    self.class.jwks_keys.fetch(name)
  end

  def b64url(bytes)
    Base64.urlsafe_encode64(bytes, padding: false)
  end

  def user_claims(claims = {})
    {"sid" => "session_42", "auth_time" => Time.now.to_i, "exp" => Time.now.to_i + 60}.merge(claims)
  end

  # An RSA key in the shape that the WorkOS JWKS has today.
  def rsa_jwk(key = jwks_key(:rsa), kid: "rsa-1")
    der = key.public_key.to_der
    {
      "kty" => "RSA", "alg" => "RS256", "use" => "sig", "kid" => kid,
      "n" => b64url(key.n.to_s(2)), "e" => b64url(key.e.to_s(2)),
      # The SDK does not read the next two members, so they are not a real certificate.
      "x5c" => [Base64.strict_encode64(der)],
      "x5t#S256" => b64url(OpenSSL::Digest.digest("SHA256", der))
    }
  end

  def ec_jwk(key = jwks_key(:ec), kid: "ec-1", crv: "P-256", alg: "ES256")
    point = key.public_key.to_octet_string(:uncompressed)
    size = (point.bytesize - 1) / 2
    {
      "kty" => "EC", "crv" => crv, "alg" => alg, "use" => "sig", "kid" => kid,
      "x" => b64url(point[1, size]), "y" => b64url(point[1 + size, size])
    }
  end

  def p384_jwk
    ec_jwk(jwks_key(:p384), kid: "p384-1", crv: "P-384", alg: "ES384")
  end

  # An EC key for each algorithm of EC_ALGORITHMS. The key ID is the name of the algorithm.
  def ec_jwks
    EC_ALGORITHMS.map { |alg, (name, crv, _size)| ec_jwk(jwks_key(name), kid: alg, crv: crv, alg: alg) }
  end

  # Keys of types that ruby-jwt cannot import: Ed25519, ML-DSA and a type that does not exist.
  def unusable_jwks
    [
      {"kty" => "OKP", "crv" => "Ed25519", "alg" => "EdDSA", "use" => "sig", "kid" => "okp-1", "x" => b64url(SecureRandom.random_bytes(32))},
      {"kty" => "AKP", "alg" => "ML-DSA-65", "use" => "sig", "kid" => "akp-1", "pub" => b64url(SecureRandom.random_bytes(1952))},
      {"kty" => "FUTURE", "alg" => "FUTURE512", "kid" => "future-1", "x" => false, "params" => {"a" => [1, 2, 3]}}
    ]
  end

  def rs256_jwt(key = jwks_key(:rsa), kid: "rsa-1", claims: user_claims, header: {})
    JWT.encode(claims, key, "RS256", {kid: kid}.merge(header))
  end

  def es256_jwt(key = jwks_key(:ec), kid: "ec-1", claims: user_claims, header: {})
    JWT.encode(claims, key, "ES256", {kid: kid}.merge(header))
  end

  # A token that ruby-jwt signs with this algorithm.
  def signed_jwt(alg, key, kid:, claims: user_claims)
    JWT.encode(claims, key, alg, {kid: kid})
  end

  # Build a token from a header and the signature that the block gives for the signing input.
  def craft_jwt(header, claims = user_claims)
    input = [header, claims].map { |part| b64url(JSON.generate(part)) }.join(".")
    "#{input}.#{b64url(yield(input))}"
  end

  # The SHA-2 digest that an algorithm uses, for example SHA384 for ES384.
  def digest_of(alg)
    "SHA#{alg.delete("^0-9")}"
  end

  # The signature that OpenSSL makes, with SHA-256 by default. For an EC key, it is in the DER form.
  def openssl_signature(key, input, digest: "SHA256")
    key.sign(OpenSSL::Digest.new(digest), input)
  end

  # r and s of an ECDSA signature, each as a string of `size` bytes.
  def ecdsa_r_and_s(key, input, size: 32, digest: "SHA256")
    der = openssl_signature(key, input, digest: digest)
    OpenSSL::ASN1.decode(der).value.map { |integer| integer.value.to_s(2).rjust(size, "\x00".b) }
  end

  def stub_jwks(keys)
    stub_request(:get, JWKS_URL).to_return(status: 200, body: {"keys" => keys}.to_json)
  end

  def authenticate_access_token(access_token, session_manager: @sm)
    sealed = session_manager.seal_data({"access_token" => access_token}, PASSWORD)
    session_manager.authenticate(seal_data: sealed, cookie_password: PASSWORD)
  end

  def assert_authenticated(result, message = nil)
    assert_kind_of WorkOS::SessionManager::AuthSuccess, result, message
    assert result.authenticated, message
    assert_equal "session_42", result.session_id, message
  end

  # The token is not valid: the result is an AuthError, and no exception escapes.
  # If `reason` is nil, each reason for a token that is not valid is correct.
  def assert_invalid_token(reason, result, message = nil)
    assert_kind_of WorkOS::SessionManager::AuthError, result, message
    refute result.authenticated, message
    if reason
      assert_equal reason, result.reason, message
    else
      assert_includes INVALID_TOKEN_REASONS, result.reason, message
    end
  end

  # The hand-written files of the session token verifier and of its signatures.
  VERIFIER_FILES = ["lib/workos/session.rb", "lib/workos/session_manager.rb", "rbi/workos/session_manager.rbi"].freeze

  # Give each file of the verifier that has this text.
  def verifier_files_with(text)
    VERIFIER_FILES.select { |path| File.read(File.expand_path("../../#{path}", __dir__)).include?(text) }
  end

  def test_session_manager_has_no_jwk_algorithms_constant
    refute WorkOS::SessionManager.const_defined?(:JWK_ALGORITHMS, false)
    assert_raises(NameError) { WorkOS::SessionManager::JWK_ALGORITHMS }

    # The search finds a name that each file has. It does not find the name of the constant.
    assert_equal VERIFIER_FILES, verifier_files_with("INVALID_JWT_ALGORITHM")
    assert_empty verifier_files_with("JWK_ALGORITHMS")
  end

  def test_authenticate_accepts_es256_token
    stub = stub_jwks([ec_jwk])
    assert_authenticated authenticate_access_token(es256_jwt)
    assert_requested(stub, times: 1)
    assert_requested(:get, JWKS_URL, headers: {"User-Agent" => WorkOS::BaseClient::USER_AGENT})
  end

  def test_decode_jwt_returns_claims_of_es256_token
    stub_jwks([rsa_jwk, ec_jwk])
    assert_equal "session_42", @sm.decode_jwt(es256_jwt)["sid"]
    assert_equal "session_42", @sm.decode_jwt(rs256_jwt)["sid"]
  end

  {
    "rsa_then_ec" => ->(rsa, ec) { [rsa, ec] },
    "ec_then_rsa" => ->(rsa, ec) { [ec, rsa] }
  }.each do |order, keys|
    define_method(:"test_authenticate_accepts_rs256_token_with_mixed_jwks_#{order}") do
      stub_jwks(keys.call(rsa_jwk, ec_jwk))
      assert_authenticated authenticate_access_token(rs256_jwt)
    end

    define_method(:"test_authenticate_accepts_es256_token_with_mixed_jwks_#{order}") do
      stub_jwks(keys.call(rsa_jwk, ec_jwk))
      assert_authenticated authenticate_access_token(es256_jwt)
    end

    define_method(:"test_authenticate_selects_key_by_algorithm_when_keys_share_a_kid_#{order}") do
      stub_jwks(keys.call(rsa_jwk(kid: "shared"), ec_jwk(kid: "shared")))
      assert_authenticated authenticate_access_token(rs256_jwt(kid: "shared"))
      assert_authenticated authenticate_access_token(es256_jwt(kid: "shared"))
    end
  end

  def test_authenticate_ignores_okp_akp_and_unknown_key_types_in_jwks
    stub = stub_jwks(unusable_jwks + [rsa_jwk, ec_jwk])
    assert_authenticated authenticate_access_token(rs256_jwt)
    assert_authenticated authenticate_access_token(es256_jwt)

    # A token cannot use one of these keys.
    token = craft_jwt({"alg" => "ES256", "kid" => "okp-1"}) { |input| ecdsa_r_and_s(jwks_key(:ec), input).join }
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token)
    token = craft_jwt({"alg" => "EdDSA", "kid" => "okp-1"}) { SecureRandom.random_bytes(64) }
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT_ALGORITHM, authenticate_access_token(token)
    token = craft_jwt({"alg" => "ML-DSA-65", "kid" => "akp-1"}) { SecureRandom.random_bytes(3309) }
    # ruby-jwt and OpenSSL can verify ML-DSA-65 on some versions and not on others.
    assert_invalid_token nil, authenticate_access_token(token)

    assert_requested(stub, times: 1)
  end

  def test_authenticate_ignores_keys_that_it_cannot_use_when_a_token_does_not_name_them
    stub_jwks([
      nil, "a string", 5, ["an", "array"],
      {"kty" => "RSA", "n" => "no kid", "e" => "AQAB"},
      {"kty" => "RSA", "kid" => "rsa-not-base64", "n" => "!!!", "e" => 65537},
      ec_jwk.merge("kid" => "ec-not-on-curve", "y" => b64url(SecureRandom.random_bytes(32))),
      ec_jwk.merge("kid" => "ec-x-is-a-number", "x" => 5),
      ec_jwk.merge("kid" => "ec-no-coordinates").except("x", "y"),
      p384_jwk,
      rsa_jwk(jwks_key(:other_rsa), kid: "rsa-enc").merge("use" => "enc", "alg" => "RSA-OAEP"),
      rsa_jwk,
      ec_jwk
    ])
    assert_authenticated authenticate_access_token(rs256_jwt)
    assert_authenticated authenticate_access_token(es256_jwt)
  end

  def test_authenticate_accepts_rs256_token_when_rsa_key_has_no_x5c_and_x5t
    stub_jwks([rsa_jwk.except("x5c", "x5t#S256"), ec_jwk])
    assert_authenticated authenticate_access_token(rs256_jwt)
  end

  def test_authenticate_accepts_keys_that_have_only_the_necessary_members
    stub_jwks([rsa_jwk.slice("kty", "kid", "n", "e"), ec_jwk.slice("kty", "kid", "crv", "x", "y")])
    assert_authenticated authenticate_access_token(rs256_jwt)
    assert_authenticated authenticate_access_token(es256_jwt)
  end

  def test_authenticate_rejects_rs256_header_when_kid_names_ec_key
    stub_jwks([rsa_jwk, ec_jwk])

    # Signed with the RSA key, but the key ID is that of the EC key.
    result = authenticate_access_token(rs256_jwt(kid: "ec-1"))
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, result

    # Signed with the EC key in the DER form. OpenSSL accepts this signature
    # if the caller does not make sure that an RS256 key is an RSA key.
    token = craft_jwt({"alg" => "RS256", "kid" => "ec-1"}) { |input| openssl_signature(jwks_key(:ec), input) }
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token)

    # Signed with the EC key in the raw form.
    token = craft_jwt({"alg" => "RS256", "kid" => "ec-1"}) { |input| ecdsa_r_and_s(jwks_key(:ec), input).join }
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token)
  end

  def test_authenticate_rejects_es256_header_when_kid_names_rsa_key
    stub_jwks([rsa_jwk, ec_jwk])

    # Signed with the EC key, but the key ID is that of the RSA key.
    result = authenticate_access_token(es256_jwt(kid: "rsa-1"))
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, result

    # Signed with the RSA key.
    token = craft_jwt({"alg" => "ES256", "kid" => "rsa-1"}) { |input| openssl_signature(jwks_key(:rsa), input) }
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token)
  end

  # The keys of the two tests above have an `alg` member, so that member also
  # rejects their tokens. The keys of the two tests below have no `alg` member,
  # or an `alg` member that agrees with the token. Thus only the key type and
  # the curve can reject the tokens of this method.
  def assert_rejects_tokens_for_a_key_of_a_different_type
    # An RS256 header with the key ID of an EC key, signed with that EC key in the DER form.
    {"ec-1" => :ec, "p384-1" => :p384}.each do |kid, name|
      token = craft_jwt({"alg" => "RS256", "kid" => kid}) { |input| openssl_signature(jwks_key(name), input) }
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token), kid
    end

    # An ES256 header with the key ID of the RSA key, signed with that RSA key.
    token = craft_jwt({"alg" => "ES256", "kid" => "rsa-1"}) { |input| openssl_signature(jwks_key(:rsa), input) }
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token)

    # An ES256 header with the key ID of the P-384 key, signed with that key and with the P-256 key.
    token = craft_jwt({"alg" => "ES256", "kid" => "p384-1"}) do |input|
      ecdsa_r_and_s(jwks_key(:p384), input, size: 48).join
    end
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token)
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(es256_jwt(kid: "p384-1"))
  end

  def test_authenticate_binds_the_algorithm_to_the_key_type_when_keys_have_no_alg_member
    stub_jwks([rsa_jwk.except("alg"), ec_jwk.except("alg"), p384_jwk.except("alg")])

    assert_authenticated authenticate_access_token(rs256_jwt)
    assert_authenticated authenticate_access_token(es256_jwt)
    assert_rejects_tokens_for_a_key_of_a_different_type
  end

  def test_authenticate_binds_the_algorithm_to_the_key_type_when_alg_member_of_key_agrees_with_the_token
    stub_jwks([rsa_jwk.merge("alg" => "ES256"), ec_jwk.merge("alg" => "RS256"), p384_jwk.merge("alg" => "ES256")])

    assert_rejects_tokens_for_a_key_of_a_different_type
  end

  def test_authenticate_rejects_hs256_token_signed_with_public_key_as_secret
    stub_jwks([rsa_jwk, ec_jwk])
    rsa_public = jwks_key(:rsa).public_key
    ec_point = jwks_key(:ec).public_key.to_octet_string(:uncompressed)
    secrets = {
      "rsa-1" => [rsa_public.to_pem, rsa_public.to_der, rsa_public.n.to_s(2), rsa_jwk["n"]],
      "ec-1" => [jwks_key(:ec).public_to_pem, jwks_key(:ec).public_to_der, ec_point, ec_jwk["x"]]
    }

    secrets.each do |kid, public_key_bytes|
      public_key_bytes.each do |secret|
        ["HS256", "HS384", "HS512"].each do |alg|
          token = craft_jwt({"alg" => alg, "kid" => kid}) do |input|
            OpenSSL::HMAC.digest(alg.sub("HS", "SHA"), secret, input)
          end
          assert_invalid_token WorkOS::SessionManager::INVALID_JWT_ALGORITHM, authenticate_access_token(token)
        end
      end
    end
  end

  def test_authenticate_rejects_alg_none
    stub_jwks([rsa_jwk, ec_jwk])
    signature = rs256_jwt.split(".").last

    ["none", "None", "NONE", "nOnE"].each do |alg|
      ["rsa-1", "ec-1"].each do |kid|
        token = craft_jwt({"alg" => alg, "kid" => kid}) { "" }
        assert_invalid_token WorkOS::SessionManager::INVALID_JWT_ALGORITHM, authenticate_access_token(token), alg

        # The same token without the last period, and with the signature of a different token.
        assert_invalid_token nil, authenticate_access_token(token.delete_suffix(".")), alg
        assert_invalid_token WorkOS::SessionManager::INVALID_JWT_ALGORITHM, authenticate_access_token(token + signature), alg
      end
    end
  end

  def test_authenticate_has_no_allow_list_and_the_alg_member_of_the_key_selects_the_algorithm
    stub_jwks([rsa_jwk, ec_jwk, p384_jwk])
    tokens = {
      "RS384" => JWT.encode(user_claims, jwks_key(:rsa), "RS384", {kid: "rsa-1"}),
      "RS512" => JWT.encode(user_claims, jwks_key(:rsa), "RS512", {kid: "rsa-1"}),
      "PS256" => JWT.encode(user_claims, jwks_key(:rsa), "PS256", {kid: "rsa-1"}),
      "ES384" => JWT.encode(user_claims, jwks_key(:p384), "ES384", {kid: "p384-1"})
    }

    tokens.each do |alg, token|
      assert_equal alg, JSON.parse(Base64.urlsafe_decode64(token.split(".").first))["alg"]
      assert_empty verifier_files_with(alg), alg
    end

    # The P-384 key has the `alg` member ES384, so the SDK accepts the ES384 token.
    assert_authenticated authenticate_access_token(tokens.delete("ES384"))

    # The RSA key has the `alg` member RS256, so it cannot verify a different algorithm.
    assert_equal ["RS384", "RS512", "PS256"], tokens.keys
    tokens.each do |alg, token|
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token), alg
    end
  end

  def test_authenticate_compares_the_algorithm_name_exactly
    stub_jwks([rsa_jwk, ec_jwk])

    # Each token has a correct signature. Only the algorithm name is not correct.
    ["rs256", "Rs256", "RS256 ", " RS256", ["RS256"], {"alg" => "RS256"}, 256, true, nil].each do |alg|
      token = craft_jwt({"alg" => alg, "kid" => "rsa-1"}) { |input| openssl_signature(jwks_key(:rsa), input) }
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT_ALGORITHM, authenticate_access_token(token), alg.inspect
    end

    ["es256", "Es256", "ES256 ", ["ES256"]].each do |alg|
      token = craft_jwt({"alg" => alg, "kid" => "ec-1"}) { |input| ecdsa_r_and_s(jwks_key(:ec), input).join }
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT_ALGORITHM, authenticate_access_token(token), alg.inspect
    end

    # A header that has no `alg` member.
    token = craft_jwt({"kid" => "rsa-1"}) { |input| openssl_signature(jwks_key(:rsa), input) }
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT_ALGORITHM, authenticate_access_token(token)
  end

  def test_authenticate_rejects_token_that_has_a_crit_header
    stub_jwks([rsa_jwk, ec_jwk])
    extension = {:crit => ["urn:example:extension"], "urn:example:extension" => true}

    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(rs256_jwt(header: extension))
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(es256_jwt(header: extension))
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(rs256_jwt(header: {crit: []}))
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(es256_jwt(header: {crit: ["b64"], b64: false}))
  end

  def test_authenticate_rejects_es256_token_when_kid_names_p384_key
    stub_jwks([rsa_jwk, ec_jwk, p384_jwk])

    # A correct ES256 signature from a different key, with the key ID of the P-384 key.
    result = authenticate_access_token(es256_jwt(kid: "p384-1"))
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, result

    # Signed with the P-384 key. That signature is 96 bytes long.
    token = craft_jwt({"alg" => "ES256", "kid" => "p384-1"}) do |input|
      ecdsa_r_and_s(jwks_key(:p384), input, size: 48).join
    end
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token)
  end

  def test_authenticate_rejects_es256_token_when_p384_key_has_p256_label
    stub_jwks([rsa_jwk, ec_jwk(jwks_key(:p384), kid: "p384-1", crv: "P-256", alg: "ES256")])

    token = craft_jwt({"alg" => "ES256", "kid" => "p384-1"}) do |input|
      ecdsa_r_and_s(jwks_key(:p384), input, size: 48).join
    end
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token)
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(es256_jwt(kid: "p384-1"))
  end

  def test_authenticate_rejects_token_when_alg_member_of_key_is_a_different_algorithm
    stub_jwks([
      rsa_jwk.merge("alg" => "PS256"),
      ec_jwk.merge("alg" => "ES384"),
      rsa_jwk(jwks_key(:other_rsa), kid: "rsa-2").merge("alg" => "ES256"),
      ec_jwk(jwks_key(:other_ec), kid: "ec-2").merge("alg" => "RS256"),
      rsa_jwk(jwks_key(:other_rsa), kid: "rsa-3").merge("alg" => "rs256"),
      ec_jwk(jwks_key(:other_ec), kid: "ec-3").merge("alg" => "es256")
    ])

    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(rs256_jwt)
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(es256_jwt)
    ["rsa-2", "rsa-3"].each do |kid|
      result = authenticate_access_token(rs256_jwt(jwks_key(:other_rsa), kid: kid))
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, result, kid
    end
    ["ec-2", "ec-3"].each do |kid|
      result = authenticate_access_token(es256_jwt(jwks_key(:other_ec), kid: kid))
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, result, kid
    end
  end

  def test_authenticate_rejects_token_when_use_member_of_key_is_not_sig
    stub_jwks([rsa_jwk.merge("use" => "enc"), ec_jwk.merge("use" => "enc")])

    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(rs256_jwt)
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(es256_jwt)
  end

  def test_authenticate_rejects_token_when_the_selected_key_is_not_correct
    zero = b64url("\x00".b * 32)
    stub_jwks([
      ec_jwk.merge("kid" => "ec-not-on-curve", "y" => b64url(SecureRandom.random_bytes(32))),
      ec_jwk.merge("kid" => "ec-zero-point", "x" => zero, "y" => zero),
      ec_jwk.merge("kid" => "ec-short-x", "x" => b64url(Base64.urlsafe_decode64(ec_jwk["x"])[0, 31])),
      ec_jwk.merge("kid" => "ec-x-is-a-number", "x" => 5),
      ec_jwk.merge("kid" => "ec-not-base64", "x" => "!!!"),
      ec_jwk.merge("kid" => "ec-no-coordinates").except("x", "y"),
      rsa_jwk.merge("kid" => "rsa-not-base64", "n" => "!!!"),
      rsa_jwk.merge("kid" => "rsa-e-is-a-number", "e" => 65537),
      rsa_jwk.merge("kid" => "rsa-no-modulus").except("n"),
      rsa_jwk.merge("kid" => "rsa-empty-modulus", "n" => "")
    ])

    ["ec-not-on-curve", "ec-zero-point", "ec-short-x", "ec-x-is-a-number", "ec-not-base64", "ec-no-coordinates"].each do |kid|
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(es256_jwt(kid: kid)), kid
      assert_raises(JWT::DecodeError, kid) { @sm.decode_jwt(es256_jwt(kid: kid)) }
    end
    ["rsa-not-base64", "rsa-e-is-a-number", "rsa-no-modulus"].each do |kid|
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(rs256_jwt(kid: kid)), kid
    end
    # OpenSSL makes a key from an empty modulus on some versions and not on others.
    assert_invalid_token nil, authenticate_access_token(rs256_jwt(kid: "rsa-empty-modulus"))
  end

  def test_authenticate_rejects_unknown_kid
    stub = stub_jwks([rsa_jwk, ec_jwk])

    result = authenticate_access_token(rs256_jwt(jwks_key(:other_rsa), kid: "rsa-unknown"))
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, result
    result = authenticate_access_token(es256_jwt(jwks_key(:other_ec), kid: "ec-unknown"))
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, result
    # The key signed the token, but the key ID is not that of the key.
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(rs256_jwt(kid: "rsa-unknown"))
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(es256_jwt(kid: "ec-unknown"))

    # The cache is new, so the unknown key IDs do not cause a second request.
    assert_requested(stub, times: 1)
  end

  def test_authenticate_rejects_token_when_jwks_has_no_keys
    stub_jwks([])

    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(rs256_jwt)
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(es256_jwt)
  end

  def test_authenticate_rejects_token_without_a_string_kid
    stub_jwks([rsa_jwk, ec_jwk, rsa_jwk(kid: ""), ec_jwk(kid: "").except("kid")])

    [nil, "", 1, ["ec-1"], {"kid" => "ec-1"}].each do |kid|
      header = {"alg" => "ES256", "kid" => kid}.compact
      token = craft_jwt(header) { |input| ecdsa_r_and_s(jwks_key(:ec), input).join }
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token), kid.inspect

      header = {"alg" => "RS256", "kid" => kid}.compact
      token = craft_jwt(header) { |input| openssl_signature(jwks_key(:rsa), input) }
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token), kid.inspect
    end
  end

  def test_authenticate_rejects_token_signed_with_a_different_key_that_has_the_same_kid
    stub_jwks([rsa_jwk, ec_jwk])

    result = authenticate_access_token(rs256_jwt(jwks_key(:other_rsa)))
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT_SIGNATURE, result
    result = authenticate_access_token(es256_jwt(jwks_key(:other_ec)))
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT_SIGNATURE, result
  end

  def test_authenticate_rejects_es256_token_when_the_signature_is_changed
    stub_jwks([rsa_jwk, ec_jwk])
    header, payload, signature = es256_jwt.split(".")
    bytes = Base64.urlsafe_decode64(signature)

    [0, 31, 32, 63].each do |index|
      changed = bytes.dup
      changed.setbyte(index, changed.getbyte(index) ^ 0x01)
      result = authenticate_access_token([header, payload, b64url(changed)].join("."))
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT_SIGNATURE, result, "byte #{index}"
    end

    # r and s in the opposite sequence.
    result = authenticate_access_token([header, payload, b64url(bytes[32, 32] + bytes[0, 32])].join("."))
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT_SIGNATURE, result

    # The same signature on different claims.
    other_payload = b64url(JSON.generate(user_claims("sid" => "session_43")))
    result = authenticate_access_token([header, other_payload, signature].join("."))
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT_SIGNATURE, result
  end

  def test_authenticate_accepts_es256_signature_only_in_the_raw_form_of_64_bytes
    stub_jwks([rsa_jwk, ec_jwk])
    header = {"alg" => "ES256", "kid" => "ec-1"}
    r = s = der = nil
    correct = craft_jwt(header) do |input|
      der = jwks_key(:ec).sign(OpenSSL::Digest.new("SHA256"), input)
      r, s = OpenSSL::ASN1.decode(der).value.map { |integer| integer.value.to_s(2).rjust(32, "\x00".b) }
      r + s
    end
    assert_authenticated authenticate_access_token(correct)

    zero = "\x00".b
    signatures = {
      "empty" => "",
      "63 bytes" => (r + s)[0, 63],
      "65 bytes, one more byte at the end" => r + s + zero,
      "65 bytes, one zero byte before r" => zero + r + s,
      # ruby-jwt reads these bytes as the same r and s, and thus accepts this signature.
      "65 bytes, one zero byte before s" => r + zero + s,
      "66 bytes" => zero + r + zero + s,
      "128 bytes" => r + s + r + s,
      "DER" => der
    }
    signatures.each do |name, signature|
      token = craft_jwt(header) { signature }
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT_SIGNATURE, authenticate_access_token(token), name
    end
  end

  def test_authenticate_rejects_es256_signature_of_63_bytes_when_s_starts_with_a_zero_byte
    stub_jwks([rsa_jwk, ec_jwk])
    header = {"alg" => "ES256", "kid" => "ec-1"}
    input = [header, user_claims].map { |part| b64url(JSON.generate(part)) }.join(".")

    # ECDSA signatures are random. Sign again until s starts with a zero byte (1 in 256).
    r, s = ecdsa_r_and_s(jwks_key(:ec), input)
    100_000.times do
      break if s.getbyte(0).zero?

      r, s = ecdsa_r_and_s(jwks_key(:ec), input)
    end
    assert_equal 0, s.getbyte(0)

    assert_authenticated authenticate_access_token("#{input}.#{b64url(r + s)}")

    # Without its first byte, s is the same integer. ruby-jwt accepts this signature.
    short = r + s[1, 31]
    assert_equal 63, short.bytesize
    result = authenticate_access_token("#{input}.#{b64url(short)}")
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT_SIGNATURE, result
  end

  def test_authenticate_gets_the_jwks_again_for_an_unknown_kid_when_the_cooldown_is_over
    stub_jwks([rsa_jwk])
    # The cache is 31 seconds old.
    @sm.send(:fetch_jwks, now: Time.now - 31)
    assert_requested(:get, JWKS_URL, times: 1)

    # The API starts to use a new key.
    stub_jwks([rsa_jwk, ec_jwk])
    assert_authenticated authenticate_access_token(es256_jwt)
    assert_requested(:get, JWKS_URL, times: 2)

    # The last request is new, so one more unknown key ID does not cause a request.
    result = authenticate_access_token(es256_jwt(jwks_key(:other_ec), kid: "ec-unknown"))
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, result
    assert_authenticated authenticate_access_token(rs256_jwt)
    assert_requested(:get, JWKS_URL, times: 2)
  end

  def test_authenticate_does_not_get_the_jwks_again_for_an_unknown_kid_during_the_cooldown
    stub_jwks([rsa_jwk])
    # The cache is 10 seconds old.
    @sm.send(:fetch_jwks, now: Time.now - 10)

    stub_jwks([rsa_jwk, ec_jwk])
    3.times do
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(es256_jwt)
    end
    assert_requested(:get, JWKS_URL, times: 1)
  end

  def test_refetch_jwks_uses_the_cooldown_and_fetch_jwks_uses_the_cache_ttl
    kids = ->(jwks) { jwks["keys"].map { |jwk| jwk["kid"] } }
    start = Time.now
    stub_jwks([rsa_jwk])
    assert_equal ["rsa-1"], kids.call(@sm.send(:fetch_jwks, now: start))

    stub_jwks([rsa_jwk, ec_jwk])
    assert_equal ["rsa-1"], kids.call(@sm.send(:refetch_jwks, now: start + 29))
    assert_requested(:get, JWKS_URL, times: 1)
    assert_equal ["rsa-1", "ec-1"], kids.call(@sm.send(:refetch_jwks, now: start + 30))
    assert_requested(:get, JWKS_URL, times: 2)

    # The cache stays for 5 minutes after the last request.
    assert_equal ["rsa-1", "ec-1"], kids.call(@sm.send(:fetch_jwks, now: start + 329))
    assert_requested(:get, JWKS_URL, times: 2)
    assert_equal ["rsa-1", "ec-1"], kids.call(@sm.send(:fetch_jwks, now: start + 330))
    assert_requested(:get, JWKS_URL, times: 3)
  end

  def test_authenticate_uses_the_cached_keys_when_the_jwks_request_for_an_unknown_kid_fails
    failures = {
      "status 503" => ->(stub) { stub.to_return(status: 503, body: {"message" => "unavailable"}.to_json) },
      "timeout" => ->(stub) { stub.to_timeout },
      "TLS error" => ->(stub) { stub.to_raise(OpenSSL::SSL::SSLError.new("handshake failure")) },
      "body that is not JSON" => ->(stub) { stub.to_return(status: 200, body: "<html>maintenance</html>") },
      "empty body" => ->(stub) { stub.to_return(status: 200, body: "") },
      "document without a keys array" => ->(stub) { stub.to_return(status: 200, body: {"keys" => "none"}.to_json) }
    }

    failures.each do |name, failure|
      WebMock.reset!
      sm = WorkOS::Client.new(api_key: "sk_test_session", client_id: "client_001", max_retries: 0).session_manager
      stub_jwks([rsa_jwk])
      # The cache is 31 seconds old.
      sm.send(:fetch_jwks, now: Time.now - 31)

      failure.call(stub_request(:get, JWKS_URL))
      2.times do
        assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(es256_jwt, session_manager: sm), name
      end
      assert_authenticated authenticate_access_token(rs256_jwt, session_manager: sm)
      # The request that failed starts a new cooldown.
      assert_requested(:get, JWKS_URL, times: 2)
    end
  end

  def test_authenticate_does_not_report_a_jwks_request_failure_as_a_token_that_is_not_valid
    sm = WorkOS::Client.new(api_key: "sk_test_session", client_id: "client_001", max_retries: 0).session_manager
    sealed = sm.seal_data({"access_token" => es256_jwt}, PASSWORD)

    stub_request(:get, JWKS_URL).to_return(status: 503, body: {"message" => "unavailable"}.to_json)
    assert_raises(WorkOS::APIError) { sm.authenticate(seal_data: sealed, cookie_password: PASSWORD) }

    # A TLS failure of the JWKS request is an OpenSSL error, but it is not an error of the token.
    stub_request(:get, JWKS_URL).to_raise(OpenSSL::SSL::SSLError.new("handshake failure"))
    error = assert_raises(StandardError) { sm.authenticate(seal_data: sealed, cookie_password: PASSWORD) }
    refute_kind_of JWT::DecodeError, error

    stub_jwks([ec_jwk])
    assert_authenticated sm.authenticate(seal_data: sealed, cookie_password: PASSWORD)
  end

  def test_authenticate_rejects_token_and_does_not_cache_a_jwks_document_without_a_keys_array
    [{"keys" => "not an array"}, {"keys" => {"kid" => "rsa-1"}}, {"keys" => nil}, {}, [], "keys", nil].each do |document|
      WebMock.reset!
      sm = WorkOS::Client.new(api_key: "sk_test_session", client_id: "client_001").session_manager

      stub_request(:get, JWKS_URL).to_return(status: 200, body: document.to_json)
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(rs256_jwt, session_manager: sm), document.inspect
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(es256_jwt, session_manager: sm), document.inspect

      stub_jwks([rsa_jwk, ec_jwk])
      assert_authenticated authenticate_access_token(rs256_jwt, session_manager: sm)
      assert_authenticated authenticate_access_token(es256_jwt, session_manager: sm)
      assert_requested(:get, JWKS_URL, times: 3)
    end
  end

  def test_authenticate_rejects_token_and_does_not_cache_a_jwks_response_that_is_not_json
    document = {"keys" => [rsa_jwk, ec_jwk]}.to_json
    responses = {
      "HTML" => {status: 200, body: "<html>maintenance</html>"},
      "empty body" => {status: 200, body: ""},
      "no content" => {status: 204, body: nil},
      "JSON that is not complete" => {status: 200, body: document[0, document.size / 2]},
      "bytes that are not UTF-8" => {status: 200, body: "\xFF\xFE{".b},
      "too many levels" => {status: 200, body: ("[" * 200) + ("]" * 200)}
    }

    responses.each do |name, response|
      WebMock.reset!
      sm = WorkOS::Client.new(api_key: "sk_test_session", client_id: "client_001").session_manager

      # The first JWKS request of this client gets the response.
      stub_request(:get, JWKS_URL).to_return(response)
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(rs256_jwt, session_manager: sm), name
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(es256_jwt, session_manager: sm), name
      assert_raises(JWT::DecodeError, name) { sm.decode_jwt(rs256_jwt) }

      stub_jwks([rsa_jwk, ec_jwk])
      assert_authenticated authenticate_access_token(rs256_jwt, session_manager: sm)
      assert_authenticated authenticate_access_token(es256_jwt, session_manager: sm)
      assert_requested(:get, JWKS_URL, times: 4)
    end
  end

  def test_authenticate_reads_keys_from_the_jwks_response_and_not_from_the_token
    stub_jwks([rsa_jwk, ec_jwk])
    attacker = jwks_key(:other_ec)
    header = {"alg" => "ES256", "kid" => "ec-1", "jwk" => ec_jwk(attacker), "jku" => "https://attacker.example/jwks"}
    token = craft_jwt(header) { |input| ecdsa_r_and_s(attacker, input).join }

    assert_invalid_token WorkOS::SessionManager::INVALID_JWT_SIGNATURE, authenticate_access_token(token)
    assert_not_requested(:get, "https://attacker.example/jwks")

    # The same for a key that the token gives as a certificate chain.
    header = {
      "alg" => "ES256", "kid" => "ec-1",
      "x5c" => [Base64.strict_encode64(attacker.public_to_der)], "x5u" => "https://attacker.example/chain.pem"
    }
    token = craft_jwt(header) { |input| ecdsa_r_and_s(attacker, input).join }

    assert_invalid_token WorkOS::SessionManager::INVALID_JWT_SIGNATURE, authenticate_access_token(token)
    assert_not_requested(:get, "https://attacker.example/chain.pem")
  end

  def test_refresh_returns_refresh_success_for_es256_access_token
    old_access = es256_jwt(claims: user_claims("sid" => "session_old", "exp" => Time.now.to_i - 60))
    sealed = @sm.seal_data({"access_token" => old_access, "refresh_token" => "rt_old", "user" => {"id" => "u_1"}}, PASSWORD)
    new_access = es256_jwt(claims: user_claims("sid" => "session_new", "org_id" => "org_1"))

    stub_request(:post, "https://api.workos.com/user_management/authenticate")
      .to_return(status: 200, body: {"access_token" => new_access, "refresh_token" => "rt_new", "user" => {"id" => "u_1"}}.to_json)
    stub_jwks([rsa_jwk, ec_jwk])

    result = @sm.load(seal_data: sealed, cookie_password: PASSWORD).refresh
    assert_kind_of WorkOS::SessionManager::RefreshSuccess, result
    assert result.authenticated
    assert_equal "session_new", result.session_id
    assert_equal "org_1", result.organization_id
    assert_equal new_access, @sm.unseal_data(result.sealed_session, PASSWORD)["access_token"]
  end

  def test_authenticate_returns_expired_jwt_for_expired_es256_token
    stub_jwks([rsa_jwk, ec_jwk])
    token = es256_jwt(claims: user_claims("exp" => Time.now.to_i - 60))

    assert_invalid_token WorkOS::SessionManager::EXPIRED_JWT, authenticate_access_token(token)
  end

  def test_authenticate_rejects_es256_token_that_is_not_a_user_access_token
    stub_jwks([rsa_jwk, ec_jwk])
    token = es256_jwt(claims: user_claims("sub_type" => "agent").except("sid", "auth_time"))

    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token)
  end

  # --- The JWKS key selects the algorithm -----------------------------------
  #
  # The files of the verifier have none of the algorithm names in
  # RSA_ALGORITHMS and EC_ALGORITHMS. ruby-jwt has each of these algorithms.

  def test_authenticate_accepts_each_algorithm_that_ruby_jwt_has_for_a_key_without_an_alg_member
    stub = stub_jwks([rsa_jwk.except("alg")] + ec_jwks.map { |jwk| jwk.except("alg") })

    RSA_ALGORITHMS.each do |alg|
      assert_authenticated authenticate_access_token(signed_jwt(alg, jwks_key(:rsa), kid: "rsa-1")), alg
    end
    EC_ALGORITHMS.each do |alg, (name, _crv, size)|
      token = signed_jwt(alg, jwks_key(name), kid: alg)
      assert_equal 2 * size, Base64.urlsafe_decode64(token.split(".").last).bytesize
      assert_authenticated authenticate_access_token(token), alg
    end

    # The files of the verifier have none of these algorithm names.
    (RSA_ALGORITHMS + EC_ALGORITHMS.keys).each { |alg| assert_empty verifier_files_with(alg), alg }
    assert_requested(stub, times: 1)
  end

  def test_authenticate_accepts_each_algorithm_when_it_is_the_alg_member_of_the_key
    rsa_jwks = RSA_ALGORITHMS.map { |alg| rsa_jwk(kid: alg).merge("alg" => alg) }
    stub_jwks(rsa_jwks + ec_jwks)

    RSA_ALGORITHMS.each do |alg|
      assert_authenticated authenticate_access_token(signed_jwt(alg, jwks_key(:rsa), kid: alg)), alg
      assert_equal "session_42", @sm.decode_jwt(signed_jwt(alg, jwks_key(:rsa), kid: alg))["sid"], alg
    end
    EC_ALGORITHMS.each do |alg, (name, _crv, _size)|
      assert_authenticated authenticate_access_token(signed_jwt(alg, jwks_key(name), kid: alg)), alg
    end
  end

  def test_authenticate_accepts_rs256_token_of_an_rsa_key_of_2048_3072_and_4096_bits
    keys = {2048 => jwks_key(:rsa)}.merge(self.class.large_rsa_keys)
    stub_jwks(keys.map { |bits, key| rsa_jwk(key, kid: "rsa-#{bits}") })

    keys.each do |bits, key|
      assert_equal bits, key.n.num_bits
      assert_authenticated authenticate_access_token(rs256_jwt(key, kid: "rsa-#{bits}")), bits
    end
  end

  def test_authenticate_rejects_token_when_its_algorithm_is_not_the_alg_member_of_the_key
    rsa_jwks = RSA_ALGORITHMS.map { |alg| rsa_jwk(kid: alg).merge("alg" => alg) }
    stub_jwks(rsa_jwks)

    # Each token has a correct signature of the RSA key. Only the `alg` member of the key rejects it.
    RSA_ALGORITHMS.each do |key_alg|
      (RSA_ALGORITHMS - [key_alg]).each do |alg|
        result = authenticate_access_token(signed_jwt(alg, jwks_key(:rsa), kid: key_alg))
        assert_invalid_token WorkOS::SessionManager::INVALID_JWT, result, "#{alg} token, #{key_alg} key"
      end
    end
  end

  # The keys of this method have no `alg` member, or an `alg` member that
  # agrees with the token. Thus only the key type and the curve can reject
  # the tokens. Each signature is a correct signature of the key that the
  # token names.
  def assert_rejects_each_algorithm_for_a_key_of_a_different_type
    # The algorithm of an RSA key with the key ID of an EC key. The signature is in the DER form.
    RSA_ALGORITHMS.each do |alg|
      EC_ALGORITHMS.each do |kid, (name, _crv, _size)|
        token = craft_jwt({"alg" => alg, "kid" => kid}) { |input| openssl_signature(jwks_key(name), input, digest: digest_of(alg)) }
        assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token), "#{alg} token, #{kid} key"
      end
    end

    EC_ALGORITHMS.each_key do |alg|
      # The algorithm of an EC key with the key ID of the RSA key.
      token = craft_jwt({"alg" => alg, "kid" => "rsa-1"}) { |input| openssl_signature(jwks_key(:rsa), input, digest: digest_of(alg)) }
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token), "#{alg} token, RSA key"

      # The algorithm of an EC key with the key ID of a key on a different curve.
      EC_ALGORITHMS.except(alg).each do |kid, (name, _crv, size)|
        token = craft_jwt({"alg" => alg, "kid" => kid}) do |input|
          ecdsa_r_and_s(jwks_key(name), input, size: size, digest: digest_of(alg)).join
        end
        assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token), "#{alg} token, #{kid} key"
      end
    end
  end

  def test_authenticate_binds_each_algorithm_to_the_key_type_and_the_curve_when_keys_have_no_alg_member
    stub_jwks([rsa_jwk.except("alg")] + ec_jwks.map { |jwk| jwk.except("alg") })

    assert_rejects_each_algorithm_for_a_key_of_a_different_type
  end

  def test_authenticate_binds_each_algorithm_to_the_key_type_and_the_curve_when_alg_member_of_key_agrees_with_the_token
    (RSA_ALGORITHMS + EC_ALGORITHMS.keys).each do |alg|
      WebMock.reset!
      sm = WorkOS::Client.new(api_key: "sk_test_session", client_id: "client_001").session_manager
      # Each key says that it is a key for the algorithm of the token.
      stub_jwks([rsa_jwk.merge("alg" => alg)] + ec_jwks.map { |jwk| jwk.merge("alg" => alg) })

      EC_ALGORITHMS.each do |kid, (name, _crv, size)|
        next if kid == alg

        token = craft_jwt({"alg" => alg, "kid" => kid}) do |input|
          # The form of the signature that the algorithm of the token has.
          if RSA_ALGORITHMS.include?(alg)
            openssl_signature(jwks_key(name), input, digest: digest_of(alg))
          else
            ecdsa_r_and_s(jwks_key(name), input, size: size, digest: digest_of(alg)).join
          end
        end
        result = authenticate_access_token(token, session_manager: sm)
        assert_invalid_token WorkOS::SessionManager::INVALID_JWT, result, "#{alg} token, #{kid} key"
      end
      next if RSA_ALGORITHMS.include?(alg)

      token = craft_jwt({"alg" => alg, "kid" => "rsa-1"}) { |input| openssl_signature(jwks_key(:rsa), input, digest: digest_of(alg)) }
      result = authenticate_access_token(token, session_manager: sm)
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, result, "#{alg} token, RSA key"
    end
  end

  def test_authenticate_rejects_token_when_ec_key_has_the_label_of_a_different_curve
    labels = EC_ALGORITHMS.values.map { |_name, crv, _size| crv }
    jwks = EC_ALGORITHMS.flat_map do |alg, (name, crv, _size)|
      (labels - [crv]).map { |label| ec_jwk(jwks_key(name), kid: "#{alg}-as-#{label}", crv: label).except("alg") }
    end
    stub_jwks(jwks)

    jwks.each do |jwk|
      alg, label = jwk["kid"].split("-as-")
      name, _crv, size = EC_ALGORITHMS.fetch(alg)
      # A token with the algorithm of the curve of the key.
      token = signed_jwt(alg, jwks_key(name), kid: jwk["kid"])
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token), jwk["kid"]

      # A token with the algorithm of the curve that the key names.
      label_alg = EC_ALGORITHMS.keys.find { |candidate| EC_ALGORITHMS.fetch(candidate)[1] == label }
      token = craft_jwt({"alg" => label_alg, "kid" => jwk["kid"]}) do |input|
        ecdsa_r_and_s(jwks_key(name), input, size: size, digest: digest_of(label_alg)).join
      end
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token), jwk["kid"]
    end
  end

  # The signature of an RSA key for the signing input: RSASSA-PKCS1-v1_5 for an RS algorithm, RSASSA-PSS for a PS algorithm.
  def rsa_signature(alg, key, input)
    return openssl_signature(key, input, digest: digest_of(alg)) if alg.start_with?("RS")

    key.sign_pss(digest_of(alg), input, salt_length: :digest, mgf1_hash: digest_of(alg))
  end

  def test_authenticate_compares_the_name_of_each_algorithm_exactly
    stub_jwks([rsa_jwk.except("alg")] + ec_jwks.map { |jwk| jwk.except("alg") })

    # Each token has a correct signature. Only the algorithm name is not correct.
    RSA_ALGORITHMS.each do |alg|
      token = craft_jwt({"alg" => alg, "kid" => "rsa-1"}) { |input| rsa_signature(alg, jwks_key(:rsa), input) }
      assert_authenticated authenticate_access_token(token), alg

      [alg.downcase, alg.capitalize, "#{alg} ", " #{alg}", [alg]].each do |name|
        token = craft_jwt({"alg" => name, "kid" => "rsa-1"}) { |input| rsa_signature(alg, jwks_key(:rsa), input) }
        assert_invalid_token WorkOS::SessionManager::INVALID_JWT_ALGORITHM, authenticate_access_token(token), name.inspect
      end
    end
    EC_ALGORITHMS.each do |alg, (name, _crv, size)|
      [alg.downcase, alg.capitalize, "#{alg} ", [alg]].each do |header_alg|
        token = craft_jwt({"alg" => header_alg, "kid" => alg}) do |input|
          ecdsa_r_and_s(jwks_key(name), input, size: size, digest: digest_of(alg)).join
        end
        assert_invalid_token WorkOS::SessionManager::INVALID_JWT_ALGORITHM, authenticate_access_token(token), header_alg.inspect
      end
    end
  end

  def test_authenticate_rejects_alg_none_when_keys_have_no_alg_member_or_the_alg_member_none
    stub_jwks([
      rsa_jwk.except("alg"), ec_jwk.except("alg"),
      rsa_jwk(kid: "rsa-none").merge("alg" => "none"), ec_jwk(kid: "ec-none", alg: "none")
    ])
    signature = rs256_jwt.split(".").last

    ["none", "None", "NONE", "nOnE"].each do |alg|
      ["rsa-1", "ec-1", "rsa-none", "ec-none"].each do |kid|
        token = craft_jwt({"alg" => alg, "kid" => kid}) { "" }
        assert_invalid_token WorkOS::SessionManager::INVALID_JWT_ALGORITHM, authenticate_access_token(token), "#{alg} #{kid}"

        # The same token without the last period, and with the signature of a different token.
        assert_invalid_token nil, authenticate_access_token(token.delete_suffix(".")), "#{alg} #{kid}"
        assert_invalid_token WorkOS::SessionManager::INVALID_JWT_ALGORITHM, authenticate_access_token(token + signature), "#{alg} #{kid}"
        assert_raises(JWT::DecodeError, "#{alg} #{kid}") { @sm.decode_jwt(token) }
        assert_raises(JWT::DecodeError, "#{alg} #{kid}") { @sm.decode_jwt(token.delete_suffix(".")) }
      end
    end
  end

  def test_authenticate_rejects_hmac_token_signed_with_public_key_as_secret_when_keys_have_no_alg_member
    stub_jwks([
      rsa_jwk.except("alg"), ec_jwk.except("alg"),
      rsa_jwk(kid: "rsa-hs256").merge("alg" => "HS256"), ec_jwk(kid: "ec-hs256", alg: "HS256")
    ])
    rsa_public = jwks_key(:rsa).public_key
    ec_point = jwks_key(:ec).public_key.to_octet_string(:uncompressed)
    rsa_secrets = [rsa_public.to_pem, rsa_public.to_der, rsa_public.n.to_s(2), rsa_jwk["n"]]
    ec_secrets = [jwks_key(:ec).public_to_pem, jwks_key(:ec).public_to_der, ec_point, ec_jwk["x"]]
    secrets = {"rsa-1" => rsa_secrets, "rsa-hs256" => rsa_secrets, "ec-1" => ec_secrets, "ec-hs256" => ec_secrets}

    secrets.each do |kid, public_key_bytes|
      public_key_bytes.each do |secret|
        ["HS256", "HS384", "HS512"].each do |alg|
          token = craft_jwt({"alg" => alg, "kid" => kid}) do |input|
            OpenSSL::HMAC.digest(alg.sub("HS", "SHA"), secret, input)
          end
          assert_invalid_token WorkOS::SessionManager::INVALID_JWT_ALGORITHM, authenticate_access_token(token), "#{alg} #{kid}"
          assert_raises(JWT::DecodeError, "#{alg} #{kid}") { @sm.decode_jwt(token) }
        end
      end
    end
  end

  def test_authenticate_rejects_hmac_token_when_the_jwks_has_an_oct_key_with_the_kid_of_the_token
    secret = SecureRandom.random_bytes(64)
    pem = jwks_key(:rsa).public_key.to_pem
    oct_jwk = ->(kid, k, members = {}) { {"kty" => "oct", "kid" => kid, "k" => b64url(k)}.merge(members) }
    stub_jwks([
      oct_jwk.call("oct-1", secret),
      oct_jwk.call("oct-sig", secret, "use" => "sig"),
      oct_jwk.call("oct-HS256", secret, "alg" => "HS256"),
      oct_jwk.call("oct-HS384", secret, "alg" => "HS384"),
      oct_jwk.call("oct-HS512", secret, "alg" => "HS512"),
      # The secret is the text of the RSA public key.
      oct_jwk.call("oct-pem", pem),
      # This key has the key ID of the RSA key, and it is before the RSA key.
      oct_jwk.call("rsa-1", secret),
      rsa_jwk.except("alg")
    ])

    # Each token has a correct MAC for the `k` member of the key that it names.
    ["HS256", "HS384", "HS512"].each do |alg|
      {"oct-1" => secret, "oct-sig" => secret, "oct-#{alg}" => secret, "oct-pem" => pem, "rsa-1" => secret}.each do |kid, k|
        token = craft_jwt({"alg" => alg, "kid" => kid}) { |input| OpenSSL::HMAC.digest(alg.sub("HS", "SHA"), k, input) }
        assert_invalid_token WorkOS::SessionManager::INVALID_JWT_ALGORITHM, authenticate_access_token(token), "#{alg} #{kid}"
        assert_raises(JWT::DecodeError, "#{alg} #{kid}") { @sm.decode_jwt(token) }
      end
    end

    # A token of a public key algorithm cannot use a symmetric key.
    ["oct-1", "oct-sig", "oct-pem"].each do |kid|
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(rs256_jwt(kid: kid)), kid
      token = craft_jwt({"alg" => "RS256", "kid" => kid}) { |input| OpenSSL::HMAC.digest("SHA256", secret, input) }
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token), kid
    end

    # The symmetric key does not stop the RSA key that has the same key ID.
    assert_authenticated authenticate_access_token(rs256_jwt)
  end

  def test_authenticate_reads_no_key_for_an_unsigned_token_or_a_token_with_a_mac
    stub_jwks([rsa_jwk.except("alg")])
    # The cache is 31 seconds old, so a token that names an unknown key ID causes a JWKS request.
    @sm.send(:fetch_jwks, now: Time.now - 31)

    ["none", "HS256", "HS384", "HS512"].each do |alg|
      token = craft_jwt({"alg" => alg, "kid" => "unknown"}) { |input| OpenSSL::HMAC.digest("SHA256", "secret", input) }
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT_ALGORITHM, authenticate_access_token(token), alg
    end
    assert_requested(:get, JWKS_URL, times: 1)

    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(rs256_jwt(kid: "unknown"))
    assert_requested(:get, JWKS_URL, times: 2)
  end

  def test_authenticate_rejects_an_algorithm_that_ruby_jwt_does_not_have
    stub_jwks(unusable_jwks + [rsa_jwk.except("alg"), ec_jwk.except("alg")])

    # Each token has a correct signature of the key for a different algorithm.
    # The first names are not algorithms. A later version of ruby-jwt can have
    # the algorithms of the other names, and then the reason can change.
    {
      "RS1" => WorkOS::SessionManager::INVALID_JWT_ALGORITHM, "RS256K" => WorkOS::SessionManager::INVALID_JWT_ALGORITHM,
      "PS128" => WorkOS::SessionManager::INVALID_JWT_ALGORITHM, "ES256 K" => WorkOS::SessionManager::INVALID_JWT_ALGORITHM,
      "FUTURE512" => WorkOS::SessionManager::INVALID_JWT_ALGORITHM, "" => WorkOS::SessionManager::INVALID_JWT_ALGORITHM,
      "EdDSA" => nil, "Ed25519" => nil, "ML-DSA-65" => nil
    }.each do |alg, reason|
      token = craft_jwt({"alg" => alg, "kid" => "rsa-1"}) { |input| openssl_signature(jwks_key(:rsa), input) }
      assert_invalid_token reason, authenticate_access_token(token), alg
      token = craft_jwt({"alg" => alg, "kid" => "ec-1"}) { |input| ecdsa_r_and_s(jwks_key(:ec), input).join }
      assert_invalid_token reason, authenticate_access_token(token), alg
      assert_raises(JWT::DecodeError, alg) { @sm.decode_jwt(token) }
    end
  end

  EC_ALGORITHMS.except("ES256").each do |alg, (name, _crv, size)|
    define_method(:"test_authenticate_accepts_#{alg.downcase}_signature_only_in_the_raw_form_of_#{2 * size}_bytes") do
      stub_jwks(ec_jwks.map { |jwk| jwk.except("alg") })
      header = {"alg" => alg, "kid" => alg}
      r = s = der = nil
      correct = craft_jwt(header) do |input|
        der = openssl_signature(jwks_key(name), input, digest: digest_of(alg))
        r, s = OpenSSL::ASN1.decode(der).value.map { |integer| integer.value.to_s(2).rjust(size, "\x00".b) }
        r + s
      end
      assert_authenticated authenticate_access_token(correct)

      zero = "\x00".b
      signatures = {
        "empty" => "",
        "one byte less" => (r + s)[0, 2 * size - 1],
        "one more byte at the end" => r + s + zero,
        "one zero byte before r" => zero + r + s,
        # ruby-jwt reads these bytes as the same r and s, and thus accepts this signature.
        "one zero byte before s" => r + zero + s,
        "two more bytes" => zero + r + zero + s,
        "two signatures" => r + s + r + s,
        "DER" => der
      }
      signatures.each do |description, signature|
        token = craft_jwt(header) { signature }
        assert_invalid_token WorkOS::SessionManager::INVALID_JWT_SIGNATURE, authenticate_access_token(token), description
      end
    end
  end

  def test_authenticate_ignores_keys_that_ruby_jwt_cannot_import
    skipped = [
      ec_jwk.merge("kid" => "ec-unknown-crv", "crv" => "P-999"),
      ec_jwk.merge("kid" => "ec-crv-is-a-number", "crv" => 256),
      {"kty" => "OKP", "crv" => "Ed448", "kid" => "okp-unknown-crv", "x" => b64url(SecureRandom.random_bytes(57))},
      {"kty" => "AKP", "kid" => "akp-no-alg", "pub" => b64url(SecureRandom.random_bytes(1312))},
      {"kty" => "rsa", "kid" => "kty-lower-case", "n" => rsa_jwk["n"], "e" => rsa_jwk["e"]},
      {"kty" => ["RSA"], "kid" => "kty-is-an-array", "n" => rsa_jwk["n"], "e" => rsa_jwk["e"]},
      {"kid" => "no-kty", "n" => rsa_jwk["n"], "e" => rsa_jwk["e"]},
      {"kty" => "oct", "kid" => "oct-no-k"},
      {"kty" => "oct", "kid" => "oct-1", "k" => b64url(SecureRandom.random_bytes(32))}
    ]
    stub = stub_jwks(unusable_jwks + skipped + [rsa_jwk, ec_jwk, p384_jwk])

    # The other keys verify their tokens.
    assert_authenticated authenticate_access_token(rs256_jwt)
    assert_authenticated authenticate_access_token(es256_jwt)
    assert_authenticated authenticate_access_token(signed_jwt("ES384", jwks_key(:p384), kid: "p384-1"))

    # A token that names a key that the SDK ignores is not valid, and no error escapes.
    (unusable_jwks + skipped).each do |jwk|
      kid = jwk["kid"]
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(rs256_jwt(kid: kid)), kid
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(es256_jwt(kid: kid)), kid
      assert_raises(JWT::DecodeError, kid) { @sm.decode_jwt(es256_jwt(kid: kid)) }
    end

    assert_requested(stub, times: 1)
  end

  def test_authenticate_skips_a_key_that_it_cannot_use_when_keys_share_a_kid
    stub_jwks([
      {"kty" => "FUTURE", "kid" => "shared", "x" => false},
      {"kty" => "oct", "kid" => "shared", "k" => b64url(SecureRandom.random_bytes(32))},
      ec_jwk(kid: "shared").merge("y" => b64url(SecureRandom.random_bytes(32))).except("alg"),
      ec_jwk(kid: "shared").merge("x" => 5).except("alg"),
      ec_jwk(kid: "shared").merge("x" => "!!!").except("alg"),
      ec_jwk(kid: "shared").merge("crv" => "P-999").except("alg"),
      rsa_jwk(kid: "shared").merge("n" => "!!!").except("alg"),
      rsa_jwk(kid: "shared").merge("e" => 65537).except("alg"),
      rsa_jwk(jwks_key(:other_rsa), kid: "shared").merge("use" => "enc").except("alg"),
      rsa_jwk(jwks_key(:other_rsa), kid: "shared").merge("alg" => "RSA-OAEP"),
      ec_jwk(kid: "shared").except("alg"),
      rsa_jwk(kid: "shared").except("alg")
    ])

    # The SDK uses the first key with the key ID that can verify the algorithm of the token.
    assert_authenticated authenticate_access_token(es256_jwt(kid: "shared"))
    assert_authenticated authenticate_access_token(rs256_jwt(kid: "shared"))
    assert_authenticated authenticate_access_token(signed_jwt("PS256", jwks_key(:rsa), kid: "shared"))

    # No key with the key ID can verify these tokens.
    result = authenticate_access_token(signed_jwt("ES384", jwks_key(:p384), kid: "shared"))
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, result
    result = authenticate_access_token(rs256_jwt(jwks_key(:other_rsa), kid: "shared"))
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT_SIGNATURE, result
  end

  {
    "rsa_then_ec" => ->(rsa, ec) { [rsa, ec] },
    "ec_then_rsa" => ->(rsa, ec) { [ec, rsa] }
  }.each do |order, keys|
    define_method(:"test_authenticate_selects_key_by_key_type_when_keys_without_an_alg_member_share_a_kid_#{order}") do
      stub_jwks(keys.call(rsa_jwk(kid: "shared").except("alg"), ec_jwk(kid: "shared").except("alg")))
      assert_authenticated authenticate_access_token(rs256_jwt(kid: "shared"))
      assert_authenticated authenticate_access_token(es256_jwt(kid: "shared"))
    end
  end

  def test_authenticate_does_not_read_the_private_members_of_a_jwks_key
    private_rsa = JWT::JWK.new(jwks_key(:rsa)).export(include_private: true).transform_keys(&:to_s)
    private_ec = JWT::JWK.new(jwks_key(:ec)).export(include_private: true).transform_keys(&:to_s)
    stub_jwks([
      private_rsa.merge("kid" => "rsa-private"),
      # ruby-jwt cannot make a key from these private members.
      rsa_jwk(kid: "rsa-only-d").merge("d" => private_rsa.fetch("d")),
      rsa_jwk(kid: "rsa-d-is-a-number").merge("d" => 5, "p" => "!!!"),
      private_ec.merge("kid" => "ec-private"),
      ec_jwk(kid: "ec-d-is-a-number").merge("d" => 5),
      ec_jwk(kid: "ec-d-not-base64").merge("d" => "!!!")
    ])

    ["rsa-private", "rsa-only-d", "rsa-d-is-a-number"].each do |kid|
      assert_authenticated authenticate_access_token(rs256_jwt(kid: kid)), kid
    end
    ["ec-private", "ec-d-is-a-number", "ec-d-not-base64"].each do |kid|
      assert_authenticated authenticate_access_token(es256_jwt(kid: kid)), kid
    end
    # The SDK gives ruby-jwt a key that has no private part.
    refute_predicate @sm.send(:import_jwk, private_rsa.merge("kid" => "rsa-private"), JWT::JWA.find("RS256")), :private?
    refute_predicate @sm.send(:import_jwk, private_ec.merge("kid" => "ec-private"), JWT::JWA.find("ES256")), :private_key?
  end

  def test_decode_jwt_raises_a_decode_error_for_a_token_that_is_nil_or_has_no_header
    stub_jwks([rsa_jwk, ec_jwk])

    [nil, "", ".", "..", "a.b.c", "#{b64url("[]")}.e30.e30", "#{b64url("null")}.e30.e30"].each do |token|
      assert_raises(JWT::DecodeError, token.inspect) { @sm.decode_jwt(token) }
    end
    ["", "..", "a.b.c"].each do |token|
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token), token.inspect
    end
  end

  # Byte sequences that are not UTF-8. UTF-8 does not use the bytes 0xFF and
  # 0xC1. The byte 0xC3 starts a sequence of two bytes, but the tests put no
  # second byte after it.
  NOT_UTF8_BYTES = ["\xFF", "\xC1", "\xC3"].map { |bytes| bytes.b.freeze }.freeze

  # Build a token from the bytes of a header and the signature that the block gives for the signing input.
  # JSON.generate does not accept text that is not UTF-8, so the caller writes the JSON text of the header.
  def craft_jwt_from_header_bytes(header, claims = user_claims)
    input = "#{b64url(header)}.#{b64url(JSON.generate(claims))}"
    "#{input}.#{b64url(yield(input))}"
  end

  # Stub a JWKS response that has the byte sequence `bytes` at each place where a key has the text NOT_UTF8.
  def stub_jwks_with_bytes(keys, bytes)
    stub_request(:get, JWKS_URL).to_return(status: 200, body: {"keys" => keys}.to_json.b.gsub("NOT_UTF8", bytes))
  end

  def test_authenticate_rejects_an_algorithm_name_that_has_bytes_that_are_not_utf8
    stub_jwks([rsa_jwk.except("alg"), ec_jwk.except("alg")])
    # The key ID and the signature of a token for each algorithm.
    tokens = {
      "RS256" => ["rsa-1", ->(input) { rsa_signature("RS256", jwks_key(:rsa), input) }],
      "PS256" => ["rsa-1", ->(input) { rsa_signature("PS256", jwks_key(:rsa), input) }],
      "ES256" => ["ec-1", ->(input) { ecdsa_r_and_s(jwks_key(:ec), input).join }],
      "HS256" => ["rsa-1", ->(input) { OpenSSL::HMAC.digest("SHA256", jwks_key(:rsa).public_key.to_pem, input) }],
      "none" => ["rsa-1", ->(_input) { "" }]
    }

    tokens.each do |alg, (kid, signature)|
      # With the correct algorithm name, the token of a public key algorithm is valid.
      unless ["HS256", "none"].include?(alg)
        token = craft_jwt_from_header_bytes(%({"alg":"#{alg}","kid":"#{kid}"}), &signature)
        assert_authenticated authenticate_access_token(token), alg
      end

      # The algorithm name of each of these tokens is not UTF-8. The last name is in an array.
      NOT_UTF8_BYTES.each do |bytes|
        names = [%("#{alg}#{bytes}"), %("#{bytes}#{alg}"), %("#{bytes}"), %("#{bytes}#{bytes}"), %(["#{alg}#{bytes}"])]
        names.each do |name|
          refute_predicate name.dup.force_encoding("UTF-8"), :valid_encoding?
          token = craft_jwt_from_header_bytes(%({"alg":#{name},"kid":"#{kid}"}).b, &signature)

          assert_invalid_token WorkOS::SessionManager::INVALID_JWT_ALGORITHM, authenticate_access_token(token), name.inspect
          assert_raises(JWT::DecodeError, name.inspect) { @sm.decode_jwt(token) }
        end
      end
    end
  end

  def test_authenticate_ignores_a_jwks_member_when_its_name_has_bytes_that_are_not_utf8
    NOT_UTF8_BYTES.each do |bytes|
      WebMock.reset!
      sm = WorkOS::Client.new(api_key: "sk_test_session", client_id: "client_001").session_manager
      # The SDK and ruby-jwt read no member that has one of these names.
      unknown = {"xNOT_UTF8" => "1", "NOT_UTF8" => ["a", {"b" => 2}]}
      stub = stub_jwks_with_bytes([
        rsa_jwk.merge(unknown),
        rsa_jwk(kid: "rsa-no-alg").except("alg").merge(unknown),
        ec_jwk.merge(unknown),
        # The name of each member is not the name of a member that the SDK reads.
        rsa_jwk(kid: "rsa-no-use").except("alg", "use").merge("algNOT_UTF8" => "ES256", "useNOT_UTF8" => "enc"),
        ec_jwk(kid: "ec-no-y").except("y").merge("yNOT_UTF8" => ec_jwk["y"])
      ], bytes)

      # The key verifies its tokens, as it does without the member.
      assert_authenticated authenticate_access_token(rs256_jwt, session_manager: sm), bytes.inspect
      assert_equal "session_42", sm.decode_jwt(rs256_jwt)["sid"], bytes.inspect
      token = signed_jwt("PS256", jwks_key(:rsa), kid: "rsa-no-alg")
      assert_authenticated authenticate_access_token(token, session_manager: sm), bytes.inspect
      assert_authenticated authenticate_access_token(es256_jwt, session_manager: sm), bytes.inspect
      assert_authenticated authenticate_access_token(rs256_jwt(kid: "rsa-no-use"), session_manager: sm), bytes.inspect

      # This key has no `y` member, so the SDK ignores the key.
      token = es256_jwt(kid: "ec-no-y")
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token, session_manager: sm), bytes.inspect
      assert_raises(JWT::DecodeError, bytes.inspect) { sm.decode_jwt(token) }

      assert_requested(stub, times: 1)
    end
  end

  def test_authenticate_rejects_token_when_a_member_of_the_selected_key_has_bytes_that_are_not_utf8
    rsa = rsa_jwk.except("alg")
    ec = ec_jwk.except("alg")
    # Each key has one member that is not correct. The key ID has the name of that member.
    rsa_entries = {
      "kty" => "RSANOT_UTF8", "alg" => "RS256NOT_UTF8", "use" => "sigNOT_UTF8",
      "n" => "NOT_UTF8#{rsa["n"]}", "e" => "#{rsa["e"]}NOT_UTF8"
    }.map { |member, value| rsa.merge("kid" => "rsa-#{member}", member => value) }
    ec_entries = {
      "crv" => "P-256NOT_UTF8", "x" => "NOT_UTF8#{ec["x"]}", "y" => "#{ec["y"]}NOT_UTF8"
    }.map { |member, value| ec.merge("kid" => "ec-#{member}", member => value) }

    NOT_UTF8_BYTES.each do |bytes|
      WebMock.reset!
      sm = WorkOS::Client.new(api_key: "sk_test_session", client_id: "client_001").session_manager
      stub = stub_jwks_with_bytes(rsa_entries + ec_entries + [
        # The key that is not correct is before a correct key that has the same key ID.
        rsa.merge("kid" => "shared", "n" => "NOT_UTF8#{rsa["n"]}"), rsa.merge("kid" => "shared"),
        # The SDK does not read these members of a key.
        rsa_jwk(kid: "rsa-other-members").merge("x5t#S256" => "NOT_UTF8", "key_ops" => ["NOT_UTF8"], "d" => "NOT_UTF8"),
        rsa, ec
      ], bytes)

      # A token that names a key that is not correct is not valid, and no error escapes.
      rsa_entries.each do |jwk|
        ["RS256", "PS256", "RS384"].each do |alg|
          token = signed_jwt(alg, jwks_key(:rsa), kid: jwk["kid"])
          message = "#{alg} #{jwk["kid"]} #{bytes.inspect}"
          assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token, session_manager: sm), message
          assert_raises(JWT::DecodeError, message) { sm.decode_jwt(token) }
        end
      end
      ec_entries.each do |jwk|
        token = es256_jwt(kid: jwk["kid"])
        message = "#{jwk["kid"]} #{bytes.inspect}"
        assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token, session_manager: sm), message
        assert_raises(JWT::DecodeError, message) { sm.decode_jwt(token) }
      end

      # The other keys verify their tokens.
      assert_authenticated authenticate_access_token(rs256_jwt, session_manager: sm), bytes.inspect
      assert_authenticated authenticate_access_token(es256_jwt, session_manager: sm), bytes.inspect
      assert_authenticated authenticate_access_token(rs256_jwt(kid: "shared"), session_manager: sm), bytes.inspect
      assert_authenticated authenticate_access_token(rs256_jwt(kid: "rsa-other-members"), session_manager: sm), bytes.inspect

      assert_requested(stub, times: 1)
    end
  end

  def test_refresh_returns_refresh_success_for_access_token_of_each_algorithm
    stub_jwks([rsa_jwk.except("alg")] + ec_jwks)
    keys = {"PS256" => [jwks_key(:rsa), "rsa-1"], "RS512" => [jwks_key(:rsa), "rsa-1"], "ES384" => [jwks_key(:p384), "ES384"], "ES512" => [jwks_key(:p521), "ES512"]}

    keys.each do |alg, (key, kid)|
      old_access = signed_jwt(alg, key, kid: kid, claims: user_claims("sid" => "session_old", "exp" => Time.now.to_i - 60))
      sealed = @sm.seal_data({"access_token" => old_access, "refresh_token" => "rt_old", "user" => {"id" => "u_1"}}, PASSWORD)
      new_access = signed_jwt(alg, key, kid: kid, claims: user_claims("sid" => "session_new", "org_id" => "org_1"))
      stub_request(:post, "https://api.workos.com/user_management/authenticate")
        .to_return(status: 200, body: {"access_token" => new_access, "refresh_token" => "rt_new", "user" => {"id" => "u_1"}}.to_json)

      assert_invalid_token WorkOS::SessionManager::EXPIRED_JWT, authenticate_access_token(old_access), alg
      result = @sm.load(seal_data: sealed, cookie_password: PASSWORD).refresh
      assert_kind_of WorkOS::SessionManager::RefreshSuccess, result, alg
      assert_equal "session_new", result.session_id, alg
      assert_equal new_access, @sm.unseal_data(result.sealed_session, PASSWORD)["access_token"], alg
    end
  end

  # --- Key types and algorithms from an extension of ruby-jwt ---------------
  #
  # A gem can give ruby-jwt a key class and an algorithm that ruby-jwt does
  # not have. For example, the jwt-eddsa gem gives the OKP key type and the
  # EdDSA algorithm. The classes below do the same for the tests. A key class
  # has the methods that ruby-jwt calls to verify a token: `jwa` and
  # `verify_key`. It has no `public_key` method. A key class also has the
  # `members` method. The SDK gets the public members of a key from that
  # method. The comment of a key class shows which of these methods the class
  # does not have.
  #
  # ruby-jwt has no method that removes a key class or an algorithm. Thus the
  # names below are not the names of a real key type or of a real algorithm,
  # and no other test uses them. The SDK source code does not have the names.

  class ExtensionJwk < JWT::JWK::KeyBase
    def initialize(key, params = nil, options = {})
      super(options, key.transform_keys(&:to_sym).merge((params || {}).transform_keys(&:to_sym)))
    end
  end

  # An Ed25519 public key with the key type TEST-OKP. OpenSSL makes the key.
  class TestOkpJwk < ExtensionJwk
    KTYS = ["TEST-OKP"].freeze

    def members
      {kty: self[:kty], x: self[:x]}
    end

    def jwa
      JWT::JWA.find("TEST-EdDSA")
    end

    def verify_key
      OpenSSL::PKey.new_raw_public_key("ED25519", Base64.urlsafe_decode64(self[:x]))
    end
  end

  # The algorithm of a TEST-OKP key. OpenSSL verifies the Ed25519 signature.
  class TestEddsa
    include JWT::JWA::SigningAlgorithm

    def initialize
      @alg = "TEST-EdDSA"
    end

    def verify(data:, signature:, verification_key:)
      # The Ed25519 library of the jwt-eddsa gem raises this error for a signature that does not have 64 bytes.
      raise ArgumentError, "expected 64 byte signature, got #{signature.bytesize}" unless signature.bytesize == 64

      verification_key.verify(nil, signature, data)
    end

    register_algorithm(new)
  end

  # A symmetric key with the key type TEST-SECRET.
  class TestSecretJwk < ExtensionJwk
    KTYS = ["TEST-SECRET"].freeze

    def members
      {k: self[:k], kty: self[:kty]}
    end

    def jwa
      JWT::JWA.find("TEST-MAC")
    end

    def verify_key
      Base64.urlsafe_decode64(self[:k])
    end
  end

  # The algorithm of a TEST-SECRET key: an HMAC with SHA-256.
  class TestMac
    include JWT::JWA::SigningAlgorithm

    def initialize
      @alg = "TEST-MAC"
    end

    def verify(data:, signature:, verification_key:)
      signature == OpenSSL::HMAC.digest("SHA256", verification_key, data)
    end

    register_algorithm(new)
  end

  # An Ed25519 public key with the key type TEST-NO-MEMBERS. The key class has no `members` method.
  class TestNoMembersJwk < ExtensionJwk
    KTYS = ["TEST-NO-MEMBERS"].freeze

    def jwa
      JWT::JWA.find("TEST-EdDSA")
    end

    def verify_key
      OpenSSL::PKey.new_raw_public_key("ED25519", Base64.urlsafe_decode64(self[:x]))
    end
  end

  # A key class with the key type TEST-BROKEN. Its `members` method raises an error for each key.
  # The error class is not a class of Ruby, of ruby-jwt or of OpenSSL. The key class has no other method.
  class TestBrokenJwk < ExtensionJwk
    KTYS = ["TEST-BROKEN"].freeze

    class Error < StandardError; end

    def members
      raise Error, "The key class cannot read the key"
    end
  end

  # The JWKS form of an Ed25519 public key with the key type of the extension.
  def extension_jwk(key, kid: "ext-1")
    {"kty" => "TEST-OKP", "kid" => kid, "x" => b64url(key.raw_public_key)}
  end

  # A token with the algorithm of the extension and the Ed25519 signature of the key.
  def extension_jwt(key, kid: "ext-1")
    craft_jwt({"alg" => "TEST-EdDSA", "kid" => kid}) { |input| key.sign(nil, input) }
  end

  def test_authenticate_accepts_a_key_type_and_an_algorithm_from_an_extension_of_ruby_jwt
    key = OpenSSL::PKey.generate_key("ED25519")
    stub = stub_jwks([
      extension_jwk(key),
      extension_jwk(key, kid: "ext-alg").merge("alg" => "TEST-EdDSA", "use" => "sig"),
      rsa_jwk.except("alg"), ec_jwk.except("alg")
    ])

    ["ext-1", "ext-alg"].each do |kid|
      token = extension_jwt(key, kid: kid)
      assert_authenticated authenticate_access_token(token), kid
      assert_equal "session_42", @sm.decode_jwt(token)["sid"], kid
    end
    assert_authenticated authenticate_access_token(rs256_jwt)
    assert_authenticated authenticate_access_token(es256_jwt)

    # The signature of a different key, and a signature that no key makes.
    other_key = OpenSSL::PKey.generate_key("ED25519")
    [extension_jwt(other_key), craft_jwt({"alg" => "TEST-EdDSA", "kid" => "ext-1"}) { "\x00".b * 64 }].each do |token|
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT_SIGNATURE, authenticate_access_token(token)
      assert_raises(JWT::VerificationError) { @sm.decode_jwt(token) }
    end

    # ruby-jwt has one algorithm for the key type of the extension. This is not the algorithm of a different key type.
    ["rsa-1", "ec-1"].each do |kid|
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(extension_jwt(key, kid: kid)), kid
    end
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(rs256_jwt(kid: "ext-1"))
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(es256_jwt(kid: "ext-1"))

    # The SDK compares the algorithm name exactly.
    token = craft_jwt({"alg" => "test-eddsa", "kid" => "ext-1"}) { |input| key.sign(nil, input) }
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT_ALGORITHM, authenticate_access_token(token)

    assert_requested(stub, times: 1)
  end

  def test_authenticate_skips_a_key_when_openssl_raises_an_error_for_the_key
    key = OpenSSL::PKey.generate_key("ED25519")
    # An Ed25519 public key has 32 bytes. OpenSSL raises an error for this key of 31 bytes.
    # The key class does not catch the error.
    short_jwk = extension_jwk(key, kid: "shared").merge("x" => b64url(key.raw_public_key[0, 31]))
    assert_raises(OpenSSL::PKey::PKeyError) { JWT::JWK.import(short_jwk).verify_key }
    stub_jwks([short_jwk, extension_jwk(key, kid: "shared"), short_jwk.merge("kid" => "short")])

    # The key that OpenSSL cannot read does not stop the correct key that has the same key ID.
    assert_authenticated authenticate_access_token(extension_jwt(key, kid: "shared"))

    # A token that names only the key that OpenSSL cannot read is not valid, and no error escapes.
    token = extension_jwt(key, kid: "short")
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token)
    assert_raises(JWT::DecodeError) { @sm.decode_jwt(token) }
  end

  def test_authenticate_skips_a_key_when_the_key_class_raises_an_error_for_the_key
    key = OpenSSL::PKey.generate_key("ED25519")
    # The `x` member of this key is not Base64. The key class does not catch the ArgumentError of the Base64 decoder.
    not_base64_jwk = extension_jwk(key, kid: "shared").merge("x" => "!!!")
    assert_raises(ArgumentError) { JWT::JWK.import(not_base64_jwk).verify_key }
    # The key class of this key raises an error of its own class.
    broken_jwk = {"kty" => "TEST-BROKEN", "kid" => "shared", "x" => b64url(key.raw_public_key)}
    assert_raises(TestBrokenJwk::Error) { JWT::JWK.import(broken_jwk).members }
    stub_jwks([not_base64_jwk, broken_jwk, extension_jwk(key, kid: "shared"), broken_jwk.merge("kid" => "broken")])

    # The keys that a key class cannot read do not stop the correct key that has the same key ID.
    assert_authenticated authenticate_access_token(extension_jwt(key, kid: "shared"))

    # A token that names only a key that the key class cannot read is not valid, and no error escapes.
    token = extension_jwt(key, kid: "broken")
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token)
    assert_raises(JWT::DecodeError) { @sm.decode_jwt(token) }
  end

  def test_authenticate_rejects_token_when_the_key_class_has_no_members_method
    key = OpenSSL::PKey.generate_key("ED25519")
    no_members_jwk = {"kty" => "TEST-NO-MEMBERS", "kid" => "no-members", "x" => b64url(key.raw_public_key)}
    assert_raises(NoMethodError) { JWT::JWK.import(no_members_jwk).members }
    stub_jwks([no_members_jwk, no_members_jwk.merge("kid" => "shared"), extension_jwk(key, kid: "shared"), rsa_jwk])

    # ruby-jwt verifies the signature of this token when it gets the key.
    token = extension_jwt(key, kid: "no-members")
    input, _dot, signature = token.rpartition(".")
    assert JWT::JWK.import(no_members_jwk).verify(data: input, signature: Base64.urlsafe_decode64(signature))

    # The SDK cannot get the public members of the key, so it does not use the key.
    # The token is not valid, and no error escapes.
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token)
    assert_raises(JWT::DecodeError) { @sm.decode_jwt(token) }
    # A token that has the algorithm of a different key type is also not valid.
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(rs256_jwt(kid: "no-members"))

    # The key does not stop the correct key that has the same key ID. The other keys verify their tokens.
    assert_authenticated authenticate_access_token(extension_jwt(key, kid: "shared"))
    assert_authenticated authenticate_access_token(rs256_jwt)
  end

  def test_authenticate_rejects_token_when_ruby_jwt_or_an_extension_raises_an_argument_error
    key = OpenSSL::PKey.generate_key("ED25519")
    # The `x` member of this key is not Base64. The key class does not catch the ArgumentError of the Base64 decoder.
    not_base64_jwk = extension_jwk(key, kid: "ext-not-base64").merge("x" => "!!!")
    assert_raises(ArgumentError) { JWT::JWK.import(not_base64_jwk).verify_key }
    stub_jwks([not_base64_jwk, extension_jwk(key), rsa_jwk])

    token = extension_jwt(key, kid: "ext-not-base64")
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token)
    assert_raises(JWT::DecodeError) { @sm.decode_jwt(token) }

    # The algorithm of the extension raises an ArgumentError for a signature that does not have 64 bytes.
    [0, 63, 65].each do |size|
      token = craft_jwt({"alg" => "TEST-EdDSA", "kid" => "ext-1"}) { |input| (key.sign(nil, input) * 2)[0, size] }
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token), size
      assert_raises(JWT::DecodeError, size.to_s) { @sm.decode_jwt(token) }
    end

    # ruby-jwt raises an ArgumentError for a token that is not a String.
    [123, 1.5, true, ["a"], {"a" => 1}].each do |not_a_string|
      assert_raises(ArgumentError, not_a_string.inspect) { JWT.decode(not_a_string, nil, false) }
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(not_a_string), not_a_string.inspect
      assert_raises(JWT::DecodeError, not_a_string.inspect) { @sm.decode_jwt(not_a_string) }
    end

    # The other keys verify their tokens.
    assert_authenticated authenticate_access_token(extension_jwt(key))
    assert_authenticated authenticate_access_token(rs256_jwt)
  end

  def test_authenticate_never_uses_a_symmetric_key_from_an_extension_of_ruby_jwt
    secret = SecureRandom.random_bytes(32)
    secret_jwk = {"kty" => "TEST-SECRET", "kid" => "secret-1", "k" => b64url(secret)}
    stub_jwks([secret_jwk, secret_jwk.merge("kid" => "secret-alg", "alg" => "TEST-MAC", "use" => "sig"), rsa_jwk])

    ["secret-1", "secret-alg"].each do |kid|
      # The token has a correct MAC for the `k` member of the key that it names.
      # ruby-jwt verifies this MAC when it gets the key.
      mac = nil
      token = craft_jwt({"alg" => "TEST-MAC", "kid" => kid}) { |input| mac = OpenSSL::HMAC.digest("SHA256", secret, input) }
      assert JWT::JWK.import(secret_jwk).verify(data: token.rpartition(".").first, signature: mac), kid

      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(token), kid
      assert_raises(JWT::DecodeError, kid) { @sm.decode_jwt(token) }
    end

    assert_authenticated authenticate_access_token(rs256_jwt)
  end

  def test_authenticate_rejects_token_when_openssl_raises_an_error_in_the_verification
    stub_jwks([rsa_jwk.except("alg")])
    rs512 = signed_jwt("RS512", jwks_key(:rsa), kid: "rsa-1")
    assert_authenticated authenticate_access_token(rs512)

    # Until the `ensure` clause, `OpenSSL::Digest.new` raises an OpenSSL error for the SHA-512 digest.
    # ruby-jwt does not catch this error.
    OpenSSL::Digest.singleton_class.define_method(:new) do |name, *arguments|
      raise OpenSSL::Digest::DigestError, "Digest initialization failed" if name.to_s.casecmp?("SHA512")

      super(name, *arguments)
    end
    begin
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT, authenticate_access_token(rs512)
      assert_raises(JWT::DecodeError) { @sm.decode_jwt(rs512) }
      # A token that uses a different digest is valid.
      assert_authenticated authenticate_access_token(rs256_jwt)
    ensure
      OpenSSL::Digest.singleton_class.remove_method(:new)
    end

    assert_authenticated authenticate_access_token(rs512)
  end

  # --- Session constructor validation ---------------------------------------

  def test_session_load_requires_cookie_password
    assert_raises(ArgumentError) { @sm.load(seal_data: "x", cookie_password: nil) }
    assert_raises(ArgumentError) { @sm.load(seal_data: "x", cookie_password: "") }
  end

  # --- BYO encryptor ---------------------------------------------------------

  def test_custom_encryptor_is_used_for_seal_and_unseal
    custom = Object.new
    def custom.seal(data, _key)
      Base64.strict_encode64(JSON.generate(data))
    end

    def custom.unseal(sealed, _key)
      JSON.parse(Base64.decode64(sealed))
    end

    sm = WorkOS::Client.new(api_key: "sk_test_enc", client_id: "client_enc")
      .session_manager(encryptor: custom)

    sealed = sm.seal_data({"a" => 1}, PASSWORD)
    assert_equal({"a" => 1}, JSON.parse(Base64.decode64(sealed)))
    assert_equal({"a" => 1}, sm.unseal_data(sealed, PASSWORD))
  end

  def test_custom_encryptor_authenticate_round_trip
    custom = Object.new

    def custom.seal(data, _key)
      Base64.strict_encode64(data.is_a?(String) ? data : JSON.generate(data))
    end

    def custom.unseal(sealed, _key)
      JSON.parse(Base64.decode64(sealed))
    end

    sm = WorkOS::Client.new(api_key: "sk_test_enc2", client_id: "client_enc2")
      .session_manager(encryptor: custom)

    rsa, pub = signing_key_pair
    access_token = make_jwt({"sid" => "s_custom", "org_id" => "org_c", "exp" => Time.now.to_i + 60}, rsa)
    sealed = sm.seal_data({"access_token" => access_token, "user" => {"id" => "u_c"}}, PASSWORD)

    stub_request(:get, "https://api.workos.com/sso/jwks/client_enc2")
      .to_return(status: 200, body: jwks_payload(pub).to_json)

    result = sm.authenticate(seal_data: sealed, cookie_password: PASSWORD)
    assert_kind_of WorkOS::SessionManager::AuthSuccess, result
    assert_equal "s_custom", result.session_id
  end

  private

  def legacy_v6_seal(data, key)
    cipher = OpenSSL::Cipher.new("aes-256-gcm").encrypt
    iv = SecureRandom.random_bytes(12)
    cipher.key = key
    cipher.iv = iv
    ciphertext = cipher.update(JSON.generate(data)) + cipher.final

    Base64.encode64(iv + ciphertext + cipher.auth_tag)
  end
end
