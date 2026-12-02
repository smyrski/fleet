# typed: false
# frozen_string_literal: true

require "logger"
require "stringio"
require "fleet/aws_credentials"

RSpec.describe Fleet::AwsCredentials::Source do
  let(:snapshot) { Fleet::AwsCredentials::Snapshot }
  let(:clock) { [1_000_000] }
  let(:log) { StringIO.new }

  # Issues ASIA1, ASIA2, ... each living `lifetime_ms` from the clock at fetch time, or raises
  # what the queue holds next.
  let(:fetcher_class) do
    Class.new do
      include Fleet::AwsCredentials::Fetcher

      attr_reader :count
      attr_accessor :failures

      define_method(:issue) do |clock, lifetime_ms|
        @clock = clock
        @lifetime_ms = lifetime_ms
        @count = 0
        @failures = []
        self
      end

      define_method(:fetch) do
        raise @failures.shift if @failures.any?

        @count += 1
        Fleet::AwsCredentials::Snapshot.new(access_key_id: "ASIA#{@count}", secret_access_key: "s#{@count}",
                                            session_token: "t#{@count}", expires_at_ms: @clock[0] + @lifetime_ms)
      end

      define_method(:description) { "test fetcher" }
    end
  end

  define_method(:source_for) do |fetcher, **opts|
    described_class.new(fetcher: fetcher, clock: -> { clock[0] }, logger: Logger.new(log), **opts)
  end

  it "fetches on first use and reuses the credentials until their refresh point" do
    fetcher = fetcher_class.new.issue(clock, 3_600_000)
    source = source_for(fetcher)
    expect(fetcher.count).to eq(0)
    first = source.credentials
    expect([first.access_key_id, first.secret_access_key, first.session_token]).to eq(%w[ASIA1 s1 t1])
    expect(source.expires_at_ms).to eq(1_000_000 + 3_600_000)
    clock[0] += 3_600_000 - 300_001 # one millisecond before five minutes ahead of expiry
    expect(source.credentials.access_key_id).to eq("ASIA1")
    clock[0] += 1
    expect(source.credentials.access_key_id).to eq("ASIA2")
    expect(fetcher.count).to eq(2)
    expect(source.description).to eq("test fetcher")
  end

  it "refreshes short-lived credentials at half their lifetime" do
    fetcher = fetcher_class.new.issue(clock, 4_000)
    source = source_for(fetcher)
    source.credentials
    clock[0] += 1_999
    expect(source.credentials.access_key_id).to eq("ASIA1")
    clock[0] += 1
    expect(source.credentials.access_key_id).to eq("ASIA2")
  end

  it "fetches static credentials once and never refreshes them" do
    static = Fleet::AwsCredentials::Static.new(snapshot.new(access_key_id: "AKID", secret_access_key: "s"))
    allow(static).to receive(:fetch).and_call_original
    source = source_for(static)
    clock[0] += 3 * 365 * 86_400_000
    expect(Array.new(3) { source.credentials.access_key_id }).to eq(%w[AKID AKID AKID])
    expect(static).to have_received(:fetch).once
    expect(source.expires_at_ms).to be_nil
    expect(source.credentials.session_token).to be_nil
  end

  it "surfaces the first failure, and a failure once the current credentials have expired" do
    fetcher = fetcher_class.new.issue(clock, 10_000)
    fetcher.failures = [Fleet::AwsCredentials::Error.new("web identity (role r): STS said no")]
    source = source_for(fetcher)
    expect { source.credentials }.to raise_error(Fleet::AwsCredentials::Error, "web identity (role r): STS said no")
    source.credentials
    clock[0] += 10_000
    fetcher.failures = [Fleet::AwsCredentials::Error.new("STS down")]
    expect { source.credentials }.to raise_error(Fleet::AwsCredentials::Error, "STS down")
  end

  it "keeps signing with unexpired credentials when a refresh fails, retrying after a pause" do
    fetcher = fetcher_class.new.issue(clock, 600_000)
    source = source_for(fetcher, retry_after_failure_ms: 1_000)
    source.credentials
    clock[0] += 300_000 # due: five minutes left
    fetcher.failures = [Fleet::AwsCredentials::Error.new("STS throttled")]
    expect(source.credentials.access_key_id).to eq("ASIA1")
    expect(log.string).to include("STS throttled; still signing with the current credentials, which expire at " \
                                  "1600000 (epoch ms)")
    clock[0] += 999
    expect(source.credentials.access_key_id).to eq("ASIA1") # no new attempt yet
    expect(fetcher.count).to eq(1)
    clock[0] += 1
    expect(source.credentials.access_key_id).to eq("ASIA2")
  end

  it "refuses credentials that are already expired when issued" do
    fetcher = fetcher_class.new.issue(clock, 0)
    expect { source_for(fetcher).credentials }
      .to raise_error(Fleet::AwsCredentials::Error, /test fetcher: the issued credentials expired at 1000000/)
  end

  it "lets exactly one of many concurrent callers refresh, and gives them all the new credentials" do
    gate = Queue.new
    fetcher = fetcher_class.new.issue(clock, 3_600_000)
    source = source_for(fetcher)
    source.credentials
    clock[0] += 3_400_000
    slow = fetcher.method(:fetch)
    allow(fetcher).to receive(:fetch) do
      gate.pop
      slow.call
    end
    threads = Array.new(8) { Thread.new { source.credentials.access_key_id } }
    sleep(Rational(50, 1000)) until threads.all? { |t| t.status == "sleep" }
    gate << true
    expect(threads.map(&:value)).to all(eq("ASIA2"))
    expect(fetcher).to have_received(:fetch).once
  end
end
