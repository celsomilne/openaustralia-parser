# frozen_string_literal: true

require "spec_helper"
require "csv"
require "tmpdir"
require_relative "../../scripts/extract_wa_history"

RSpec.describe WaHistory do
  subject(:archive) { described_class.new(root, client, delay: 0) }

  let(:client) { instance_double(WaChromeClient) }
  let(:root) { Dir.mktmpdir }
  let(:success) { instance_double(Process::Status, success?: true) }
  let(:date) { Date.new(1891, 1, 20) }
  let(:event) { { "houseCode" => "uh", "hasPdf" => true, "houseName" => "Legislative Council" } }

  after { FileUtils.remove_entry(root) }

  it "keeps OCR out of parsed debates and reuses an unchanged source" do
    allow(client).to receive(:get).and_return([200, "%PDF-example"])
    parser = instance_double(WaPdfDay)
    allow(WaPdfDay).to receive(:new).and_return(parser)
    allow(parser).to receive(:extract).and_raise(WaPdfDay::Error, "Bad header")
    allow(Open3).to receive(:capture3).with(anything, "pdfinfo", any_args).and_return(["Pages: 2", "", success])
    allow(Open3).to receive(:capture3).with(anything, "pdftoppm", any_args).and_return(["", "", success])
    allow(Open3).to receive(:capture3).with(anything, "tesseract", any_args).and_return(["First", "", success], ["Second", "", success])
    2.times { expect(archive.extract_day(date, event)).to be(true) }
    folder = File.join(root, "uh", date.to_s)
    expect(File.read(File.join(folder, "ocr.txt"))).to eq("First\fSecond")
    expect(File.exist?(File.join(folder, "parsed.xml"))).to be(false)
    expect(client).to have_received(:get).once
    expect(Open3).to have_received(:capture3).with(anything, "tesseract", any_args).twice
  end

  it "reports an absent volume and extracts the other years in the index" do
    html = '<a href="/Parliament/Library/Minutes1832to1870.nsf/vwMainBackground/1832/$File/a.pdf">1832</a>'
    allow(client).to receive(:get).and_return([200, html], [200, "%PDF-1.4"])
    allow(Open3).to receive(:capture3).with(anything, "pdftotext", any_args).and_return(["Minutes", "", success])
    expect(archive.minutes(1832..1833)).to eq(1)
    expect(File.read(File.join(root, "minutes/1832/minutes.txt"))).to eq("Minutes")
  end

  it "rejects invalid responses before caching them" do
    allow(client).to receive(:get).and_return([200, "<html>Unavailable</html>"])
    expect(archive.extract_day(date, event)).to be(false)
    expect(Dir.children(root)).to be_empty
  end

  it "separates the 1832 appointments from the first and subsequent oaths" do
    founding = CSV.read("data/wa/members.csv", headers: true).select { |row| row["date of election"] == "7.2.1832" }
    expect(founding.size).to eq(5)
    rolls = CSV.read("data/wa/swearing-in.csv", headers: true)
    first = rolls.find { |row| row["date"] == "7.2.1832" }
    expect(first["member ids"].split).to match_array(%w[8900012 8900022 8900032 8900052])
    expect(rolls.find { |row| row["date"] == "9.6.1832" }["member ids"]).to eq("8900042")
  end
end
