# frozen_string_literal: true

require "csv"
require "date"
require "digest"
require "fileutils"
require "logger"
require "nokogiri"
require_relative "wa_chrome_client"

# The WA Parliamentary Library's Biographical Register covers both current and former members.
# Its FileMaker number identifies a person across changes of seat, party and house.
class WaMembersFetcher
  class Error < StandardError; end
  class Review < StandardError; end

  SITE = "https://www.parliament.wa.gov.au"
  REGISTER = "#{SITE}/parliament/library/mphistoricaldata.nsf/viewMemberFMID".freeze
  CHAMBERS = { "MLA" => "Legislative Assembly", "MLC" => "Legislative Council" }.freeze
  ID_OFFSET = 8_000_000
  DATE = /\d{1,2} [A-Za-z]+ \d{4}/
  PERIOD = /\A(ML[AC]) (?:for )?(.+?)[, ]+(?:from )?(#{DATE})(?: \(by[- ]election\))? *(?:(?:–|-|to) *(#{DATE}|present))?(?=[., (]|\z)/i
  Stint = Struct.new(:house, :seat, :entered, :left, :party, :reason)
  Person = Struct.new(:id, :title, :first_name, :last_name, :stints)

  def initialize(cache_dir:, delay: 0.5, logger: Logger.new($stdout), client: WaChromeClient.new)
    @cache_dir = cache_dir
    @delay = delay
    @logger = logger
    @client = client
  end

  def fetch
    FileUtils.mkdir_p(@cache_dir)
    @review = []
    entries = listing
    current = current_members
    counts = entries.map(&:first).tally
    people = entries.filter_map do |id, name|
      url = "#{REGISTER}/#{id}?OpenDocument"
      raise Review, "duplicate register id #{id}" if counts[id] > 1
      raise Review, "id outside the WA numbering scheme" unless id.between?(10, 999990) && (id % 10).zero?

      page = html("#{id}.html", url)
      member(id, name, page, current.delete(id))
    rescue Review, Date::Error => e
      @review << [name, url, e.message]
      nil
    end
    current.each { |id, row| @review << [row[:name], row[:url], "no register entry for #{id}"] }
    exclude_conflicts(people)
    raise Error, "No WA members found" if people.empty?

    people.each do |person|
      next unless person.stints.any? { |stint| stint.party.to_s.empty? }

      @review << ["#{person.first_name} #{person.last_name}", "#{REGISTER}/#{person.id}?OpenDocument", "check party history (party left blank)"]
    end

    [people.sort_by(&:id), @review]
  ensure
    @client.close
  end

  # The photo a member's register entry shows, which the register sends as a JPEG or a GIF, or nil when the entry has
  # none. The entry is read from the cache when it is there.
  def photo(id)
    source = html("#{id}.html", "#{REGISTER}/#{id}?OpenDocument").at_css('img[src*="/Photo/"]')&.[]("src")
    return unless source

    url = SITE + source
    @logger.info url
    sleep @delay
    status, body = @client.get(url, binary: true)
    raise Error, "#{url} returned #{status}" unless status == 200

    body
  end

  def close
    @client.close
  end

  def self.write(directory, people, review)
    FileUtils.mkdir_p(directory)
    CSV.open(File.join(directory, "people.csv"), "w") do |csv|
      csv << ["wa id", "title", "first name", "last name"]
      people.each { |p| csv << [p.id, p.title, p.first_name, p.last_name] }
    end
    CSV.open(File.join(directory, "members.csv"), "w") do |csv|
      csv << ["member id", "wa id", "name", "chamber", "electorate", "party", "date of election", "type of election",
              "date ceased to be a member", "reason"]
      people.each { |p| member_rows(p).each { |row| csv << row } }
    end
    CSV.open(File.join(directory, "review.csv"), "w") do |csv|
      csv << %w[name url reason]
      review.each { |row| csv << row }
    end
  end

  # WA's ids already end in zero, including the six-digit ids. Use that digit for the period.
  def self.member_rows(person)
    first = { "MLA" => 1, "MLC" => 2 }
    later = (3..9).each
    person.stints.each_with_index.map do |s, index|
      digit = first.delete(s.house) || later.next
      change = index.positive? && person.stints[index - 1].reason == "changed_party"
      [ID_OFFSET + person.id + digit, person.id, "#{person.first_name} #{person.last_name}", CHAMBERS.fetch(s.house),
       s.seat, s.party, s.entered.strftime("%-d.%-m.%Y"), change ? "changed_party" : nil,
       s.left&.strftime("%-d.%-m.%Y"), s.reason]
    end
  end

  private

  # An Assembly district has only one member. The outgoing and incoming members may share
  # an election date, but longer overlaps need a person to check both biographies.
  def exclude_conflicts(people)
    districts = Hash.new { |hash, seat| hash[seat] = [] }
    people.each do |person|
      person.stints.each do |stint|
        districts[stint.seat.downcase.gsub(/[^a-z]/, "")] << [person, stint] if stint.house == "MLA"
      end
    end
    conflicts = {}
    districts.each_value do |rows|
      rows.sort_by { |_, stint| stint.entered }.combination(2) do |(a, first), (b, second)|
        next if first.left && first.left <= second.entered

        conflicts[a.id] = "check #{first.seat} dates against WA id #{b.id}"
        conflicts[b.id] = "check #{second.seat} dates against WA id #{a.id}"
      end
    end
    people.reject! do |person|
      next unless conflicts.key?(person.id)

      url = "#{REGISTER}/#{person.id}?OpenDocument"
      @review << ["#{person.first_name} #{person.last_name}", url, conflicts.fetch(person.id)]
    end
  end

  def cached(file, url)
    path = File.join(@cache_dir, file)
    return File.read(path) if File.exist?(path)

    @logger.info url
    sleep @delay
    status, body = @client.get(url)
    raise Error, "#{url} returned #{status}" unless status == 200

    File.write(path, body)
    body
  end

  def html(file, url)
    Nokogiri::HTML(cached(file, url), nil, "UTF-8")
  end

  def listing
    doc = Nokogiri::XML(cached("list.xml", "#{REGISTER}?ReadViewEntries&Count=1500")) { |config| config.strict.nonet }
    rows = doc.xpath("/viewentries/viewentry")
    raise Error, "Incomplete WA register" if rows.empty? || rows.size != doc.root["toplevelentries"].to_i

    rows.map do |row|
      [Integer(row.at_xpath('entrydata[@name="filemakermemberid"]/text').text, 10), row.at_xpath('entrydata[@columnnumber="1"]/text').text.strip]
    end
  end

  # Only a listing here establishes that a period with no end date is still current.
  def current_members
    current = {}
    CHAMBERS.each_key do |house|
      code = house.delete_prefix("M")
      list = html("#{code.downcase}.html", "#{SITE}/parliament/memblist.nsf/WebCurrentMemb#{code}")
      links = list.css('a[href*="WAllMembersFlat2/"]')
      raise Error, "Empty #{house} list" if links.empty?

      links.each do |link|
        path = link["href"].tr("\\", "/")
        profile = html("#{Digest::SHA256.hexdigest(path)}.html", SITE + path)
        id = profile.at_css('a[href*="viewMemberFMID/"]')&.[]("href").to_s[%r{viewMemberFMID/(\d+)}, 1]
        raise Error, "Missing biography link on #{path}" unless id

        # Nick Goiran's profile points at a missing page (100130). His register entry is 7270.
        id = "7270" if id == "100130" && link.text.include?("GOIRAN")
        raise Error, "Duplicate current id #{id}" if current.key?(id.to_i)

        current[id.to_i] = { house: house, seat: link.parent.at_xpath("following-sibling::td").text.strip,
                             party: link.parent.text[/Party:\s*(\S+)/, 1], name: clean(link), url: SITE + path }
      end
    end
    current
  end

  def clean(node)
    node&.text.to_s.tr("\u00a0", " ").split.join(" ")
  end

  def field(doc, key)
    doc.at_xpath("//label[@for='#{key}']/ancestor::tr[1]/td[last()]")
  end

  def member(id, name, page, current)
    last, given = name.split(", ", 2)
    raise Review, "incomplete name" if given.to_s.empty? || last.empty?

    title = given.slice!(/\A(?:Hon Dr|Hon|Mr|Mrs|Ms|Miss|Dr|Sir) /)&.strip
    first = given.delete("*").gsub(/ *\([^)]*\)/, "").strip
    if current
      raise Review, "current surname differs from register" unless current[:name].downcase.end_with?(last.downcase)

      first = current[:name][0...-last.size].sub(/\A(?:Hon Dr|Hon|Mr|Mrs|Ms|Miss|Dr) /, "").strip
    end
    raise Review, "missing given name" if first.empty?

    stints = history(page, current)
    assign_party(page, stints, current)
    raise Review, "too many periods" if stints.size - stints.map(&:house).uniq.size > 7

    Person.new(id, title, first, last, stints)
  end

  def history(page, current)
    service = field(page, "ParliamentaryService")
    raise Error, "Missing Parliamentary Service section" unless service

    lines = service.css("li").map { |li| clean(li) }.grep(/\A(?:Nominated |Official )?ML[AC]\b/)
    # Some biographies also list seats held in SA, Victoria and NSW.
    lines.reject! { |line| line.start_with?("MLA Burra Burra (SA House of Assembly)", "MLC Monash, Victoria", "MLA Northumberland,") }
    elected = clean(field(page, "DateElected"))
    stints = lines.flat_map { |line| periods(line, elected) }.sort_by(&:entered)
    if current && stints.empty?
      # A few new members have a paragraph instead of a list of periods.
      raise Review, "check current term" unless elected.match?(/\A#{DATE}\z/) && clean(service).include?(elected) &&
                                                clean(field(page, "Electorate")) == current[:seat] && clean(field(page, "House")) == current[:house]

      stints << Stint.new(current[:house], current[:seat], Date.parse(elected))
    end
    raise Review, "no dated MLA or MLC periods" if stints.empty?

    # A short mention of a new seat sometimes precedes its full entry (for example Bateman).
    stints.reject! { |s| !s.left && stints.any? { |t| t.left && [t.house, t.seat, t.entered] == [s.house, s.seat, s.entered] } }
    check_start(stints.first, elected)
    # MacTiernan moved directly from North Metropolitan to South West in the 2021 Council election.
    if lines.any? { |line| line.start_with?("MLC North Metropolitan Region elected 11 March 2017") } &&
       lines.any? { |line| line.start_with?("MLC South West Region 13 March 2021") }
      stints.find { |s| s.entered == Date.new(2017, 5, 22) && !s.left }&.left = Date.new(2021, 5, 21)
    end
    check_dates(stints, clean(field(page, "YearRetired")), current)
    stints
  end

  def check_start(first, elected)
    return unless elected.match?(/\A#{DATE}\z/)

    date = Date.parse(elected)
    return if date == first.entered
    # Council elections precede the start of the term, sometimes in the previous calendar year.
    return if first.house == "MLC" && first.entered.strftime("%d-%m") == "22-05" && (first.entered - date).between?(1, 365)

    raise Review, "first service date differs from #{elected}" if first.entered.year == date.year || first.entered > date
  end

  def check_dates(stints, retired, current)
    stints.each_cons(2) do |earlier, later|
      # The statewide Council replaced every region in 2025. Several pages still say "present"
      # for the old region. A move between regions also ends the previous term.
      if earlier.house == "MLC" && later.house == "MLC" && later.entered == Date.new(2025, 5, 22) &&
         later.seat == "Western Australia" && earlier.entered >= Date.new(2017, 5, 22) && !earlier.left
        earlier.left = later.entered - 1
      end
      if earlier.seat == "South Metropolitan Region" && later.seat == "North Metropolitan Region" &&
         later.entered == Date.new(2021, 5, 22) && earlier.left == Date.new(2025, 5, 21)
        earlier.left = later.entered - 1
      end
      earlier.left = later.entered - 1 if earlier.left == later.entered
      raise Review, "overlapping or missing end dates" if !earlier.left || earlier.left >= later.entered
    end
    raise Review, "end before start" if stints.any? { |s| s.left && s.left < s.entered }

    last = stints.last
    if current
      raise Review, "check current seat or dates" unless last.house == current[:house] && !last.left &&
                                                         last.seat.tr("-", " ") == current[:seat].tr("-", " ")

      last.seat = current[:seat]
    elsif !last.left || ![last.left.year.to_s, last.left.strftime("%-d %B %Y")].include?(retired)
      raise Review, "check final date against retirement year"
    end
  end

  def periods(line, elected)
    house = line[/\AML[AC]/]
    line.split(/;\s*/).map.with_index do |part, index|
      part = "#{house} #{part}" if index.positive? && !part.start_with?("ML")
      # The year is missing in one statewide Council entry but appears in Date first elected.
      part = part.sub("22 May to present", "22 May 2025 to present") if elected == "22 May 2025"
      match = PERIOD.match(part)
      raise Review, "check service: #{part[0, 100]}" unless match && !match[2].match?(/\d/)
      raise Review, "multiple date ranges in one entry" if match.post_match.match?(/#{DATE} *(?:–|-|to) *#{DATE}/)

      _, chamber, seat, from, to = match.to_a
      seat = seat.delete("*").sub(/\Athe (?:seat of )?/, "").sub(/ (?:\(by-election\)|\(new seat\)|elected)\z/, "")
      seat = "Mirrabooka" if seat == "Mirrabooks" && part.include?("for Mirrabooka")
      raise Review, "check electorate #{seat}" if seat.match?(/[(),]/)

      entered = Date.parse(from)
      left = to && to != "present" ? Date.parse(to) : nil
      if chamber == "MLC"
        entered, left = council_dates(part, entered, left)
      elsif !left && part.include?("Electorate abolished in the redistribution of 2023")
        left = Date.new(2025, 3, 7)
      end
      Stint.new(chamber, seat, entered, left)
    end
  end

  # A Council term ends on 21 May. A defeat in March doesn't end it on election day.
  # Use explicit evidence of a new term, never bridge a gap between elections.
  def council_dates(part, entered, left)
    start = part[/term commencing (?:on )?(22 May \d{4})/i, 1]
    entered = Date.parse(start) if start && (Date.parse(start) - entered).between?(1, 365)
    if part.include?("Defeated 13 March 2021") && !left
      left = Date.new(2021, 5, 21)
    elsif part.include?("Re-elected 2017, 2021 and 2025") && left == Date.new(2021, 5, 21)
      left = Date.new(2025, 5, 21)
    end
    [entered, left]
  end

  def assign_party(page, stints, current)
    party = field(page, "PoliticalPartyService")
    text = clean(party)
    # A biography can describe several affiliations in prose without dating the changes.
    name = text[/\A(?:Labor|Liberal|Country Party|Nationalist|National Party|Independent|Nationals WA|Greens \(WA\)|Forrest Party|Oppositionist)(?=\z| Member | Joined )/]
    name = nil if text.match?(/resigned|then |until |expelled| independent|left the party|disendors|suspend/i)
    stints.each { |s| s.party = name }
    return unless current

    if (change = text.match(/\AIndependent Resigned from the Liberal Party (#{DATE})\z/))
      previous = stints.last
      date = Date.parse(change[1])
      raise Review, "check party change date" unless date > previous.entered

      previous.party = "Liberal"
      previous.left = date - 1
      previous.reason = "changed_party"
      stints << Stint.new(previous.house, previous.seat, date)
    end
    stints.last.party = { "ALP" => "Labor", "LIB" => "Liberal", "NAT" => "Nationals WA", "GWA" => "Greens (WA)",
                          "ONP" => "Pauline Hanson's One Nation", "IND" => "Independent", "LCWA" => "Legalise Cannabis WA",
                          "AC" => "Australian Christians", "AJP" => "Animal Justice Party" }.fetch(current[:party], current[:party])
  end
end
