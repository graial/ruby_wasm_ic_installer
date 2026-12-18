# frozen_string_literal: true

module RubyWasmIcInstaller
  # The Build, Release and Ruby an install is for. Resolved, highest first,
  # from the module about to be installed (its Module record, which every
  # declared value must agree with), the --build / --release / --ruby flags,
  # the config file (the declared target), the canister's own report (what it
  # runs now), and last the assumption that the canister is `minimal`, which
  # is what 0.1.x always assumed. A canister reporting Release 0.0.0 (a CI dry
  # run's module) reports no Release.
  #
  # `ruby` is a Ruby series ("3.3", "4.0") when something said it; nil means
  # the Release's own Ruby (Rules.series). `record` is the Record whose facts
  # the target's linked names and versions come from: the module's about to
  # be installed, or the canister's when it runs the target; nil means this
  # gem's tables.
  Target = Struct.new(:build, :release, :ruby, :build_source, :release_source, :ruby_source, :assumed, :record,
                      keyword_init: true) do
    def self.resolve(flags:, config:, info:, record: nil, running: nil)
      build, bsrc = pick(flags[:build], "--build", config.build, config.path, info[:build], "the canister")
      reported = Rules.release?(info[:release]) ? info[:release] : nil
      release, rsrc = pick(flags[:release], "--release", config.release, config.path, reported, "the canister")
      ruby, usrc = pick(flags[:ruby], "--ruby", config.ruby, config.path, nil, nil)
      if record
        from = "the module's record (#{record.source})"
        build, bsrc = agree(record.build, from, build, bsrc, "build", declared: [flags[:build], config.build])
        if record.release
          release, rsrc = agree(record.release, from, release, rsrc, "release",
                                declared: [flags[:release], config.release])
        end
        ruby, usrc = agree(record.series, from, ruby, usrc, "ruby", declared: [flags[:ruby], config.ruby]) if record.series
      end
      assumed = build.nil?
      if assumed
        build = "minimal"
        bsrc = "assumed: no --build, no #{Config::FILE}, and the canister does not report its Build"
      end
      facts = record || (running if runs?(running, build, release, ruby))
      if facts && ruby.nil? && facts.series
        ruby = facts.series
        usrc = "the canister's record"
      end
      new(build: Config.check_build(build, bsrc), release: release && Config.check_release(release, rsrc),
          ruby: ruby && Config.check_ruby(ruby, usrc), build_source: bsrc, release_source: rsrc, ruby_source: usrc,
          assumed: assumed, record: facts).tap(&:check!)
    end

    def self.pick(flag, flag_name, declared, path, reported, who)
      return [flag, flag_name] if flag
      return [declared, path] if declared
      return [reported, who] if reported

      [nil, nil]
    end

    # The record's value, unless a declared one says otherwise. A value only
    # the canister reported gives way: that is a Transition.
    def self.agree(recorded, from, value, source, key, declared:)
      if declared.compact.any? && value.to_s != recorded.to_s
        raise Error, "#{source} says #{key} #{value}, and #{from} says #{recorded}: pack again, or change #{key}:"
      end

      [recorded, from]
    end

    # Whether the canister's record is of the target's module.
    def self.runs?(running, build, release, ruby)
      running && running.build == build && (release.nil? || running.release.nil? || running.release == release) &&
        (ruby.nil? || running.series == ruby)
    end

    def to_s = [build, release, ("ruby #{ruby}" if ruby)].compact.join(" ")

    def describe
      src = ["build from #{build_source}", *(release ? ["release from #{release_source}"] : []),
             *(ruby ? ["ruby from #{ruby_source}"] : [])].join(", ")
      "target: #{self} (#{src})"
    end

    # nil when the Release is unknown, or 0.0.0.
    def release_version = Rules.release?(release) ? ::Gem::Version.new(release) : nil

    def assumed? = assumed == true

    # What the target's Release says about this Installer's tables: a warning
    # when it is newer than every Known Release.
    def warnings
      return [] unless release_version && !Rules::KNOWN_RELEASES.satisfied_by?(release_version)

      ["release #{release} is newer than this Installer knows (#{Rules::NEWEST_KNOWN} at most): " \
       "its tables may be out of date"]
    end

    def check!
      if release_version && release_version < Rules::OLDEST_KNOWN
        raise Error, "#{release_source}: release #{release} is older than this Installer knows " \
                     "(#{Rules::OLDEST_KNOWN} or later)"
      end
      published = Rules.series_of(release)
      return if ruby.nil? || published.empty? || published.include?(ruby)

      raise Error, "#{ruby_source}: ruby #{ruby}, but Release #{release} publishes Ruby #{published.join(' and ')} " \
                   "only#{ruby == '3.3' ? '' : " (Ruby #{ruby} modules start at 0.18.0)"}"
    end
  end
end
