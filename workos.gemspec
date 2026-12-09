# frozen_string_literal: true

require "English"

lib = File.expand_path("lib", __dir__)
$LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)
require "workos/version"

Gem::Specification.new do |spec|
  spec.name = "workos"
  spec.version = WorkOS::VERSION
  spec.authors = ["WorkOS"]
  spec.email = ["support@workos.com"]
  spec.description = "API client for WorkOS"
  spec.summary = "API client for WorkOS"
  spec.homepage = "https://github.com/workos/workos-ruby"
  spec.license = "MIT"
  spec.metadata = {
    "documentation_uri" => "https://docs.workos.com/sdk/ruby"
  }

  # gems/ holds the workload identity provider gems. Each is packaged and
  # released on its own and is not part of this gem. sorbet/ holds the type
  # check's own files, which are used in development only.
  spec.files = `git ls-files`.split($INPUT_RECORD_SEPARATOR).reject { |file| file.start_with?("gems/", "sorbet/") }
  spec.require_paths = ["lib"]

  spec.add_dependency "jwt", "~> 3.3", ">= 3.3.1"
  spec.add_dependency "logger", "~> 1.7"
  spec.add_dependency "zeitwerk", "~> 2.6"

  spec.add_development_dependency "bundler", ">= 2.0.1"
  spec.add_development_dependency "minitest", "~> 6.0"
  spec.add_development_dependency "rake"
  spec.add_development_dependency "standard", "~> 1.49"
  spec.add_development_dependency "webmock", "~> 3.26"

  spec.required_ruby_version = ">= 3.3"
end
