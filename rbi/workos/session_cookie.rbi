# frozen_string_literal: true

# @oagen-ignore-file — hand-maintained signatures for lib/workos/session_cookie.rb

# typed: strong

module WorkOS
  module SessionCookie
    DEFAULT_MAX_COOKIE_SIZE = T.let(T.unsafe(nil), Integer)

    # `SplitResult` is `Data.define(:cookies, :stale_names)` in lib/.
    class SplitResult
      # Each element is a pair: the cookie name and the cookie value.
      sig { returns(T::Array[[String, String]]) }
      def cookies; end

      sig { returns(T::Array[String]) }
      def stale_names; end
    end

    class << self
      # `existing_names` is an Enumerable of cookie names (String or Symbol),
      # or an object that answers `to_hash`: a Hash, or the cookie jar of
      # Rails. The keys of that Hash are then the names. Sorbet has no type
      # for an object that answers `to_hash`, so the type is `T.untyped`.
      sig do
        params(
          name: String,
          value: String,
          existing_names: T.untyped,
          max_total_size: Integer,
          max_cookie_size: Integer
        ).returns(WorkOS::SessionCookie::SplitResult)
      end
      def split_session_cookie(name, value, existing_names, max_total_size, max_cookie_size = T.unsafe(nil)); end

      # `cookies` is an object that answers `[]` with a String key: a Hash, the
      # `request.cookies` Hash of Rack, or the cookie jar of Rails. Sorbet has
      # no type for such an object, so the type is `T.untyped`.
      sig { params(name: String, cookies: T.untyped).returns(T.nilable(String)) }
      def join_session_cookie(name, cookies); end

      sig { params(name: String, existing_names: T.untyped).returns(T::Array[String]) }
      def session_cookie_names(name, existing_names); end
    end
  end
end
