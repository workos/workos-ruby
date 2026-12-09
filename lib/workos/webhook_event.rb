# frozen_string_literal: true

# @oagen-ignore-file — hand-maintained runtime
require "json"

module WorkOS
  # Typed wrapper around a parsed webhook event payload.
  #
  #   event = client.webhooks.construct_event(
  #     payload: body, sig_header: sig, secret: ENV["WORKOS_WEBHOOK_SECRET"]
  #   )
  #   event.event      # => "connection.activated"
  #   event.id         # => "evt_01..."
  #   event.data       # => WorkOS::ConnectionActivatedData (typed) or Hash (unknown event)
  #   event.created_at # => "2026-04-16T..."
  #   event.raw        # => original Hash for escape hatch
  class WebhookEvent
    attr_reader :id, :event, :data, :created_at, :raw

    # Map of event type string -> data model class name.
    # The generator writes the map from the spec, so each event of the spec
    # has an entry. An event that is not in the map returns the raw hash.
    EVENT_DATA_MODELS = WebhookEventDataModels::BY_EVENT

    def initialize(raw_hash)
      @raw = raw_hash
      @id = raw_hash["id"]
      @event = raw_hash["event"]
      @created_at = raw_hash["created_at"]
      @data = coerce_data(raw_hash["data"])
    end

    private

    def coerce_data(data_hash)
      return data_hash unless data_hash.is_a?(Hash) && @event
      model_name = EVENT_DATA_MODELS[@event]
      return data_hash unless model_name

      klass = Object.const_get(model_name)
      klass.new(data_hash)
    rescue NameError, JSON::ParserError
      data_hash
    end
  end
end
