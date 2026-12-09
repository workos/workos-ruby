# frozen_string_literal: true

# @oagen-ignore-file
require "aws-sdk-sts"
require_relative "aws/version"

# This gem does not depend on the WorkOS SDK gem. The parent modules are
# opened here so it loads before the SDK, after it, or without it.
module WorkOS
  module WorkloadIdentity
    # Identity token provider for AWS. It asks STS for a signed JWT that
    # identifies the workload's IAM principal (`sts:GetWebIdentityToken`,
    # IAM outbound identity federation).
    #
    # The account must have outbound identity federation enabled, and the
    # principal needs permission for `sts:GetWebIdentityToken`.
    #
    # @example
    #   credentials = WorkOS::WorkloadIdentity::Credentials.new(
    #     client_id: "client_123",
    #     identity_token_provider: WorkOS::WorkloadIdentity::AWS.aws_sts("us-east-1")
    #   )
    module AWS
      # Raised when STS cannot supply an identity token.
      class Error < StandardError; end

      SIGNING_ALGORITHM = "RS256"
      # Seconds allowed for connecting to STS, and for STS to answer.
      HTTP_TIMEOUT = 10

      # Builds the STS client once, from the AWS SDK's default credential
      # chain. Fails here, not on first use, when there is no region.
      #
      # The provider takes no audience here. The credentials know the client
      # ID, so they pass the audience of the client,
      # `urn:workos:client:<client_id>`, on each call.
      #
      # @param region [String, nil] The AWS region whose STS endpoint to
      #   call. When nil, the region the AWS SDK resolves (`AWS_REGION`, the
      #   shared config file) is used.
      # @return [#call] A provider: each `call(audience:)` makes one STS
      #   request and returns the JWT. It keeps no cache and does not retry.
      # @raise [Error] when no region is given and the AWS SDK finds none.
      def self.aws_sts(region = nil)
        Provider.new(region)
      end

      class Provider
        # `sts_client` exists for this gem's tests only: anything with a
        # `get_web_identity_token(audience:, signing_algorithm:)` method.
        def initialize(region = nil, sts_client: nil)
          @sts_client = sts_client || build_client(region)
          @region = sts_client ? region : @sts_client.config.region
        end

        # @param audience [String] The audience to request the token for.
        #   `WorkOS::WorkloadIdentity::Credentials` passes the audience of
        #   the client, `urn:workos:client:<client_id>`.
        # @return [String] the JWT that STS issued
        # @raise [Error]
        def call(audience:)
          raise ArgumentError, "audience is required" unless audience.is_a?(String) && !audience.strip.empty?

          web_identity_token(audience)
        end

        # Never dumps the STS client, which holds the AWS credentials.
        def inspect
          "#<#{self.class.name} region=#{@region.inspect}>"
        end

        private

        def web_identity_token(audience)
          # No duration is sent, so STS applies its default lifetime.
          response = @sts_client.get_web_identity_token(audience: [audience], signing_algorithm: SIGNING_ALGORITHM)
          token = response.web_identity_token
          raise Error, "sts:GetWebIdentityToken returned no token." unless token.is_a?(String) && !token.empty?

          token
        rescue Error
          raise
        rescue ::Aws::Errors::ServiceError => e
          raise Error, "sts:GetWebIdentityToken failed with #{e.code}: #{e.message}"
        rescue => e
          raise Error, "sts:GetWebIdentityToken failed: #{e.class}: #{e.message}"
        end

        # GetWebIdentityToken is not served by the global STS endpoint, so
        # the client is pinned to the regional endpoint of its region, even
        # where the environment asks for the legacy global one. The AWS SDK's
        # own retries are off (in every retry mode): a provider makes one
        # request per call, and the WorkOS SDK retries the provider. That one
        # request gets the time limit the other providers use, in place of
        # the AWS SDK's 15 seconds to connect and 60 to read.
        def build_client(region)
          options = {
            sts_regional_endpoints: "regional",
            max_attempts: 1,
            retry_limit: 0,
            http_open_timeout: HTTP_TIMEOUT,
            http_read_timeout: HTTP_TIMEOUT
          }
          options[:region] = region.to_s unless region.nil? || region.to_s.strip.empty?
          client = ::Aws::STS::Client.new(**options)
          if client.config.region.end_with?("-global")
            raise Error, "sts:GetWebIdentityToken needs a regional STS endpoint; #{client.config.region} is not a region."
          end

          client
        rescue ::Aws::Errors::MissingRegionError
          raise Error, "No AWS region. Pass one to aws_sts(region), or set AWS_REGION."
        rescue ::Aws::Errors::InvalidRegionError => e
          raise Error, "The AWS region is not valid: #{e.message.lines.first.to_s.strip}"
        end
      end
      private_constant :Provider
    end
  end
end
