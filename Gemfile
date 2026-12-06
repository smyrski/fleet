# frozen_string_literal: true

source "https://rubygems.org"

ruby file: ".ruby-version"

# Control plane
gem "importmap-rails"
gem "propshaft"
gem "rails", "~> 8.1.4"
gem "stimulus-rails"
gem "turbo-rails"

# Durable execution
gem "temporalio"

# LLM provider abstraction and MCP client
gem "ruby_llm"
gem "ruby_llm-mcp"

# Official MCP Ruby SDK: used by the generated per-agent scripts server and spike servers
gem "mcp"
gem "rackup"
gem "webrick"

# Typing
gem "sorbet-runtime"

# Config, schema, bundles
gem "json-schema"
gem "minitar"
gem "toml-rb"

# Registry databases: Postgres in deployments, SQLite in development and test
gem "pg"
gem "sqlite3"

# HTTP services (gateway, MCP servers, authority endpoint)
gem "puma"

# Secrets
gem "vault"

# AWS credentials for fleet's own processes (IRSA web identity via STS); required lazily by
# Fleet::AwsCredentials so the CLI never loads it
gem "aws-sdk-core", "~> 3.273", require: false
# Amazon SQS for queue triggers (design §7.5), consumed by the control worker with the same
# credential chain; required lazily by the SQS queue adapter
gem "aws-sdk-sqs", "1.122.0", require: false
# AWS service APIs for the `aws` platform tool service (lib/fleet/mcp/aws, ADR-0011 §2),
# exact pins compatible with aws-sdk-core 3.263; required lazily on a tool call, so the CLI
# never loads them
gem "aws-sdk-autoscaling", "1.173.0", require: false
gem "aws-sdk-cloudtrail", "1.133.0", require: false
gem "aws-sdk-cloudwatch", "1.154.0", require: false
gem "aws-sdk-ec2", "1.663.0", require: false
gem "aws-sdk-ecs", "1.254.0", require: false
gem "aws-sdk-elasticloadbalancingv2", "1.164.0", require: false
gem "aws-sdk-health", "1.111.0", require: false
gem "aws-sdk-rds", "1.329.0", require: false

# Observability
gem "logger"
# OpenTelemetry tracing (design §17). Required only by Fleet::Telemetry.setup, when an OTLP
# endpoint is configured, so the CLI and untraced processes never load it.
gem "opentelemetry-exporter-otlp", "~> 0.37", require: false
gem "opentelemetry-sdk", "~> 1.13", require: false

group :development, :test do
  # Not required by Bundler: dotenv 3 would hook into Rails and load .env into every test
  # process, putting real provider keys within reach of specs. Entry points that want it
  # (bin/fleet-brain, bin/dev, the spikes) require it explicitly.
  gem "dotenv", require: false
  gem "rack-test"
  gem "rake"
  gem "rspec"
  gem "rspec-rails"
  gem "rubocop", require: false
  gem "rubocop-rails", require: false
  gem "rubocop-rspec", require: false
  gem "rubocop-sorbet", require: false
  gem "simplecov", require: false
  gem "sorbet", require: false
  gem "tapioca", require: false
  gem "webmock"
end
