# frozen_string_literal: true

# @oagen-ignore-file
# Hand-maintained session-cookie helpers (H04-H07, H13):
#   - SessionManager#load(seal_data:, cookie_password:)  -> Session (H04)
#   - SessionManager#authenticate / #refresh             -> inline convenience (H05)
#   - SessionManager#seal_data / #unseal_data            -> raw seal/unseal (H06)
#   - SessionManager#seal_session_from_auth_response     -> H07
#   - Session#authenticate / #refresh / #get_logout_url
#
# Symmetric encryption: AES-256-GCM by default. Users may supply a custom
# encryptor (any object responding to `seal(data, key)` and `unseal(sealed, key)`)
# for compatibility with other sealing formats (e.g. Iron/Next.js).

require "json"
require "jwt"
require "openssl"

module WorkOS
  # Manages sealed-session lifecycle: loading, authenticating, refreshing,
  # and sealing sessions from authentication responses.
  #
  # @example Load and authenticate a session
  #   session = client.session_manager.load(
  #     seal_data: cookies["wos-session"],
  #     cookie_password: ENV["COOKIE_PASSWORD"]
  #   )
  #   result = session.authenticate
  #
  # @example Seal a session from an auth response
  #   sealed = client.session_manager.seal_session_from_auth_response(
  #     access_token: response.access_token,
  #     refresh_token: response.refresh_token,
  #     cookie_password: ENV["COOKIE_PASSWORD"]
  #   )
  class SessionManager
    # The signature algorithms that the SDK accepts for an access token.
    # The list is fixed. The SDK does not take it from the token, from the
    # JWKS or from the caller.
    JWK_ALGORITHMS = ["RS256", "ES256"].freeze

    # The key type, and for an EC key the curve, that each algorithm uses.
    JWK_ALGORITHM_KEYS = {
      "RS256" => {"kty" => "RSA"}.freeze,
      "ES256" => {"kty" => "EC", "crv" => "P-256"}.freeze
    }.freeze

    # The public members that the SDK reads from a key of each type.
    JWK_PUBLIC_MEMBERS = {
      "RSA" => ["n", "e"].freeze,
      "EC" => ["crv", "x", "y"].freeze
    }.freeze

    # A JWS ES256 signature is r || s: two integers of 32 bytes each
    # (RFC 7518, section 3.4).
    ES256_SIGNATURE_BYTES = 64

    # Seconds that the SDK keeps a JWKS before it gets a new one.
    JWKS_CACHE_TTL = 300

    # Minimum seconds between a JWKS request and the subsequent JWKS request
    # that an unknown key ID causes.
    JWKS_REFETCH_COOLDOWN = 30

    private_constant :JWK_ALGORITHM_KEYS, :JWK_PUBLIC_MEMBERS, :ES256_SIGNATURE_BYTES,
      :JWKS_CACHE_TTL, :JWKS_REFETCH_COOLDOWN

    # H04 success / failure shapes — kept minimal & frozen.
    class AuthSuccess
      RESERVED_KEYS = [
        :authenticated, :reason, :session_id, :organization_id, :role, :roles,
        :permissions, :entitlements, :user, :impersonator, :feature_flags
      ].freeze

      attr_reader(*RESERVED_KEYS)

      def initialize(
        authenticated:,
        session_id:, organization_id:, role:, roles:, permissions:, entitlements:, user:, impersonator:, feature_flags:, reason: nil,
        custom_claims: nil
      )
        @authenticated = authenticated
        @reason = reason
        @session_id = session_id
        @organization_id = organization_id
        @role = role
        @roles = roles
        @permissions = permissions
        @entitlements = entitlements
        @user = user
        @impersonator = impersonator
        @feature_flags = feature_flags
        @custom_claims = normalize_custom_claims(custom_claims)
        define_custom_claim_readers(@custom_claims)
      end

      def [](key)
        sym_key = key.to_sym
        return public_send(sym_key) if RESERVED_KEYS.include?(sym_key)

        @custom_claims[sym_key]
      end

      def to_h
        RESERVED_KEYS.to_h { |key| [key, public_send(key)] }.merge(@custom_claims)
      end

      private

      def define_custom_claim_readers(claims)
        claims.each_key do |key|
          next if respond_to?(key)

          define_singleton_method(key) { @custom_claims[key] }
        end
      end

      def normalize_custom_claims(custom_claims)
        return {} if custom_claims.nil?
        raise ArgumentError, "claim_extractor must return a Hash" unless custom_claims.is_a?(Hash)

        claims = custom_claims.each_with_object({}) do |(key, value), memo|
          sym_key = key.to_sym
          if RESERVED_KEYS.include?(sym_key)
            raise ArgumentError, "claim_extractor cannot overwrite reserved key #{sym_key.inspect}"
          end

          memo[sym_key] = value
        end
        claims.freeze
      end
    end
    AuthError = Struct.new(:authenticated, :reason)

    RefreshSuccess = Struct.new(
      :authenticated, :sealed_session, :session_id, :organization_id, :role,
      :roles, :permissions, :entitlements, :user, :impersonator, :feature_flags
    )
    RefreshError = Struct.new(:authenticated, :reason, :sealed_session)

    # Failure reason constants
    NO_SESSION_COOKIE_PROVIDED = "no_session_cookie_provided"
    INVALID_SESSION_COOKIE = "invalid_session_cookie"
    INVALID_JWT = "invalid_jwt"
    INVALID_JWT_ALGORITHM = "invalid_jwt_algorithm"
    INVALID_JWT_SIGNATURE = "invalid_jwt_signature"
    EXPIRED_JWT = "expired_jwt"

    # @param client [WorkOS::Client]
    # @param encryptor [#seal, #unseal] Optional custom encryptor. Defaults to
    #   {WorkOS::Encryptors::AesGcm}. A custom encryptor must respond to
    #   `seal(data, key) -> String` and `unseal(sealed_string, key) -> Hash`.
    def initialize(client, encryptor: nil)
      @client = client
      @encryptor = encryptor || Encryptors::AesGcm.new
      @jwks_cache = nil
      @jwks_cache_at = nil
      @jwks_requested_at = nil
      @jwks_mutex = Mutex.new
    end

    attr_reader :client

    # H04 — Load a Session object from a sealed cookie.
    def load(seal_data:, cookie_password:)
      Session.new(self, seal_data: seal_data, cookie_password: cookie_password)
    end

    # H05 — Inline convenience: authenticate without manual Session construction.
    def authenticate(seal_data:, cookie_password:, include_expired: false, &claim_extractor)
      load(seal_data: seal_data, cookie_password: cookie_password).authenticate(include_expired: include_expired, &claim_extractor)
    end

    # H05 — Inline convenience: refresh without manual Session construction.
    def refresh(seal_data:, cookie_password:, organization_id: nil)
      load(seal_data: seal_data, cookie_password: cookie_password)
        .refresh(organization_id: organization_id)
    end

    # H06 — Raw seal: encrypt arbitrary data with a key string.
    # Delegates to the configured encryptor (default: AES-256-GCM).
    def seal_data(data, key)
      validate_cookie_password!(key)
      @encryptor.seal(data, key)
    end

    # H06 — Raw unseal: returns parsed JSON (Hash) or raw string if not JSON.
    # Delegates to the configured encryptor (default: AES-256-GCM).
    def unseal_data(sealed, key)
      validate_cookie_password!(key)
      @encryptor.unseal(sealed, key)
    end

    # H07 — Build a sealed session string directly from auth-response fields.
    def seal_session_from_auth_response(access_token:, refresh_token:, cookie_password:, user: nil, impersonator: nil)
      payload = {"access_token" => access_token, "refresh_token" => refresh_token}
      payload["user"] = user if user
      payload["impersonator"] = impersonator if impersonator
      # Delegates to seal_data, which calls validate_cookie_password!; no need
      # to validate here too.
      seal_data(payload, cookie_password)
    end

    # Verify an access-token JWT against the WorkOS JWKS for this client.
    # Used by Session#authenticate; exposed publicly for advanced cases.
    #
    # The token must use RS256 or ES256 ({JWK_ALGORITHMS}). The `kid` header
    # of the token selects the JWKS key. That key must be an RSA key for
    # RS256 and an EC P-256 key for ES256. The SDK ignores all other keys in
    # the JWKS, also keys of a type that it does not know. A token that has a
    # `crit` header is not valid, because the SDK implements no header
    # extension (RFC 7515, section 4.1.11).
    #
    # The `iss` claim is only checked when the client was built with
    # `jwt_issuer:` (a String or an Array of accepted issuers).
    #
    # NOTE on iss/aud/required_claims: by default this method does not
    # enforce iss, aud, or required_claims. workos-node's `jose` call and
    # workos-php's `isset($exp) && $exp < time()` accept exp-less tokens, and
    # cross-SDK parity is required for the planned coordinated hardening of
    # these claims. See commit 9ce069f for the rationale behind dropping the
    # required_claims: ['exp'] tightening that was considered here.
    def decode_jwt(access_token, verify_expiration: true)
      jwks = fetch_jwks
      options = {
        algorithms: JWK_ALGORITHMS,
        verify_aud: false,
        verify_expiration: verify_expiration
      }
      unless client.jwt_issuer.nil?
        options[:iss] = client.jwt_issuer
        options[:verify_iss] = true
      end
      verify_jwt(access_token, options, jwks)
    end

    private

    # Verify the signature and the claims of a token. Return the claims.
    def verify_jwt(access_token, options, jwks)
      # The block gives ruby-jwt the one key that can verify this token.
      # ruby-jwt then verifies the signature and the claims.
      claims, _header = JWT.decode(access_token, nil, true, options) do |header|
        verification_key(header, access_token, jwks)
      end
      claims
    rescue OpenSSL::OpenSSLError => e
      # ruby-jwt does not catch all OpenSSL errors. A key or a signature that
      # OpenSSL cannot use makes the token not valid.
      raise JWT::DecodeError, "Could not verify the token (#{e.class})"
    end

    # Give the public key that can verify a token. ruby-jwt calls this method
    # with the header of the token before it verifies the signature, so the
    # header is not trusted data. Each failure raises a JWT::DecodeError,
    # which Session#authenticate reports as a token that is not valid.
    def verification_key(header, access_token, jwks)
      raise JWT::DecodeError, "Token header not a JSON object" unless header.is_a?(Hash)
      # The SDK implements no header extension, so it cannot obey a `crit`
      # header (RFC 7515, section 4.1.11).
      raise JWT::DecodeError, "Unsupported critical header parameter (crit)" if header.key?("crit")

      algorithm = header["alg"]
      # ruby-jwt compares algorithm names without case. This comparison is exact.
      raise JWT::IncorrectAlgorithm, "Expected a different algorithm" unless JWK_ALGORITHMS.include?(algorithm)

      kid = header["kid"]
      raise JWT::DecodeError, "No key id (kid) found from token headers" unless kid.is_a?(String) && !kid.empty?

      key = import_jwk(find_jwk(jwks, kid, algorithm))

      # ruby-jwt reads the first 32 bytes of an ES256 signature as r and all
      # subsequent bytes as s, so it also accepts some signatures that are
      # not 64 bytes long.
      if algorithm == "ES256" && JWT::EncodedToken.new(access_token).signature.bytesize != ES256_SIGNATURE_BYTES
        raise JWT::VerificationError, "Signature verification failed"
      end

      key
    end

    # Find the JWKS key that has this key ID and can verify this algorithm.
    #
    # If no cached key has the key ID, the key can be newer than the cache.
    # The SDK then gets the JWKS again (see #refetch_jwks).
    def find_jwk(jwks, kid, algorithm)
      with_kid = ->(key_set) { key_set["keys"].select { |jwk| jwk["kid"] == kid } }
      keys = with_kid.call(jwks)
      keys = with_kid.call(refetch_jwks) if keys.empty?
      raise JWT::DecodeError, "Could not find public key for kid #{kid}" if keys.empty?

      keys.find { |jwk| jwk_for_algorithm?(jwk, algorithm) } ||
        raise(JWT::DecodeError, "The public key for kid #{kid} cannot verify #{algorithm}")
    end

    # Each algorithm is bound to one key type: RS256 to an RSA key and ES256
    # to an EC P-256 key. If the key has an `alg` member, it must be the
    # algorithm of the token. If the key has a `use` member, it must be `sig`.
    # ruby-jwt does not do all these checks in all its versions.
    def jwk_for_algorithm?(jwk, algorithm)
      JWK_ALGORITHM_KEYS.fetch(algorithm).all? { |member, value| jwk[member] == value } &&
        [nil, algorithm].include?(jwk["alg"]) &&
        [nil, "sig"].include?(jwk["use"])
    end

    # Make an OpenSSL public key from the public members of a JWK. The SDK
    # reads no other member, so a member that it does not use cannot make the
    # key fail. A key that is not correct raises a JWT::JWKError, which is a
    # JWT::DecodeError.
    def import_jwk(jwk)
      members = JWK_PUBLIC_MEMBERS.fetch(jwk["kty"])
      raise JWT::JWKError, "Key format is invalid for #{jwk["kty"]}" unless members.all? { |member| jwk[member].is_a?(String) }

      JWT::JWK.import(jwk.slice("kty", "kid", *members)).verify_key
    rescue OpenSSL::OpenSSLError
      # ruby-jwt before 3.3.1 does not catch the OpenSSL error for some keys
      # that are not correct (for example an EC point that is not on the curve).
      raise JWT::JWKError, "Key format is invalid for #{jwk["kty"]}"
    end

    # Validate a cookie_password is non-empty and at least the minimum
    # byte length required by Session::MIN_COOKIE_PASSWORD_BYTES (32).
    # Defense-in-depth — Session#initialize enforces the same invariant
    # on the load path; this guards the inline #seal_data / #unseal_data
    # entry points.
    def validate_cookie_password!(key)
      raise ArgumentError, "cookie_password is required" if key.nil? || key.empty?
      raise ArgumentError, "cookie_password must be at least #{Session::MIN_COOKIE_PASSWORD_BYTES} bytes" if key.bytesize < Session::MIN_COOKIE_PASSWORD_BYTES
    end

    # Cached JWKS fetch (5-minute TTL, thread-safe).
    def fetch_jwks(now: Time.now)
      @jwks_mutex.synchronize do
        return @jwks_cache if @jwks_cache && @jwks_cache_at && (now - @jwks_cache_at) < JWKS_CACHE_TTL

        request_jwks(now)
      end
    end

    # Get the JWKS again because a token names a key ID that the cache does
    # not have. The SDK does this only if the last JWKS request is older than
    # the cooldown. Thus unknown key IDs cannot cause a JWKS request for each
    # token. If the request fails, the SDK continues to use the cached keys.
    def refetch_jwks(now: Time.now)
      @jwks_mutex.synchronize do
        return request_jwks(now) unless @jwks_cache
        return @jwks_cache if (now - @jwks_requested_at) < JWKS_REFETCH_COOLDOWN

        begin
          request_jwks(now)
        rescue
          @jwks_cache
        end
      end
    end

    # Get the JWKS from the API and put it in the cache. Call this method
    # only while the thread holds the mutex.
    #
    # The SDK reads the JWKS as raw JSON. The generated JwksResponse model
    # has only the members of an RSA key, so it cannot hold other key types.
    # The cache keeps each key as the API sent it. A key that the SDK cannot
    # use is not an error: only a token that names such a key is not valid.
    #
    # A response body that is not a JWKS document raises a JWT::JWKError,
    # which is a JWT::DecodeError. A request that fails raises the error
    # that the client gives for it (for example WorkOS::APIError).
    def request_jwks(now)
      @jwks_requested_at = now
      response = @client.request(
        method: :get,
        path: "/sso/jwks/#{WorkOS::Util.encode_path(@client.client_id)}",
        auth: true
      )
      document = begin
        JSON.parse(response.body.to_s)
      rescue JSON::ParserError
        # A body that is not JSON has no keys array.
        nil
      end
      keys = document["keys"] if document.is_a?(Hash)
      # The SDK does not put this response in the cache, so the subsequent
      # token causes a new request.
      raise JWT::JWKError, "The JWKS response has no keys array" unless keys.is_a?(Array)

      @jwks_cache_at = now
      @jwks_cache = {"keys" => keys.grep(Hash)}
    end
  end
end
