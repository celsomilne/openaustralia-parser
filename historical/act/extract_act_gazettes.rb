# frozen_string_literal: true

# Manual source review only. Keep Gazette files and transcriptions outside the source tree.
require "csv"
require "fileutils"
require "open3"
require "tempfile"

def capture(*command)
  output, error, status = Open3.capture3(*command)
  raise "#{command.first} failed: #{error}" unless status.success?

  output
end

def extract(pdf, page, force_ocr)
  pages = ["-f", page, "-l", page]
  unless force_ocr
    text = capture("pdftotext", "-layout", *pages, pdf, "-")
    return text unless text.strip.empty?
  end

  Tempfile.create(["gazette-", ".png"]) do |image|
    capture("pdftoppm", "-r", "300", "-png", "-singlefile", *pages, pdf, image.path.delete_suffix(".png"))
    capture("tesseract", image.path, "stdout", "-l", "eng")
  end
end

ocr = ARGV.delete("--ocr")
abort "Usage: ruby extract_act_gazettes.rb OUTPUT_DIRECTORY [YEAR ...] [--ocr]" if ARGV.empty?
directory = ARGV.shift
rows = CSV.read(File.join(__dir__, "gazettes.csv"), headers: true)
unknown = ARGV - rows["year"]
abort "No return listed for #{unknown.join(', ')}" unless unknown.empty?
FileUtils.mkdir_p(directory)
rows.each do |row|
  next unless ARGV.empty? || ARGV.include?(row["year"])

  issue = row.fetch("issue")
  page = row.fetch("page")
  url = "https://www.legislation.gov.au/files/gazettes/historic/#{row.fetch('year')}/#{issue}.pdf"
  pdf = File.join(directory, "#{issue}.pdf")
  unless File.exist?(pdf)
    Tempfile.create(["download", ".pdf"], directory) do |file|
      capture("curl", "--fail", "--silent", "--show-error", "--location", "--max-time", "90", "--output", file.path, url)
      raise "Expected a PDF from #{url}" unless File.binread(file.path, 5) == "%PDF-"

      File.rename(file.path, pdf)
    end
  end
  output = File.join(directory, "#{issue}-p#{page}#{'-ocr' if ocr}.txt")
  text = extract(pdf, page, ocr)
  raise "No text recovered from #{issue} page #{page}" if text.strip.empty?

  File.write(output, text)
  puts "#{output} from #{url}#page=#{page}"
end
