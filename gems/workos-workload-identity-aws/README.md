# workos-workload-identity-aws

AWS identity token provider for [WorkOS](https://workos.com) workload identity federation. With it, a workload on AWS calls the WorkOS API using a token STS issues for its IAM principal, and no API key is stored.

Use it with the [`workos`](https://rubygems.org/gems/workos) gem. This gem depends on the AWS SDK's STS client (`aws-sdk-sts`); the `workos` gem does not.

## Installation

```ruby
gem "workos"
gem "workos-workload-identity-aws"
```

## Usage

```ruby
require "workos"
require "workos-workload-identity-aws"

credentials = WorkOS::WorkloadIdentity::Credentials.new(
  client_id: "client_...",
  environment_id: "environment_...",
  identity_token_provider: WorkOS::WorkloadIdentity::AWS.aws_sts("us-east-1")
)

client = WorkOS::Client.new(credentials: credentials)
```

The argument is the AWS region; leave it out to use the region the AWS SDK resolves (`AWS_REGION` or the shared config file). With no region, `aws_sts` raises.

The provider takes no audience. The credentials pass the audience of the client, `urn:workos:client:<client_id>`, to the provider on each call.

Requirements on the AWS side:

- Outbound identity federation is enabled for the account.
- The workload's IAM principal is allowed to call `sts:GetWebIdentityToken`.

Each call makes one `GetWebIdentityToken` request with `RS256`, through the AWS SDK's default credential chain, on the regional STS endpoint. The provider keeps no cache and does not retry (the AWS SDK's own retries are turned off); the SDK does both. The request has 10 seconds to connect and 10 seconds to wait for an answer.
