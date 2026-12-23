require 'faraday'

module Saasu
  # Client-side enforcement of Saasu's published API limits
  # (https://www.saasu.com/help/api-limits/): max 1 request/sec on every
  # plan, plus a daily request budget that depends on the subscription
  # plan. Enabled by setting Saasu::Config.rate_limit_plan; a no-op when
  # unset, so existing apps are unaffected.
  #
  # The budgets are the published ones on purpose. A live Growing file was
  # served about 5,000 requests before its first 429 (December 2026, see
  # docs/getting-started.md), but that allowance is undocumented and going
  # past it blocks the account.
  #
  # Both limits are built on one primitive — an atomic counter with expiry.
  # The counter store is pluggable via Saasu::Config.rate_limit_store: any
  # object responding to `increment(key, ttl_seconds) => Integer`. The
  # default MemoryStore is in-process; point rate_limit_store at CacheStore
  # (or your own store) to share the limits across processes and servers.
  class RateLimiter < Faraday::Middleware
    DAILY_LIMITS = {
      small:   2_000, # the help page says 4,000, believed to be a typo — a smaller plan shouldn't out-budget Growing's 3,000
      growing: 3_000,
      medium:  6_000,
      large:   8_000,
      x_large: 20_000,
      unlimited: Float::INFINITY # no daily budget; pacing at 1 req/sec still applies
    }.freeze

    # Default store: correct for a single process, zero configuration.
    class MemoryStore
      def initialize
        @mutex = Mutex.new
        @counters = {} # key => [count, expires_at]
      end

      def increment(key, ttl)
        @mutex.synchronize do
          now = Time.now.to_f
          @counters.delete_if { |_, (_, expires_at)| expires_at <= now }
          entry = (@counters[key] ||= [0, now + ttl])
          entry[0] += 1
        end
      end
    end

    # Centralised store backed by any ActiveSupport::Cache::Store whose
    # increment is atomic (redis_cache_store and mem_cache_store are).
    # Shares the limits across processes and servers:
    #   Saasu::Config.rate_limit_store = Saasu::RateLimiter::CacheStore.new(Rails.cache)
    class CacheStore
      def initialize(cache)
        @cache = cache
      end

      def increment(key, ttl)
        @cache.increment(key, 1, expires_in: ttl)
      end
    end

    def call(env)
      self.class.throttle!
      @app.call(env)
    end

    class << self
      def throttle!
        plan = Saasu::Config.rate_limit_plan
        return unless plan

        limit = DAILY_LIMITS.fetch(plan.to_sym) do
          raise ArgumentError,
                "Unknown rate_limit_plan #{plan.inspect}. Known plans: #{DAILY_LIMITS.keys.join(', ')}"
        end

        check_daily_budget!(plan, limit)
        pace!
      end

      private

      def store
        Saasu::Config.rate_limit_store || (@default_store ||= MemoryStore.new)
      end

      def check_daily_budget!(plan, limit)
        day = Time.now.utc.to_date # ponytail: assumes the daily window is a UTC calendar day; Saasu only says "daily"
        count = store.increment("saasu-rl:day:#{day.iso8601}", 172_800)
        return if count <= limit

        raise RateLimitError.new(
          "Daily Saasu API request budget spent (#{limit} requests on the #{plan} plan). " \
          "The counter resets at midnight UTC; exceeding the limit server-side blocks the account for 24 hours.")
      end

      # "Maximum 1 request p/sec": claim the counter for the current clock
      # second; if the slot is already taken (by this or any other process
      # sharing the store), sleep to the next second and try again.
      def pace!
        loop do
          now = Time.now.to_f
          break if store.increment("saasu-rl:sec:#{now.to_i}", 60) <= 1
          sleep(now.floor + 1 - now)
        end
      end
    end
  end
end
