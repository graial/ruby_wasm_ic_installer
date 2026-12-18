# frozen_string_literal: true

module RubyWasmIcInstaller
  # The off-chain half's acts against one canister, through a Runner:
  # `install` (the lock's gems the canister lacks, then the setup file),
  # `status` (what installed() says), `verify` (require the config's names on
  # the canister) and `prune` (every version neither the running boot nor the
  # pending setup names). Each returns the lines of its report; nothing here
  # prints.
  #
  # The decisions are made here, on the developer's machine, from the config
  # (the desired state) and what the canister reports (the observed state);
  # the canister only answers facts.
  class Installer
    MINIMAL = "ruby_wasm_ic_minimal"
    REQUIRED = %i[running pending gems partial load_paths running_paths].freeze
    # Fields a protocol-1 canister half does not have (`linked`, a protocol-2
    # one; `boot`, a protocol-3 one).
    BOOT_CALL = "RubyWasmIcInstaller::Canister.boot_finished"

    OPTIONAL = { protocol: 1, build: nil, release: nil, load_failures: [], linked: nil, boot: nil, history: [],
                 applications: [], application: nil, running_application: nil, manifest: nil, env: [],
                 secrets: [], shadowed: [], manifest_problems: [], data: [], verifies: false, digests: [] }.freeze
    RAN = %i[generation build release boot load_paths application].freeze
    RAN_OPTIONAL = { manifest: nil, secrets: [] }.freeze

    # The target would load a gem that refuses it, the lock holds a compiled
    # gem, or --strict met a warning: nothing was sent.
    class Refused < Error; end

    # `verify` found failures; `lines` is the whole report.
    class VerifyFailed < Error
      attr_reader :lines

      def initialize(lines)
        @lines = lines
        super("verification failed")
      end
    end

    # `allow_breaking`: an upgrade may break the Candid interface (Breaking).
    def initialize(runner:, gem_files:, budget: Plan::DEFAULT_BUDGET, config: Config.empty, flags: {}, app_files: nil,
                   allow_breaking: false)
      @runner = runner
      @breaking = Breaking.new(runner: runner, allow: allow_breaking,
                               did: config.packed_module&.sub(/\.wasm\z/, ".did"))
      @gem_files = gem_files
      @app_files = app_files || (config.application && AppFiles.new(config.application, ignore: config.ignore))
      @budget = budget
      @config = config
      @flags = flags
      @manifest = BootManifest.new(config)
    end

    def status
      i = installed
      target = target_of(i)
      [
        "running generation: #{i[:running] || 'none'}",
        "pending generation: #{i[:pending] || 'none'}#{pending_note(i)}",
        "installed: #{i[:gems].empty? ? 'none' : i[:gems].join(', ')}",
        *(i[:partial].empty? ? [] : ["half-sent (.partial): #{i[:partial].join(', ')}"]),
        *canister_lines(i), target.describe, known_line, *target.warnings.map { "warning: #{_1}" },
        *transition_lines(i, target), *linked(target, i).last,
        *refusal_lines(target, i), *application_lines(i), *manifest_lines(i), *manifest_warnings(i),
        *boot_lines(i, hint: true), *history_lines(i), *sums_lines(i)
      ]
    end

    # `dry_run`: plan and report, call nothing that writes. `upgrade`: after
    # sending, deploy the project as an upgrade and verify the boot.
    # `upgrade_after` (deploy's): the upgrade that follows this install, for
    # the cycles check: `{ module: path, always: }`, where `always` false
    # means only when the install writes a Generation.
    def install(lockfile, dry_run: false, upgrade: false, upgrade_after: nil)
      upgrade_after = { module: @config.packed_module, always: true } if upgrade
      i = installed
      target = target_of(i)
      names, drift = linked(target, i)
      report = [*canister_lines(i), target.describe, *transition_lines(i, target), *drift]
      locked, unlocked = exclude(lockfile.gems, report)
      refuse!(target, locked.map { [_1.name, _1.version] }, report)
      application_protocol!(i, report)
      report.concat(manifest_warnings(i).reject { _1.include?("not yet sent") || _1.include?("shadowed") })

      partly = Rules.partly_linked(target, names)
      skip = skips(target, locked, names).reject { |name, _| partly.key?(name) }
      skipped, wanted = locked.partition { skip.key?(_1.name) }
      skipped.each { report << "skip #{_1.name_version}: #{skip[_1.name]}" }
      wanted.select { partly.key?(_1.name) }.each do |g|
        report << "note: #{g.name_version} is sent without its extension: #{target.build} on Ruby " \
                  "#{Rules.ruby_label(target)} links #{partly[g.name].join(', ')} but ships only a stub of " \
                  "#{g.name}, which the gem's own files shadow"
      end
      warnings, notes = linked_versions(target, skipped, Rules.linked_gems(names))
      warnings = target.warnings + warnings + unlocked + lock_ruby(lockfile, target)
      report.concat(warnings.map { "warning: #{_1}" }, notes.map { "note: #{_1}" })
      strict!(target, warnings, report)
      prepared = wanted.map do |g|
        partly.key?(g.name) ? @gem_files.prepare(g, leave_out_extension: true) : @gem_files.prepare(g)
      end
      ruby_warnings = required_ruby!(target, prepared, report)
      report.concat(ruby_warnings.map { "warning: #{_1}" })
      strict!(target, ruby_warnings, report) if ruby_warnings.any?
      report.concat(unlinked_requires(target, prepared))
      app = @app_files&.prepare

      plan = Plan.new(prepared, i, budget: @budget, application: app, sums: i[:protocol] >= 7)
      report << "application unchanged: #{app.digest}" if app && !plan.sent.include?(app)
      report.concat(differs_lines(i, [app, *prepared].compact - plan.sent))
      report.concat(check_lines(i)) if plan.sent.any?
      cycles!(plan, report, dry_run, upgrade_after, target)
      plan.sent.each do |unit|
        label = unit.equal?(app) ? "application #{app.digest}" : unit.name_version
        report << "send #{label} (#{unit.files.size} files, #{unit.bytes} bytes)"
        if dry_run && unit.equal?(app)
          report.concat(unit.files.keys.map { "  would send #{_1}" })
          report.concat(unit.ignored.map { "  skip #{_1} (ignore:)" })
          report.concat(unit.unexported.map { "  skip #{_1} (export-ignore)" })
        end
      end
      send_plan(plan, report, dry_run)
      report << "upgrade the canister to load it (icp deploy --mode upgrade)" if plan.generation && !dry_run && !upgrade
      upgrade!(report) if upgrade && !dry_run
      report
    end

    # Requires the config's `verify` names on the canister, and reports its
    # boot's load failures. Raises VerifyFailed if either has any.
    def verify
      i = installed
      raise Error, "the canister half is protocol #{i[:protocol]}: run `ruby_wasm_ic_installer setup` and upgrade" if i[:protocol] < 2

      lines = @config.verify.empty? ? ["no verify: list in #{Config::FILE}; checking the boot's load failures only"] : []
      results = @config.verify.empty? ? [] : verify_calls(@config.verify)
      lines.concat(results)
      lines.concat(boot_lines(i))
      lines.concat(manifest_warnings(i))
      failed = results.grep(/\AFAIL /).size + boot_failures(i)
      raise VerifyFailed, lines + ["#{failed} failed"] unless failed.zero?

      lines << "verified: #{results.size} require names" \
               "#{i[:boot] == 'booted' ? '; the boot reported it booted' : ', no load failures'}"
    end

    # A Rollback: a new generation with the contents of one that ran before
    # (by default the newest one that isn't running), taking effect at the
    # next upgrade. Refused for one that didn't run here, the running one,
    # one whose boot failed, one that ran on another Target, one whose
    # contents were pruned, and any on a canister running a Release that
    # publishes two Rubies, as protocol 7's history doesn't say which ran.
    def rollback(generation = nil, dry_run: false, upgrade: false)
      i = installed
      if i[:protocol] < 5
        raise Error, "the canister half is protocol #{i[:protocol]}, which records no generations that ran: re-run " \
                     "`ruby_wasm_ic_installer setup`, pack, and upgrade first"
      end

      entry = rollback_entry!(i, generation)
      n = [i[:pending], i[:running]].compact.max.to_i + 1
      contents = [*entry[:load_paths], *(entry[:application] ? ["application #{entry[:application]}"] : [])]
      report = ["rollback: generation #{n} has generation #{entry[:generation]}'s contents (#{contents.join(', ')})"]
      if entry[:manifest] && i[:manifest] && entry[:manifest] != i[:manifest]
        report << "warning: generation #{entry[:generation]} ran under Boot Manifest #{entry[:manifest]}; the running " \
                  "module carries #{i[:manifest]}, which a Rollback keeps"
      end
      note = "write setup generation #{n} (#{entry[:load_paths].size} load paths" \
             "#{entry[:application] ? ", application #{entry[:application]}" : ''})"
      if dry_run
        report << "would call install_commit: #{note}"
      else
        args = Candid.install_commit(gems: [], setup: { generation: n, load_paths: entry[:load_paths],
                                                        application: entry[:application] })
        report << "call install_commit: #{note}" << "  #{Candid.decode(@runner.call('install_commit', args)).first}"
      end
      report << "setup generation #{n} takes effect at the next upgrade"
      report << "upgrade the canister to load it (icp deploy --mode upgrade)" unless dry_run || upgrade
      upgrade!(report) if upgrade && !dry_run
      report
    end

    # The protocol the canister half speaks.
    def protocol = installed[:protocol]

    # [running, pending]: the Generations the canister runs and will load at
    # its next upgrade.
    def generations = installed.values_at(:running, :pending)

    # Sends a Provided Secret's value, read on the host (stdin or a host
    # environment variable), for the next boot. Only a name the config
    # declares `provided`; the value never appears in a report.
    def secret_set(name, value)
      unless @config.provided.include?(name)
        raise Refused, "#{name} is not a Provided Secret in #{Config::FILE}: declare it under secrets: (#{name}: provided)"
      end
      raise Refused, "#{name}: the value is empty" if value.to_s.empty?

      i = installed
      raise Error, "the canister half is protocol #{i[:protocol]}, which keeps no secrets: re-run `ruby_wasm_ic_installer setup`, pack, and upgrade" if i[:protocol] < 6

      reply = Candid.decode(@runner.call("install_secret_put", Candid.install_files([{ path: name, body: value.b }]))).first
      ["secret #{name}: #{reply}"]
    end

    # Removes a kept Drawn or Provided Secret; a Drawn one is drawn again at
    # the next boot that declares it.
    def secret_remove(name)
      reply = Candid.decode(@runner.call("install_secret_remove", Candid.text_arg(name))).first
      ["secret #{name}: #{reply}"]
    end

    # Keeps what the running and pending setups name, and what the last
    # `keep:` generations that ran name.
    def prune(dry_run: false)
      i = installed
      named = (names_of(i[:load_paths]) + names_of(i[:running_paths]) +
               apps_of([i[:application], i[:running_application]])).uniq
      kept = {}
      i[:history].first(@config.keep).each do |h|
        (names_of(h[:load_paths]) + apps_of([h[:application]])).each do |nv|
          kept[nv] ||= h[:generation] unless named.include?(nv)
        end
      end
      units = i[:gems] + apps_of(i[:applications])
      lines = (units & kept.keys).sort_by { -kept[_1] }.map { "keep #{_1} (named by generation #{kept[_1]})" }
      gone = units - named - kept.keys
      if gone.empty?
        n = @config.keep
        return lines + ["nothing to prune: every installed version is named by the running or pending setup, " \
                        "or by the last #{n} generation#{n == 1 ? '' : 's'} that ran"]
      end

      lines + gone.map do |nv|
        next "would remove #{nv}" if dry_run

        reply = Candid.decode(@runner.call("install_remove", Candid.text_arg(nv))).first
        "remove #{nv}: #{reply}"
      end
    end

    # The lock's gems' entry points, for `verify-init`: [found names, gems
    # with none found]. Gems the target links in or stands in for are left out.
    def entry_points(lockfile)
      i = installed
      target = target_of(i)
      locked = lockfile.gems.reject { @config.exclude.key?(_1.name) }
      names = linked(target, i).first
      partly = Rules.partly_linked(target, names)
      skip = skips(target, locked, names).reject { |name, _| partly.key?(name) }
      found = []
      unresolved = []
      locked.reject { skip.key?(_1.name) }.each do |g|
        names = @gem_files.entry_points(g)
        names.empty? ? unresolved << g.name_version : found.concat(names)
      end
      [found.uniq, unresolved]
    end

    private

    def target_of(i) = Target.resolve(flags: @flags, config: @config, info: i, record: packed_record,
                                      running: running_record)

    # The Module record of the module about to be installed: the config's
    # packed_module, once pack has written it. nil before then, or for a
    # file that isn't a module.
    def packed_record
      return @packed_record if defined?(@packed_record)

      path = @config.packed_module
      @packed_record = path && File.file?(path) && File.binread(path, 4) == Record::WASM_MAGIC ? Record.from_wasm(path) : nil
    end

    # The canister's own Module record (`icp canister metadata ... rbicp:build`),
    # or nil when the runner can't read one: a module before 0.15.0, or no icp.
    def running_record
      return @running_record if defined?(@running_record)

      text = @runner.respond_to?(:metadata) ? @runner.metadata(Record::METADATA) : nil
      @running_record = text && !text.strip.empty? ? Record.parse(text, source: "the canister") : nil
    rescue Error
      @running_record = nil
    end

    def installed
      v = Candid.decode(@runner.call("installed", Candid.empty_args, query: true)).first
      rec = Candid.record(v, *REQUIRED)
      OPTIONAL.each do |name, default|
        h = Candid.idl_hash(name)
        rec[name] = v.key?(h) ? v[h] : default
      end
      rec[:history] = rec[:history].map do |h|
        ran = Candid.record(h, *RAN)
        RAN_OPTIONAL.each { |name, default| ran[name] = h.fetch(Candid.idl_hash(name), default) }
        ran
      end
      rec
    end

    def send_plan(plan, report, dry_run)
      if plan.empty?
        report << "nothing to send: the canister has every locked gem and the setup file already names them"
        return
      end

      plan.steps.each do |step|
        report << "#{dry_run ? 'would call' : 'call'} #{step.method}: #{step.note}"
        next if dry_run

        reply = Candid.decode(@runner.call(step.method, step.args)).first
        report << "  #{reply}"
      end
      report << (plan.generation ? "setup generation #{plan.generation} takes effect at the next upgrade" \
                                 : "the setup file is unchanged")
    end

    # Refuses, before the first call, a plan the canister can't pay for
    # (Cycles), with the upgrade after it when there is one (0.9.4): a
    # refused upgrade would leave the install sent and its Generation
    # pending on the old module. Without an upgrade, only a plan that sends
    # files: a lone install_commit costs a few million cycles. A dry run
    # reports what a real run would refuse.
    def cycles!(plan, report, dry_run, upgrade_after, target)
      upgrade = upgrade_after && (upgrade_after[:always] || plan.generation) ? Cycles::Upgrade.of(upgrade_after[:module], series: series_move(target)) : nil
      return if (plan.sent.empty? && upgrade.nil?) || @flags[:cycles_check] == false
      return report << "cycles: not checked (the runner can't read a balance)" unless @runner.respond_to?(:cycles_status)

      lines, short = Cycles.check(@runner.cycles_status, plan.steps, upgrade: upgrade)
      report.concat(lines)
      return if short.zero?

      what = upgrade ? "this install and the upgrade after it" : "this install"
      top_up = "top it up by at least #{Cycles.fmt(short)} cycles (icp canister top-up <canister> --amount #{short}), " \
               "or pass --no-cycles-check"
      if dry_run
        return report << "warning: #{upgrade ? 'deploy' : 'install'} would be refused: the canister is " \
                         "#{Cycles.fmt(short)} cycles short of #{what}: #{top_up}"
      end

      raise Refused, (report + ["refused: nothing was sent: the canister is #{Cycles.fmt(short)} cycles short " \
                                "of #{what}: #{top_up}"]).join("\n")
    end

    # [from, to] when the target's Ruby series is not the one the canister's
    # Module record says it runs; nil when either is unknown.
    def series_move(target)
      from = running_record&.series
      to = target.ruby
      from && to && from != to ? [from, to] : nil
    end

    # Deploys the project as an upgrade, then checks the boot.
    def upgrade!(report)
      report << "call icp deploy --mode upgrade"
      @breaking.deploy(report)
      i = installed
      results = @config.verify.empty? ? [] : verify_calls(@config.verify)
      report.concat(results)
      report.concat(boot_lines(i))
      report.concat(manifest_warnings(i))
      failed = results.grep(/\AFAIL /).size + boot_failures(i)
      raise VerifyFailed, report + ["upgraded, but #{failed} failed"] unless failed.zero?

      report << "upgraded: the boot loaded every gem#{@config.verify.empty? ? '' : " and #{results.size} verify names"}"
    end

    def verify_calls(names)
      Candid.decode(@runner.call("install_verify", Candid.texts_arg(names), query: true)).first
    end

    # The Excluded Gems: reported with their reasons and dropped from the
    # lock, before anything is refused. Returns [the rest, warnings for the
    # names the lock doesn't hold].
    def exclude(gems, report)
      excluded, rest = gems.partition { @config.exclude.key?(_1.name) }
      excluded.each { report << "exclude #{_1.name_version}: #{@config.exclude[_1.name]}" }
      unlocked = (@config.exclude.keys - gems.map(&:name)).map { "exclude: names #{_1}, which the lock doesn't hold" }
      [rest, unlocked]
    end

    # What the target does not need sent: the gems its linked extensions
    # (`names`, require names) belong to, and on minimal the stand-ins the
    # lock's ruby_wasm_ic_minimal carries.
    def skips(target, locked, names)
      skip = Rules.core(target).to_h { [_1, "part of Ruby #{Rules.ruby_label(target)}, so it is not sent"] }
      skip.merge!(Rules.linked_gems(names).to_h { [_1, "linked into the #{target.build} module, so it is not sent"] })
      minimal = target.build == "minimal" && locked.find { _1.name == MINIMAL }
      return skip unless minimal

      @gem_files.standins(minimal).to_h { [_1, "#{MINIMAL} stands in for #{_1} on a minimal canister"] }.merge(skip)
    end

    # The require names the target links, and the drift lines: the Module
    # record's when the target has one (the module about to be installed, or
    # the canister's when it runs the target), compared with this gem's table
    # where that has a row for the record's Release and Ruby; else the
    # canister's own list when it runs the target; else (a transition, or a
    # canister half or module that does not report one) this gem's table.
    def linked(target, i)
      return record_linked(target) if target.record

      table = Rules.linked(target)
      reported = i[:linked]
      return [table, []] if reported.nil? || !runs_target?(i, target)

      [reported, drift_lines("the canister", reported, table)]
    end

    def record_linked(target)
      names = target.record.linked
      exact = target.release && Rules.ruby_of(target.release) || (target.release && target.ruby &&
                                                                  Rules.series_of(target.release).include?(target.ruby))
      return [names, []] unless exact

      [names, drift_lines("the module's record", names, Rules.mirrored(target))]
    end

    def drift_lines(who, reported, table)
      extra = reported - table
      missing = table - reported
      [*(extra.any? ? ["drift: #{who} links #{extra.join(', ')}, which this Installer's table lacks"] : []),
       *(missing.any? ? ["drift: this Installer's table has #{missing.join(', ')}, which #{who} does not link"] : [])]
    end

    # Files of the gems about to be sent that require an extension the
    # target doesn't link, such as `ripper`, which Ruby 4.0's `full` has
    # not: they raise LoadError when loaded. Reported, not refused (the
    # require may sit on a path the app never takes), and under a prefix of
    # its own so --strict doesn't refuse it.
    UNLINKED = %w[ripper].freeze

    def unlinked_requires(target, prepared)
      missing = UNLINKED - Rules.linked(target)
      return [] if missing.empty?

      pattern = /^\s*require\s*\(?\s*["'](#{missing.map { Regexp.escape(_1) }.join('|')})["']/
      prepared.flat_map do |unit|
        unit.files.filter_map do |path, body|
          next unless path.end_with?(".rb") && (name = body.b[pattern, 1])

          "unlinked: #{unit.name_version}'s #{path} requires #{name}, which #{target.build} on Ruby " \
            "#{Rules.ruby_label(target)} doesn't link: it raises LoadError if that file is loaded"
        end
      end
    end

    # The canister runs the target's Build, and its Release when both say a
    # real one.
    def runs_target?(i, target)
      rel = Rules.release?(i[:release]) ? i[:release] : nil
      i[:build] == target.build && (target.release.nil? || rel.nil? || rel == target.release)
    end

    # [warnings, notes] for the skipped linked gems: a locked version other
    # than the one the Build links, a gem the Build has as part of Ruby, or
    # one this gem does not mirror. When the target's Release doesn't say its
    # Ruby, a version is checked against each Ruby the tables know.
    def linked_versions(target, skipped, linked_gems)
      warnings = []
      notes = []
      skipped.select { linked_gems.include?(_1.name) }.each do |g|
        have = Rules.linked_versions(target, g.name)
        if Rules.part_of_ruby?(target, g.name)
          notes << "#{g.name_version} is locked; #{target.build} carries #{g.name} as part of Ruby " \
                   "#{Rules.ruby_label(target)}, not as a gem"
        elsif have.empty?
          notes << "#{g.name_version} is locked; #{target.build} links #{g.name}, a version this Installer does not mirror"
        elsif have.size == 1 && have != [g.version]
          warnings << "#{g.name_version} is locked; #{target.build} links #{g.name} #{have.first}, which is what will load"
        elsif have.size > 1
          declare = Rules.series(target) ? "release:" : "release: and ruby:"
          by_release = "#{target.build} links #{g.name} #{have.join(' or ')}, by Release: declare #{declare} to know which"
          (have.include?(g.version) ? notes : warnings) << "#{g.name_version} is locked; #{by_release}"
        end
      end
      [warnings, notes]
    end

    # --strict (or strict: true) refuses what is otherwise a warning: a linked
    # version other than the lock's, and a target nothing declared or reported.
    def strict!(target, warnings, report)
      return unless @flags[:strict] || @config.strict

      msgs = warnings.dup
      msgs << "the target is assumed (#{target.build_source}): declare build: and release:" if target.assumed?
      return if msgs.empty?

      raise Refused, (report + ["refused (strict): nothing was sent:"] + msgs.map { "  #{_1}" }).join("\n")
    end

    # The lock's RUBY VERSION against the target's Ruby series: its gems were
    # resolved for the Ruby it names. A warning, as --strict refuses.
    def lock_ruby(lockfile, target)
      have = lockfile.respond_to?(:ruby_series) ? lockfile.ruby_series : nil
      series = Rules.series(target)
      return [] unless have && series && have != series

      ["the lock was made with Ruby #{lockfile.ruby_version} (its RUBY VERSION), and the target carries Ruby " \
       "#{Rules.ruby_label(target)}: lock again on Ruby #{series}, so its gems are resolved for the Ruby that loads them"]
    end

    # Each gem about to be sent against the Ruby the target carries, on this
    # machine, before anything is sent: the canister loads it by load path,
    # so nothing there checks its required_ruby_version. Refused when it
    # excludes every Ruby the target may carry; a warning (returned) when only
    # some, which declaring ruby: and release: settles.
    def required_ruby!(target, prepared, report)
      rubies = Rules.rubies(target)
      refused = []
      warnings = []
      prepared.each do |gem|
        req = gem.respond_to?(:required_ruby) ? gem.required_ruby : nil
        next if req.nil? || rubies.empty?

        excluded = rubies.reject { req.satisfied_by?(::Gem::Version.new(_1)) }
        next if excluded.empty?

        said = "#{gem.name_version} requires Ruby #{req}"
        if excluded.size == rubies.size
          refused << "#{said}, and the target carries Ruby #{rubies.join(' or ')}: lock a version that supports it"
        else
          warnings << "#{said}, which excludes Ruby #{excluded.join(' and ')}, one the target may carry: declare " \
                      "release: and ruby:"
        end
      end
      return warnings if refused.empty?

      raise Refused, (report + ["refused: nothing was sent:"] + refused.map { "  #{_1}" }).join("\n")
    end

    def refuse!(target, gems, report)
      msgs = Rules.refused(target, gems)
      return if msgs.empty?

      raise Refused, (report + ["refused: nothing was sent:"] + msgs.map { "  #{_1}" }).join("\n")
    end

    def canister_lines(i)
      return ["canister half: protocol 1, which reports no Build and no load failures: run " \
              "`ruby_wasm_ic_installer setup` to update it"] if i[:protocol] < 2

      ["canister: protocol #{i[:protocol]}, #{i[:build] ? "build #{i[:build]}" : 'build not reported'}" \
       "#{i[:release] ? ", release #{i[:release]}" : ''}#{running_record&.ruby ? ", ruby #{running_record.ruby}" : ''}",
       *(i[:protocol] < 3 ? ["canister half: protocol #{i[:protocol]}, which reports no linked extensions: re-run " \
                             "`ruby_wasm_ic_installer setup` to update it"] : []),
       *(i[:protocol] == 3 ? ["canister half: protocol 3, which reports no Boot outcome: re-run " \
                              "`ruby_wasm_ic_installer setup` to update it"] : []),
       *(i[:protocol] == 4 ? ["canister half: protocol 4, which records no generations that ran: re-run " \
                              "`ruby_wasm_ic_installer setup` to update it"] : []),
       *(i[:protocol] == 5 ? ["canister half: protocol 5, which carries no Boot Manifest: re-run " \
                              "`ruby_wasm_ic_installer setup` to update it"] : []),
       *(i[:protocol] == 6 ? ["canister half: protocol 6, which doesn't check files on arrival: re-run " \
                              "`ruby_wasm_ic_installer setup` to update it"] : [])]
    end

    # The declared target against what the canister runs: a move to another
    # Build or Release. Release 0.0.0 (a CI dry run's module) is no Release.
    def transition_lines(i, target)
      from = [i[:build], (i[:release] if Rules.release?(i[:release]))].compact.join(" ")
      return [] if from.empty? || runs_target?(i, target)

      ["transition: the canister runs #{from}; this is for #{target}"]
    end

    # What the pending and running setups would load that the target refuses.
    def refusal_lines(target, i)
      pairs = (i[:load_paths] + i[:running_paths]).map { _1.split("/").first }.uniq.map { _1.rpartition("-").then { |a, _, v| [a, v] } }
      Rules.refused(target, pairs).map { "refuses #{target}: #{_1}" }
    end

    def known_line = "known releases: #{Rules::OLDEST_KNOWN} to #{Rules::NEWEST_KNOWN} (ruby_wasm_ic_installer #{VERSION})"

    # The Boot outcome, and the load failures read by it: rescued when the
    # boot reported it booted, clues when it reported failing, and failures
    # in their own right when it reported nothing. `hint`: say how to report
    # it, when the canister half could.
    def boot_lines(i, hint: false)
      case i[:boot]
      when nil
        unreported =
          if @app_files then ["boot: not reported, and an Installed Application needs it: call #{BOOT_CALL} at the end of the boot"]
          elsif hint && i[:protocol] >= 4 then ["boot: not reported (call #{BOOT_CALL} at the end of the boot to report it)"]
          else []
          end
        unreported + i[:load_failures].map { "load failure: #{_1}" } + problem_lines(i)
      when "booted" then ["boot: booted", *i[:load_failures].map { "rescued during boot: #{_1}" }, *problem_lines(i)]
      else ["boot: #{i[:boot]}", *i[:load_failures].map { "before the failure: #{_1}" }, *problem_lines(i)]
      end
    end

    def problem_lines(i) = i[:manifest_problems].map { "manifest problem: #{_1}" }

    # What fails a verify or an upgrade: the boot's own error when it reported
    # one, nothing when it reported it booted, and else each load failure.
    def boot_failures(i)
      i[:manifest_problems].size +
        case i[:boot]
        when nil then i[:load_failures].size + (@app_files ? 1 : 0)
        when "booted" then 0
        else 1
        end
    end

    # What the Boot Manifest set up on the canister: its digest, the plain
    # values, the secrets (names, kinds and states, never values) and the
    # Data paths with their sizes.
    def manifest_lines(i)
      return [] if i[:protocol] < 6

      lines = ["boot manifest: #{i[:manifest] || 'none in the running module'}"]
      lines << "env: #{i[:env].join(', ')}" if i[:env].any?
      if i[:secrets].any?
        lines << "secrets: #{i[:secrets].map { |s| s.split(' ', 3).then { |n, k, st| "#{n} (#{k}, #{st})" } }.join(', ')}"
      end
      lines << "data: #{i[:data].map { |d| d.split(' ', 3).then { |n, rel, size| "#{n} #{rel} (#{size =~ /\A\d+\z/ ? "#{size} bytes" : size})" } }.join(', ')}" if i[:data].any?
      lines
    end

    # What the host should hear about the Boot Manifest: a running module that
    # carries another one than the config compiles to, names a canister
    # environment variable shadows, and Provided Secrets not sent yet.
    def manifest_warnings(i)
      if i[:protocol] < 6
        return declares_manifest? ? ["warning: the canister half is protocol #{i[:protocol]}, which carries no Boot Manifest: re-run `ruby_wasm_ic_installer setup`, pack, and upgrade"] : []
      end

      w = []
      if (i[:manifest] || declares_manifest?) && i[:manifest] != @manifest.digest
        w << "warning: the running module's Boot Manifest is #{i[:manifest] || 'none'}; #{Config::FILE} compiles to " \
             "#{@manifest.digest}: pack and upgrade"
      end
      i[:shadowed].each { w << "warning: #{_1} is shadowed: a canister environment variable wins over the Boot Manifest" }
      missing = i[:secrets].map(&:split).select { |n, k, st| k == "provided" && st == "missing" }.map(&:first)
      missing.each { w << "warning: #{_1} is a Provided Secret not yet sent: `ruby_wasm_ic_installer secrets set CANISTER #{_1}`" }
      w
    end

    def declares_manifest?
      f = @manifest.fields
      [f[:env], f[:secrets], f[:server], f[:data]].any?(&:any?) || f[:stand_ins] || f[:status_visibility] != "controllers"
    end

    # The generations that ran, newest first, from a canister half that
    # records them.
    def history_lines(i)
      return [] if i[:protocol] < 5
      return ["generations that ran: none"] if i[:history].empty?

      ran = i[:history].map do |h|
        on = [h[:build], (h[:release] if Rules.release?(h[:release]))].compact.join(" ")
        "#{h[:generation]} (#{on.empty? ? '' : "#{on}, "}#{h[:boot] || 'boot not reported'})"
      end
      ["generations that ran: #{ran.join(', ')}"]
    end

    # How what is sent is checked on arrival, for a protocol-7 canister half.
    def check_lines(i)
      return [] if i[:protocol] < 7
      return ["check: each file goes with its sha256, and the canister refuses one whose bytes don't match"] if i[:verifies]

      ["note: this module has no IC.sha256 (ruby_wasm_builder 0.17.0 or later), so files are sent with their " \
       "sha256 but not checked on arrival"]
    end

    # Installed versions this run doesn't send whose digest on the canister
    # differs from what this lock would send: sent by another Installer, or
    # changed since.
    def differs_lines(i, units)
      have = i[:digests].to_h { _1.split(" ", 2) }
      units.filter_map do |u|
        theirs = have[u.name_version]
        ours = theirs && Plan.digest(u.files)
        next unless ours && ours != theirs

        "note: #{u.name_version} on the canister (#{theirs[0, 12]}) differs from what this lock would send " \
          "(#{ours[0, 12]}): another Installer version prepared it, or it changed; it is kept as it is"
      end
    end

    # What a protocol-7 canister half says about checking on arrival.
    def sums_lines(i)
      return [] if i[:protocol] < 7
      unless i[:verifies]
        return ["checked on arrival: no, this module has no IC.sha256 (ruby_wasm_builder 0.17.0 or later)"]
      end

      units = i[:gems].size + i[:applications].size
      ["checked on arrival: yes (IC.sha256); #{i[:digests].size} of #{units} installed versions have digests"]
    end

    def names_of(paths) = paths.map { _1.split("/").first }.uniq
    def apps_of(digests) = digests.compact.map { "application/#{_1}" }

    def rollback_entry!(i, generation)
      history = i[:history]
      if generation.nil?
        entry = history.find { _1[:generation] != i[:running] }
        raise Error, "nothing to roll back to: no generation before the running one has run on this canister" unless entry
      else
        back = generation == i[:running]
        raise Refused, "generation #{generation} is the running one, and none other is pending: nothing to roll back" if back && !newer_pending?(i)

        entry = history.find { _1[:generation] == generation }
        raise Refused, "generation #{generation} hasn't run on this canister (or is older than the history keeps)" unless entry
        if back && i[:load_paths] == entry[:load_paths] && i[:application] == entry[:application]
          raise Refused, "the pending generation #{i[:pending]} already has the running generation #{generation}'s contents"
        end
        # Back to the running one, past a pending one that never ran (0.9.4):
        # it ran on this very module, whatever its Ruby.
        if back
          missing = missing_of(i, entry)
          raise Refused, "#{missing.join(', ')}, which generation #{generation} names, is no longer installed: install instead" if missing.any?

          return entry
        end
      end
      g = entry[:generation]
      raise Refused, "generation #{g}'s boot failed (#{entry[:boot].delete_prefix('failed ')}): roll back to one that booted" if entry[:boot]&.start_with?("failed")

      ran_on = [entry[:build], entry[:release]]
      runs = [i[:build], i[:release]]
      if ran_on.all? && runs.all? && ran_on != runs
        raise Refused, "generation #{g} ran on #{ran_on.join(' ')}; this canister runs #{runs.join(' ')}: install instead"
      end

      if Rules.two_series?(i[:release])
        raise Refused, "the canister runs Release #{i[:release]}, which publishes more than one Ruby, and its history " \
                       "doesn't say which Ruby generation #{g} ran on: install instead (0.10.0 records the Ruby, " \
                       "and allows a Rollback within one)"
      end

      missing = missing_of(i, entry)
      raise Refused, "#{missing.join(', ')}, which generation #{g} names, is no longer installed: install instead" if missing.any?

      entry
    end

    def missing_of(i, entry)
      missing = names_of(entry[:load_paths]) - i[:gems]
      missing << "application #{entry[:application]}" if entry[:application] && !i[:applications].include?(entry[:application])
      missing
    end

    def newer_pending?(i) = !i[:pending].nil? && i[:pending] != i[:running]

    # The generation that ran with the pending setup's contents, when the
    # pending one is new: what a Rollback wrote, or a lock sent again.
    def rollback_of(i)
      return nil if i[:pending].nil? || i[:pending] == i[:running]

      i[:history].find do |h|
        h[:generation] != i[:pending] && h[:load_paths] == i[:load_paths] && h[:application] == i[:application]
      end&.dig(:generation)
    end

    # An Installed Application needs a canister half that can hold one.
    def application_protocol!(i, report)
      return unless @app_files && i[:protocol] < 5

      raise Refused, (report + ["refused: nothing was sent: the canister half is protocol #{i[:protocol]}, which " \
                                "cannot install an Application: re-run `ruby_wasm_ic_installer setup`, pack, and " \
                                "upgrade, then install again"]).join("\n")
    end

    # Which Installed Application runs, and which the pending setup names.
    def application_lines(i)
      return [] unless @app_files || i[:applications].any?

      run = i[:running_application]
      pend = i[:pending] && i[:pending] != i[:running] ? i[:application] : nil
      return ["application: none"] unless run || pend

      parts = [("running #{run}" if run), ("pending #{pend} (takes effect at the next upgrade)" if pend)].compact
      ["application: #{parts.join('; ')}"]
    end

    def pending_note(i)
      return "" if i[:pending].nil? || i[:pending] == i[:running]

      from = rollback_of(i)
      from ? " (a rollback to #{from}; takes effect at the next upgrade)" : " (takes effect at the next upgrade)"
    end
  end
end
