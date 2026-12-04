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
    # This list does not limit the signature algorithms that the SDK accepts.
    # The SDK has no list of permitted algorithms: the JWKS key that a token
    # names selects the algorithm (see {#decode_jwt}). The SDK does not read
    # this constant. The constant stays because earlier versions made it
    # public.
    JWK_ALGORITHMS = ["RS256", "ES256"].freeze

    # Seconds that the SDK keeps a JWKS before it gets a new one.
    JWKS_CACHE_TTL = 300

    # Minimum seconds between a JWKS request and the subsequent JWKS request
    # that an unknown key ID causes.
    JWKS_REFETCH_COOLDOWN = 30

    private_constant :JWKS_CACHE_TTL, :JWKS_REFETCH_COOLDOWN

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
    # The SDK has no list of permitted signature algorithms. WorkOS selects
    # the algorithm when it publishes a key in the JWKS. The `kid` header of
    # the token selects the JWKS key. If that key has an `alg` member, the
    # `alg` header of the token must be equal to it. The token must use an
    # algorithm that ruby-jwt has for the type of the key. For an EC key,
    # this is the one algorithm of its curve. The SDK accepts each such
    # algorithm that ruby-jwt and OpenSSL can verify with that key. Thus a
    # new algorithm needs a newer ruby-jwt or OpenSSL, and no change of the
    # SDK.
    #
    # The SDK verifies a token only with a public key. An unsigned token and
    # a token with a MAC are thus never valid. The SDK ignores all other keys
    # in the JWKS, also keys that ruby-jwt cannot read. A token that has a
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
        algorithms: token_algorithms(access_token),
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

    # Give the ruby-jwt algorithm for the `alg` header of a token, as the
    # list that ruby-jwt uses to verify the token. The SDK has no list of
    # algorithm names: ruby-jwt finds the algorithm.
    #
    # The list is empty for an unsigned token and for a token with a MAC. The
    # SDK verifies a token only with a public key. ruby-jwt then reports that
    # the algorithm is not correct, and the SDK reads no key.
    def token_algorithms(access_token)
      # ruby-jwt reports a token that is not a String.
      return [] unless access_token.is_a?(String)

      name = JWT::EncodedToken.new(access_token).header["alg"]
      # ruby-jwt raises an ArgumentError for a name that has bytes that are
      # not UTF-8. Such a name is not the name of an algorithm.
      return [] if name.is_a?(String) && !name.valid_encoding?

      algorithm = JWT::JWA.find(name)
      (algorithm.is_a?(JWT::JWA::None) || algorithm.is_a?(JWT::JWA::Hmac)) ? [] : [algorithm]
    end

    # Verify the signature and the claims of a token. Return the claims.
    def verify_jwt(access_token, options, jwks)
      # The block gives ruby-jwt the one key that can verify this token.
      # ruby-jwt then verifies the signature and the claims.
      claims, _header = JWT.decode(access_token, nil, true, options) do |header|
        verification_key(header, access_token, jwks, options[:algorithms])
      end
      claims
    rescue OpenSSL::OpenSSLError, ArgumentError => e
      # ruby-jwt does not catch all OpenSSL errors. ruby-jwt raises an
      # ArgumentError for a token that is not a String. An algorithm from an
      # extension of ruby-jwt can raise an ArgumentError for a signature that
      # it cannot read. Each of these errors makes the token not valid.
      raise JWT::DecodeError, "Could not verify the token (#{e.class})"
    end

    # Give the public key that can verify a token. ruby-jwt calls this method
    # with the header of the token before it verifies the signature, so the
    # header is not trusted data. Each failure raises a JWT::DecodeError,
    # which Session#authenticate reports as a token that is not valid.
    def verification_key(header, access_token, jwks, algorithms)
      # The SDK implements no header extension, so it cannot obey a `crit`
      # header (RFC 7515, section 4.1.11).
      raise JWT::DecodeError, "Unsupported critical header parameter (crit)" if header.key?("crit")

      # ruby-jwt compares algorithm names without case. This comparison is exact.
      algorithm = algorithms.find { |candidate| candidate.alg == header["alg"] }
      raise JWT::IncorrectAlgorithm, "Expected a different algorithm" unless algorithm

      kid = header["kid"]
      raise JWT::DecodeError, "No key id (kid) found from token headers" unless kid.is_a?(String) && !kid.empty?

      key = find_jwk(jwks, kid, algorithm)

      # A JWS ECDSA signature is r || s: two integers that each have the byte
      # length of the curve (RFC 7518, section 3.4). ruby-jwt reads the first
      # bytes as r and all subsequent bytes as s, so it also accepts some
      # signatures that do not have this length.
      if key.is_a?(OpenSSL::PKey::EC) &&
          JWT::EncodedToken.new(access_token).signature.bytesize != 2 * ((key.group.degree + 7) / 8)
        raise JWT::VerificationError, "Signature verification failed"
      end

      key
    end

    # Find the JWKS key that has this key ID and can verify this algorithm.
    # Give its public key.
    #
    # If no cached key has the key ID, the key can be newer than the cache.
    # The SDK then gets the JWKS again (see #refetch_jwks).
    def find_jwk(jwks, kid, algorithm)
      with_kid = ->(key_set) { key_set["keys"].select { |jwk| jwk["kid"] == kid } }
      keys = with_kid.call(jwks)
      keys = with_kid.call(refetch_jwks) if keys.empty?
      raise JWT::DecodeError, "Could not find public key for kid #{kid}" if keys.empty?

      keys.lazy.filter_map { |jwk| import_jwk(jwk, algorithm) if jwk_for_algorithm?(jwk, algorithm) }.first ||
        raise(JWT::DecodeError, "The public key for kid #{kid} cannot verify #{algorithm.alg}")
    end

    # If the key has an `alg` member, it must be the algorithm of the token.
    # If the key has a `use` member, it must be `sig`. ruby-jwt does not read
    # these members, because the SDK gives it the key and not the JWK.
    def jwk_for_algorithm?(jwk, algorithm)
      [nil, algorithm.alg].include?(jwk["alg"]) && [nil, "sig"].include?(jwk["use"])
    end

    # Make a public key from a JWKS key. Return nil if ruby-jwt cannot read
    # the key, or if the key cannot verify this algorithm.
    #
    # ruby-jwt selects the key class from the `kty` member, so the SDK has no
    # list of key types. The SDK makes the key only from the members that
    # ruby-jwt reads for that key type. Thus a private member, or a member
    # that the SDK does not use, cannot change the key. The SDK never uses a
    # symmetric key.
    def import_jwk(jwk, algorithm)
      # ruby-jwt raises an EncodingError for a member name that has bytes that
      # are not UTF-8. ruby-jwt reads no member with such a name, so the SDK
      # does not give that member to ruby-jwt.
      members = JWT::JWK.import(jwk.select { |name, _value| name.valid_encoding? }).members
      public_jwk = JWT::JWK.import(members, kid: jwk["kid"])
      # ruby-jwt gets the key of each key class with the `verify_key` method.
      # A key class from an extension of ruby-jwt can have no other method
      # that gives the key.
      key = public_jwk.verify_key if key_algorithm?(public_jwk, algorithm)
      # The verification key of a symmetric key is the secret, which is a
      # String. A public key is not a String.
      key unless key.is_a?(String)
    rescue
      # ruby-jwt, the key class or OpenSSL cannot make a key from this JWKS
      # key, so the SDK ignores the JWKS key. The SDK has no list of error
      # classes, because a key class can raise an error of any class. For
      # example, ruby-jwt raises a NoMethodError for a member that is not a
      # String, and an ArgumentError for a String that is not UTF-8. A key
      # class from an extension of ruby-jwt can have no `members` method. The
      # SDK then cannot get the public members of the key.
      nil
    end

    # Tell if ruby-jwt has this algorithm for the type of the key. ruby-jwt
    # gives the one algorithm of an EC key from the curve of the key. It
    # gives no algorithm for an RSA key, because an RSA key can verify the
    # algorithms of two ruby-jwt classes (RSASSA-PKCS1-v1_5 and RSASSA-PSS).
    def key_algorithm?(public_jwk, algorithm)
      return algorithm.is_a?(JWT::JWA::Rsa) || algorithm.is_a?(JWT::JWA::Ps) if public_jwk.is_a?(JWT::JWK::RSA)

      public_jwk.jwa.equal?(algorithm)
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
