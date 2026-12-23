# Getting Started

This gem is a Ruby client for the [Saasu](https://www.saasu.com/) accounting
API. It ships two namespaces in one gem:

- **`Saasu`** — the original, stable, hash-based client. Every existing app
  keeps working unchanged. See [The Saasu namespace](saasu-legacy.md).
- **`Saasi`** — the typed successor: snake_case attributes, type coercion,
  client-side validation, typed nested objects. New code should prefer it.
  See [The Saasi namespace](saasi.md) and the [migration guide](migration.md).

Both namespaces share the same configuration, HTTP client, and authentication —
`Saasi` classes delegate all HTTP to their `Saasu` counterparts, so there is
exactly one way requests are made regardless of which API you use.

## Installation

```ruby
# Gemfile
gem 'saasu2'
```

```
$ bundle
```

Requirements: Ruby 3.x and ActiveModel >= 6.1 (installed automatically as a
dependency).

## Configuration

Create an initializer (e.g. `config/initializers/saasu.rb` in Rails):

```ruby
require 'saasu'

Saasu::Config.configure do |c|
  c.username = 'username@email.com'   # your Saasu login
  c.password = 'password'
  c.file_id  = 1234                   # https://secure.saasu.com/a/net/webservicessettings.aspx
end

# Identical — Saasi.configure is an alias for the same config:
Saasi.configure do |c|
  c.file_id = 1234
end
```

All options:

| Option | Default | Purpose |
|---|---|---|
| `username` | — | Saasu login for the OAuth password grant |
| `password` | — | |
| `file_id` | — | The Saasu file (organisation) every request targets; appended as `FileId=` to each request |
| `api_url` | `https://api.saasu.com/` | Override for testing/sandboxes |
| `scope` | `'full'` | OAuth scope string; supports context scopes, e.g. `'view fileid:1234'`. Note: Saasu currently ignores incoming scopes ("may [support them] in the future"); the granted token's scope lists the file ids your login can access |
| `two_factor_code` | `nil` | When set, authentication uses the `token-2fa` endpoint with this verification code |
| `rate_limit_plan` | `nil` | Your Saasu subscription plan (`:small`, `:growing`, `:medium`, `:large`, `:x_large`); enables client-side [rate limiting](#rate-limits). Unset = disabled |
| `rate_limit_store` | `nil` | Counter store for rate limiting; default is in-process. Set for [multi-process enforcement](#sharing-the-limits-across-processes-and-servers) |

Configuration is process-global: one set of credentials and one `file_id` per
process. To discover which files your login can access, call
`Saasu::FileIdentity.all` (or `Saasi::FileIdentity.all`).

## Authentication — you don't manage it

The client authenticates lazily on the first request (OAuth password grant),
caches the access token, tracks its expiry, and refreshes it transparently
with the refresh token when it lapses. There is nothing to call and no token
to store. Two useful entry points exist anyway:

```ruby
Saasu::Auth.ping   # GET authorisation/ping — cheap connectivity/credentials check
```

Authentication failures raise a `RuntimeError` asking you to check your
username and password. Two lifecycle details worth knowing: **refresh tokens
expire after 12 months**, after which the next authentication falls back to a
fresh password grant (automatic, since the gem holds your credentials), and
accounts with **two-factor authentication** need a handshake:

```ruby
Saasu::Auth.request_two_factor_code   # => true — the API SMSes a code to the account's mobile
Saasu::Config.two_factor_code = '123456'  # code the user received
Saasu::Auth.ping                      # any request now authenticates via token-2fa
```

A plain request against a 2FA-protected account raises
`Saasu::TwoFactorRequiredError` (also aliased as `Saasi::TwoFactorRequiredError`).

## First requests

```ruby
# Typed (recommended for new code)
invoice = Saasi::Invoice.find(1234)
invoice.transaction_date          # => #<Date 2026-08-06> — a real Date
invoice.line_items.first.quantity # => BigDecimal — typed nested objects

# Legacy (hash-based; still fully supported)
invoice = Saasu::Invoice.find(1234)
invoice['TransactionDate']        # => "2026-08-06T00:00:00" — raw API string
invoice.transaction_date          # same string, via the generated reader
```

## Error handling

All HTTP errors are raised from one place, whichever namespace you use:

```ruby
begin
  Saasi::Invoice.find(999_999)
rescue Saasi::NotFoundError            # 404 (Saasi::NotFoundError == Saasu::NotFoundError)
  ...
rescue Saasi::Error => e               # any other non-2xx (== Saasu::Error)
  e.status                             # => 400
  e.body                               # => parsed error body from the API
end
```

Both error classes subclass `RuntimeError`, so pre-existing
`rescue RuntimeError` code keeps working.

`Saasi` adds one client-side error: `Saasi::ValidationError`, raised by
`save`/`create` *before any HTTP* when the model is invalid. It carries
`#model` and `#errors` (a standard `ActiveModel::Errors`).

## Rate limits

Saasu enforces [API limits](https://www.saasu.com/help/api-limits/): at most
1 request per second, plus a daily request budget set by your subscription
plan. Exceeding the daily budget gets your account blocked for 24 hours.

The client can enforce both limits for you. Set your plan and it will pace
requests to 1/sec (sleeping between calls when needed) and raise
`Saasu::RateLimitError` (also `Saasi::RateLimitError`) *before* sending a
request that would blow the daily budget:

```ruby
Saasu::Config.configure do |config|
  config.rate_limit_plan = :medium # :small, :growing, :medium, :large, :x_large
end
```

Daily budgets: small 2,000 · growing 3,000 · medium 6,000 · large 8,000 ·
x_large 20,000. (Saasu's help page lists Small as 4,000; this client treats
that as a typo, since a smaller plan shouldn't out-budget Growing.) The
`:unlimited` plan has no client-side daily budget, but still paces requests to 1/sec.
Leave `rate_limit_plan` unset to disable rate limiting entirely (the default —
existing behaviour is unchanged).

### What Saasu does when you go over

If Saasu itself refuses a request it answers 429, and the client raises the
same `RateLimitError`, with `status` 429 and Saasu's message in `body`. (The
client-side check raises it with a `nil` status, which is how to tell the two
apart.) This applies to the sign-in requests too: a 429 there is never
reported as bad credentials or retried with another grant.

```ruby
begin
  Saasi::Invoice.where(Page: 1)
rescue Saasi::RateLimitError => e
  e.status # nil: this client's own budget. 429: Saasu refused.
end
```

What a live file on the Growing plan (published budget 3,000 a day) did in
December 2026, with the client-side budget switched off:

- Saasu served about 5,000 requests, made at one a second over a little more
  than two hours, before the first 429. So there is an allowance well above the
  published figure. It is not documented and may not be the same for other
  plans or at other times.
- The count did not restart at midnight UTC: about 3,100 of those requests fell
  on one UTC day and 1,900 on the next. Saasu's period is either a rolling
  window or a day in another time zone.
- The 429 is `text/plain` with the body "Maximum number of allowed API calls
  for the period has been reached. Please see
  https://www.saasu.com/system-requirements/#limit for limits and penalties."
  There is no `Retry-After` header and nothing else that says when to resume.
- Every data request was refused from then on; it had not lifted nearly
  two hours later. The token endpoint kept answering.

The client's budgets stay at the published limits on purpose. The allowance
above them is undocumented, and the cost of finding its edge is a blocked
account. Since Saasu's period is not a UTC day, a budget counted by UTC day
(which is what this client does) can still add up to more than one day's
published budget inside Saasu's period, for example a full budget late on one
UTC day and another early on the next. Treat a 429 as a signal to stop calling,
not to retry.

### Sharing the limits across processes and servers

By default the counters live in process memory, which is only correct for a
single process. To enforce the limits globally — multiple workers, multiple
servers — point `rate_limit_store` at a centralised counter store. Any object
responding to `increment(key, ttl_seconds) => Integer` (atomically increment
the counter, creating it with the given expiry if absent, and return the new
value) works.

**Via your Rails cache** — if `Rails.cache` is backed by Redis or Memcached
(both have atomic increments), this is one line and no new infrastructure:

```ruby
Saasu::Config.configure do |config|
  config.rate_limit_plan  = :medium
  config.rate_limit_store = Saasu::RateLimiter::CacheStore.new(Rails.cache)
end
```

(Don't use this with `:memory_store` or `:file_store` — their increments
aren't shared across processes.)

**Via your database** — perfectly adequate for this workload: the store sees
at most one increment per second, far below what any database notices. One
table and one atomic upsert (PostgreSQL shown; MySQL users swap the upsert
for `INSERT ... ON DUPLICATE KEY UPDATE`):

```ruby
# migration
create_table :saasu_rate_limits, id: false do |t|
  t.string   :key,        null: false, index: { unique: true }
  t.integer  :count,      null: false, default: 0
  t.datetime :expires_at, null: false
end
```

```ruby
class SaasuDbRateLimitStore
  def increment(key, ttl)
    connection = ActiveRecord::Base.connection
    connection.delete("DELETE FROM saasu_rate_limits WHERE expires_at < clock_timestamp()")
    connection.select_value(ActiveRecord::Base.sanitize_sql_array([<<~SQL, key: key, ttl: ttl])).to_i
      INSERT INTO saasu_rate_limits (key, count, expires_at)
      VALUES (:key, 1, clock_timestamp() + make_interval(secs => :ttl))
      ON CONFLICT (key) DO UPDATE SET count = saasu_rate_limits.count + 1
      RETURNING count
    SQL
  end
end

Saasu::Config.rate_limit_store = SaasuDbRateLimitStore.new
```

Whichever store you use, hosts must agree on the time (standard NTP sync is
fine) — counter keys are derived from the wall clock.

## Where to next

- [The Saasi namespace](saasi.md) — typed models, validation, nested objects
- [The Saasu namespace](saasu-legacy.md) — the hash API and its compatibility guarantees
- [Migration guide](migration.md) — moving code from `Saasu::` to `Saasi::`
- [Resource reference](resources.md) — every resource, its operations and filters
- [Model relationships](models.md) — entity-relationship diagram
