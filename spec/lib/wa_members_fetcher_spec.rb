# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "wa_members_fetcher"

RSpec.describe WaMembersFetcher do
  subject(:fetcher) { described_class.new(cache_dir: directory, client: client, delay: 0, logger: Logger.new(nil)) }

  let(:directory) { Dir.mktmpdir }
  let(:client) { instance_double(WaChromeClient, close: nil) }
  let(:people) { fetcher.fetch.first }

  def fixture(name)
    File.read(File.join(__dir__, "../fixtures/wa", name))
  end

  before do
    allow(client).to receive(:get) do |url|
      body = case url
             when %r{/Photo/} then "photo bytes"
             when /ReadViewEntries/ then fixture("list.xml")
             when /WebCurrentMemb(LA|LC)/ then fixture("#{Regexp.last_match(1).downcase}.html")
             when /WAllMembersFlat2/
               id = url.include?("Example") ? 500010 : 20
               %(<a href="/parliament/library/mphistoricaldata.nsf/viewMemberFMID/#{id}?OpenDocument">Biography</a>)
             else fixture("#{url[%r{/(\d+)\?}, 1]}.html")
             end
      [200, body]
    end
  end

  after { FileUtils.remove_entry(directory) }

  it "keeps the register id, the roster name and the party change across both houses" do
    rows = described_class.member_rows(people.last)
    expect(rows.map { |row| row.values_at(0, 1, 2, 3, 5, 6, 7, 8, 9) }).to eq([
                                                                                [8500012, 500010, "Ada Example", "Legislative Council", nil, "22.5.2021", nil, "11.2.2025", nil],
                                                                                [8500011, 500010, "Ada Example", "Legislative Assembly", "Liberal", "8.3.2025", nil, "24.6.2026", "changed_party"],
                                                                                [8500013, 500010, "Ada Example", "Legislative Assembly", "Independent", "25.6.2026", "changed_party", nil, nil]
                                                                              ])
  end

  it "preserves a gap before a return to the statewide Council" do
    expect(described_class.member_rows(people.first).map { |r| r.values_at(0, 6, 8) })
      .to eq([[8000022, "22.5.2017", "21.5.2021"], [8000023, "22.5.2025", nil]])
  end

  it "ends the former seat the day before a change" do
    expect(described_class.member_rows(people[1]).first[8]).to eq("13.4.1975")
  end

  it "writes all three CSVs and sets both entries with a repeated id aside" do
    described_class.write(directory, *fetcher.fetch)
    expect(CSV.read(File.join(directory, "people.csv"), headers: true)["wa id"]).to eq(%w[20 30 500010])
    expect(CSV.read(File.join(directory, "members.csv"), headers: true).size).to eq(7)
    expect(CSV.read(File.join(directory, "review.csv"), headers: true)["name"]).to eq(["Unclear, Dee", "Duplicate, Eli", "Ada Example", "Bo Sample", "Cy Former"])
  end

  it "uses saved responses on a second run" do
    original = fetcher.fetch
    expect(fetcher.fetch).to eq(original)
    expect(client).to have_received(:get).exactly(8).times
  end

  it "stops when the register returns only its first page" do
    File.write(File.join(directory, "list.xml"), fixture("list.xml").sub('entries="5"', 'entries="6"'))
    expect { fetcher.fetch }.to raise_error(described_class::Error, /Incomplete/)
  end

  it "leaves a former member with no exact end date out" do
    File.write(File.join(directory, "30.html"), fixture("30.html").sub("8 March 1980", "March 1980"))
    expect(people.map(&:id)).to eq([20, 500010])
  end

  it "holds both members for review when an Assembly seat has conflicting dates" do
    page = fixture("30.html").sub("Another Seat", "Exampleton").gsub("1980", "2026")
    File.write(File.join(directory, "30.html"), page)
    expect(people.map(&:id)).to eq([20])
  end

  it "uses the start of a Council term when the election was earlier" do
    page = fixture("20.html").sub("22 May 2017.", "11 March 2017 for the term commencing 22 May 2017.")
    File.write(File.join(directory, "20.html"), page)
    expect(people.first.stints.first.entered).to eq(Date.new(2017, 5, 22))
  end

  describe "#photo" do
    it "gives the bytes of the photo a register entry shows" do
      expect(fetcher.photo(20)).to eq("photo bytes")
    end

    it "asks for the photo as bytes, from the address the entry gives" do
      fetcher.photo(20)
      expect(client).to have_received(:get)
        .with("#{described_class::SITE}/parliament/library/mphistoricaldata.nsf/f55186aea595330c48258c5f002ff969/" \
              "66ac0c8151f05d4f48258a390031f3a8/Photo/0.84?OpenElement&FieldElemFormat=gif", binary: true)
    end

    it "gives nil for an entry with no photo" do
      expect(fetcher.photo(30)).to be_nil
    end

    it "reads an entry already in the cache" do
      File.write(File.join(directory, "20.html"), "<p>No photo here</p>")
      expect(fetcher.photo(20)).to be_nil
    end
  end
end
