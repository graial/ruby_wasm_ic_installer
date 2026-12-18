# frozen_string_literal: true

module RubyWasmIcInstaller
  # What depends on the target Build and Release. Each table is this gem's
  # mirror of the builder's: a change to it is a release of this gem.
  module Rules
    # The C extensions each Build links, by require name, as
    # IC::LINKED_EXTENSIONS reports them. `full` on Ruby 3.3 is the same 26
    # from 0.13.0, its first Release, and a builder Challenge pins it;
    # `minimal` links none. `full` on Ruby 4.0 (from 0.18.0) has no `nkf`, no
    # `ripper`, and no `pathname`, which 4.0 has as part of Ruby.
    FULL_3_3 = %w[bigdecimal cgi/escape continuation coverage date_core digest digest/bubblebabble digest/md5
                  digest/rmd160 digest/sha1 digest/sha2 etc fcntl json/ext/generator json/ext/parser monitor nkf
                  objspace openssl pathname psych rbconfig/sizeof ripper stringio strscan zlib].freeze
    FULL_4_0 = (FULL_3_3 - %w[nkf pathname ripper]).freeze

    # The version of each linked gem a Build carries: read by the builder
    # from its Release Bundle's default gemspecs.
    FULL_3_3_3 = { "bigdecimal" => "3.1.5", "cgi" => "0.4.1", "date" => "3.3.4", "digest" => "3.1.1",
                   "etc" => "1.4.3", "fcntl" => "1.1.0", "json" => "2.7.1", "nkf" => "0.1.3", "openssl" => "3.2.0",
                   "pathname" => "0.3.0", "psych" => "5.1.2", "stringio" => "3.1.1", "strscan" => "3.0.9",
                   "zlib" => "3.1.1" }.freeze
    FULL_3_3_14 = FULL_3_3_3.merge("cgi" => "0.4.2", "json" => "2.7.2", "openssl" => "3.2.4", "zlib" => "3.1.2").freeze
    # The builder's note of 18 December 2026 on 0.18.0: 3.3 as 0.17.2 but
    # openssl 4.1.0; 4.0.10's gems. `cgi/escape` has no gem on 4.0.
    FULL_3_3_14_0_18 = FULL_3_3_14.merge("openssl" => "4.1.0").freeze
    FULL_4_0_10 = { "bigdecimal" => "4.0.1", "date" => "3.5.1", "digest" => "3.2.1", "etc" => "1.4.6",
                    "fcntl" => "1.3.0", "json" => "2.18.3", "openssl" => "4.1.0", "psych" => "5.3.1",
                    "stringio" => "3.2.0", "strscan" => "3.1.6", "zlib" => "3.2.3" }.freeze

    # One row per Ruby a Release range publishes: from, to (inclusive), the
    # Ruby series, the Ruby itself (nil when the builder hasn't said), and
    # `full`'s linked names and versions. A Release that moves Ruby is a new
    # row, not an edit; from 0.18.0 one Release publishes two Rubies, so two
    # rows share it. A version the builder hasn't stated is left out: the
    # module's own record (Record) says it, and wins over every row anyway.
    Row = Struct.new(:releases, :series, :ruby, :linked, :versions, keyword_init: true) do
      def label = ruby || series
    end

    ROWS = [
      ["0.13.0", "0.17.1", "3.3", "3.3.3", FULL_3_3, FULL_3_3_3],
      ["0.17.2", "0.17.2", "3.3", "3.3.14", FULL_3_3, FULL_3_3_14],
      # The fork's note of 17 December 2026 (its ADR-0078), and the builder's
      # of 18 December, which states the Rubies and every gem version.
      ["0.18.0", "0.18.0", "3.3", "3.3.14", FULL_3_3, FULL_3_3_14_0_18],
      ["0.18.0", "0.18.0", "4.0", "4.0.10", FULL_4_0, FULL_4_0_10]
    ].map do |from, to, series, ruby, full, versions|
      Row.new(releases: ::Gem::Requirement.new(">= #{from}", "<= #{to}"), series: series, ruby: ruby,
              linked: { "full" => full }.freeze, versions: { "full" => versions.freeze }.freeze).freeze
    end.freeze

    # The Ruby series a Base Module may carry, as its file name says
    # (ruby-<series>-wasm32-unknown-icp-<build>-<release>.wasm).
    SERIES = ROWS.map(&:series).uniq.freeze
    DEFAULT_SERIES = "3.3"

    # A linked require name's gem, where it is not the name's first segment.
    GEM_OF = { "date_core" => "date" }.freeze

    # Gems each Ruby has as part of Ruby, with no gemspec: the linked names
    # with no gem, and on 4.0 `pathname` and `set`, which are core there. A locked gem of
    # one of these names gets a note, never a warning.
    PART_OF_RUBY = {
      "3.3" => %w[continuation coverage monitor objspace rbconfig ripper],
      "4.0" => %w[cgi continuation coverage monitor objspace rbconfig pathname set]
    }.freeze

    # Gems a Ruby has as part of itself that no Build links as an extension:
    # `require` finds them on every Build, so a locked one is not sent.
    # `Set` is core in 4.0 as `Pathname` is (the builder's note on the 0.18.0
    # release): a locked `set` would redefine it, so it isn't sent.
    CORE = { "3.3" => [], "4.0" => %w[pathname set] }.freeze

    # Partly linked gems: the target links the gem's C extension but ships
    # only a stub of its Ruby library, so the gem's Ruby files are sent and
    # its extension left out, and its `lib` (before the Shipped library on the
    # load path) shadows the stub. On 4.0 `cgi.rb` only requires `cgi/escape`
    # (the builder's note on the 0.18.0 release): no `CGI.new`, no
    # `CGI::Cookie`. On 3.3 the whole library ships, so `cgi` is skipped.
    PARTLY_LINKED = { "3.3" => {}, "4.0" => { "cgi" => %w[cgi/escape] } }.freeze

    # Built-in gems: compiled into the Ruby both Builds carry, not linked as
    # an extension, so `require` finds them with nothing sent. A locked
    # version is another gem, which cannot replace the built-in one.
    BUILT_IN = { "3.3" => { "prism" => "0.19.0" }, "4.0" => { "prism" => "1.8.2" } }.freeze

    # The builder Releases these tables were checked against (ADR 0001). A
    # target before the oldest is refused; one after the newest is warned of.
    OLDEST_KNOWN = ::Gem::Version.new("0.13.0")
    NEWEST_KNOWN = ::Gem::Version.new("0.18.0")
    KNOWN_RELEASES = ::Gem::Requirement.new(">= #{OLDEST_KNOWN}", "<= #{NEWEST_KNOWN}")

    # The Release a CI dry run's module reports: not a Release.
    NO_RELEASE = "0.0.0"

    # A gem (and versions of it) that refuses to load on a target, on one
    # Build, or on every Build when `build` is nil.
    Refusal = Struct.new(:gem, :build, :gem_versions, :message, keyword_init: true)

    REFUSALS = [
      Refusal.new(gem: "ruby_wasm_ic_minimal", build: "full",
                  message: "ruby_wasm_ic_minimal is for `minimal` and refuses to load on `full`: remove it from the " \
                           "Gemfile: `full` links the real extensions"),
      Refusal.new(gem: "ruby_wasm_ic_minimal", build: "minimal", gem_versions: "< 0.1.5",
                  message: "ruby_wasm_ic_minimal before 0.1.5 refuses to load on minimal 0.13.0 or later: " \
                           "update it to 0.1.5 or later")
    ].freeze

    module_function

    # The messages of every Refusal the `gems` ([name, version] pairs) hit on
    # `target`, and of every locked gem the target's Ruby has built in.
    def refused(target, gems)
      gems.flat_map do |name, version|
        REFUSALS.select { hit?(_1, target, name, version) }.map { "#{name}-#{version}: #{_1.message}" } +
          built_in(target, name).map { "#{name}-#{version}: #{_1}" }
      end
    end

    def hit?(rule, target, name, version)
      return false unless rule.gem == name && (rule.build.nil? || rule.build == target.build)

      !rule.gem_versions || ::Gem::Requirement.new(rule.gem_versions).satisfied_by?(::Gem::Version.new(version))
    end

    # Why `name` can't be sent: a Ruby the target may carry has it built in.
    def built_in(target, name)
      has = serieses(target).select { BUILT_IN.fetch(_1).key?(name) }
      return [] if has.empty?

      what = has.map { |s| "Ruby #{s} has #{name.capitalize}#{BUILT_IN[s][name]&.then { " #{_1}" }} built in" }.join(", ")
      ["#{what}, which `require \"#{name}\"` loads; the locked version cannot replace it: remove #{name} from the " \
       "lock, or leave it out of what you install"]
    end

    # The rows a target may run: its Release's and its Ruby's. When the
    # Release doesn't say (none, 0.0.0, or newer than the Known Releases),
    # every row of its Ruby; when the Ruby doesn't either, every row.
    def rows(target)
      v = release?(target.release) ? ::Gem::Version.new(target.release) : nil
      by_release = v && ROWS.select { _1.releases.satisfied_by?(v) }
      by_release = ROWS if by_release.nil? || by_release.empty?
      ruby = target.respond_to?(:ruby) ? target.ruby : nil
      ruby ? by_release.select { _1.series == ruby } : by_release
    end

    # The Ruby series a Release publishes, or [] when it isn't a Known Release.
    def series_of(release)
      return [] unless release?(release)

      v = ::Gem::Version.new(release)
      ROWS.select { _1.releases.satisfied_by?(v) }.map(&:series).uniq
    end

    # The Ruby a Release carries, or nil for no Release, 0.0.0, one this
    # Installer doesn't know, or one that publishes more than one Ruby (or
    # whose Ruby the builder hasn't said).
    def ruby_of(release)
      return nil unless release?(release)

      v = ::Gem::Version.new(release)
      rubies = ROWS.select { _1.releases.satisfied_by?(v) }.map(&:ruby).uniq
      rubies.size == 1 ? rubies.first : nil
    end

    # The target's Ruby series: its record's, its declared one, else the
    # series its rows share, else nil.
    def series(target)
      s = serieses(target)
      s.size == 1 ? s.first : nil
    end

    def serieses(target)
      record = record_of(target)
      return [record.series] if record&.series

      rows(target).map(&:series).uniq
    end

    # The Ruby to name in a message: the record's, the row's, or the series.
    def ruby_label(target)
      record = record_of(target)
      return record.ruby if record&.ruby

      labels = rows(target).map(&:label).uniq
      labels.size == 1 ? labels.first : serieses(target).join(" or ")
    end

    # The Ruby versions the target may carry, to check a gem's
    # required_ruby_version against: its record's; else each row's Ruby, or
    # its series as `<series>.0` where the builder hasn't said the Ruby.
    def rubies(target)
      record = record_of(target)
      return [record.ruby] if record&.ruby

      rows(target).map { _1.ruby || "#{_1.series}.0" }.uniq
    end

    # The require names the target links: its record's when there is one;
    # else on an unknown Release every name its rows link for its Build, so
    # none is sent as a compiled gem.
    def linked(target)
      record = record_of(target)
      return record.linked if record

      rows(target).flat_map { _1.linked.fetch(target.build, []) }.uniq
    end

    # This gem's table alone, for comparing a record or a canister with it.
    def mirrored(target) = rows(target).flat_map { _1.linked.fetch(target.build, []) }.uniq

    def linked_gems(names) = names.map { |n| GEM_OF.fetch(n) { n.split("/").first } }.uniq

    # The versions of `gem` the target may link: its record's, else one per
    # row, oldest first. Empty when neither says.
    def linked_versions(target, gem)
      record = record_of(target)
      return [record.versions[gem]].compact if record

      rows(target).filter_map { _1.versions.fetch(target.build, {})[gem] }.uniq
    end

    # Whether the target's Ruby has `gem` as part of itself, not as a gem.
    def part_of_ruby?(target, gem)
      record = record_of(target)
      return true if record&.part_of_ruby&.include?(gem)

      serieses(target).any? { PART_OF_RUBY.fetch(_1).include?(gem) }
    end

    # Gems the target's Ruby has as part of itself and no Build links
    # (`pathname` on 4.0), when every Ruby it may carry has them.
    def core(target) = serieses(target).map { CORE.fetch(_1) }.reduce(:&) || []

    # Whether a Release may publish more than one Ruby series: one that does
    # (0.18.0), or one newer than the Known Releases.
    def two_series?(release)
      return false unless release?(release)

      v = ::Gem::Version.new(release)
      v > NEWEST_KNOWN || series_of(release).size > 1
    end

    # The partly linked gems of a target whose names link their extensions:
    # gem => its extension's require names. Only those every Ruby the target
    # may carry has, so 0.18.0 without ruby: keeps skipping `cgi`.
    def partly_linked(target, names = linked(target))
      tables = serieses(target).map { PARTLY_LINKED.fetch(_1, {}) }
      return {} if tables.empty?

      tables.reduce { |a, b| a.slice(*b.keys) }.select { |_, exts| (exts - names).empty? }
    end

    def record_of(target) = target.respond_to?(:record) ? target.record : nil

    def release?(release) = !release.nil? && release != NO_RELEASE
  end
end
