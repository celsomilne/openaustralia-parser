# frozen_string_literal: true

require_relative "../spec_helper"
require_relative "../../sa-photos"
require "tmpdir"

RSpec.describe SaPhotos do
  let(:image) { File.binread(File.expand_path("../fixtures/images/JohnCurtin-150w.jpg", __dir__)) }
  let(:data_dir) { Dir.mktmpdir }
  let(:output_dir) { Dir.mktmpdir }
  let(:fetcher) { instance_double(SaMembersFetcher) }

  def run
    described_class.new(output: output_dir, fetcher: fetcher, data_dir: data_dir).run
  end

  def size_of(size, person_id)
    Magick::Image.ping(File.join(output_dir, size, "#{person_id}.jpg")).first.then { |i| [i.columns, i.rows] }
  end

  before do
    FileUtils.mkdir_p(File.join(data_dir, "sa"))
    File.write(File.join(data_dir, "sa", "people.csv"),
               "sa id,title,first name,last name\n1,Ms,Pat,Placeholder\n2,Mr,Sam,Sample\n3,Dr,Alex,Example\n" \
               "4,Mr,Cy,Nophoto\n")
    File.write(File.join(data_dir, "person-links.csv"),
               "person id,state,state id,name\n19998,SA,2,Sam Sample\n19999,SA,3,Alex Example\n" \
               "19997,VIC,1,Someone Else\n")
    FileUtils.mkdir_p(File.join(output_dir, "mps"))
    File.write(File.join(output_dir, "mps", "19999.jpg"), "federal")
    allow(fetcher).to receive(:photo).and_return(image)
    allow(fetcher).to receive(:photo).with(4).and_return(nil)
  end

  after { [data_dir, output_dir].each { |dir| FileUtils.remove_entry(dir) } }

  it "names a photo by the person id the sa id gives" do
    expect { run }.to output.to_stdout
    expect(File).to exist(File.join(output_dir, "mpsXL", "5000001.jpg"))
  end

  it "makes each size the federal photos come in" do
    expect { run }.to output.to_stdout
    expect(%w[mps mpsL mpsXL].map { |size| size_of(size, 5_000_001) }).to eq([[44, 59], [88, 118], [150, 200]])
  end

  it "gives a linked person with no photo their South Australian one" do
    expect { run }.to output.to_stdout
    expect(File).to exist(File.join(output_dir, "mps", "19998.jpg"))
  end

  it "keeps a linked person's federal photo" do
    expect { run }.to output.to_stdout
    expect(File.read(File.join(output_dir, "mps", "19999.jpg"))).to eq("federal")
  end

  it "only follows links for South Australia" do
    expect { run }.to output.to_stdout
    expect(File).not_to exist(File.join(output_dir, "mps", "19997.jpg"))
  end

  it "doesn't read a photo already in every size" do
    expect { run }.to output.to_stdout
    expect { run }.to output(/Wrote 0 photos/).to_stdout
  end

  it "counts someone whose page has no photo" do
    expect { run }.to output(/no photo for 1 people/).to_stdout
  end
end
