# frozen_string_literal: true

# Makes pinned Fastlane safe to use here. By default, its API client saves every
# request and response to a file in the temp folder. When Fastlane uploads a
# listing it also reads the review details, so that log would save the review
# storage key to disk. This turns the log off, even in verbose mode.
require "logger"
require "spaceship"
require_relative "context"

module Release
  module FastlaneSupport
    module NoRequestLog
      def logger = @logger ||= Logger.new(IO::NULL)
    end
    Spaceship::Client.prepend(NoRequestLog)

    # These would send Apple's traffic through a proxy or print extra output.
    UNSAFE = %w[SPACESHIP_DEBUG SPACESHIP_PROXY SPACESHIP_PROXY_SSL_VERIFY_NONE DEBUG VERBOSE].freeze

    module_function

    # Signs Fastlane in without passing it the key as an option, because it
    # prints its options and shared values.
    def sign_in(key)
      UNSAFE.each { |name| ENV.delete(name) }
      Spaceship::ConnectAPI.token = Spaceship::ConnectAPI::Token.create(
        key_id: key[:key_id], issuer_id: key[:issuer_id], key: key[:pem].reveal
      )
    rescue OpenSSL::OpenSSLError
      raise Error, "the App Store Connect key isn't a valid private key", cause: nil
    end
  end
end
