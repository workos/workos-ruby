# frozen_string_literal: true

# @oagen-ignore-file — hand-maintained runtime
require "digest"
require "json"
require "logger"
require "net/http"
require "securerandom"
require "time"
require "uri"
require "workos/errors"

module WorkOS
  # Instance-scoped HTTP runtime that implements request execution,
  # retry policy with exponential backoff + jitter, error translation,
  # and per-request option overrides.
  #
  # @example Create a client with custom settings
  #   client = WorkOS::Client.new(
  #     api_key: "sk_...",
  #     client_id: "client_...",
  #     timeout: 60,
  #     max_retries: 3,
  #     logger: Logger.new($stdout),
  #     log_level: :info
  #   )
  #
  # @example Route this client's requests through an HTTP proxy
  #   client = WorkOS::Client.new(
  #     api_key: "sk_...",
  #     proxy: "http://user:pass@proxy.example.com:8080"
  #   )
  #
  # @example Shut down connections before forking
  #   client.shutdown
  class BaseClient
    DEFAULT_BASE_URL = "https://api.workos.com"
    DEFAULT_TIMEOUT = 30
    DEFAULT_MAX_RETRIES = 2
    RETRYABLE_STATUSES = [408, 409, 429, 500, 502, 503, 504].freeze
    MAX_CACHED_CONNECTIONS = 8
    RETRY_BACKOFF_BASE = 0.5
    LOG_SEVERITY = {debug: 0, info: 1, warn: 2, error: 3, unknown: 4}.freeze

    USER_AGENT = [
      "WorkOS",
      "#{defined?(::RUBY_ENGINE) ? ::RUBY_ENGINE : "ruby"}/#{RUBY_VERSION}",
      RUBY_PLATFORM,
      "v#{WorkOS::VERSION}"
    ].join("; ").freeze

    attr_reader :api_key, :base_url, :client_id, :timeout, :max_retries, :logger, :log_level, :jwt_issuer, :proxy

    # @param proxy [String, URI::HTTP, nil] URL of an HTTP proxy to send this
    #   client's requests through, e.g. `"http://user:pass@proxy.example.com:8080"`.
    #   Only `http://` proxy URLs are supported; HTTPS API traffic is tunneled
    #   through the proxy with CONNECT. An explicit proxy is always used, so
    #   the `no_proxy` environment variable does not apply to it. When nil
    #   (the default), Net::HTTP keeps reading the proxy from the
    #   `http_proxy` / `no_proxy` environment variables.
    # @param jwt_issuer [String, Array<String>, nil] Expected `iss` claim of
    #   session access tokens (one issuer or a list of accepted issuers).
    #   When nil, the issuer is not validated.
    def initialize(api_key: nil, base_url: DEFAULT_BASE_URL, client_id: nil,
      timeout: DEFAULT_TIMEOUT, max_retries: DEFAULT_MAX_RETRIES,
      logger: nil, log_level: nil, jwt_issuer: nil, random: Random.new, proxy: nil)
      @api_key = api_key
      @base_url = base_url
      @client_id = client_id
      @timeout = timeout
      @max_retries = max_retries
      @logger = logger
      @log_level = log_level
      @jwt_issuer = jwt_issuer
      @random = random
      @proxy = proxy
      @proxy_uri = BaseClient.parse_proxy(proxy)
      @proxy_key_suffix = @proxy_uri && "#{PROXY_KEY_MARKER}#{Digest::SHA256.hexdigest(@proxy_uri.to_s)}"
    end

    # The API key, for a request that sends it in the body as `client_secret`:
    # the sign-in calls on `/user_management/authenticate` and the SSO token
    # exchange on `/sso/token`.
    #
    # A client with no API key (a public client running a PKCE flow) gets nil,
    # which leaves the field out of the request.
    #
    # @api private
    # @param _method_name [String] The calling method.
    # @return [String, nil]
    def client_secret(_method_name)
      return @api_key if @api_key && !@api_key.empty?

      nil
    end

    # Parses a proxy setting into a URI, or returns nil when none is set.
    # {WorkOS::Configuration#proxy=} calls it too, so that a bad value is
    # reported where it is set. Error messages never echo the proxy URL
    # because it can hold credentials.
    #
    # @api private
    # @raise [ArgumentError] if the value is not an `http://` URL with a host
    def self.parse_proxy(proxy)
      return nil if proxy.nil?

      uri = begin
        URI(proxy.to_s)
      rescue URI::InvalidURIError
        nil
      end
      unless uri.is_a?(URI::HTTP) && uri.scheme == "http" && uri.hostname && !uri.hostname.empty?
        raise ArgumentError, "proxy must be an http:// URL such as \"http://proxy.example.com:8080\""
      end

      uri
    end

    # -- Request builders -------------------------------------------------

    def get_request(path:, auth: false, params: {}, request_options: nil)
      build_request(Net::HTTP::Get, append_query(path, params),
        auth: auth, request_options: request_options)
    end

    def post_request(path:, auth: false, body: {}, params: {}, request_options: nil)
      req = build_request(Net::HTTP::Post, append_query(path, params),
        auth: auth, request_options: request_options)
      req.body = body.nil? ? "" : body.to_json
      req["Content-Type"] = "application/json"
      inject_idempotency_key(req, request_options)
      # Keyed before the first attempt, so a retry after a lost response
      # carries the key the server already saw.
      req["Idempotency-Key"] ||= SecureRandom.uuid
      req
    end

    def put_request(path:, auth: false, body: {}, params: {}, request_options: nil)
      req = build_request(Net::HTTP::Put, append_query(path, params),
        auth: auth, request_options: request_options)
      req.body = body.nil? ? "" : body.to_json
      req["Content-Type"] = "application/json"
      inject_idempotency_key(req, request_options)
      req
    end

    def patch_request(path:, auth: false, body: {}, params: {}, request_options: nil)
      req = build_request(Net::HTTP::Patch, append_query(path, params),
        auth: auth, request_options: request_options)
      req.body = body.nil? ? "" : body.to_json
      req["Content-Type"] = "application/json"
      inject_idempotency_key(req, request_options)
      req
    end

    def delete_request(path:, auth: false, body: nil, params: {}, request_options: nil)
      req = build_request(Net::HTTP::Delete, append_query(path, params),
        auth: auth, request_options: request_options)
      if body
        req.body = body.to_json
        req["Content-Type"] = "application/json"
      end
      req
    end

    # -- Convenience entry point ------------------------------------------

    # Unified request helper: builds the verb-specific request and executes
    # it in a single call, removing the need for callers to pass
    # request_options twice.
    def request(method:, path:, auth: true, params: {}, body: nil, request_options: {})
      raise ArgumentError, "unsupported method" unless %i[get post put patch delete].include?(method)
      request_options = (request_options || {}).transform_keys(&:to_sym)

      req = case method
      when :get
        get_request(path: path, auth: auth, params: params, request_options: request_options)
      when :post
        post_request(path: path, auth: auth, body: body, params: params, request_options: request_options)
      when :put
        put_request(path: path, auth: auth, body: body, params: params, request_options: request_options)
      when :patch
        patch_request(path: path, auth: auth, body: body, params: params, request_options: request_options)
      when :delete
        delete_request(path: path, auth: auth, body: body, params: params, request_options: request_options)
      end
      execute_request(request: req, request_options: request_options)
    end

    # -- Execution --------------------------------------------------------

    def execute_request(request:, request_options: nil)
      opts = (request_options || {}).transform_keys(&:to_sym)
      base = opts[:base_url] || @base_url
      timeout = opts[:timeout] || @timeout
      retries = opts[:max_retries] || @max_retries
      attempt = 0

      loop do
        loggable_path = redact_path(request.path)
        log(:debug, "request start", method: request.method, path: loggable_path, attempt: attempt + 1)
        http = connection_for(base, timeout)
        request_completed = false
        begin
          response = http.request(request)
          request_completed = true
        ensure
          # Any exit from #request other than a returned response can leave
          # the socket mid-stream: a connection error the rescue below knows
          # about, one it doesn't (OpenSSL::SSL::SSLError,
          # Net::HTTPBadResponse), or a non-local exit such as an
          # application-level Timeout.timeout or Thread#kill. A half-read
          # socket handed back to the pool desyncs the *next* request on this
          # thread, so drop it here rather than in the rescue.
          evict_connection(base) unless request_completed
        end
        return response if response.is_a?(Net::HTTPSuccess)

        if attempt < retries && retryable?(response)
          attempt += 1
          inject_retry_idempotency_key(request)
          log(:info, "request retry", method: request.method, path: loggable_path, attempt: attempt + 1, status: response.code.to_i)
          sleep(retry_delay(response, attempt))
          next
        end
        log(:warn, "request error", method: request.method, path: loggable_path, status: response.code.to_i, request_id: response["x-request-id"] || response["X-Request-Id"])
        handle_error_response(response)
      rescue Net::OpenTimeout, Net::ReadTimeout,
        Errno::ECONNRESET, Errno::ECONNREFUSED,
        IOError, Errno::EPIPE, Net::HTTPExceptions => e
        evict_connection(base)
        # Net::HTTP raises a Net::HTTPExceptions error in one case only: a
        # proxy answered CONNECT with a non-2xx status, so the request never
        # left this process. The proxy's status decides whether another
        # attempt can help: a 503 may clear up, a 407 for bad credentials
        # will not.
        proxy_response = e.response if e.is_a?(Net::HTTPExceptions)
        if attempt < retries && (proxy_response.nil? || retryable?(proxy_response))
          attempt += 1
          inject_retry_idempotency_key(request)
          log(:info, "request retry", method: request.method, path: loggable_path, attempt: attempt + 1, error: e.class.name)
          sleep(retry_delay(proxy_response, attempt))
          next
        end
        message = proxy_response ? "Proxy rejected the connection: #{e.message}" : e.message
        log(:warn, "connection error", method: request.method, path: loggable_path, error: e.class.name, message: message)
        raise WorkOS::APIConnectionError.new(message: message)
      end
    end

    # Close all persistent connections cached by this client on the current
    # thread.
    #
    # Call this before forking (e.g. in a Puma `on_worker_boot` block) to
    # avoid sharing `Net::HTTP` sockets across processes.
    #
    # @return [void]
    def shutdown
      connections = thread_connections.values
      thread_connections.clear
      connections.each { |connection| connection.finish if connection.started? }
    end

    private

    # Redact path segments that carry bearer-equivalent tokens (e.g.
    # `/user_management/invitations/by_token/<token>`,
    # `/user_management/magic_auth/<token>`, password-reset / email-
    # verification token paths) before the path is written to a logger.
    # The WorkOS API exposes a small number of "by_token" endpoints whose
    # path segments are themselves authentication material; redacting them
    # here means the SDK never emits the token in its own log/retry/error
    # messages even when the host application configures verbose logging.
    REDACTED_TOKEN_PREFIXES = %w[
      /user_management/invitations/by_token
      /user_management/magic_auth
      /user_management/password_reset
      /user_management/email_verification
    ].freeze
    private_constant :REDACTED_TOKEN_PREFIXES

    # Query-string keys whose values are bearer-equivalent or otherwise
    # sensitive and should never appear in SDK log lines. Defense-in-depth
    # for any path that flows through execute_request with a sensitive
    # query parameter (most WorkOS-issued tokens are path segments or POST
    # bodies, but a few flows — e.g. authorize/logout redirects — surface
    # them in the query string).
    REDACTED_QUERY_KEYS = %w[
      token
      code
      code_challenge
      code_verifier
      session_id
      refresh_token
      access_token
    ].freeze
    private_constant :REDACTED_QUERY_KEYS

    def redact_path(path)
      return path if path.nil? || path.empty?

      # Strip query string for the prefix match; reattach (scrubbed) after.
      path_only, query = path.split("?", 2)
      REDACTED_TOKEN_PREFIXES.each do |prefix|
        next unless path_only.start_with?("#{prefix}/")

        # Replace every segment after the matched prefix with "[REDACTED]".
        remainder = path_only[(prefix.length + 1)..]
        next if remainder.nil? || remainder.empty?

        redacted = remainder.split("/").map { "[REDACTED]" }.join("/")
        path_only = "#{prefix}/#{redacted}"
        break
      end
      query ? "#{path_only}?#{redact_query(query)}" : path_only
    end

    def redact_query(query)
      return query if query.nil? || query.empty?

      query.split("&").map { |pair|
        key, value = pair.split("=", 2)
        if value && !value.empty? && REDACTED_QUERY_KEYS.include?(key)
          "#{key}=[REDACTED]"
        else
          pair
        end
      }.join("&")
    end

    def append_query(path, params)
      return path unless params.is_a?(Hash) && !params.empty?

      query = URI.encode_www_form(params.compact)
      return path if query.empty?

      path.include?("?") ? "#{path}&#{query}" : "#{path}?#{query}"
    end

    def connection_for(base_url, timeout)
      uri = URI(base_url)
      key = connection_key(uri, timeout)
      conn = thread_connections[key]

      if conn&.started?
        conn.read_timeout = timeout
        conn.open_timeout = timeout
        return conn
      end

      http = build_http(uri)
      http.use_ssl = (uri.scheme == "https")
      http.read_timeout = timeout
      http.open_timeout = timeout
      http.keep_alive_timeout = 30
      http.start
      cache = thread_connections
      cache[key] = http
      evict_lru_connections(cache) if cache.size > MAX_CACHED_CONNECTIONS
      http
    end

    # Only pass proxy arguments when a proxy was configured. Passing an
    # explicit nil proxy address would turn off Net::HTTP's default lookup
    # of the `http_proxy` environment variable.
    def build_http(uri)
      return Net::HTTP.new(uri.host, uri.port) unless @proxy_uri

      Net::HTTP.new(
        uri.host,
        uri.port,
        @proxy_uri.hostname,
        @proxy_uri.port,
        decode_proxy_credential(@proxy_uri.user),
        decode_proxy_credential(@proxy_uri.password)
      )
    end

    def decode_proxy_credential(value)
      value && URI.decode_uri_component(value)
    end

    # Evicts this client's pooled connections to the host, at every timeout.
    # Clients on another route (a different proxy, or none) hold their own
    # sockets to the same host, so their connections stay pooled.
    def evict_connection(base_url)
      uri = URI(base_url)
      prefix = "#{uri.scheme}:#{uri.host}:#{uri.port}:"
      keys = thread_connections.keys.select { |key| key.start_with?(prefix) && own_route?(key) }
      keys.each do |key|
        connection = thread_connections.delete(key)
        connection&.finish if connection&.started?
      end
    rescue IOError
      # Already closed, ignore
    end

    # Whether a cache key belongs to the route this client uses: its own
    # proxy, or no explicit proxy.
    def own_route?(key)
      @proxy_key_suffix ? key.end_with?(@proxy_key_suffix) : !key.include?(PROXY_KEY_MARKER)
    end

    def evict_lru_connections(cache)
      while cache.size > MAX_CACHED_CONNECTIONS
        oldest_key = cache.keys.first
        conn = cache.delete(oldest_key)
        conn&.finish if conn&.started?
      end
    rescue IOError
      # Already closed, ignore
    end

    # Marks the part of a cache key that names an explicit proxy.
    PROXY_KEY_MARKER = ":proxy="
    private_constant :PROXY_KEY_MARKER

    # Clients with different proxies must never share a pooled connection, so
    # an explicit proxy is part of the key. It is hashed so that its
    # credentials are not stored there. Without one the key is unchanged.
    def connection_key(uri, timeout)
      "#{uri.scheme}:#{uri.host}:#{uri.port}:#{timeout}#{@proxy_key_suffix}"
    end

    # Per-fiber connection cache (non-inherited).
    #
    # Uses Thread.current[] (Ruby fiber-local storage) rather than
    # Fiber[] (inheritable fiber storage). Fiber[] is inherited *by
    # reference* by every child fiber and every child thread, so a live
    # Net::HTTP socket cached in a parent fiber would be shared across
    # worker threads spawned afterward (e.g. Solid Queue, Puma). Net::HTTP
    # sockets are not thread-safe; concurrent use corrupts the stream and
    # surfaces as FrozenError on the SSLContext, Errno::EBADF, "stream
    # closed in another thread" (IOError), and Net::HTTPBadResponse.
    # Thread.current[] is not inherited across threads, so each thread
    # gets its own isolated cache.
    #
    # Note: Thread.current[] is fiber-local in Ruby — each Fiber within a
    # thread has its own slot. In fiber-based servers (Async, Falcon) this
    # means one connection cache per fiber rather than per OS thread, which
    # is the desired behavior: each concurrent request gets its own sockets.
    def thread_connections
      Thread.current[:workos_connections] ||= {}
    end

    def build_request(klass, path, auth:, request_options:)
      opts = request_options.is_a?(Hash) ? request_options : {}
      request = klass.new(path)
      if auth
        key = opts[:api_key] || opts["api_key"] || @api_key
        request["Authorization"] = "Bearer #{key}" if key && !key.empty?
      end
      request["User-Agent"] = USER_AGENT
      # Apply user headers before idempotency injection so caller-supplied
      # Idempotency-Key values win.
      apply_extra_headers(request, request_options)
      request
    end

    def apply_extra_headers(request, request_options)
      return unless request_options.is_a?(Hash)

      extra = request_options[:extra_headers] || request_options["extra_headers"]
      return unless extra.is_a?(Hash)

      extra.each { |k, v| request[k.to_s] = v.to_s }
    end

    def inject_idempotency_key(request, request_options)
      opts = request_options.is_a?(Hash) ? request_options : {}
      key = opts[:idempotency_key] || opts["idempotency_key"]
      return if key.nil? || key.to_s.empty?

      request["Idempotency-Key"] ||= key
    end

    def inject_retry_idempotency_key(request)
      return unless %w[POST PUT PATCH].include?(request.method)
      return if request["Idempotency-Key"]

      request["Idempotency-Key"] = SecureRandom.uuid
    end

    def log(level, message, details = {})
      sink = @logger
      return unless sink
      return unless loggable?(level)

      formatter = details.compact.map { |key, value| "#{key}=#{value}" }.join(" ")
      line = formatter.empty? ? message : "#{message} #{formatter}"
      if sink.respond_to?(level)
        sink.public_send(level, line)
      elsif sink.respond_to?(:add)
        sink.add(log_level_to_severity(level), line)
      end
    end

    def loggable?(level)
      LOG_SEVERITY.fetch(level, LOG_SEVERITY[:unknown]) >= LOG_SEVERITY.fetch(@log_level || :debug, LOG_SEVERITY[:debug])
    end

    def log_level_to_severity(level)
      case level
      when :debug then ::Logger::DEBUG
      when :info then ::Logger::INFO
      when :warn then ::Logger::WARN
      when :error then ::Logger::ERROR
      else ::Logger::UNKNOWN
      end
    end

    def retryable?(response)
      RETRYABLE_STATUSES.include?(response.code.to_i)
    end

    def retry_delay(response, attempt)
      retry_after = retry_after_seconds(response)
      return retry_after if retry_after

      base = RETRY_BACKOFF_BASE * (2**(attempt - 1))
      jitter = @random.rand * 0.25 * base
      base + jitter
    end

    # Retry-After is either a number of seconds or an HTTP-date (RFC 9110,
    # section 10.2.3). Returns nil when the header is missing, is neither
    # form, or does not point to the future, so the caller uses its backoff.
    def retry_after_seconds(response)
      value = response && response["Retry-After"]
      return nil unless value

      seconds = value.to_f
      seconds = Time.httpdate(value) - Time.now unless seconds.positive?
      seconds if seconds.positive?
    rescue ArgumentError
      nil
    end

    def handle_error_response(response)
      status = response.code.to_i
      body = begin
        JSON.parse(response.body.to_s)
      rescue JSON::ParserError
        {}
      end
      request_id = response["x-request-id"] || response["X-Request-Id"]
      error_args = {
        message: body["message"] || "HTTP #{status}",
        http_status: status,
        request_id: request_id,
        code: body["code"],
        body: body
      }

      case status
      when 400 then raise WorkOS::InvalidRequestError.new(**error_args)
      when 401 then raise WorkOS::AuthenticationError.new(**error_args)
      when 403 then raise WorkOS::ForbiddenRequestError.new(**error_args)
      when 404 then raise WorkOS::NotFoundError.new(**error_args)
      when 409
        raise WorkOS::IdempotencyError.new(**error_args) if body["code"] == "idempotency_error"

        raise WorkOS::APIError.new(**error_args)
      when 422 then raise WorkOS::UnprocessableEntityError.new(**error_args)
      when 429 then raise WorkOS::RateLimitExceededError.new(**error_args)
      else raise WorkOS::APIError.new(**error_args)
      end
    end
  end
end
