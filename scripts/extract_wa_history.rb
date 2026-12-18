# frozen_string_literal: true

require "bundler/setup"
require "digest"
require "optparse"
require "tmpdir"
require_relative "../lib/wa_hansard_fetcher"
require_relative "../lib/wa_pdf_day"

# One-off extraction into an isolated review directory. Never writes loader receipts.
class WaHistory < WaHansardFetcher
  def initialize(directory, client, ocr: false, delay: 1.0)
    super(output_dir: directory, client: client, delay: delay)
    @directory = directory
    @force_ocr = ocr
  end

  MINUTES = "https://www.parliament.wa.gov.au/Parliament/Library/Minutes1832to1870.nsf/vwMainBackground"

  def minutes(range)
    @sleeper.call(@delay)
    status, html = @client.get("#{MINUTES}?OpenView&Count=100")
    raise Error, "Minutes index returned #{status}" unless status == 200

    links = Nokogiri::HTML(html).css("a[href]").filter_map do |link|
      href = link["href"].tr("\\", "/")
      next unless href.match?(%r{\A/Parliament/Library/Minutes1832to1870\.nsf/.*\.pdf\z}i)

      [link.text.strip, WaChromeClient::SITE + href.gsub(" ", "%20")]
    end.to_h
    expected = range.map(&:to_s)
    expected.concat(links.keys.grep_v(/\A\d+\z/))
    expected.count do |label|
      url = links.fetch(label)
      folder = File.join(@directory, "minutes", label.gsub(/[^A-Za-z0-9]+/, "_").downcase)
      path = File.join(folder, "minutes.pdf")
      bytes = download(url, path) do |body|
        raise Error, "Expected a minutes PDF" unless body.start_with?("%PDF-")
      end
      text = command("pdftotext", "-layout", path, "-") unless @force_ocr
      ocr = text.to_s.strip.empty?
      save(File.join(folder, "minutes.txt"), ocr ? transcribe(path) : text)
      record(folder, url, bytes, ocr ? "ocr-review" : "minutes")
      false
    rescue StandardError => e
      warn "#{label}: #{e.message}"
      true
    end
  end

  def extract(range)
    failures = 0
    (range.first.year..range.last.year).each do |year|
      events = sittings(year)
      raise Error, "Empty calendar" if events.empty?

      events.each do |date, event|
        next unless range.cover?(date)

        failures += 1 unless extract_day(date, event)
      end
    rescue StandardError => e
      warn "#{year}: #{e.message}"
      failures += 1
    end
    failures
  end

  def extract_day(date, event)
    code = event.fetch("houseCode")
    folder = File.join(@directory, code, date.to_s)
    if event["hasXml"]
      url = "#{BASE_URL}/daily/#{code}/#{date}/download/dailyxml"
      xml = download(url, File.join(folder, "day.xml")) { |bytes| check_day(bytes, date, event) }
      record(folder, url, xml, "xml")
    elsif event["hasPdf"]
      extract_pdf(folder, date, code)
    else
      raise Error, "No published XML or PDF"
    end
    true
  rescue StandardError => e
    warn "#{date} #{code}: #{e.message}"
    false
  end

  private

  def download(url, path)
    if File.file?(path)
      bytes = File.binread(path)
      yield bytes
      return bytes
    end

    @sleeper.call(@delay)
    status, bytes = @client.get(url, binary: true)
    raise Error, "#{url} returned #{status}" unless status == 200

    yield bytes
    save(path, bytes)
    bytes
  end

  def extract_pdf(folder, date, code)
    url = "#{BASE_URL}/daily/#{code}/#{date}"
    path = File.join(folder, "day.pdf")
    bytes = download(url, path) do |body|
      raise Error, "Expected PDF" unless body.start_with?("%PDF-")
    end
    review = File.join(folder, "ocr.txt")
    if !@force_ocr && File.file?(review) && File.file?(File.join(folder, "source.json"))
      metadata = JSON.parse(File.read(File.join(folder, "source.json")))
      return if metadata["format"] == "ocr-review" && metadata["sha256"] == Digest::SHA256.hexdigest(bytes)
    end
    unless @force_ocr
      begin
        xml = WaPdfDay.new(date, code).extract(bytes)
        save(File.join(folder, "parsed.xml"), xml)
        return record(folder, url, bytes, "pdf")
      rescue WaPdfDay::Error => e
        warn "#{date} #{code}: #{e.message}. Saving OCR for review."
      end
    end
    save(review, transcribe(path))
    record(folder, url, bytes, "ocr-review")
  end

  def record(folder, url, bytes, format)
    data = { source: url, sha256: Digest::SHA256.hexdigest(bytes), format: format }
    save(File.join(folder, "source.json"), JSON.pretty_generate(data))
  end

  def transcribe(path)
    count = command("pdfinfo", path)[/^Pages:\s+(\d+)/, 1].to_i
    raise Error, "No pages" if count.zero?

    Dir.mktmpdir do |tmp|
      image = File.join(tmp, "page")
      (1..count).map do |page|
        command("pdftoppm", "-f", page.to_s, "-l", page.to_s, "-r", "300", "-singlefile", "-png", path, image)
        text = command("tesseract", "#{image}.png", "stdout", "-l", "eng")
        warn "#{path} page #{page}: no text" if text.strip.empty?
        text
      end.join("\f")
    end
  end

  def command(*args)
    output, errors, status = Open3.capture3({ "LC_ALL" => "C" }, *args)
    raise Error, "#{args.first}: #{errors}" unless status.success?

    output
  end
end

if $PROGRAM_NAME == __FILE__
  force = false
  minutes = false
  options = OptionParser.new do |opts|
    opts.banner = "Usage: bundle exec ruby scripts/extract_wa_history.rb [--ocr] [--minutes] FROM TO DIRECTORY"
    opts.on("--minutes", "Council minutes, whole years 1832–1870") { minutes = true }
    opts.on("--ocr", "Force OCR on PDF days") { force = true }
  end
  options.parse!
  abort options.to_s unless ARGV.size == 3
  first, last = ARGV.first(2).map { |s| Date.iso8601(s) }
  abort options.to_s if last < first || (minutes ? first.year < 1832 || last.year > 1870 : first.year < 1870)
  client = WaChromeClient.new
  begin
    archive = WaHistory.new(ARGV.last, client, ocr: force)
    failed = minutes ? archive.minutes(first.year..last.year) : archive.extract(first..last)
    abort "#{failed} days or calendars failed. Re-run to retry." if failed.positive?
  ensure
    client.close
  end
end
