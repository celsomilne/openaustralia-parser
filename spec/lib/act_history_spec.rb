# frozen_string_literal: true

require "csv"
require "spec_helper"

RSpec.describe "ACT historical sources" do # rubocop:disable RSpec/DescribeClass
  def records(name)
    CSV.read("historical/act/#{name}.csv", headers: true)
  end

  it "includes the 19 Advisory Councils and keeps appointments separate" do
    rows = records("advisory-council")
    expect(rows["Council"].map(&:to_i).uniq.sort).to eq((1..19).to_a)
    expect(rows["Entry"].count("election")).to eq(89)
    expect(rows["Mandate source"]).to all(start_with("https://"))
  end

  it "identifies 18 directly elected mandates in each advisory Assembly" do
    elections = records("advisory-assemblies").reject { |row| row["First marker basis"] == "replacement" }
    expect(elections.map { |row| row["Poll year"] }.tally).to eq("1974" => 18, "1979" => 18, "1982" => 18)
  end

  it "restricts Gazette filenames to the issue for the named year" do
    records("gazettes").each do |row|
      expect(row["issue"]).to match(/\A#{row['year']}[A-Z]+\d+\z/)
      expect(Integer(row["page"])).to be_positive
    end
  end
end
