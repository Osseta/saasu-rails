require 'spec_helper'

describe Saasu::RateLimiter do
  describe Saasu::RateLimiter::MemoryStore do
    it 'counts per key and returns the new value' do
      store = described_class.new

      expect(store.increment('a', 60)).to eq 1
      expect(store.increment('a', 60)).to eq 2
      expect(store.increment('b', 60)).to eq 1
    end

    it 'expires keys after their ttl' do
      store = described_class.new
      now = 100.0
      allow(Time).to receive(:now) { Time.at(now) }

      store.increment('a', 60)
      now = 161.0

      expect(store.increment('a', 60)).to eq 1
    end
  end

  describe Saasu::RateLimiter::CacheStore do
    it 'delegates to the cache increment with an expiry' do
      cache = double('cache')
      expect(cache).to receive(:increment).with('k', 1, expires_in: 60).and_return(3)

      expect(described_class.new(cache).increment('k', 60)).to eq 3
    end
  end

  describe '.throttle!' do
    before do
      Saasu::Config.rate_limit_plan = :medium
      Saasu::Config.rate_limit_store = Saasu::RateLimiter::MemoryStore.new
      @now = 100.0
      allow(Time).to receive(:now) { Time.at(@now).utc }
      allow(Saasu::RateLimiter).to receive(:sleep) { |s| @now += s }
    end

    after do
      Saasu::Config.rate_limit_plan = nil
      Saasu::Config.rate_limit_store = nil
    end

    it 'is a no-op when no plan is configured' do
      Saasu::Config.rate_limit_plan = nil
      expect(Saasu::Config.rate_limit_store).not_to receive(:increment)

      expect { 2.times { Saasu::RateLimiter.throttle! } }.not_to raise_error
    end

    it 'does not sleep on the first request' do
      Saasu::RateLimiter.throttle!

      expect(Saasu::RateLimiter).not_to have_received(:sleep)
    end

    it 'sleeps to the next second when two requests land in the same second' do
      Saasu::RateLimiter.throttle!
      Saasu::RateLimiter.throttle!

      expect(Saasu::RateLimiter).to have_received(:sleep).with(1.0)
      expect(@now).to eq 101.0
    end

    it 'does not sleep when the previous request is over a second old' do
      Saasu::RateLimiter.throttle!
      @now = 101.5
      Saasu::RateLimiter.throttle!

      expect(Saasu::RateLimiter).not_to have_received(:sleep)
    end

    it 'raises RateLimitError once the daily plan budget is spent' do
      Saasu::Config.rate_limit_plan = :growing

      3_000.times { |i| @now = 100.0 + i; Saasu::RateLimiter.throttle! }

      expect { Saasu::RateLimiter.throttle! }.
        to raise_error(Saasu::RateLimitError, /3000 .*growing/)
    end

    it 'resets the budget on a new UTC day' do
      Saasu::Config.rate_limit_plan = :growing
      3_000.times { |i| @now = 100.0 + i; Saasu::RateLimiter.throttle! }

      @now = 86_500.0 # Time.at(100) is 1970-01-01 UTC; this is the next UTC day

      expect { Saasu::RateLimiter.throttle! }.not_to raise_error
    end

    it 'rejects unknown plans with the list of known ones' do
      Saasu::Config.rate_limit_plan = :enterprise

      expect { Saasu::RateLimiter.throttle! }.
        to raise_error(ArgumentError, /enterprise.*small, growing, medium, large, x_large/m)
    end

    it 'paces but never raises on the unlimited plan' do
      Saasu::Config.rate_limit_plan = :unlimited
      store = Class.new { def increment(key, _ttl) = key.include?(':day:') ? 1_000_000 : 1 }.new
      Saasu::Config.rate_limit_store = store

      expect { Saasu::RateLimiter.throttle! }.not_to raise_error
    end

    it 'still sleeps to the next second on the unlimited plan' do
      Saasu::Config.rate_limit_plan = :unlimited

      2.times { Saasu::RateLimiter.throttle! }

      expect(Saasu::RateLimiter).to have_received(:sleep).with(1.0)
    end

    it 'falls back to a shared in-process MemoryStore when no store is configured' do
      Saasu::Config.rate_limit_store = nil

      expect { Saasu::RateLimiter.throttle! }.not_to raise_error
    end
  end

  it 'exposes RateLimitError rescuable as Saasu::Error and RuntimeError' do
    expect(Saasu::RateLimitError.ancestors).to include(Saasu::Error, RuntimeError)
  end
end
