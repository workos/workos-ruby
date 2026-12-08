# frozen_string_literal: true

# @oagen-ignore-file

# typed: strong

module WorkOS
  module WorkloadIdentity
    module AWS
      class Error < StandardError; end

      VERSION = T.let(T.unsafe(nil), String)
      SIGNING_ALGORITHM = T.let(T.unsafe(nil), String)
      HTTP_TIMEOUT = T.let(T.unsafe(nil), Integer)

      sig { params(region: T.nilable(String)).returns(Provider) }
      def self.aws_sts(region = nil); end

      class Provider
        sig { params(region: T.nilable(String), sts_client: T.untyped).void }
        def initialize(region = nil, sts_client: nil); end

        sig { params(audience: String).returns(String) }
        def call(audience:); end

        sig { returns(String) }
        def inspect; end
      end
      private_constant :Provider
    end
  end
end
