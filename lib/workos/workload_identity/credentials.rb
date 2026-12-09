# frozen_string_literal: true

# @oagen-ignore-file — hand-maintained runtime
require "json"
require "net/http"
require "timeout"
require "uri"
require "workos/errors"

module WorkOS
  module WorkloadIdentity
    # Credentials that exchange a workload's identity token (a JWT from
    # GitHub Actions, GCP, AWS, a file, an environment variable or any
    # callable) for a short-lived WorkOS access token, and keep that token
    # fresh.
    #
    # Pass an instance to `WorkOS::Client.new(credentials: ...)`. The token
    # is cached on the instance, in memory only. It is exchanged on first
    # use and again, on demand, once less than
    # min(60 seconds, 20% of its lifetime) remains. Concurrent callers share
    # one exchange.
    #
    # Configuration is fixed at construction. To change a setting, build a
    # new instance.
    #
    # @example
    #   credentials = WorkOS::WorkloadIdentity::Credentials.new(
    #     client_id: "client_...",
    #     environment_id: "environment_...",
    #     identity_token_provider: ->(audience:) { fetch_my_jwt(audience) }
    #   )
    #   client = WorkOS::Client.new(credentials: credentials)
    class Credentials
      # One exchange in progress, shared by every caller that arrives while
      # it runs. Guarded by the credentials' mutex.
      Exchange = Struct.new(:thread, :done, :token, :generation, :error)
      private_constant :Exchange

      # Why the last exchange attempt did not produce a token.
      Failure = Struct.new(:code, :description, :cause)
      private_constant :Failure

      # What stands in for the assertion where the token endpoint repeats it.
      REDACTED = "[redacted]"
      private_constant :REDACTED

      attr_reader :client_id, :token_url, :environment_id, :resource, :scope

      # The audience of the client: `urn:workos:client:<client_id>`. The token
      # endpoint accepts an identity token only when its `aud` claim has this
      # value. The credentials pass it to each provider that takes an
      # `audience:` keyword.
      #
      # @return [String]
      attr_reader :audience

      # @param identity_token_provider [#call] Returns the workload's JWT as
      #   a String. Called once per exchange attempt. A provider whose `call`
      #   takes an `audience:` keyword, or any keyword (`**`), gets the
      #   audience of the client, `urn:workos:client:<client_id>`, on each
      #   call. The platform providers (GitHub Actions, GCP, AWS) take it. A
      #   provider that takes no such keyword is called with no arguments.
      # @param client_id [String] The M2M application's client ID. Required,
      #   and set only here: no environment variable is read for it. The
      #   audience comes from it.
      # @param token_url [String, nil] The token exchange endpoint. Defaults
      #   to `https://signin.workos.com/oauth2/token`, which serves every
      #   environment. Set only here: no environment variable is read for it.
      #   Nil or an empty string counts as not set. A value of only
      #   whitespace is a value that you set, and the credentials refuse it.
      #   A URL that you set must be an absolute `https` URL: the
      #   request carries the workload's identity token and the response
      #   carries the access token, so an `http` URL is refused, for
      #   `localhost` and loopback addresses too. The credentials also refuse
      #   a URL that carries a user name or a password.
      # @param environment_id [String, nil] Optional, and set only here: no
      #   environment variable is read for it. Nil or an empty string counts
      #   as not set. The server binds a workload identity client to exactly
      #   one environment and takes the environment from that binding, so
      #   this selects nothing. Setting it is a safety check: it is sent as
      #   the `x-url-environment-id` header on every API request, and a value
      #   that names a different environment gets `403 environment_mismatch`.
      #   When it is not set, the header is not sent.
      # @param resource [String, nil] Defaults to `https://api.workos.com`.
      # @param scope [String, nil] Optional, and set only here: no
      #   environment variable is read for it. Left out of the exchange when
      #   nil or empty.
      # @param proxy [String, URI::HTTP, nil] URL of an HTTP proxy to send the
      #   token exchange through, e.g. `"http://user:pass@proxy.example.com:8080"`.
      #   The rules are those of the client's `proxy` option. Only `http://`
      #   proxy URLs are supported. The exchange always uses an explicit
      #   proxy, so the `no_proxy` environment variable does not apply to it.
      #   When nil (the default), Net::HTTP reads the proxy from the
      #   `http_proxy` / `no_proxy` environment variables. The credentials
      #   make the exchange themselves, so the `proxy` of the client that
      #   uses them does not apply to it: set the proxy here too.
      # @param clock [#call] Returns the current time in seconds. For tests.
      # @param sleeper [#call] Waits the given number of seconds between
      #   exchange attempts. For tests.
      # @param random [Random] Source of backoff jitter. For tests.
      # @raise [WorkOS::WorkloadIdentityError] with code
      #   `invalid_configuration` when a required setting is missing, when
      #   `token_url` is not an absolute `https` URL or carries a user name or
      #   a password, or when `proxy` is not an `http://` URL.
      def initialize(identity_token_provider: nil, client_id: nil, token_url: nil,
        environment_id: nil, resource: nil, scope: nil, proxy: nil,
        clock: nil, sleeper: nil, random: Random.new)
        @client_id = required("client_id", client_id)
        @audience = "#{AUDIENCE_PREFIX}#{@client_id}".freeze
        @token_url = token_url_or_default(token_url)
        @environment_id = presence(environment_id)&.dup&.freeze
        @resource = (presence(resource) || DEFAULT_RESOURCE).dup.freeze
        @scope = presence(scope)&.dup&.freeze
        @token_uri = parse_token_url(@token_url)
        @proxy_uri = parse_proxy(proxy)
        unless identity_token_provider.respond_to?(:call)
          raise invalid_configuration("identity_token_provider is required and must respond to call")
        end
        @provider = identity_token_provider
        @provider_takes_audience = takes_audience?(identity_token_provider)

        @clock = clock || -> { monotonic }
        @sleeper = sleeper || ->(seconds) { sleep(seconds) }
        @random = random
        @max_retries = BaseClient::DEFAULT_MAX_RETRIES

        @mutex = Mutex.new
        @settled = ConditionVariable.new
        @token = nil
        @lifetime = 0
        @expires_at = -Float::INFINITY
        @generation = 0
        @inflight = nil
      end

      # The headers for one HTTP attempt. Returns the cached token while it
      # is fresh; otherwise waits for the one shared exchange.
      #
      # @param timeout [Numeric, nil] Seconds this caller is willing to wait
      #   for an exchange. Giving up does not stop the exchange.
      # @return [WorkOS::CredentialSnapshot]
      # @raise [WorkOS::WorkloadIdentityError] when the exchange fails.
      # @raise [WorkOS::APIConnectionError] when `timeout` runs out first.
      def resolve(timeout: nil)
        token, generation = current_token(timeout)
        headers = {"Authorization" => "Bearer #{token}"}
        headers[ENVIRONMENT_HEADER] = @environment_id if @environment_id
        CredentialSnapshot.new(
          headers: headers.freeze,
          generation: generation,
          recoverable: true
        )
      end

      # Discard the token of the given generation, so the next {#resolve}
      # exchanges again. Does nothing when a newer token is already cached,
      # which is what keeps a late 401 for an old token from throwing away a
      # good one.
      def invalidate(generation)
        @mutex.synchronize do
          @expires_at = -Float::INFINITY if @generation == generation
        end
        nil
      end

      # Never includes the cached token or the proxy, which can hold a
      # password. The token URL holds none: the constructor refuses one that
      # does.
      def inspect
        "#<#{self.class.name} client_id=#{@client_id.inspect} token_url=#{@token_url.inspect} environment_id=#{@environment_id.inspect}>"
      end

      private

      # -- Configuration ----------------------------------------------------

      # Every setting comes from the caller: no environment variable is read.
      def required(field, explicit)
        value = presence(explicit)
        raise invalid_configuration("#{field} is required") if value.nil?

        value.dup.freeze
      end

      def presence(value)
        return nil if value.nil?

        value = value.to_s.strip
        value.empty? ? nil : value
      end

      # The default token URL when none is set: nil and an empty string count
      # as not set. A value of only whitespace is a value that the caller
      # set. It is not replaced by the default, so the https check refuses it.
      def token_url_or_default(token_url)
        return DEFAULT_TOKEN_URL.dup.freeze if token_url.nil? || token_url.to_s.empty?

        token_url.to_s.strip.freeze
      end

      # https only, with no exception for localhost or loopback addresses: the
      # POST carries the workload's identity token and the response carries
      # the access token. The scheme is compared without regard to case.
      def parse_token_url(token_url)
        uri = begin
          URI.parse(token_url)
        rescue URI::InvalidURIError
          nil
        end
        unless uri && uri.scheme.to_s.downcase == "https" && !uri.hostname.to_s.empty?
          raise invalid_configuration("token_url must be an absolute https URL")
        end
        # Net::HTTP never sends the user name or the password of a URL, so
        # they do nothing for the exchange. They only show up where code
        # prints the token URL: in #inspect and in the caller's logs.
        unless uri.userinfo.nil?
          raise invalid_configuration("token_url must not contain a user name or password")
        end

        uri
      end

      # True when the `call` of the provider takes an `audience:` keyword, or
      # any keyword. A lambda and a Method object describe their own
      # parameters. Any other provider describes them through its `call`
      # method.
      def takes_audience?(provider)
        callable = (provider.is_a?(Proc) || provider.is_a?(Method)) ? provider : provider.method(:call)
        callable.parameters.any? do |type, name|
          type == :keyrest || (name == :audience && (type == :key || type == :keyreq))
        end
      rescue NameError
        false
      end

      # The description never repeats the proxy URL, because it can hold a
      # password.
      def parse_proxy(proxy)
        BaseClient.parse_proxy(proxy)
      rescue ArgumentError
        raise invalid_configuration("proxy must be an http:// URL")
      end

      def invalid_configuration(description)
        WorkloadIdentityError.new(code: "invalid_configuration", description: description)
      end

      # -- Cache ------------------------------------------------------------

      def current_token(timeout)
        @mutex.synchronize do
          return [@token, @generation] if fresh?

          wait_for(join_or_start_exchange, timeout)
        end
      end

      # Called with the lock held.
      def fresh?
        return false if @token.nil?

        threshold = [REFRESH_THRESHOLD, REFRESH_FRACTION * @lifetime].min
        (@expires_at - @clock.call) >= threshold
      end

      # -- Shared exchange --------------------------------------------------

      # Called with the lock held. Returns the exchange to wait on.
      def join_or_start_exchange
        call = @inflight
        return call if call&.thread&.alive?

        # The slot is held by an exchange whose thread is gone without having
        # settled it: the process forked, and threads do not survive a fork.
        settle(call, error: interrupted) if call

        call = Exchange.new
        call.thread = Thread.new { run_exchange(call) }
        call.thread.name = "workos-workload-identity-exchange"
        call.thread.report_on_exception = false
        @inflight = call
      end

      # Called with the lock held; the wait releases it. `call` is this
      # caller's own reference and is never re-read from @inflight.
      def wait_for(call, timeout)
        give_up_at = timeout && (monotonic + timeout)
        until call.done
          remaining = give_up_at && (give_up_at - monotonic)
          if remaining && remaining <= 0
            # Only this caller stops waiting. The exchange keeps running for
            # the others and still fills the cache.
            raise APIConnectionError.new(message: "Timed out after #{timeout}s waiting for the workload identity token exchange")
          end
          @settled.wait(@mutex, remaining)
        end

        if (error = call.error)
          # A fresh error per caller, so each gets its own backtrace.
          raise WorkloadIdentityError.new(code: error.code, description: error.description), cause: error.cause
        end
        [call.token, call.generation]
      end

      # Runs on its own thread, under its own deadline, so that no caller's
      # timeout, interrupt or death can cancel the exchange the others are
      # waiting on.
      def run_exchange(call)
        token = lifetime = error = nil
        begin
          token, lifetime = Timeout.timeout(EXCHANGE_DEADLINE) { exchange }
        rescue WorkloadIdentityError => e
          error = e
        rescue Timeout::Error
          error = WorkloadIdentityError.new(code: "exchange_failed", description: "the exchange did not finish within #{EXCHANGE_DEADLINE} seconds")
        rescue => e
          error = WorkloadIdentityError.new(code: "exchange_failed", description: e.class.name)
        ensure
          # Also reached when the thread is killed, so the slot is always freed.
          @mutex.synchronize { settle(call, token: token, lifetime: lifetime, error: error) }
        end
      end

      # Called with the lock held. Stores the token (on success), frees the
      # in-flight slot and wakes the waiters, all in one locked section: a
      # caller that wakes up with an error and calls again starts a new
      # exchange and can never join this finished one.
      def settle(call, token: nil, lifetime: nil, error: nil)
        return if call.done

        if token
          @token = token
          @lifetime = lifetime
          @expires_at = @clock.call + lifetime
          @generation += 1
          call.token = token
          call.generation = @generation
        else
          call.error = error || interrupted
        end
        call.done = true
        @inflight = nil if @inflight.equal?(call)
        @settled.broadcast
      end

      def interrupted
        WorkloadIdentityError.new(code: "exchange_failed", description: "the exchange was interrupted before it finished")
      end

      # -- Exchange ---------------------------------------------------------

      # One exchange: up to 1 + max_retries attempts. A failing provider, a
      # transport failure, a 429 and a 5xx are retried, and the provider is
      # asked for a token again on every attempt. Anything else is final.
      #
      # @return [Array(String, Numeric)] access token and lifetime in seconds
      def exchange
        started = monotonic
        failure = nil
        throttled = nil

        (0..@max_retries).each do |attempt|
          if attempt.positive?
            delay = BaseClient.retry_delay(throttled, attempt, @random)
            break if delay > EXCHANGE_DEADLINE - (monotonic - started)

            @sleeper.call(delay)
          end
          throttled = nil

          assertion = begin
            identity_token
          rescue => e
            failure = Failure.new("provider_failed", provider_failure(e), e)
            next
          end

          response = begin
            post_form(assertion, EXCHANGE_DEADLINE - (monotonic - started))
          rescue => e
            failure = Failure.new("exchange_failed", "#{e.class}: #{e.message}", e)
            next
          end

          # The status is checked before the body: a 429 or 5xx is retried
          # even when its body carries an OAuth error.
          status = response.code.to_i
          if status == 429 || status >= 500
            throttled = response
            code, description = oauth_error(response, assertion)
            failure = Failure.new(code || "exchange_failed", description || "HTTP #{status}", nil)
            next
          end

          return read_token(response, assertion)
        end

        raise WorkloadIdentityError.new(code: failure.code, description: failure.description), cause: failure.cause
      end

      def identity_token
        token = @provider_takes_audience ? @provider.call(audience: @audience) : @provider.call
        token = token.strip if token.is_a?(String)
        unless token.is_a?(String) && !token.empty?
          raise WorkloadIdentityError.new(code: "provider_failed", description: "the identity token provider returned no token")
        end

        token
      end

      def provider_failure(error)
        error.is_a?(WorkloadIdentityError) ? error.description : "#{error.class}: #{error.message}"
      end

      # No client secret, no Authorization header and no API key: the
      # assertion is the only credential. Net::HTTP does not follow redirects.
      def post_form(assertion, time_left)
        form = {
          "grant_type" => GRANT_TYPE,
          "assertion" => assertion,
          "client_id" => @client_id,
          "resource" => @resource
        }
        form["scope"] = @scope if @scope

        request = Net::HTTP::Post.new(@token_uri.request_uri)
        request["Content-Type"] = "application/x-www-form-urlencoded"
        request["Accept"] = "application/json"
        request["User-Agent"] = BaseClient::USER_AGENT
        request.body = URI.encode_www_form(form)

        timeout = time_left.clamp(0.001, BaseClient::DEFAULT_TIMEOUT)
        http = BaseClient.build_http(@token_uri.hostname, @token_uri.port, @proxy_uri)
        # Always TLS: the token URL is https, checked at construction.
        http.use_ssl = true
        http.open_timeout = timeout
        http.read_timeout = timeout
        http.write_timeout = timeout
        http.max_retries = 0
        http.start { |connection| connection.request(request) }
      end

      # A response that is neither a 429 nor a 5xx: a token, or a final error.
      def read_token(response, assertion)
        status = response.code.to_i
        code, description = oauth_error(response, assertion)
        raise WorkloadIdentityError.new(code: code, description: description) if code

        if (300..399).cover?(status)
          raise WorkloadIdentityError.new(code: "exchange_failed", description: "HTTP #{status}: the token endpoint redirected, and redirects are not followed")
        end

        body = json_object(response)
        unless status == 200 && body
          raise WorkloadIdentityError.new(code: "invalid_response", description: (status == 200) ? "the response was not a JSON object" : "HTTP #{status}")
        end

        token = body["access_token"]
        unless token.is_a?(String) && !token.empty?
          raise WorkloadIdentityError.new(code: "invalid_response", description: "the response had no access_token")
        end

        expires_in = body["expires_in"]
        usable = expires_in.is_a?(Numeric) && expires_in.finite? && expires_in.positive?
        [token, usable ? expires_in : DEFAULT_LIFETIME]
      end

      # The OAuth `error` and `error_description` of a response, when its
      # body has them. A server may repeat the assertion it was sent, so every
      # occurrence is taken out of both here, before either string is kept and
      # before the error cuts the description to its length limit.
      def oauth_error(response, assertion)
        body = json_object(response)
        code = body && body["error"]
        return nil unless code.is_a?(String) && !code.empty?

        description = body["error_description"]
        description = "" unless description.is_a?(String)
        [code.gsub(assertion, REDACTED), description.gsub(assertion, REDACTED)]
      end

      def json_object(response)
        parsed = JSON.parse(response.body.to_s)
        parsed.is_a?(Hash) ? parsed : nil
      rescue JSON::ParserError
        nil
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
