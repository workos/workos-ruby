# V11 Migration Guide

This guide lists the breaking changes between `workos` 10.7.0 and 11.0.0. For each change, it shows how to update your code.

## At a Glance

- For 87 more webhook event types, `event.data` is now a typed model. In 10.7.0, it is a Hash.
- Version 11.0.0 removes `client.pipes_provider`. Its two methods are now on `client.pipes`.
- Four Directory Sync methods have new names.
- Two constants are gone, and one class has a new letter case.
- The SDK now requires the `jwt` gem, version 3.3.1 or later, and the session verifier has new rules.

The JSON that the SDK sends and reads does not change. The keyword arguments of each service method stay the same.

## How to Upgrade

Ruby has no compile step. Each of these changes causes an error only when the changed line runs.

1. Change the version in your `Gemfile`, then run `bundle update workos`:

   ```ruby
   gem "workos", "~> 11.0"
   ```

2. Search your code for each text in the first table below. Correct each result.
3. If you use Sorbet, run `srb tc`.
4. Run your tests. Make sure that a test runs each webhook handler.

| Search for | Section |
| --- | --- |
| `.data[`, `.data.dig(`, `.data.fetch(`, `.data.to_h` | 1 |
| `pipes_provider`, `PipesProvider` | 2 |
| `list_directory_groups`, `list_directory_users`, `get_directory_group`, `get_directory_user` | 3 |
| `PkceNotSupportedOAuthErrorBody`, `JWK_ALGORITHMS` | 4 |
| `.secret`, `.user_code`, `.occurred_at` | 5 |

The second table shows the messages that Ruby gives for code of 10.7.0.

| Ruby message | Section |
| --- | --- |
| `NoMethodError: undefined method '[]' for an instance of WorkOS::DirectoryUser` | 1 |
| `NoMethodError: undefined method 'pipes_provider' for an instance of WorkOS::Client` | 2 |
| `NameError: uninitialized constant WorkOS::PipesProvider` | 2 |
| `NoMethodError: undefined method 'list_directory_groups' for an instance of WorkOS::DirectorySync` | 3 |
| `NameError: uninitialized constant WorkOS::PkceNotSupportedOAuthErrorBody` | 4 |
| `NameError: uninitialized constant WorkOS::SessionManager::JWK_ALGORITHMS` | 4 |

## 1. Webhook Event Data

`client.webhooks.construct_event` gives a `WorkOS::WebhookEvent`. In 10.7.0, `event.data` is a typed model for 64 event types and a Hash for each other event type. In 11.0.0, `event.data` is a typed model for each of the 151 event types of the API.

Thus `event.data` changes from a Hash to a model for 87 event types. The appendix lists each one. The most frequent ones are:

- `user.created`, `user.updated` and `user.deleted`
- `dsync.user.created` and `dsync.user.deleted`
- `dsync.group.created` and `dsync.group.deleted`
- `group.created`, `group.updated` and `group.deleted`

A model has no `[]` method. For these event types, the code of 10.7.0 has these results in 11.0.0:

| Code of 10.7.0 | Result in 11.0.0 |
| --- | --- |
| `event.data["id"]` | `NoMethodError` |
| `event.data.dig("email")`, `event.data.fetch("email")` | `NoMethodError` |
| `event.data.to_h["id"]` | `nil`, with no error: `to_h` of a model has Symbol keys |

Use one of these two corrections:

- Read a field as a method: `event.data.id`.
- Read the Hash of the payload: `event.raw["data"]["id"]`. This Hash has String keys, as `event.data` has in 10.7.0.

### Before

```ruby
event = client.webhooks.construct_event(payload: payload, sig_header: signature, secret: secret)

if event.event == "user.created"
  user_id = event.data["id"]
  email = event.data["email"]
end
```

### After

```ruby
event = client.webhooks.construct_event(payload: payload, sig_header: signature, secret: secret)

if event.event == "user.created"
  user_id = event.data.id
  email = event.data.email
end
```

### No change

- The 64 event types that have a model in 10.7.0 keep the same model class.
- An event type that the SDK does not know continues to give a Hash.
- `event.id`, `event.event`, `event.created_at` and `event.raw` do not change.

## 2. Pipes Provider

Version 10.7.0 has the accessor `client.pipes_provider` and the class `WorkOS::PipesProvider`. Version 11.0.0 removes them. The two methods of the class are now on `client.pipes`. The method names and the keyword arguments do not change.

| Call in 10.7.0 | Call in 11.0.0 |
| --- | --- |
| `client.pipes_provider.list_organization_data_integration_configurations` | `client.pipes.list_organization_data_integration_configurations` |
| `client.pipes_provider.update_organization_data_integration_configuration` | `client.pipes.update_organization_data_integration_configuration` |

Version 11.0.0 also removes the constant `WorkOS::Types::PipesProviderOwnership`. Use `WorkOS::Types::PipesOwnership`, which has the same values in 10.7.0 and in 11.0.0.

### Before

```ruby
configurations = client.pipes_provider.list_organization_data_integration_configurations(
  organization_id: "org_01EHZNVPK3SFK441A1RGBFSHRT",
  ownership: WorkOS::Types::PipesProviderOwnership::ORGANIZATION
)
```

### After

```ruby
configurations = client.pipes.list_organization_data_integration_configurations(
  organization_id: "org_01EHZNVPK3SFK441A1RGBFSHRT",
  ownership: WorkOS::Types::PipesOwnership::ORGANIZATION
)
```

## 3. Directory Sync

Four methods of `client.directory_sync` have new names. The keyword arguments and the return types do not change.

| Method in 10.7.0 | Method in 11.0.0 |
| --- | --- |
| `list_directory_groups` | `list_groups_for_directory` |
| `list_directory_users` | `list_users_for_directory` |
| `get_directory_group` | `get_group_for_directory` |
| `get_directory_user` | `get_user_for_directory` |

The methods `list_groups`, `list_users`, `get_group` and `get_user` do not change.

### Before

```ruby
groups = client.directory_sync.list_directory_groups(directory_id: "directory_01ECAZ4NV9QMV47GW873HDCX74")
group = client.directory_sync.get_directory_group(
  directory_id: "directory_01ECAZ4NV9QMV47GW873HDCX74",
  group_id: "directory_group_01E1JJS84MFPPQ3G655FHTKX6Z"
)
```

### After

```ruby
groups = client.directory_sync.list_groups_for_directory(directory_id: "directory_01ECAZ4NV9QMV47GW873HDCX74")
group = client.directory_sync.get_group_for_directory(
  directory_id: "directory_01ECAZ4NV9QMV47GW873HDCX74",
  group_id: "directory_group_01E1JJS84MFPPQ3G655FHTKX6Z"
)
```

## 4. Constants

| Constant in 10.7.0 | In 11.0.0 |
| --- | --- |
| `WorkOS::PkceNotSupportedOAuthErrorBody` | `WorkOS::PKCENotSupportedOAuthErrorBody` |
| `WorkOS::PipesProvider` | `WorkOS::Pipes` (refer to section 2) |
| `WorkOS::Types::PipesProviderOwnership` | `WorkOS::Types::PipesOwnership` (refer to section 2) |
| `WorkOS::SessionManager::JWK_ALGORITHMS` | Removed |

### `WorkOS::SessionManager::JWK_ALGORITHMS`

Each release from 7.0.0 through 10.7.0 has this constant with the value `["RS256"]`. Version 11.0.0 removes it, because the session verifier no longer has a list of algorithms (refer to section 7).

Remove each use of the constant. `authenticate` and `decode_jwt` have no algorithm parameter. If your code uses the value for its own purposes, define the value in your code.

## 5. Attributes That Can Be `nil`

In the Sorbet signatures of the SDK, three attributes change from `String` to `T.nilable(String)`:

- `WorkOS::WebhookEndpoint#secret`
- `WorkOS::ClaimViewResponse#user_code`
- `WorkOS::AuditLogEvent#occurred_at`

Add a check for `nil` before you use the value. Sorbet reports each use that has no check.

For a request with a scoped API key, the API gives the secret of a webhook endpoint only in the response that creates the endpoint. In other responses, `WebhookEndpoint#secret` is `nil`.

### Before

```ruby
length = endpoint.secret.length
```

### After

```ruby
length = endpoint.secret.nil? ? 0 : endpoint.secret.length
```

## 6. Dependencies

The requirement for the `jwt` gem changes from `~> 3.1` to `~> 3.3`, `>= 3.3.1`. `bundle update workos` also updates the `jwt` gem. If your `Gemfile` holds `jwt` below 3.3.1, change that requirement first.

The Ruby requirement (`>= 3.3`) and the requirements for `logger` and `zeitwerk` do not change.

## 7. Session Verification

The public methods, keyword arguments and return types of `WorkOS::SessionManager` and `WorkOS::Session` do not change. The failure reason constants do not change. The one exception is the `JWK_ALGORITHMS` constant (refer to section 4).

The rules for the access token of a session are different. Version 10.7.0 accepts only the `RS256` algorithm. Version 11.0.0 accepts each algorithm that the JWKS key of the token can verify, for example `ES256`.

In these conditions, 10.7.0 gives a valid session and 11.0.0 gives the `invalid_jwt` reason:

- The JWKS key of the token has an `alg` member that is different from the `alg` of the token.
- The JWKS key of the token has a `use` member that is not `sig`.
- The token has a `crit` header.

In these conditions, the result of 10.7.0 is a failure and 11.0.0 gives a valid session:

- The JWKS has a key that is not an RSA key, and the token is a correct `RS256` token. In 10.7.0, one such key makes each session check fail with the `invalid_jwt` reason.
- The token has a different algorithm, for example `ES256`, and its JWKS key can verify it. In 10.7.0, the reason is `invalid_jwt_algorithm`.

A JWKS response that is not JSON now gives the `invalid_jwt` reason. In 10.7.0, `authenticate` raises `JSON::ParserError`.

## 8. Items That Do Not Change

- **JSON.** The JSON property names and the values of the enum constants do not change.
- **Keyword arguments.** No service method has a keyword argument with a new name, and no service method has a new required keyword argument.
- **Names that are now a different name for a second class.** `WorkOS::ErrorBodyWithCode`, `WorkOS::ItContactListListMetadata`, `WorkOS::CreateRedirectUri` and `WorkOS::Types::RadarListType` continue to work. Each one is now the same class as `WorkOS::ApplicationTokenExchangeFailedDataError`, `WorkOS::IssuerTrustListListMetadata`, `WorkOS::ClaimViewResponseResource` and `WorkOS::Types::RadarDetectionListType`. The attributes and the values do not change.
- **Agent blueprint permissions.** The `permissions:` argument of `client.agents.create_blueprint` and `update_blueprint` continues to accept an Array of Strings.
- **Other Directory Sync methods.** `list_directories`, `get_directory`, `delete_directory`, `list_groups`, `list_users`, `get_group` and `get_user` do not change.

## Appendix: Event Types With a New Type of `event.data`

For each of these 87 event types, `event.data` is a Hash in 10.7.0 and a typed model in 11.0.0.

| Family | Count | Event types |
| --- | --- | --- |
| `action` | 2 | `action.authentication.denied`, `action.user_registration.denied` |
| `agent` | 18 | `agent.blueprint.created`, `agent.blueprint.deleted`, `agent.blueprint.updated`, `agent.identity.deleted`, `agent.identity.merged`, `agent.instance.created`, `agent.instance.deleted`, `agent.instance.session.created`, `agent.instance.session.revoked`, `agent.registration.claim.attempt.created`, `agent.registration.claim.completed`, `agent.registration.created`, `agent.registration.credential.issued`, `agent.registration.deleted`, `agent.registration.expired`, `agent.registration.organization.switched`, `agent.registration.refreshed`, `agent.registration.revoked` |
| `api_key` | 1 | `api_key.updated` |
| `application` | 6 | `application.client_access_denied`, `application.grant.created`, `application.grant.downscoped`, `application.grant.revoked`, `application.token_exchange_failed`, `application.token_exchange_succeeded` |
| `authentication` | 3 | `authentication.email_verification_failed`, `authentication.mfa_failed`, `authentication.reauthentication_succeeded` |
| `connection` | 1 | `connection.saml_certificate_replaced` |
| `dsync` | 6 | `dsync.group.created`, `dsync.group.deleted`, `dsync.token.created`, `dsync.token.revoked`, `dsync.user.created`, `dsync.user.deleted` |
| `feature_flags` | 8 | `feature_flags.flag.created`, `feature_flags.flag.deleted`, `feature_flags.flag.updated`, `feature_flags.flag_rule.created`, `feature_flags.flag_rule.deleted`, `feature_flags.flag_rule.updated`, `feature_flags.flag_target.created`, `feature_flags.flag_target.deleted` |
| `group` | 3 | `group.created`, `group.deleted`, `group.updated` |
| `issuer_trust` | 3 | `issuer_trust.created`, `issuer_trust.deleted`, `issuer_trust.updated` |
| `pipes` | 9 | `pipes.account_connection.add_failed`, `pipes.account_connection.connected`, `pipes.account_connection.connection_failed`, `pipes.account_connection.disconnected`, `pipes.account_connection.reauthorization_needed`, `pipes.connected_account.connected`, `pipes.connected_account.connection_failed`, `pipes.connected_account.disconnected`, `pipes.connected_account.reauthorization_needed` |
| `protected_resource` | 3 | `protected_resource.created`, `protected_resource.deleted`, `protected_resource.updated` |
| `radar` | 1 | `radar.challenge_created` |
| `resource_export` | 4 | `resource_export.completed`, `resource_export.created`, `resource_export.downloaded`, `resource_export.failed` |
| `user` | 3 | `user.created`, `user.deleted`, `user.updated` |
| `vault` | 13 | `vault.byok_key.deleted`, `vault.byok_key.verification_completed`, `vault.data.created`, `vault.data.deleted`, `vault.data.read`, `vault.data.updated`, `vault.dek.decrypted`, `vault.dek.read`, `vault.dek.rekeyed`, `vault.kek.created`, `vault.kek.deleted`, `vault.metadata.read`, `vault.names.listed` |
| `waitlist_user` | 3 | `waitlist_user.approved`, `waitlist_user.created`, `waitlist_user.denied` |
