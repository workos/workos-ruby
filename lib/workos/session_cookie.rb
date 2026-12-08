# frozen_string_literal: true

# @oagen-ignore-file
# Hand-maintained helpers that keep one sealed session in more than one cookie.

require "digest"
require "openssl"

module WorkOS
  # Functions that keep one sealed session in more than one cookie.
  #
  # A browser does not store a cookie that is larger than 4096 bytes. A sealed
  # session with a large access token (for example a token with many claims)
  # can be larger. With these functions, an application keeps such a session
  # in two or more cookies.
  #
  # The functions are pure. They need no client and no configuration. The SDK
  # does not read or write HTTP cookies. The application writes the cookies
  # that `split_session_cookie` gives, and it gives the request cookies to
  # `join_session_cookie`.
  #
  # ## The cookies of one session
  #
  # The head cookie has the name `name`. If the session fits in one cookie, the
  # head cookie holds the sealed value, and there is no other cookie. If the
  # session does not fit, the head cookie holds the marker `chunks-N-T`. The
  # chunk cookies `name_0` to `name_{N-1}` then hold the parts of the sealed
  # value. `N` is the count of the chunk cookies. `T` is the first 16
  # hexadecimal characters of the SHA-256 digest of the sealed value.
  #
  # `join_session_cookie` gives a value from chunk cookies only if the value
  # has the digest that is in the head cookie. Thus it does not give a mix of
  # two sessions. The digest is not a signature, and `join_session_cookie`
  # does not examine its result. `Session#authenticate` unseals the result and
  # verifies the signature and the expiration of the access token.
  #
  # ## What the functions do not do
  #
  # - They do not make the session smaller. The browser sends all cookies of
  #   the session in one `Cookie` request header. The server sends them in
  #   `Set-Cookie` response headers. A server or a proxy has limits for the
  #   size of these headers. It refuses a request above its limit before the
  #   application runs, so the application cannot delete the cookies. Thus the
  #   application must give `max_total_size`.
  # - They do not write or delete a cookie, and they set no cookie attributes.
  #   Write each cookie of the session with the same attributes. To delete a
  #   cookie, use the same `path` and `domain` options as for the write. A
  #   cookie whose name starts with `__Host-` or `__Secure-` also needs the
  #   `Secure` attribute in the deletion. Without that attribute, the browser
  #   ignores the deletion. The `secure` option of Rails gives the attribute.
  # - They do not seal, unseal or verify a session.
  #
  # ## How to find `max_total_size`
  #
  # `max_total_size` is the largest size, in bytes, that all cookies of the
  # session can have together. Use the smaller of these two numbers:
  #
  # - The request limit. Find the limit of the server and of each proxy for a
  #   request header. Subtract the size of the other cookies of the
  #   application. If a limit is for all request headers together, subtract
  #   the other request headers also. If a limit counts the full header line,
  #   also subtract 10 bytes. These are the 8 bytes of `Cookie: ` and the 2
  #   bytes of the line end. Subtract 2 bytes for the separator between the
  #   session cookies and the other cookies.
  # - The response limit. Find the limit of the server and of each proxy for
  #   the response headers. Subtract the other response headers. Subtract 174
  #   bytes for each cookie of the session: the text `Set-Cookie: `, the line
  #   end, and 160 bytes of attributes. Each cookie that the response deletes
  #   adds one more `Set-Cookie` line. The count of the stale names comes from
  #   the cookies of the request.
  #
  # Take each limit from the documentation of the server or the proxy. Do not
  # use the result of one test request as the limit.
  #
  # Example: Puma 8.1.4 refuses a request header whose value is larger than
  # 81,920 bytes. This is the `FIELD_VALUE` limit (80 * 1024) of its HTTP
  # parser. Puma has no setting for it. A proxy can have a smaller limit.
  # nginx 1.31.3 has the setting `large_client_header_buffers` for the request
  # limit. With its default of `4 8k`, nginx refuses a `Cookie` header whose
  # value is larger than 8,182 bytes. nginx has the setting `proxy_buffer_size`
  # for the response headers of the application. Its default is one memory
  # page. If the response headers do not fit in this buffer, nginx gives the
  # status 502.
  #
  # ## Rules for the application
  #
  # - Delete each cookie of `stale_names` in the same response that writes
  #   `cookies`. There are two reasons. The first reason is the size.
  #   `max_total_size` counts only the cookies that `split_session_cookie`
  #   gives. If a stale chunk cookie stays in the browser, the next `Cookie`
  #   header can be larger than the limit of the server. The server then
  #   refuses the request before the application runs. The second reason is
  #   the earlier session. If the new session is in one cookie, the stale
  #   chunk cookies are a full copy of the earlier sealed session. If they
  #   stay and the browser later has a head cookie with the marker of that
  #   earlier session, `join_session_cookie` gives the earlier session.
  # - If `split_session_cookie` raises `ArgumentError` because the cookies are
  #   larger than `max_total_size`, write no session cookie. The browser then
  #   keeps the cookies of the earlier session, and `join_session_cookie`
  #   gives that earlier value on the subsequent request. After a new sign-in,
  #   delete the session cookies (`session_cookie_names`). The earlier session
  #   can be the session of a different user. In other conditions, make a
  #   decision. Delete the session cookies so that the user signs in again, or
  #   keep the earlier session.
  # - Write and read the cookies with the same encoding. The cookie functions
  #   of one framework do this. `join_session_cookie` needs the decoded cookie
  #   values.
  # - Do not use other cookies with the names `name_0`, `name_1` and so on.
  #
  # If two responses write the session at the same time, the browser can hold
  # cookies of two sessions. `join_session_cookie` then gives one full session
  # or `nil`. It does not give a mix of two sessions. If the result is `nil`,
  # the user must sign in again.
  #
  # The browser can hold two sets of session cookies with different `Path` or
  # `Domain` attributes. The `Cookie` header can then have a name two times.
  # The framework selects one value for each name, as it does for one cookie.
  # For example, Rack 3.2.9 keeps the first value.
  #
  # ## Deploy sequence
  #
  # An application version that does not use `join_session_cookie` cannot
  # read a session in chunks. It reads the marker as the sealed value, and the
  # unseal function fails. For an application with more than one instance, use
  # this sequence:
  #
  # 1. Deploy a version that reads the session with `join_session_cookie`.
  #    This version writes the session in one cookie. When it writes or deletes
  #    that cookie, it also deletes each other name that
  #    `session_cookie_names` gives.
  # 2. When each instance runs that version, deploy the version that writes
  #    the session with `split_session_cookie`.
  #
  # Rollback hazard: a version that does not delete the chunk cookies writes
  # the cookie `name` and leaves the chunk cookies in the browser. The `Cookie`
  # header can then be larger than the limit of the server. Roll back only to
  # the version of step 1.
  module SessionCookie
    # The default of `max_cookie_size`: 4096 bytes minus 160 bytes. The 160
    # bytes are room for the cookie attributes, because RFC 6265 counts the
    # attributes in the size of a cookie.
    DEFAULT_MAX_COOKIE_SIZE = 3936

    # The result of `split_session_cookie`.
    #
    # @!attribute [r] cookies
    #   The cookies to write, in sequence. Each element is a pair: the cookie
    #   name and the cookie value. If the session is in chunks, the head
    #   cookie is the last element.
    #   @return [Array<Array(String, String)>]
    # @!attribute [r] stale_names
    #   The names of the cookies to delete. These are cookies of an earlier
    #   session that the new session does not use.
    #   @return [Array<String>]
    SplitResult = Data.define(:cookies, :stale_names)

    # The largest count of chunk cookies of one session.
    MAX_CHUNKS = 999

    # The start of the marker `chunks-N-T`.
    MARKER_PREFIX = "chunks-"

    # The count of characters of the tag `T` in the marker.
    TAG_LENGTH = 16

    # Each table has one element for each byte value.
    alphanumeric = [*"A".."Z", *"a".."z", *"0".."9"].join.bytes
    byte_table = ->(bytes) { Array.new(256) { |byte| bytes.include?(byte) }.freeze }

    # Tells if a byte is a cookie-name character of RFC 6265, and not `$` or
    # `%`.
    NAME_BYTES = byte_table.call(alphanumeric + "!#&'*+-.^_`|~".bytes)

    # Tells if a byte is a cookie-value character of RFC 6265.
    VALUE_BYTES = byte_table.call([0x21, *0x23..0x2B, *0x2D..0x3A, *0x3C..0x5B, *0x5D..0x7E])

    # The size of each byte in a header. An ASCII letter, a digit, `-`, `_` and
    # `.` have the size 1. A framework can write each other byte in the
    # percent-encoded form, which has 3 bytes.
    WEIGHTS = byte_table.call(alphanumeric + "-_.".bytes).map { |light| light ? 1 : 3 }.freeze

    # The classes of objects that answer `[]` and that are not the cookies of
    # a request.
    NOT_COOKIES = [String, Array, Symbol, Numeric, Proc, Method].freeze

    # The error text for an object that is not the cookies of a request.
    NOT_COOKIES_MESSAGE = "cookies must be the request cookies: an object that answers [] with a String key"

    private_constant :MAX_CHUNKS, :MARKER_PREFIX, :TAG_LENGTH, :NAME_BYTES, :VALUE_BYTES, :WEIGHTS, :NOT_COOKIES,
      :NOT_COOKIES_MESSAGE

    class << self
      # Gives the cookies to write for a sealed session, and the names of the
      # stale cookies to delete.
      #
      # If the session fits in one cookie, the result has one cookie with the
      # name `name` and the full value. If the session does not fit, the result
      # has the chunk cookies and then the head cookie.
      #
      # The size of a cookie is the size of its name, plus 1 for the `=`, plus
      # the size of its value. An ASCII letter, a digit, `-`, `_` and `.` count
      # as 1 byte. Each other byte counts as 3 bytes, because a framework can
      # write it in the percent-encoded form. For example, Rack and Rails write
      # each `+`, `/` and `=` of a cookie value as 3 bytes. Thus the size is an
      # upper limit for the size of the cookie in a header. Do not increase
      # `max_total_size` for a framework that writes fewer bytes. The total size
      # is the sum of the cookie sizes, plus 2 for each cookie after the first
      # one.
      #
      # The function writes no cookie. Delete each cookie of `stale_names`, and
      # write each cookie of `cookies`, in the same response.
      #
      # @example Write the session in a Rails controller
      #   sealed = client.session_manager.seal_session_from_auth_response(
      #     access_token: response.access_token,
      #     refresh_token: response.refresh_token,
      #     cookie_password: ENV["COOKIE_PASSWORD"]
      #   )
      #   # MAX_TOTAL_SIZE is the number that the application found for its
      #   # server and its proxies.
      #   begin
      #     result = WorkOS::SessionCookie.split_session_cookie("wos-session", sealed, cookies, MAX_TOTAL_SIZE)
      #   rescue ArgumentError
      #     # Write no session cookie. This is a new sign-in, so delete the
      #     # cookies of the earlier session.
      #     WorkOS::SessionCookie.session_cookie_names("wos-session", cookies).each do |cookie_name|
      #       cookies.delete(cookie_name, secure: true)
      #     end
      #     return head(:internal_server_error)
      #   end
      #   result.stale_names.each { |stale_name| cookies.delete(stale_name, secure: true) }
      #   result.cookies.each do |cookie_name, cookie_value|
      #     cookies[cookie_name] = {value: cookie_value, httponly: true, secure: true, same_site: :lax}
      #   end
      #
      # @param name [String] The cookie name that the application uses for the
      #   sealed session. It must have only ASCII letters, digits and the
      #   characters ``!#&'*+-.^_`|~``.
      # @param value [String] The sealed session that a seal function of the
      #   SDK gives.
      # @param existing_names [Enumerable<String, Symbol>, #to_hash] The cookie
      #   names of the current request. Give an Enumerable of names. As an
      #   alternative, give the request cookies (a Hash, or the cookie jar of
      #   Rails): the keys are then the names.
      # @param max_total_size [Integer] The largest size, in bytes, that all
      #   cookies of the session can have together.
      # @param max_cookie_size [Integer] The largest size, in bytes, of one
      #   cookie. Do not use a number above the default. A browser does not
      #   store a cookie that is larger than 4096 bytes, and it gives no error.
      #   If the attributes of one cookie are larger than 160 bytes, decrease
      #   this number by the difference.
      # @return [SplitResult] The cookies to write and the names to delete.
      # @raise [ArgumentError] If an argument is not valid, if
      #   `max_cookie_size` is too small for the value, or if the cookies
      #   together are larger than `max_total_size`. A session can have 999
      #   chunk cookies at most. With an error, the function gives no cookie to
      #   write.
      def split_session_cookie(name, value, existing_names, max_total_size, max_cookie_size = DEFAULT_MAX_COOKIE_SIZE)
        check_name(name)
        check_value(value)
        check_size(max_total_size, "max_total_size")
        check_size(max_cookie_size, "max_cookie_size")
        candidates = candidate_names(existing_names)

        cookies = session_cookies(name, value, max_cookie_size)
        size = total_size(cookies)
        if size > max_total_size
          raise ArgumentError, "the session cookies have a total size of #{size} bytes, " \
            "which is larger than max_total_size (#{max_total_size})"
        end

        written = cookies.map { |cookie_name, _cookie_value| cookie_name }
        SplitResult.new(cookies: cookies.freeze, stale_names: session_names(name, candidates, written).freeze)
      end

      # Gives the sealed session from the cookies of a request, or `nil`.
      #
      # The function reads the head cookie `name`. If its value is not a
      # marker, the result is that value. If its value is a marker, the
      # function reads the chunk cookies `name_0` to `name_{N-1}`, and no other
      # cookie. The result from chunk cookies is a UTF-8 String.
      #
      # The result is `nil` in each of these conditions:
      #
      # - The head cookie is absent or empty.
      # - A chunk cookie is absent or empty.
      # - The chunk values together are not valid UTF-8.
      # - The digest of the chunk values is not the digest in the marker.
      #
      # The function raises no error for the content of `cookies`, also for a
      # name or a value that is not valid UTF-8. It does not unseal or verify
      # the result: give the result to the session manager.
      #
      # @example Read the session in a Rails controller
      #   sealed = WorkOS::SessionCookie.join_session_cookie("wos-session", cookies)
      #   session = client.session_manager.load(seal_data: sealed, cookie_password: ENV["COOKIE_PASSWORD"])
      #   result = session.authenticate
      #
      # @param name [String] The cookie name that the application uses for the
      #   sealed session.
      # @param cookies [#[]] The cookies of the current request: an object
      #   that answers `[]` with a String key and gives the decoded cookie
      #   value. This is a Hash with String keys, the `request.cookies` Hash of
      #   Rack, or the cookie jar of Rails.
      # @return [String, nil] The sealed session, or `nil` if the request has no
      #   complete session.
      # @raise [ArgumentError] If `name` is not valid, or if `cookies` is not
      #   such an object (for example `nil`, a String or an Array).
      def join_session_cookie(name, cookies)
        check_name(name)
        check_cookies(cookies)

        head = read_cookie(cookies, name)
        return nil if head.nil?

        count, tag = parse_marker(head)
        return head if count.nil?

        joined = String.new(encoding: Encoding::BINARY)
        count.times do |index|
          part = read_cookie(cookies, "#{name}_#{index}")
          return nil if part.nil?

          joined << part.b
        end
        joined.force_encoding(Encoding::UTF_8)
        return nil unless joined.valid_encoding?
        # The comparison takes the same time for each tag.
        return nil unless OpenSSL.fixed_length_secure_compare(tag_of(joined), tag)

        joined
      end

      # Gives the names of all cookies of the session, for a logout.
      #
      # The result has each element of `existing_names` that is `name`, or
      # `name`, then `_`, then one or more ASCII digits. The names are in the
      # sequence of `existing_names`, and each name occurs one time. The
      # function deletes no cookie.
      #
      # @example Delete the session in a Rails controller
      #   WorkOS::SessionCookie.session_cookie_names("wos-session", cookies).each do |cookie_name|
      #     cookies.delete(cookie_name, secure: true)
      #   end
      #
      # @param name [String] The cookie name that the application uses for the
      #   sealed session.
      # @param existing_names [Enumerable<String, Symbol>, #to_hash] The cookie
      #   names of the current request. Give an Enumerable of names. As an
      #   alternative, give the request cookies (a Hash, or the cookie jar of
      #   Rails): the keys are then the names.
      # @return [Array<String>] The names of the cookies to delete.
      # @raise [ArgumentError] If `name` is not valid, or if `existing_names`
      #   is not such an object (for example `nil`, or an Array of pairs).
      def session_cookie_names(name, existing_names)
        check_name(name)
        session_names(name, candidate_names(existing_names), []).freeze
      end

      private

      def check_name(name)
        return if name.is_a?(String) && !name.empty? && name.each_byte.all? { |byte| NAME_BYTES[byte] }

        raise ArgumentError, "name must be a String of ASCII letters, digits and the characters !#&'*+-.^_`|~"
      end

      def check_value(value)
        unless value.is_a?(String) && !value.empty? && value.each_byte.all? { |byte| VALUE_BYTES[byte] }
          raise ArgumentError, "value must be a String of cookie-value characters (RFC 6265), and not empty"
        end
        raise ArgumentError, "value must not be a chunk marker" if parse_marker(value)
      end

      def check_size(size, label)
        raise ArgumentError, "#{label} must be an Integer" unless size.is_a?(Integer)
      end

      def check_cookies(cookies)
        return if cookies.respond_to?(:[]) && NOT_COOKIES.none? { |kind| cookies.is_a?(kind) }

        raise ArgumentError, NOT_COOKIES_MESSAGE
      end

      # Gives the elements of `existing_names` that can be cookie names, as
      # Strings.
      def candidate_names(existing_names)
        elements =
          if existing_names.respond_to?(:to_hash)
            hash = existing_names.to_hash
            raise ArgumentError, "existing_names.to_hash must give a Hash" unless hash.is_a?(Hash)

            hash.keys
          elsif existing_names.is_a?(Enumerable)
            existing_names.to_a
          else
            raise ArgumentError, "existing_names must be an Enumerable of cookie names, or the request cookies"
          end

        elements.filter_map do |element|
          # A pair shows that the caller gave the cookies as a list of pairs.
          raise ArgumentError, "existing_names must hold cookie names, not pairs" if element.is_a?(Array)

          element = element.to_s if element.is_a?(Symbol)
          element if element.is_a?(String)
        end
      end

      # Gives each candidate that is a session cookie name of `name` and that
      # is not in `excluded`. Each name occurs one time.
      def session_names(name, candidates, excluded)
        seen = excluded.to_h { |cookie_name| [cookie_name.b, true] }
        candidates.select do |candidate|
          next false unless session_cookie_name?(name, candidate)

          key = candidate.b
          next false if seen.key?(key)

          seen[key] = true
        end
      end

      # Tells if `candidate` is `name`, or `name`, then `_`, then one or more
      # ASCII digits. The comparison uses bytes, so that a String that is not
      # valid in its encoding gives no error.
      def session_cookie_name?(name, candidate)
        extra = candidate.bytesize - name.bytesize
        return false if extra.negative? || extra == 1
        return false unless candidate.byteslice(0, name.bytesize).b == name.b
        return true if extra.zero?

        candidate.getbyte(name.bytesize) == "_".ord && digits?(candidate.byteslice(name.bytesize + 1, extra - 1))
      end

      # Tells if the text has only ASCII digits. The comparison uses bytes.
      def digits?(text)
        text.b.delete("0-9").empty?
      end

      # Gives the count and the tag of a marker `chunks-N-T`. Gives `nil` for
      # each other text. `N` has 1 to 3 ASCII digits, and its first digit is
      # not `0`. `T` has exactly 16 characters of `0` to `9` and `a` to `f`.
      def parse_marker(text)
        digits_length = text.bytesize - MARKER_PREFIX.bytesize - 1 - TAG_LENGTH
        return nil unless digits_length.between?(1, 3)

        bytes = text.b
        digits = bytes.byteslice(MARKER_PREFIX.bytesize, digits_length)
        tag = bytes.byteslice(-TAG_LENGTH, TAG_LENGTH)
        return nil unless bytes.start_with?(MARKER_PREFIX) && bytes.getbyte(-TAG_LENGTH - 1) == "-".ord
        return nil unless digits?(digits) && !digits.start_with?("0")
        return nil unless tag.delete("0-9a-f").empty?

        [digits.to_i, tag]
      end

      # Gives the first 16 hexadecimal characters of the SHA-256 digest of the
      # bytes of the text.
      def tag_of(text)
        Digest::SHA256.hexdigest(text)[0, TAG_LENGTH]
      end

      # Gives the value of one cookie. Gives `nil` if the cookie is absent or
      # empty, or if its value is not a String.
      def read_cookie(cookies, cookie_name)
        found = cookies[cookie_name]
        found if found.is_a?(String) && !found.empty?
      rescue NameError, IndexError
        # A Struct and a MatchData raise such an error for a key that they do
        # not have, and the message shows the key. A NoMethodError is also a
        # NameError. Its message shows the key if the object uses the key as a
        # method name. The key has the text of `name`, so the function gives
        # an error with a fixed text and no cause.
        raise ArgumentError, NOT_COOKIES_MESSAGE, cause: nil
      end

      def weight(text)
        text.each_byte.sum { |byte| WEIGHTS[byte] }
      end

      def cookie_size(cookie_name, cookie_value)
        weight(cookie_name) + 1 + weight(cookie_value)
      end

      # The `Cookie` header has the text `; ` between two cookies.
      def total_size(cookies)
        cookies.sum { |cookie_name, cookie_value| cookie_size(cookie_name, cookie_value) } + 2 * (cookies.length - 1)
      end

      # Gives the one cookie of a session that fits, or the chunk cookies and
      # then the head cookie.
      def session_cookies(name, value, max_cookie_size)
        return [[name, value].freeze] if cookie_size(name, value) <= max_cookie_size

        cookies = chunk_cookies(name, value, max_cookie_size)
        marker = "#{MARKER_PREFIX}#{cookies.length}-#{tag_of(value)}"
        if cookie_size(name, marker) > max_cookie_size
          raise ArgumentError, "max_cookie_size (#{max_cookie_size}) is too small for the head cookie"
        end

        cookies << [name, marker].freeze
      end

      def chunk_cookies(name, value, max_cookie_size)
        cookies = []
        position = 0
        while position < value.bytesize
          raise ArgumentError, "the value needs more than #{MAX_CHUNKS} chunks" if cookies.length >= MAX_CHUNKS

          chunk_name = "#{name}_#{cookies.length}"
          length = chunk_length(value, position, max_cookie_size - weight(chunk_name) - 1)
          if length.zero?
            raise ArgumentError, "max_cookie_size (#{max_cookie_size}) is too small for one byte of the value"
          end

          cookies << [chunk_name, value.byteslice(position, length)].freeze
          position += length
        end
        cookies
      end

      # Gives the byte length of the longest part of `value` that starts at
      # `position` and whose weight is not larger than `capacity`.
      def chunk_length(value, position, capacity)
        used = 0
        finish = position
        while finish < value.bytesize
          step = WEIGHTS[value.getbyte(finish)]
          break if used + step > capacity

          used += step
          finish += 1
        end
        finish - position
      end
    end
  end
end
