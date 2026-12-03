# frozen_string_literal: true

require "digest"
require "open3"

module RubyWasmIcInstaller
  # The Installed Application as it is sent: one folder of the icp project,
  # outside the Application's, holding what git would track and export in it
  # (ADR 0002, amended for 0.7.0: a file whose .gitattributes give it
  # `export-ignore` stays unsent), less what the config's `ignore:` patterns
  # name (0.7.2: export-ignore also strips source archives, `ignore:` doesn't),
  # named by a digest of its paths and contents.
  class AppFiles
    # Travels as the unit "application/<digest>", where a gem's is its
    # name-version, so Plan sends it as it sends a gem.
    Prepared = Struct.new(:digest, :files, :unexported, :ignored, keyword_init: true) do
      def name_version = "application/#{digest}"
      def bytes = files.sum { _2.bytesize }
    end

    class Refused < Error; end

    # Never sent, whatever git tracks: canister state is readable by the
    # subnet's node providers.
    SECRETS = [%r{\Aconfig/master\.key\z}, %r{\Aconfig/credentials/[^/]+\.key\z}].freeze

    # `ignore` is git pathspec globs, relative to the folder.
    def initialize(folder, ignore: [])
      @folder = File.expand_path(folder)
      @ignore = ignore
    end

    def prepare
      check_folder!
      kept, ignored = listed.partition { |rel| !ignored_listed.include?(rel) }
      sent, unexported = kept.partition { |rel| !export_ignored.include?(rel) }
      secrets!(sent)
      files = sent.to_h { |rel| [rel, read(rel)] }
      raise Refused, "nothing in #{@folder} that git would track and export" if files.empty?

      Prepared.new(digest: digest(files), files: files, unexported: unexported, ignored: ignored)
    end

    private

    def check_folder!
      raise Refused, "no folder at #{@folder}" unless File.directory?(@folder)

      if File.file?(File.join(@folder, "app.rb"))
        raise Refused, "#{@folder} holds app.rb: it is an Application, and the Installed Application must be a " \
                       "folder of its own beside it"
      end
      top = git_top
      dir = File.dirname(@folder)
      while dir.start_with?(top) && dir != File.dirname(dir)
        if File.file?(File.join(dir, "app.rb"))
          raise Refused, "#{@folder} is inside the Application #{dir}, which the packer packs whole: move it beside " \
                         "the Application"
        end
        dir = File.dirname(dir)
      end
    end

    def git_top
      out, status = Open3.capture2e("git", "-C", @folder, "rev-parse", "--show-toplevel")
      unless status.success?
        raise Refused, "#{@folder} is not in a git work tree: the Installer sends what git would track, so put the " \
                       "Installed Application under git"
      end
      File.realpath(out.strip)
    end

    # Tracked files, and untracked ones .gitignore doesn't exclude, that are
    # still there; sorted.
    def listed
      return @listed if @listed

      out, status = Open3.capture2e("git", "-C", @folder, "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", ".")
      raise Refused, "git ls-files failed in #{@folder}:\n#{out}" unless status.success?

      @listed = out.split("\0").uniq.sort.select { File.exist?(File.join(@folder, _1)) || File.symlink?(File.join(@folder, _1)) }
    end

    # The listed files the `ignore:` patterns name.
    def ignored_listed
      return [] if @ignore.empty?

      @ignored_listed ||= begin
        out, status = Open3.capture2e("git", "-C", @folder, "ls-files", "-z", "--cached", "--others",
                                      "--exclude-standard", "--", *@ignore.map { ":(glob)#{_1}" })
        raise Refused, "git ls-files failed in #{@folder} on ignore:\n#{out}" unless status.success?

        out.split("\0")
      end
    end

    # Rails' keys are never sent with the Installed Application, even when
    # git tracks them; a Provided Secret sends the master key on purpose.
    def secrets!(rels)
      secrets = rels.select { |r| SECRETS.any? { _1.match?(r) } }
      return if secrets.empty?

      raise Refused, "#{secrets.join(', ')} in #{@folder}: Rails' keys are never sent with the Installed Application, " \
                     "even when git tracks them. List them in ignore: (better: untrack them), and " \
                     "send the master key as a Provided Secret: `ruby_wasm_ic_installer secrets set CANISTER " \
                     "RAILS_MASTER_KEY < config/master.key`"
    end

    # The listed files whose git attributes say `export-ignore`.
    def export_ignored
      @export_ignored ||= begin
        out, err, status = Open3.capture3("git", "-C", @folder, "check-attr", "-z", "--stdin", "export-ignore",
                                          stdin_data: listed.map { "#{_1}\0" }.join)
        raise Refused, "git check-attr failed in #{@folder}:\n#{err}" unless status.success?

        out.split("\0").each_slice(3).select { |_, _, value| value == "set" }.map(&:first)
      end
    end

    def read(rel)
      path = File.join(@folder, rel)
      real = File.realpath(path)
      unless real.start_with?("#{File.realpath(@folder)}/")
        raise Refused, "#{rel} leads outside #{@folder} (to #{real}): an Installed Application sends only its own files"
      end

      body = File.binread(real)
      MagicComment.check!("application/#{rel}", body) if rel.end_with?(".rb")
      body
    end

    def digest(files)
      sha = Digest::SHA256.new
      files.each { |rel, body| sha << "#{rel}\0#{body.bytesize}\0" << body }
      sha.hexdigest[0, 12]
    end
  end
end
