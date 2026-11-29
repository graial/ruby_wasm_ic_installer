# frozen_string_literal: true

require "digest"
require "open3"

module RubyWasmIcInstaller
  # The Installed Application as it is sent: one folder of the icp project,
  # outside the Application's, holding what git would track in it (ADR 0002),
  # named by a digest of its paths and contents.
  class AppFiles
    # Travels as the unit "application/<digest>", where a gem's is its
    # name-version, so Plan sends it as it sends a gem.
    Prepared = Struct.new(:digest, :files, keyword_init: true) do
      def name_version = "application/#{digest}"
      def bytes = files.sum { _2.bytesize }
    end

    class Refused < Error; end

    # Never sent, whatever git tracks: canister state is readable by the
    # subnet's node providers.
    SECRETS = [%r{\Aconfig/master\.key\z}, %r{\Aconfig/credentials/[^/]+\.key\z}].freeze

    def initialize(folder)
      @folder = File.expand_path(folder)
    end

    def prepare
      check_folder!
      files = listed.to_h { |rel| [rel, read(rel)] }
      raise Refused, "nothing in #{@folder} that git would track" if files.empty?

      Prepared.new(digest: digest(files), files: files)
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
      out, status = Open3.capture2e("git", "-C", @folder, "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", ".")
      raise Refused, "git ls-files failed in #{@folder}:\n#{out}" unless status.success?

      rels = out.split("\0").uniq.sort.select { File.exist?(File.join(@folder, _1)) || File.symlink?(File.join(@folder, _1)) }
      secrets = rels.select { |r| SECRETS.any? { _1.match?(r) } }
      unless secrets.empty?
        raise Refused, "#{secrets.join(', ')} in #{@folder}: Rails' keys are never sent, even when git tracks them"
      end
      rels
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
