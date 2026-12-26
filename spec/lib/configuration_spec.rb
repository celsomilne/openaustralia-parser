# frozen_string_literal: true

require_relative "../spec_helper"

require "configuration"

RSpec.describe Configuration do
  describe "#database_port" do
    subject(:port) { described_class.new(app_env: "test").database_port }

    let(:settings) { { "database_host" => "db", "database_user" => "u", "database_password" => "p", "database_name" => "n" } }

    around do |example|
      original = ENV.delete("DB_PORT")
      example.run
      ENV["DB_PORT"] = original
    end

    before { allow(YAML).to receive(:safe_load).and_return(settings) }

    it "is MySQL's usual port when nothing sets it" do
      expect(port).to eq 3306
    end

    it "comes from the configuration file" do
      settings["database_port"] = 3308
      expect(port).to eq 3308
    end

    it "comes from DB_PORT over the configuration file" do
      settings["database_port"] = 3308
      ENV["DB_PORT"] = "3307"
      expect(port).to eq 3307
    end
  end
end
