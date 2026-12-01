# frozen_string_literal: true

# A small App Store Connect client. We don't use Fastlane's because it saves every
# request and response, including review details, to a file in the temp folder.
# This one logs nothing.
#
# Each client has a mode that limits what it can change:
#   :read     nothing (release:status and other lookups)
#   :prepare  only the requests listed below, which can't submit anything
#   :submit   only the requests needed to submit
#
# Paths were checked against Apple's OpenAPI specification 4.6.1.
require "json"
require "net/http"
require "openssl"
require "uri"
require_relative "context"

module Release
  # Includes only Apple's error codes and the names of the fields they refer to.
  # Apple's longer messages can repeat the values that were sent.
  class AppleError < Error
    attr_reader :status

    def initialize(status, action, errors)
      @status = status
      reasons = errors.map { |error| [error["code"], error.dig("source", "pointer")].compact.join(" at ") }
      super("App Store Connect refused #{action} (#{[status, *reasons].join('; ')})")
    end
  end

  class AppleAPI
    BASE = "https://api.appstoreconnect.apple.com"
    TOKEN_SECONDS = 600
    RETRY_STATUSES = [429, 500, 502, 503, 504].freeze
    ID = "[A-Za-z0-9-]+"

    ALLOWED = {
      read: [],
      prepare: [
        ["PATCH", %r{\A/v1/ageRatingDeclarations/#{ID}\z}],
        ["POST", %r{\A/v1/appStoreReviewDetails\z}],
        ["PATCH", %r{\A/v1/appStoreReviewDetails/#{ID}\z}],
        ["PATCH", %r{\A/v1/appStoreVersions/#{ID}/relationships/build\z}]
      ],
      submit: [
        ["POST", %r{\A/v1/reviewSubmissions\z}],
        ["POST", %r{\A/v1/reviewSubmissionItems\z}],
        ["PATCH", %r{\A/v1/reviewSubmissions/#{ID}\z}]
      ]
    }.freeze

    def initialize(key, mode:, base: BASE, sleeper: ->(seconds) { sleep(seconds) })
      @key = key
      @allowed = ALLOWED.fetch(mode)
      @mode = mode
      @base = base
      @sleeper = sleeper
    end

    def get(path, query = {}) = request("GET", with_query(path, query))

    # For related items that may not exist, which Apple can report as 404.
    # (A separate method, because Ruby would read a query as named options.)
    def get_if_present(path, query = {})
      get(path, query)
    rescue AppleError => error
      raise unless error.status == 404

      { "data" => nil }
    end

    # Every page of a list, as one response.
    def all(path, query = {})
      page = get(path, query)
      result = { "data" => page["data"].dup, "included" => Array(page["included"]).dup }
      while (following = page.dig("links", "next"))
        raise Error, "App Store Connect sent an unexpected page address" unless following.start_with?("#{@base}/")

        page = request("GET", following.delete_prefix(@base))
        result["data"].concat(page["data"])
        result["included"].concat(Array(page["included"]))
      end
      result
    end

    def post(path, data) = request("POST", path, { data: data })
    def patch(path, data) = request("PATCH", path, { data: data })

    private

    def with_query(path, query) = query.empty? ? path : "#{path}?#{URI.encode_www_form(query)}"

    def request(method, target, body = nil)
      path = target.split("?").first
      unless method == "GET" || @allowed.any? { |verb, pattern| verb == method && pattern.match?(path) }
        raise Error, "this command isn't allowed to send #{method} #{path} (mode: #{@mode})"
      end

      attempts = 0
      loop do
        attempts += 1
        response = send_request(method, target, body)
        # Never repeat a change automatically: the first attempt may have worked.
        if method == "GET" && RETRY_STATUSES.include?(response.code.to_i) && attempts < 4
          @sleeper.call(attempts * 2)
          next
        end
        return parse(response, "#{method} #{path}")
      end
    end

    def send_request(method, target, body)
      uri = URI("#{@base}#{target}")
      message = Net::HTTP.const_get(method.capitalize).new(uri)
      message["Authorization"] = "Bearer #{token}"
      message["Content-Type"] = "application/json"
      message.body = JSON.generate(body) if body
      Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 30, read_timeout: 120) do |http|
        http.request(message)
      end
    rescue SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError, EOFError => error
      raise Error, "couldn't reach App Store Connect (#{error.class})", cause: nil
    end

    def parse(response, action)
      status = response.code.to_i
      body = response.body.to_s.empty? ? {} : JSON.parse(response.body)
      return body if (200..299).cover?(status)

      raise AppleError.new(status, action, Array(body["errors"]))
    rescue JSON::ParserError
      raise AppleError.new(status, action, []), cause: nil
    end

    # ---- Signing in (an ES256 JSON Web Token) ----

    def token
      now = Time.now.to_i
      return @token if @token && now < @token_expires - 60

      @token_expires = now + TOKEN_SECONDS
      header = { alg: "ES256", kid: @key[:key_id], typ: "JWT" }
      claims = { iss: @key[:issuer_id], iat: now - 30, exp: @token_expires, aud: "appstoreconnect-v1" }
      unsigned = [header, claims].map { |part| url_safe(JSON.generate(part)) }.join(".")
      @token = "#{unsigned}.#{url_safe(signature(unsigned))}"
    rescue OpenSSL::OpenSSLError
      raise Error, "the App Store Connect key isn't a valid private key", cause: nil
    end

    # OpenSSL wraps the two numbers in DER. A JSON Web Token needs them as 32 bytes each.
    def signature(text)
      der = OpenSSL::PKey::EC.new(@key[:pem].reveal).sign("SHA256", text)
      OpenSSL::ASN1.decode(der).value.map { |number| number.value.to_s(2).rjust(32, "\0") }.join
    end

    def url_safe(bytes) = [bytes].pack("m0").tr("+/", "-_").delete("=")
  end
end
