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
  # The SDK accepts RS256 and ES256 tokens. The `kid` header selects the JWKS
  # key. The SDK ignores the keys that it cannot use.

  JWKS_URL = "https://api.workos.com/sso/jwks/client_001"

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
      p384: OpenSSL::PKey::EC.generate("secp384r1")
    }.freeze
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

  # Keys of types that the SDK cannot use: Ed25519, ML-DSA and a type that does not exist.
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

  # Build a token from a header and the signature that the block gives for the signing input.
  def craft_jwt(header, claims = user_claims)
    input = [header, claims].map { |part| b64url(JSON.generate(part)) }.join(".")
    "#{input}.#{b64url(yield(input))}"
  end

  # The signature that OpenSSL makes with SHA-256. For an EC key, it is in the DER form.
  def openssl_signature(key, input)
    key.sign(OpenSSL::Digest.new("SHA256"), input)
  end

  # r and s of an ECDSA signature with SHA-256, each as a string of `size` bytes.
  def ecdsa_r_and_s(key, input, size: 32)
    der = openssl_signature(key, input)
    OpenSSL::ASN1.decode(der).value.map { |integer| integer.value.to_s(2).rjust(size, "\x00".b) }
  end

  def stub_jwks(keys)
    stub_request(:get, JWKS_URL).to_return(status: 200, body: {"keys" => keys}.to_json)
  end

  def authenticate_access_token(access_token, session_manager: @sm)
    sealed = session_manager.seal_data({"access_token" => access_token}, PASSWORD)
    session_manager.authenticate(seal_data: sealed, cookie_password: PASSWORD)
  end

  def assert_authenticated(result)
    assert_kind_of WorkOS::SessionManager::AuthSuccess, result
    assert result.authenticated
    assert_equal "session_42", result.session_id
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

  def test_jwk_algorithms_is_a_fixed_list_of_rs256_and_es256
    assert_equal ["RS256", "ES256"], WorkOS::SessionManager::JWK_ALGORITHMS
    assert_predicate WorkOS::SessionManager::JWK_ALGORITHMS, :frozen?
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
    assert_invalid_token WorkOS::SessionManager::INVALID_JWT_ALGORITHM, authenticate_access_token(token)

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

  def test_authenticate_rejects_algorithms_that_are_not_in_the_allow_list
    stub_jwks([rsa_jwk, ec_jwk, p384_jwk])
    tokens = {
      "RS384" => JWT.encode(user_claims, jwks_key(:rsa), "RS384", {kid: "rsa-1"}),
      "RS512" => JWT.encode(user_claims, jwks_key(:rsa), "RS512", {kid: "rsa-1"}),
      "PS256" => JWT.encode(user_claims, jwks_key(:rsa), "PS256", {kid: "rsa-1"}),
      "ES384" => JWT.encode(user_claims, jwks_key(:p384), "ES384", {kid: "p384-1"})
    }

    tokens.each do |alg, token|
      assert_equal alg, JSON.parse(Base64.urlsafe_decode64(token.split(".").first))["alg"]
      assert_invalid_token WorkOS::SessionManager::INVALID_JWT_ALGORITHM, authenticate_access_token(token), alg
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
