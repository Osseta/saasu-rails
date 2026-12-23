require 'faraday'
require 'faraday_middleware'

module Saasu
  # RuntimeError parent keeps pre-existing `rescue RuntimeError` callers working
  class Error < RuntimeError
    attr_reader :status, :body

    def initialize(message, status: nil, body: nil)
      super(message)
      @status = status
      @body = body
    end
  end

  class NotFoundError < Error; end

  # The API call limit. Raised client-side BEFORE a request that would exceed
  # the configured plan's daily budget (status is nil), and when Saasu itself
  # refuses a request with 429 (status is 429, body is Saasu's message). After a
  # 429 Saasu keeps refusing for some time, and sends no Retry-After header, so
  # stop calling rather than retrying.
  class RateLimitError < Error; end

  # Raised when a token grant is rejected pending two-factor verification
  # (the API has SMSed a code; retry with Config.two_factor_code set)
  class TwoFactorRequiredError < Error; end

  class Client
    class_attribute :connection

    class << self
      def request(method, url, params = {}, authenticate: true)
        request_url = if authenticate
          Saasu::Auth.authenticate
          url + "?FileId=#{Saasu::Config.file_id}"
        else
          url
        end

        response = connection.send(method, request_url, params) do |req|
          # the shared connection carries the Bearer header from earlier authenticated calls
          req.headers.delete('Authorization') unless authenticate
        end

        if (200..299).cover?(response.status)
          response.body
        elsif response.status == 404
          raise NotFoundError.new("Resource not found.", status: response.status, body: response.body)
        elsif response.status == 429
          # observed body (text/plain): "Maximum number of allowed API calls for the period has been reached. ..."
          raise RateLimitError.new("Saasu refused the request: #{response.body}", status: response.status, body: response.body)
        else
          raise Error.new("Server did not return a valid response. URL: #{request_url}. Response status: #{response.status}. Response body: #{response.body}",
                          status: response.status, body: response.body)
        end
      end

      def connection
        @@connection ||= initialize_connection
      end

      private
      def initialize_connection
        con = Faraday.new(url: api_url) do |c|
          c.request :json

          c.use Saasu::RateLimiter

          c.response :json, :content_type => /\bjson$/

          c.use :instrumentation
          c.adapter  Faraday.default_adapter
        end

        con.headers['X-Api-Version'] = '1.0'
        con
      end

      def api_url
        Saasu::Config.api_url || 'https://api.saasu.com/'
      end
    end
  end
end
