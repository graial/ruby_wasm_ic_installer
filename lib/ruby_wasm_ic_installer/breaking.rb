# frozen_string_literal: true

module RubyWasmIcInstaller
  # An upgrade that breaks the Candid interface (0.7.4). `icp deploy --mode
  # upgrade` checks the new module's `candid:service` against the installed
  # one's and, run from a script, stops at the first difference unless given
  # `--yes`. The Installer never passes `--yes` on its own: `--allow-breaking`
  # asks for it, for that one upgrade, so a breaking upgrade is always a
  # choice made on the command line.
  #
  # Either way it says what breaks: the method icp-cli's check named, and,
  # when it can read both interfaces (the installed module's `candid:service`
  # and the packed module's .did), every method the installed one has and the
  # packed one lacks, since icp-cli names only the first.
  class Breaking
    def initialize(runner:, allow: false, did: nil)
      @runner = runner
      @allow = allow
      @did = did
    end

    # Runs runner.deploy(**opts); on a breaking change, refuses with what
    # breaks, or with --allow-breaking reports it and deploys with --yes.
    def deploy(report, **opts)
      @runner.deploy(**opts)
    rescue Runner::Breaking => e
      lines = describe(e)
      unless @allow
        raise Runner::CallError, [e.message, *lines,
                                  "nothing was upgraded: if the break is meant, run again with --allow-breaking " \
                                  "(icp deploy --yes, for this upgrade only)"].join("\n")
      end

      report.concat(lines)
      report << "--allow-breaking: call icp deploy again with --yes"
      @runner.deploy(**opts, yes: true)
    end

    # The methods of a .did's service, by name: the entries of its braces,
    # past any init arguments (`service : (Init) -> { ... }`).
    def self.methods_of(did)
      text = did.gsub(%r{//[^\n]*}, "")
      at = text =~ /^service\s*:/ or return []
      depth = 0
      entry = nil
      names = []
      text[at..].each_char do |c|
        if entry.nil?
          depth += 1 if c == "("
          depth -= 1 if c == ")"
          entry = +"" if c == "{" && depth.zero?
          next
        end
        depth += 1 if "({[".include?(c)
        depth -= 1 if ")}]".include?(c)
        break if depth.negative?

        if c == ";" && depth.zero?
          names << name_of(entry)
          entry = +""
        else
          entry << c
        end
      end
      names << name_of(entry.to_s)
      names.compact
    end

    def self.name_of(entry) = entry[/\A\s*"?([^\s":]+)"?\s*:/, 1]

    private

    def describe(error)
      lines = ["icp deploy's Candid check found a breaking change: #{error.details.empty? ? 'see its message above' : error.details.join('; ')}"]
      dropped = dropped_methods
      return lines unless dropped&.any?

      lines << "the installed interface has #{dropped.size} method#{dropped.size == 1 ? '' : 's'} the packed one " \
               "lacks: #{dropped.join(', ')}"
    end

    # Methods the installed `candid:service` has and the packed .did lacks;
    # nil when either can't be read.
    def dropped_methods
      return nil unless @did && File.file?(@did) && @runner.respond_to?(:metadata)

      installed = @runner.metadata("candid:service") or return nil
      self.class.methods_of(installed) - self.class.methods_of(File.read(@did))
    end
  end
end
