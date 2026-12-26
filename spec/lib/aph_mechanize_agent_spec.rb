# frozen_string_literal: true

require_relative "../spec_helper"
require "aph_mechanize_agent"

RSpec.describe AphMechanizeAgent do
  describe ".with_backoff" do
    before { allow(described_class).to receive_messages(sleep: nil, warn: nil) }

    # Runs a block that raises each error in turn, then answers "page".
    def attempt(*errors)
      described_class.with_backoff(attempts: 3) do
        error = errors.shift
        raise error if error

        "page"
      end
    end

    def response_error(code)
      Mechanize::ResponseCodeError.new(Mechanize::File.new(URI("https://www.aph.gov.au/"), nil, "", code))
    end

    [Net::ReadTimeout, Net::OpenTimeout, Net::HTTP::Persistent::Error, Errno::ECONNRESET, SocketError].each do |error|
      it "tries again after #{error}" do
        expect(attempt(error.new)).to eq "page"
      end
    end

    it "gives up after the last attempt" do
      expect { attempt(*Array.new(3) { Net::ReadTimeout.new }) }.to raise_error(Net::ReadTimeout)
    end

    it "tries again after a rate limit response" do
      expect(attempt(response_error("429"))).to eq "page"
    end

    it "does not try again after a missing page" do
      expect { attempt(response_error("404")) }.to raise_error(Mechanize::ResponseCodeError)
    end
  end
end
