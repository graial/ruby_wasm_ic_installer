# frozen_string_literal: true

require "digest"
require "fileutils"
require "net/http"
require "openssl"
require "timeout"
require "open3"
require "pathname"
require "rbconfig"
require "uri"

module RubyWasmIcInstaller
  # `ruby_wasm_ic_installer pack APP_DIR --out WASM` (decisions 4 and 14):
  # compiles the Boot Manifest into the Application, fetches the Base Module
  # for the config's Build and Release and that Release's packer, checks both,
  # and packs. The config is the only pin of Build and Release.
  #
  # What it trusts, in order: the `<file>.sha256` the Release publishes
  # beside each file (sha256sum's format, as ruby_wasm_builder does from
  # 0.15.0 at least, and 0.16.0 beside its SHA256SUMS); else base_sha256: and packer_sha256: in the config;
  # with neither it refuses. When both are there and disagree, it refuses and
  # names both. Downloads are cached per Release under the cache folder and
  # checked on every use.
  #
  # The packer's own rules apply: it writes OUT.did and canister.yaml beside
  # OUT.wasm, so each Application packs into a folder of its own, and the
  # salt file must lie inside that folder (--rand-salt-file): it is
  # <that folder>/rand_salt. `pack` creates it when it is missing (64 hex
  # characters, mode 0600), since every icp command fails while it is, and
  # replaces one icp-cli can't read; `deploy` writes a fresh one.
  #
  # Pins: a sums file from the Release guards against a corrupt download, not
  # a replaced Release. So once a file is checked, `pack` writes its sha256
  # into the config as base_sha256:/packer_sha256: when the key is absent,
  # marked "# <build> <release>, pinned by pack", and a later Release file that
  # disagrees is refused. A pin it marked for another Build or Release is
  # replaced; a pin written by hand is never touched.
  class Pack
    RELEASES_URL = "https://gitlab.com/api/v4/projects/86092698/packages/generic/ruby-wasm-builder/%<release>s/"

    class Refused < Error; end

    # `fetch` is called as fetch.(url) and returns the body, or nil when the
    # server has no such file; the default follows redirects over HTTPS.
    # `spawn` runs the packer: spawn.(*argv) returns [output, status].
    def initialize(config:, cache:, io: $stdout, fetch: nil, spawn: nil, releases_url: RELEASES_URL)
      @config = config
      @cache = cache
      @io = io
      @fetch = fetch || method(:http_get)
      @spawn = spawn || Open3.method(:capture2e)
      @releases_url = releases_url
    end

    def base_name = "ruby-#{series}-wasm32-unknown-icp-#{build}-#{release}.wasm"
    def packer_name = "packer-#{release}.tar.gz"

    # Fetches and checks the Base Module and the packer; [base path, packer dir].
    def fetch
      dir = File.join(@cache, "builder", release)
      FileUtils.mkdir_p(dir)
      default_note
      base = checked(dir, base_name, pin("base_sha256", base_label), "base_sha256")
      record!(base)
      tarball = checked(dir, packer_name, pin("packer_sha256", release), "packer_sha256")
      pin!("base_sha256", base_label, base)
      pin!("packer_sha256", release, tarball)
      [base, unpacked(tarball)]
    end

    # The whole pack: the Boot Manifest compiled, the salt file there, the
    # Release's files fetched and checked, every Declared Method found to
    # have a top-level method, the packer run.
    def run(app_dir, out:)
      app_dir = application!(app_dir)
      manifest = BootManifest.new(@config)
      @io.puts(manifest.write(app_dir) ? "wrote #{BootManifest::FILE} (boot manifest #{manifest.digest})" \
                                       : "#{BootManifest::FILE} is current (boot manifest #{manifest.digest})")
      out = File.expand_path(out)
      salt = salt!(@config.salt_file(out))
      base, packer = fetch
      declared_methods!(app_dir, packer)
      rel_salt = Pathname(salt).relative_path_from(Pathname(File.dirname(out))).to_s
      packer!(packer, "--rand-salt-file", rel_salt,
              *(@config.log_memory_limit ? ["--log-memory-limit", @config.log_memory_limit.to_s] : []),
              base, app_dir, out)
      @io.puts("packed #{out} on #{build} #{release}")
      out
    end

    # The Committed interface: ic-interface.did, written beside
    # ic-interface.rb from the packer's --did, which needs no Base Module.
    def did(app_dir)
      app_dir = application!(app_dir)
      _, packer = fetch
      text = packer!(packer, "--did", app_dir, quiet: true)
      path = File.join(app_dir, "ic-interface.did")
      File.write(path, text)
      @io.puts("wrote #{path}")
      path
    end

    private

    # Every Declared Method has a top-level method, or nothing is packed
    # (DeclaredMethods, ADR 0005). The declared names are the packer's own
    # --did; with no ic-interface.rb there is nothing to check.
    def declared_methods!(app_dir, packer)
      return unless File.file?(File.join(app_dir, "ic-interface.rb"))

      did = packer!(packer, "--did", app_dir, quiet: true)
      DeclaredMethods.new(app_dir, did, defined_at_boot: @config.defined_at_boot).check!(@io)
    end

    def build
      @config.build or raise Refused, "pack needs build: in #{Config::FILE}: it is the only pin of the Build"
    end

    def release
      @config.release or raise Refused, "pack needs release: in #{Config::FILE}: it is the only pin of the Release"
    end

    # The Ruby series in the Base Module's name: ruby: in the config, else
    # 3.3, the only one before 0.18.0. Refused when the Release is known not
    # to publish it.
    def series
      s = @config.ruby || Rules::DEFAULT_SERIES
      published = Rules.series_of(release)
      return s if published.empty? || published.include?(s)

      raise Refused, "#{Config::FILE}: ruby #{s}, but Release #{release} publishes Ruby #{published.join(' and ')} only" \
                     "#{s == Rules::DEFAULT_SERIES ? '' : " (Ruby #{s} Base Modules start at 0.18.0)"}"
    end

    # The mark of pack's base_sha256 pin, which names the Ruby series. A mark
    # without one (written before 0.9.1) reads as Ruby 3.3 (pin), so no pin
    # is replaced.
    def base_label = "#{build} #{release} ruby #{series}"

    # A note when the Default series was taken on a Release that publishes
    # more than one (ADR 0006): the default moves in a later minor release.
    def default_note
      return if @config.ruby || Rules.series_of(release).size < 2

      @io.puts("note: ruby #{Rules::DEFAULT_SERIES}, the default: Release #{release} publishes Ruby " \
               "#{Rules.series_of(release).join(' and ')}; set ruby: in #{Config::FILE} to choose (the default " \
               "moves to 4.0 in a later minor release)")
    end

    # The checked Base Module's own record must say what was asked for: a
    # Release whose file names stop saying the Ruby is caught here. A module
    # without one (before 0.15.0) is packed as before, and the packer judges
    # a file that isn't a module.
    def record!(base)
      return unless File.binread(base, 4) == Record::WASM_MAGIC

      record = Record.from_wasm(base) or return
      said = [record.build, record.release, record.series]
      asked = [build, release, series]
      unless said == asked
        raise Refused, "#{base_name}: its rbicp:build record says #{said.join(' ')}, not #{asked.join(' ')}: " \
                       "nothing was packed"
      end
      @io.puts("module record: #{record}")
    end

    def url(name) = format(@releases_url, release: release) + name

    def application!(app_dir)
      app_dir = File.expand_path(app_dir)
      raise Error, "#{app_dir} has no app.rb: it is not an Application" unless File.file?(File.join(app_dir, "app.rb"))

      app_dir
    end

    # The salt file, created when missing; never overwritten here.
    def salt!(path)
      if File.file?(path)
        return path if Salt.valid?(path)

        Salt.write(path)
        @io.puts("replaced the salt in #{path}: it wasn't 64 hex characters, which icp-cli needs")
      else
        Salt.write(path)
        @io.puts("wrote a salt to #{path} (keep it out of version control)")
      end
      path
    end

    # Runs the packer; its output.
    def packer!(packer, *args, quiet: false)
      argv = [RbConfig.ruby, File.join(packer, "pack.rb"), *args]
      output, status = @spawn.call(*argv)
      @io.puts(output) unless quiet || output.to_s.empty?
      raise Error, "the packer failed (exit #{status.exitstatus}): #{argv.join(' ')}\n#{output}" unless status.success?

      output
    end

    # The sha256 the Release publishes beside the file, if it does.
    def published(name)
      sha_of(get(url("#{name}.sha256")))
    end

    def sha_of(body) = body && body[/\A\s*(\h{64})\b/, 1]&.downcase

    # One fetch; a network failure is one line naming the URL.
    def get(url)
      @fetch.call(url)
    rescue SocketError, SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError => e
      raise Refused, "could not reach #{url} (#{e.class}: #{e.message.lines.first.to_s.strip}): pin base_sha256: and " \
                     "packer_sha256: in #{Config::FILE} to pack from the cache, or try again"
    end

    # The cached file, used without asking the Release when its sha256 is its
    # pin, or the Release's .sha256 saved beside it when it was first checked.
    # A cached file with neither (a cache filled by hand, or by 0.7.0, which
    # saved no .sha256) is kept and checked against the Release's .sha256,
    # which is then saved; it is removed only when the two disagree, so an
    # unreachable Release leaves it in the cache. Otherwise fetched (only what
    # is missing) and checked, and the Release's .sha256 saved.
    def checked(dir, name, pinned, key)
      path = File.join(dir, name)
      saved = File.file?("#{path}.sha256") ? sha_of(File.read("#{path}.sha256")) : nil
      disagree!(name, saved, pinned, key) if saved && pinned
      asked = false
      if File.file?(path)
        got = Digest::SHA256.file(path).hexdigest
        return path if got == pinned || got == saved

        if pinned.nil? && saved.nil?
          from_release = published(name)
          asked = true
          return save_sum(path, name, from_release) if got == expected(name, from_release, nil, key)
        end
        File.delete(path) # disagrees with what it is checked against: fetched again
      end

      from_release = published(name) unless asked
      path = fetched(dir, name, expected(name, from_release, pinned, key))
      from_release ? save_sum(path, name, from_release) : path
    end

    # Saves the Release's .sha256 beside the cached file; the file.
    def save_sum(path, name, sha)
      File.write("#{path}.sha256", "#{sha}  #{name}\n")
      path
    end

    PINNED_BY = /#\s*(.+?), pinned by pack\s*\z/

    def config_line(key)
      path = @config.path
      path && File.file?(path) ? File.readlines(path).find { _1.start_with?("#{key}:") } : nil
    end

    # The config's pin, unless pack wrote it for another Build, Release or
    # Ruby series. A mark that names no series is Ruby 3.3's.
    def pin(key, label)
      marked = config_line(key)&.match(PINNED_BY)
      marked && !same_mark?(marked[1], label) ? nil : @config.public_send(key)
    end

    def same_mark?(mark, label)
      mark == label || (!mark.include?(" ruby ") && "#{mark} ruby #{Rules::DEFAULT_SERIES}" == label)
    end

    # Writes the checked file's sha256 as the pin when there is none (or a
    # stale one of pack's).
    def pin!(key, label, file)
      return if pin(key, label) || !@config.path || !File.file?(@config.path)

      line = "#{key}: '#{Digest::SHA256.file(file).hexdigest}' # #{label}, pinned by pack\n"
      lines = File.readlines(@config.path)
      at = lines.index { _1.start_with?("#{key}:") }
      if at
        lines[at] = line
      else
        lines[-1] = "#{lines[-1]}\n" unless lines.empty? || lines[-1].end_with?("\n")
        lines << line
      end
      File.write(@config.path, lines.join)
      @io.puts("pinned #{key} for #{label} in #{File.basename(@config.path)} (commit it)")
    end

    def disagree!(name, from_release, pinned, key)
      return if from_release == pinned

      raise Refused, "#{name}: the Release's #{name}.sha256 says #{from_release}, #{Config::FILE}'s #{key} says " \
                     "#{pinned}: nothing was packed (if you changed build: or release:, remove #{key}:)"
    end

    def expected(name, from_release, pinned, key)
      disagree!(name, from_release, pinned, key) if from_release && pinned
      return from_release || pinned if from_release || pinned

      raise Refused, "#{name}: Release #{release} publishes no #{name}.sha256, and #{Config::FILE} has no " \
                     "#{key}: pin its sha256 there; nothing was packed"
    end

    # The cached file, fetched if absent, checked every time.
    def fetched(dir, name, sha)
      path = File.join(dir, name)
      unless File.file?(path)
        body = get(url(name)) or raise Refused, "#{url(name)}: not found"
        File.binwrite("#{path}.part", body)
        File.rename("#{path}.part", path)
      end
      got = Digest::SHA256.file(path).hexdigest
      return path if got == sha

      File.delete(path)
      raise Refused, "#{name}: sha256 is #{got}, expected #{sha}: removed it from the cache; nothing was packed"
    end

    def unpacked(tarball)
      dir = tarball.delete_suffix(".tar.gz")
      return dir if File.file?(File.join(dir, "pack.rb"))

      FileUtils.rm_rf(dir)
      FileUtils.mkdir_p(dir)
      out, status = @spawn.call("tar", "-xzf", tarball, "-C", dir, "--strip-components=1")
      raise Error, "could not unpack #{tarball}: #{out}" unless status.success?
      raise Error, "#{tarball} holds no pack.rb" unless File.file?(File.join(dir, "pack.rb"))

      dir
    end

    def http_get(url, redirects: 5)
      uri = URI(url)
      res = Net::HTTP.get_response(uri)
      case res
      when Net::HTTPSuccess then res.body
      when Net::HTTPNotFound then nil
      when Net::HTTPRedirection
        raise Error, "#{url}: too many redirects" if redirects.zero?

        http_get(URI.join(url, res["location"]).to_s, redirects: redirects - 1)
      else raise Error, "#{url}: #{res.code} #{res.message}"
      end
    end
  end
end
