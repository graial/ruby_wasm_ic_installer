# ruby_wasm_ic_installer/canister.rb: the Installer's canister half, carried
# by an Application (packed under /app, so it is there before anything is
# installed) and required at the top of its app.rb. `ruby_wasm_ic_installer
# setup <app_dir>` writes that require and the Declarations it serves.
#
# Core Ruby and the builder's IC only (IC.caller, IC.refuse, IC::DATA_DIR,
# and, from builder 0.14.0, IC::BUILD, IC::RELEASE, IC::LINKED_EXTENSIONS;
# from 0.17.0, IC.sha256):
# it loads on a `minimal` canister, so it names no Encoding constant and
# requires nothing.
#
# The Boot Manifest (0.7.0) comes compiled, as Ruby literals, in the
# Application's boot_manifest.rb, which app.rb's block loads first as
# RubyWasmIcInstaller::BOOT_MANIFEST. At every boot, before the app's own
# lines, `boot!` makes Gem load on first use (0.7.1), then carries the
# manifest out: the setup file (gem paths, the Installed Application), then ENV (the plain values, then the Drawn and the Provided
# Secrets; a name already in ENV wins and is noted as shadowed), then the
# load path (`require "bundler/setup"` does nothing but leave a Bundler whose
# require and setup do nothing; the Stand-ins first).
# Nothing it does for the manifest raises: a failure is a Manifest problem,
# reported by `installed`, and the boot goes on.
#
# The layout it keeps (W29, Q7 to Q11):
#   /data/gems/<name>-<version>/...     one directory per gem version, complete
#   /data/gems/.partial/<name>-<version>/  a version still arriving
#   /data/setup.rb                      the setup file: its generation and the
#                                       load paths, required at boot
#   /data/application/<digest>/...      one Installed Application version, complete
#   /data/application/.partial/<digest>/  a version still arriving
#   /data/history                       the generations that ran, newest last:
#                                       one tab-separated line each
#   /data/secrets/drawn/<NAME>          a Drawn Secret, drawn at the first boot
#                                       that declares it, kept until removed
#   /data/secrets/provided/<NAME>       a Provided Secret, as install_secret_put
#                                       sent it
#   /data/sums/<unit>.sha256            each file's sha256 of a complete unit,
#                                       checked on arrival (protocol 7)
#   /data/sums/.partial/<unit>.sha256   the same, for a unit still arriving
# Secrets belong to no generation: an upgrade, a Rollback and install_remove
# leave them as they are (ADR 0003).
# An Installed Application version travels as the unit
# "application/<digest>", where a gem travels as "<name>-<version>".
# Checked on arrival (protocol 7, ADR 0004): install_put takes each file's
# sha256 beside its bytes, and on a module with IC.sha256 (builder 0.17.0 on)
# refuses the whole call if any file's bytes hash to something else. The
# sums are kept per unit, one "<hex>  <path in the unit>" line per file,
# sorted by path; a unit's digest, which `installed` reports, is the sha256
# of that text. A unit any of whose files arrived unchecked gets no sums.
# A version arrives into .partial by install_put and is renamed into place by
# install_commit, which also writes the setup file, last, once every gem it
# names is complete. A new setup file takes effect at the next boot. A version
# is removed only by install_remove, and never while the running boot or the
# pending one names it. Every method is for the canister's controllers only;
# `installed` too, unless the Boot Manifest's status_visibility is "public".
module RubyWasmIcInstaller
  module Canister
    # The version of this half's API, reported by `installed`. 1 had no
    # protocol field; 2 adds protocol, build, release, load_failures and
    # install_verify; 3 adds linked; 4 adds boot, the Boot outcome; 5 adds
    # history, the generations that ran, and the Installed Application; 6
    # adds the Boot Manifest (manifest, env, secrets, shadowed,
    # manifest_problems, data), install_secret_put and install_secret_remove,
    # and the manifest and secrets each generation that ran booted with, and
    # makes `installed` controllers-only unless declared public; 7 takes each
    # file's sha256 in install_put and checks it with IC.sha256, and adds
    # verifies and digests.
    PROTOCOL = 7
    MAX_FAILURES = 50
    HISTORY_MAX = 20

    # Prepended to Object so every `require` passes through. It records an
    # error that escapes an outermost `require` and comes from an installed
    # gem, then raises it unchanged.
    #
    # Object, not Kernel: RubyGems and Zeitwerk wrap `require` later by
    # aliasing it in Kernel, and an alias taken in a module with something
    # prepended captures the prepended method, whose `super` then finds no
    # `require` ("no superclass method", seen on Ruby 4.0). On Object, the
    # Kernel aliases wrap beneath this one. A spec pins it.
    module RequireRecorder
      private

      # `require "bundler/setup"` does nothing on the canister: every gem is
      # already on the load path, and there is nothing to resolve. It leaves
      # a Bundler whose require and setup do nothing, for config/application.rb.
      def require(name)
        if name == "bundler/setup" && RubyWasmIcInstaller::Canister.booted?
          RubyWasmIcInstaller::Canister.bundler_stand_in!
          return false
        end

        RubyWasmIcInstaller::Canister.record_require { super }
      end
    end

    # A gem version's directory: a gem name, a dash, a version.
    NAME_VERSION = /\A[A-Za-z0-9][A-Za-z0-9_.\-]*-[0-9][A-Za-z0-9_.\-]*\z/
    SETUP_HEAD = "# generated by ruby_wasm_ic_installer: do not edit, it is rewritten by install_commit\n"
    GENERATION_LINE = /\A# generation: (\d+)$/
    APPLICATION_LINE = /\A# application: ([0-9a-f]+)$/
    # An Installed Application version's name: its digest's first 12 hex.
    DIGEST = /\A[0-9a-f]{12}\z/
    APPLICATION = "application"
    # A sums line for a file that arrived unchecked: the unit gets no sums.
    UNCHECKED = "-"
    # A name the Boot Manifest sets in ENV.
    ENV_NAME = /\A[A-Za-z_][A-Za-z0-9_]*\z/
    MAX_SECRET = 64 * 1024
    EMPTY_MANIFEST = { digest: nil, env: {}, secrets: {}, stand_ins: nil, server: {}, data: {},
                       status_visibility: "controllers" }.freeze

    class << self
      # The running generation (the setup file this boot loaded), or nil.
      attr_reader :running_generation

      # The running generation's Installed Application digest, or nil.
      attr_reader :running_application

      def data_dir = @data_dir || IC::DATA_DIR
      attr_writer :data_dir

      def gems_dir = File.join(data_dir, "gems")
      def partial_dir = File.join(gems_dir, ".partial")
      def setup_file = File.join(data_dir, "setup.rb")
      def history_file = File.join(data_dir, "history")
      def applications_dir = File.join(data_dir, APPLICATION)
      def application_partial_dir = File.join(applications_dir, ".partial")
      def secrets_dir = File.join(data_dir, "secrets")
      def drawn_dir = File.join(secrets_dir, "drawn")
      def provided_dir = File.join(secrets_dir, "provided")
      def sums_dir = File.join(data_dir, "sums")
      def sums_partial_dir = File.join(sums_dir, ".partial")

      # Whether this module can check what arrives: IC.sha256, from builder 0.17.0.
      def verifies? = defined?(IC) && IC.respond_to?(:sha256) ? true : false

      # The compiled Boot Manifest the Application carries, or an empty one.
      def manifest
        m = defined?(RubyWasmIcInstaller::BOOT_MANIFEST) ? RubyWasmIcInstaller::BOOT_MANIFEST : {}
        EMPTY_MANIFEST.merge(m.is_a?(Hash) ? m : {})
      end

      # The Boot Manifest's Server settings (its server: map), passed to the
      # server unread; {} when it declares none.
      def server_settings = manifest[:server] || {}

      # A Data path: the file or folder the Boot Manifest's data: map gives
      # this name, under the data directory. A name it doesn't declare raises
      # KeyError. The file may not exist yet.
      def data_path(name)
        rel = manifest[:data].fetch(name.to_s) { raise KeyError, "the Boot Manifest declares no data: #{name}" }
        File.join(data_dir, rel)
      end

      # Whether boot! has run in this Ruby (so the canister's require rules apply).
      def booted? = !!@booted

      # What the canister half couldn't set up at this boot, as `installed`
      # reports it: empty when the Boot Manifest was carried out.
      def manifest_problems = (@problems || []).dup

      # Defines Bundler, unless there is one, with `require` and `setup` that
      # do nothing: the gems are on the load path, and an app requires them
      # by name. `target` is where (a test passes its own).
      def bundler_stand_in!(target = Object)
        return if target.const_defined?(:Bundler, false)

        stand_in = Module.new
        stand_in.define_singleton_method(:require) { |*_groups| [] }
        stand_in.define_singleton_method(:setup) { |*_groups| stand_in }
        target.const_set(:Bundler, stand_in)
      end

      # Gem, loaded from the Shipped library the first time something names
      # it (Rails does), so an app that never does pays nothing. `target` is
      # where (a test passes its own).
      def gem_on_first_use!(target = Object)
        return if target.const_defined?(:Gem, false) || target.autoload?(:Gem)

        path = $LOAD_PATH.resolve_feature_path("rubygems")&.last
        target.autoload(:Gem, path) if path
      rescue StandardError, ScriptError => e
        problem("rubygems: #{describe(e)}")
      end

      # The folder of the Installed Application this boot loaded, for app.rb
      # to load the app from; nil when the running generation names none.
      def application_dir = running_application && File.join(applications_dir, running_application)

      # At boot: load the setup file if there is one. It calls #setup below.
      def boot!
        @running_generation = nil
        @running_application = nil
        @running_paths = []
        @failures = []
        @depth = 0
        @boot = nil
        @problems = []
        @shadowed = []
        @secrets_present = []
        Object.prepend(RequireRecorder) unless Object.ancestors.include?(RequireRecorder)
        gem_on_first_use! # before the gems are on the path: the Shipped library's rubygems.rb
        load(setup_file) if File.file?(setup_file)
        @booted = true
        set_env!
        set_stand_ins!
        ran!
        self
      end

      # Called by the setup file: puts its load paths on $LOAD_PATH, after
      # /app (so a Carried library still shadows an installed one) and before
      # the Shipped library, in the lock's order.
      def setup(generation, load_paths, application = nil)
        @running_generation = generation
        @running_application = application
        @running_paths = load_paths.map { |p| File.join(gems_dir, p) }
        app = $LOAD_PATH.rindex { |p| p == "/app" || p.start_with?("/app/") }
        $LOAD_PATH.insert(app ? app + 1 : 0, *(@running_paths - $LOAD_PATH))
        nil
      end

      # Called by the Application once its boot has ended: with nil when it
      # booted, or with the error that failed it. Only the first call in a
      # boot counts.
      def boot_finished(error = nil)
        @boot ||= error ? "failed #{describe(error)}" : "booted"
        ran!
        nil
      end

      # Runs a `require`; if it raises out of the outermost call, notes which
      # installed gem it came from. A gem's own `rescue LoadError` around an
      # optional require is nested, so it is not recorded; nor is anything
      # once the Application has called boot_finished.
      def record_require
        outer = (@depth ||= 0).zero?
        @depth += 1
        yield
      rescue ScriptError, StandardError => e
        record_failure(e) if outer && !@verifying && !@boot
        raise
      ensure
        @depth -= 1
      end

      # install_verify: a query. Requires each name and says how it went.
      def verify(names)
        controller!
        @verifying = true
        names.map do |n|
          require n
          "ok #{n}"
        rescue ScriptError, StandardError => e
          "FAIL #{n}: #{describe(e)}"
        end
      ensure
        @verifying = false
      end

      # install_put: files into a unit's .partial folder, each path
      # "<name-version>/<path inside the gem>" or
      # "application/<digest>/<path inside the Installed Application>", each
      # with its sha256 (32 bytes) or nil. Every file is checked before any
      # is written; one that doesn't match refuses the call.
      def put(files)
        controller!
        check = verifies?
        sums = files.map do |f|
          unit, rest = split!(f[:path])
          want = f[:sha256]
          next [unit, rest, nil] unless want && check

          IC.refuse("#{f[:path]}: a sha256 is 32 bytes, not #{want.bytesize}") unless want.bytesize == 32
          got = IC.sha256(f[:body]).b
          unless got == want.b
            IC.refuse("#{f[:path]}: its bytes hash to sha256 #{hex(got)}, not the #{hex(want)} sent with it: " \
                      "nothing in this call was written")
          end
          [unit, rest, hex(got)]
        end
        sums.zip(files).each do |(unit, rest, sum), f|
          full = File.join(partial_of(unit), rest)
          mkdir_p(File.dirname(full))
          File.binwrite(full, f[:body])
          note_sum(unit, rest, sum)
        end
        checked = sums.count { _1[2] }
        "wrote #{files.size} files, #{files.sum { _1[:body].bytesize }} bytes" \
          "#{checked.zero? ? '' : "; #{checked == files.size ? 'every' : checked} sha256 checked"}"
      end

      # install_commit: rename each named .partial directory into place, then
      # write the setup file if one is given, whose every load path must be
      # inside a complete version.
      def commit(request)
        controller!
        done = request[:gems].map do |nv|
          unit!(nv)
          from = partial_of(nv)
          to = final_of(nv)
          IC.refuse("#{nv} has nothing in .partial to commit") unless File.directory?(from)
          IC.refuse("#{nv} is already installed") if File.exist?(to)
          File.rename(from, to)
          commit_sums(nv)
          nv
        end
        msg = "committed #{done.size} gems"
        setup = request[:setup]
        return msg unless setup

        write_setup!(setup[:generation], setup[:load_paths], setup[:application])
        "#{msg}; wrote setup generation #{setup[:generation]}"
      end

      # install_remove: delete one complete version that neither the running
      # boot nor the pending setup file names, or a leftover in .partial.
      def remove(nv)
        controller!
        unit!(nv)
        if File.directory?(partial_of(nv)) && !File.exist?(final_of(nv))
          rm_r(partial_of(nv))
          rm_f(sums_partial_of(nv))
          return "removed #{nv} from .partial"
        end
        dir = final_of(nv)
        IC.refuse("#{nv} is not installed") unless File.directory?(dir)
        IC.refuse("#{nv} is named by the running boot (generation #{running_generation})") if named?(running_names, nv)
        IC.refuse("#{nv} is named by the pending setup (generation #{pending_generation})") if named?(pending_names, nv)
        rm_r(dir)
        rm_f(sums_of(nv))
        "removed #{nv}"
      end

      # install_secret_put: Provided Secrets, each file's path its name and its
      # body its value, written for the next boot. Only a name the Boot
      # Manifest declares `provided`.
      def secret_put(files)
        controller!
        files.each do |f|
          name = f[:path]
          IC.refuse("not a secret name: #{name.inspect}") unless name.is_a?(String) && name =~ ENV_NAME
          unless manifest[:secrets][name] == "provided"
            IC.refuse("#{name} is not a Provided Secret in this module's Boot Manifest: declare it (#{name}: provided), pack and upgrade")
          end
          IC.refuse("#{name}: a secret is at most #{MAX_SECRET} bytes") if f[:body].bytesize > MAX_SECRET
        end
        mkdir_p(provided_dir)
        files.each { |f| File.binwrite(File.join(provided_dir, f[:path]), f[:body]) }
        "set #{files.map { _1[:path] }.join(', ')}; takes effect at the next boot"
      end

      # install_secret_remove: a Drawn or Provided Secret, by name. A Drawn
      # one is drawn again at the next boot that declares it.
      def secret_remove(name)
        controller!
        IC.refuse("not a secret name: #{name.inspect}") unless name.is_a?(String) && name =~ ENV_NAME
        files = [File.join(drawn_dir, name), File.join(provided_dir, name)].select { File.file?(_1) }
        IC.refuse("#{name} is not kept on this canister") if files.empty?
        files.each { File.delete(_1) }
        "removed #{name}; takes effect at the next boot"
      end

      # installed: a query, for controllers unless the Boot Manifest's
      # status_visibility is "public". What runs and what is waiting.
      def installed
        unless manifest[:status_visibility] == "public" || IC.caller.controller?
          IC.refuse("only a controller may call installed (the Boot Manifest's status_visibility is controllers)")
        end
        m = manifest
        {
          running: running_generation,
          pending: pending_generation,
          gems: list(gems_dir),
          partial: list(partial_dir) + list(application_partial_dir).map { "#{APPLICATION}/#{_1}" },
          load_paths: pending_paths,
          running_paths: (@running_paths || []).map { _1.delete_prefix("#{gems_dir}/") },
          protocol: PROTOCOL,
          build: builder_const(:BUILD),
          release: builder_const(:RELEASE),
          linked: builder_list(:LINKED_EXTENSIONS),
          load_failures: (@failures || []).dup,
          boot: @boot,
          history: history.reverse,
          applications: list(applications_dir),
          application: pending_application,
          running_application: running_application,
          manifest: m[:digest],
          env: m[:env].map { |k, v| "#{k}=#{v}" },
          secrets: secret_lines(m),
          shadowed: (@shadowed || []).dup,
          manifest_problems: (@problems || []).dup,
          data: m[:data].map { |name, rel| "#{name} #{rel} #{size_of(File.join(data_dir, rel))}" },
          verifies: verifies?,
          digests: digests
        }
      end

      def pending_generation
        return nil unless File.file?(setup_file)

        File.foreach(setup_file) { |l| return Regexp.last_match(1).to_i if l =~ GENERATION_LINE }
        nil
      end

      def pending_application
        return nil unless File.file?(setup_file)

        File.foreach(setup_file) { |l| return Regexp.last_match(1) if l =~ APPLICATION_LINE }
        nil
      end

      private

      def hex(bytes) = bytes.unpack1("H*")

      # Each complete unit with sums, and its digest: "<unit> <hex>".
      def digests
        return [] unless verifies?

        units = list(gems_dir) + list(applications_dir).map { "#{APPLICATION}/#{_1}" }
        units.filter_map do |unit|
          path = sums_of(unit)
          "#{unit} #{hex(IC.sha256(File.binread(path)).b)}" if File.file?(path)
        end
      end

      def sums_of(unit) = File.join(sums_dir, "#{unit}.sha256")
      def sums_partial_of(unit) = File.join(sums_partial_dir, "#{unit}.sha256")

      # One file's sum, appended to its unit's partial sums: "-" when it
      # arrived unchecked, or when its path can't sit on a line.
      def note_sum(unit, rest, sum)
        sum = UNCHECKED if sum.nil? || rest.match?(/[\r\n]/)
        path = sums_partial_of(unit)
        mkdir_p(File.dirname(path))
        File.open(path, "ab") { _1.write("#{sum}  #{rest}\n") }
      end

      # At commit: the unit's partial sums, one line per path (the last sent
      # wins), sorted, become its sums; none if any file arrived unchecked.
      def commit_sums(unit)
        from = sums_partial_of(unit)
        to = sums_of(unit)
        rm_f(to)
        return unless File.file?(from)

        by_path = {}
        File.binread(from).each_line(chomp: true) do |line|
          sum, rest = line.split("  ", 2)
          by_path[rest] = sum
        end
        File.delete(from)
        return if by_path.value?(UNCHECKED)

        mkdir_p(File.dirname(to))
        File.binwrite(to, by_path.sort.map { |rest, sum| "#{sum}  #{rest}\n" }.join)
      end

      def rm_f(path) = File.file?(path) && File.delete(path)

      # What the builder says about this module, once it says it (IC::BUILD,
      # IC::RELEASE, IC::LINKED_EXTENSIONS); nil until then. Reported as
      # given: the Installer interprets them.
      def builder_const(name)
        return nil unless defined?(IC) && IC.const_defined?(name)

        IC.const_get(name).to_s
      end

      def builder_list(name)
        return nil unless defined?(IC) && IC.const_defined?(name)

        IC.const_get(name).map(&:to_s)
      end

      def describe(error) = "#{error.class}: #{error.message.lines.first.to_s.strip.tr("\t", " ")}"

      # ENV from the Boot Manifest: the plain values, then each Drawn Secret
      # (drawn the first time), then each Provided Secret that was sent. A
      # name already in ENV (a canister environment variable) wins.
      def set_env!
        m = manifest
        m[:env].each { |name, value| set!(name, value.to_s) }
        m[:secrets].each do |name, kind|
          if kind == "provided"
            path = File.join(provided_dir, name)
            next unless File.file?(path) # not sent yet: a warning on the host, not a problem

            set!(name, File.binread(path))
          else
            set!(name, nil) { drawn(name, kind) }
          end
          @secrets_present << name if ENV.key?(name)
        end
      rescue StandardError, ScriptError => e
        problem("env: #{describe(e)}")
      end

      # Sets one name, unless ENV has it; the block gives the value lazily.
      def set!(name, value)
        if ENV.key?(name)
          @shadowed << name
          return
        end
        value = yield if block_given?
        ENV[name] = value if value
      rescue StandardError, ScriptError => e
        problem("#{name}: #{describe(e)}")
      end

      # A Drawn Secret: read back, or drawn and kept.
      def drawn(name, kind)
        path = File.join(drawn_dir, name)
        return File.binread(path) if File.file?(path)

        bytes = { "hex64" => 64 }[kind]
        unless bytes
          problem("#{name}: no such Drawn Secret format #{kind.inspect} (known: hex64)")
          return nil
        end
        value = Random.urandom(bytes).unpack1("H*")
        mkdir_p(drawn_dir)
        File.binwrite(path, value)
        value
      end

      # The Stand-ins folder of the running Installed Application, first on
      # the load path.
      def set_stand_ins!
        rel = manifest[:stand_ins]
        return unless rel && application_dir

        dir = File.join(application_dir, rel)
        if File.directory?(dir)
          $LOAD_PATH.unshift(dir) unless $LOAD_PATH.first == dir
        else
          problem("stand_ins: no folder #{rel} in the Installed Application #{running_application}")
        end
      rescue StandardError => e
        problem("stand_ins: #{describe(e)}")
      end

      def problem(text)
        @problems ||= []
        @problems << text if @problems.size < MAX_FAILURES
      end

      # Each declared secret with its kind and state, and kept ones no longer
      # declared. Never a value.
      def secret_lines(m)
        declared = m[:secrets].map do |name, kind|
          state =
            if (@shadowed || []).include?(name) then "shadowed"
            elsif kind == "provided" then File.file?(File.join(provided_dir, name)) ? "sent" : "missing"
            else File.file?(File.join(drawn_dir, name)) ? "drawn" : "missing"
            end
          "#{name} #{kind == 'provided' ? 'provided' : 'drawn'} #{state}"
        end
        kept = (list_files(drawn_dir) + list_files(provided_dir)).uniq - m[:secrets].keys
        declared + kept.sort.map { "#{_1} kept no-longer-declared" }
      end

      def list_files(dir)
        return [] unless File.directory?(dir)

        Dir.children(dir).reject { _1.start_with?(".") }.select { File.file?(File.join(dir, _1)) }
      end

      # Bytes in a file, or in every file under a folder; "absent" if neither.
      def size_of(path)
        return File.size(path).to_s if File.file?(path)
        return "absent" unless File.directory?(path)

        total = 0
        stack = [path]
        until stack.empty?
          d = stack.pop
          Dir.children(d).each do |c|
            full = File.join(d, c)
            if File.directory?(full) && !File.symlink?(full) then stack << full
            elsif File.file?(full) then total += File.size(full)
            end
          end
        end
        total.to_s
      end

      # Notes the running generation in the history, with the Build and
      # Release it booted under and its Boot outcome so far, replacing an
      # earlier boot of the same generation. A history it cannot write is
      # left as it is: it never fails the boot.
      def ran!
        return unless running_generation

        entry = { generation: running_generation, build: builder_const(:BUILD), release: builder_const(:RELEASE),
                  boot: @boot, load_paths: (@running_paths || []).map { _1.delete_prefix("#{gems_dir}/") },
                  application: running_application, manifest: manifest[:digest], secrets: (@secrets_present || []).dup }
        lines = (history.reject { _1[:generation] == running_generation } << entry).map { history_line(_1) }
        File.write(history_file, lines.last(HISTORY_MAX).join)
      rescue SystemCallError
        nil
      end

      def history_line(h)
        "#{[h[:generation], h[:build], h[:release], h[:boot], h[:load_paths].join(' '), h[:application], h[:manifest],
            (h[:secrets] || []).join(' ')].join("\t")}\n"
      end

      # The generations that ran, oldest first.
      def history
        return [] unless File.file?(history_file)

        File.foreach(history_file).map do |line|
          gen, build, release, boot, paths, app, digest, secrets = line.chomp.split("\t", -1)
          blank = ->(v) { v.nil? || v.empty? ? nil : v }
          { generation: gen.to_i, build: blank.(build), release: blank.(release), boot: blank.(boot),
            load_paths: paths.to_s.split(" "), application: blank.(app), manifest: blank.(digest),
            secrets: secrets.to_s.split(" ") }
        end
      end

      def record_failure(error)
        return if (@failures ||= []).size >= MAX_FAILURES

        name = gem_of(error)
        @failures << "#{name}: #{describe(error)}" if name
      end

      # The installed gem an error came from: the first backtrace frame inside
      # the gems directory, or, for a SyntaxError (whose backtrace is the
      # requiring line), the path its message names.
      def gem_of(error)
        (error.backtrace_locations || []).each do |loc|
          path = loc.absolute_path || loc.path
          return path.delete_prefix("#{gems_dir}/").split("/").first if path&.start_with?("#{gems_dir}/")
        end
        error.message[%r{#{Regexp.escape(gems_dir)}/([^/]+)/}, 1]
      end

      def controller!
        IC.caller.controller? || IC.refuse("only a controller may install code")
      end

      def name_version!(nv)
        IC.refuse("not a gem version directory: #{nv.inspect}") unless nv.is_a?(String) && nv =~ NAME_VERSION
        nv
      end

      # A unit: a gem's "<name-version>", or "application/<digest>".
      def unit!(unit)
        return name_version!(unit) unless unit.is_a?(String) && unit.start_with?("#{APPLICATION}/")

        digest!(unit.delete_prefix("#{APPLICATION}/"))
        unit
      end

      def digest!(digest)
        IC.refuse("not an Installed Application digest: #{digest.inspect}") unless digest.is_a?(String) && digest =~ DIGEST
        digest
      end

      def application?(unit) = unit.start_with?("#{APPLICATION}/")

      def partial_of(unit)
        application?(unit) ? File.join(application_partial_dir, unit.delete_prefix("#{APPLICATION}/")) : File.join(partial_dir, unit)
      end

      def final_of(unit)
        application?(unit) ? File.join(applications_dir, unit.delete_prefix("#{APPLICATION}/")) : File.join(gems_dir, unit)
      end

      # "<unit>/<rest>", with no absolute path, no "..", no "." and no empty
      # segment.
      def split!(path)
        IC.refuse("path must be relative: #{path}") if path.start_with?("/")
        parts = path.split("/", -1)
        IC.refuse("path must not hold . or .. or an empty segment: #{path}") if parts.any? { ["", ".", ".."].include?(_1) }
        head = parts.first == APPLICATION ? 2 : 1
        IC.refuse("path must be <name-version>/<file> or application/<digest>/<file>: #{path}") if parts.size <= head
        [unit!(parts.first(head).join("/")), parts.drop(head).join("/")]
      end

      def write_setup!(generation, load_paths, application = nil)
        unless generation.is_a?(Integer) && generation > (pending_generation || 0) && generation > (running_generation || 0)
          IC.refuse("setup generation #{generation} must be above the pending (#{pending_generation.inspect}) " \
                    "and running (#{running_generation.inspect}) ones")
        end
        load_paths.each do |p|
          nv, = split!(p)
          IC.refuse("load path #{p} is not inside an installed gem") unless File.directory?(File.join(gems_dir, p)) &&
                                                                             File.directory?(File.join(gems_dir, nv))
        end
        if application
          digest!(application)
          IC.refuse("application #{application} is not installed") unless File.directory?(File.join(applications_dir, application))
        end
        body = SETUP_HEAD + "# generation: #{generation}\n" + (application ? "# application: #{application}\n" : "") +
               "RubyWasmIcInstaller::Canister.setup(#{generation}, #{load_paths.map(&:to_s).inspect}" \
               "#{application ? ", #{application.inspect}" : ''})\n"
        File.write(setup_file, body)
      end

      def pending_paths
        return [] unless File.file?(setup_file)

        line = File.foreach(setup_file).find { _1.start_with?("RubyWasmIcInstaller::Canister.setup(") }
        return [] unless line

        line[/\[(.*)\]/, 1].to_s.scan(/"((?:[^"\\]|\\.)*)"/).map(&:first)
      end

      def running_names
        (@running_paths || []).map { |p| p.delete_prefix("#{gems_dir}/").split("/").first } +
          [running_application].compact.map { "#{APPLICATION}/#{_1}" }
      end

      def pending_names = pending_paths.map { _1.split("/").first } + [pending_application].compact.map { "#{APPLICATION}/#{_1}" }
      def named?(names, nv) = names.include?(nv)

      def list(dir)
        return [] unless File.directory?(dir)

        Dir.children(dir).reject { _1.start_with?(".") }.select { File.directory?(File.join(dir, _1)) }.sort
      end

      def mkdir_p(dir)
        return if File.directory?(dir)

        mkdir_p(File.dirname(dir))
        Dir.mkdir(dir)
      end

      def rm_r(path)
        if File.directory?(path) && !File.symlink?(path)
          Dir.children(path).each { rm_r(File.join(path, _1)) }
          Dir.rmdir(path)
        else
          File.delete(path)
        end
      end
    end
  end
end

# The Declarations `setup` writes into ic-interface.rb are served by these.
def install_put(files) = RubyWasmIcInstaller::Canister.put(files)
def install_commit(request) = RubyWasmIcInstaller::Canister.commit(request)
def install_remove(name_version) = RubyWasmIcInstaller::Canister.remove(name_version)
def install_verify(names) = RubyWasmIcInstaller::Canister.verify(names)
def installed = RubyWasmIcInstaller::Canister.installed
def install_secret_put(files) = RubyWasmIcInstaller::Canister.secret_put(files)
def install_secret_remove(name) = RubyWasmIcInstaller::Canister.secret_remove(name)

RubyWasmIcInstaller::Canister.boot! if defined?(IC::DATA_DIR)
