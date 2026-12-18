# Changelog

What each release of `ruby_wasm_ic_installer` changes, newest first. The
version number is the Installer's own: which ruby_wasm_builder Releases a
version knows is listed under **Known Releases**, not encoded in the number.
**Protocol** is the version of the canister half's interface. When it changes,
re-run `setup` and upgrade once.

## 0.9.5: unreleased

Known Releases: 0.13.0 to 0.18.0. Protocol 7, unchanged: nothing to re-run.

From the Rails quickstart's report to the builder of 18 December: after a
3.3 → 4.0 upgrade the canister's memory nearly doubled (333 MB to 633 MB),
and so did its freezing threshold. With about 55 B left above it, the
reseed's `raw_rand` call was refused for 13 minutes, and every draw got
`juggalo_icp`'s 503.

- **The cycles check warns when an upgrade would leave less than 100 B
  above the freezing threshold**, with the top-up that would leave 100 B.
  An outgoing call needs more room than an ingress message: `raw_rand` was
  refused at about 55 B and sent at about 95 B. The figure is before what
  the upgrade's own boot spends, so treat it as an upper bound. It's a
  warning, not a refusal.
- **A move between Ruby series counts the threshold doubled.** When the
  canister's Module record says one Ruby series and the target is another,
  the warning assumes the memory, and so the threshold, doubles, and says so.

## 0.9.4: 18 December 2026

Known Releases: 0.13.0 to 0.18.0. Protocol 7, unchanged: nothing to re-run.

From the Rails quickstart's incident of 18 December: `deploy` sent the
install, then the IC refused the upgrade for cycles, leaving the new
generation pending on the old module.

- **`deploy` checks the cycles for the whole deploy before it sends
  anything,** and so does `install --upgrade`: the install's calls, plus the
  upgrade after it whenever there will be one. The upgrade counts the
  module's upload in 1 MiB chunks and `install_chunked_code`, and the
  300 billion cycles the IC wants in hand for `install_code`'s instruction
  limit before it starts. An upgrade of the module alone, with nothing to
  install, is checked too. The refusal says "short of this install and the
  upgrade after it".
- **An upgrade refused after the install was sent** says that the new
  generation is pending on the module the canister runs now, how to finish
  (run `deploy` again: install sends nothing new), and how to step back.
- **`rollback CANISTER <running generation>`** is accepted when another
  generation is pending: it writes the running one's contents again, so a
  later upgrade of the old module loads what it ran. It is allowed on any
  Ruby, since that generation ran on the module the canister runs.
- **`--cycles` in the help**: what a canister `deploy` creates starts with,
  never a top-up.

## 0.9.3: 18 December 2026

Known Releases: 0.13.0 to 0.18.0. Protocol 7, unchanged: nothing to re-run.

From the builder's note on the 0.18.0 release, whose four modules' Module
records agree with this gem's rows.

- **`cgi` on Ruby 4.0 is sent, without its extension.** 4.0's `cgi.rb` is a
  stub that loads only `cgi/escape`: no `CGI.new`, `CGI::Cookie` or
  `CGI::Session`. A locked `cgi` on 4.0 `full` now sends its Ruby files and
  leaves out its extension, which the module links, and its `cgi.rb` comes
  before the stub on the load path. On 3.3 it is skipped as before, and on
  4.0 `minimal`, which links no `cgi/escape`, it is refused as compiled.
- **`set` is part of Ruby 4.0**, as `pathname` is: a locked `set` is skipped
  there.

## 0.9.2: 18 December 2026

Known Releases: 0.13.0 to 0.18.0. Protocol 7, unchanged: nothing to re-run.

- **0.18.0's rows, from the builder's note of 18 December.** 3.3 `full` is
  Ruby 3.3.14 with 0.17.2's gems and `openssl` 4.1.0. 4.0 `full` is Ruby
  4.0.10, with every gem version (`json` 2.18.3, `date` 3.5.1, …) and Prism
  1.8.2 built in. `cgi/escape` has no gem on 4.0, so a locked `cgi` is
  skipped with a note. `minimal` ships on 4.0 too, as 0.9.0 assumed. No
  0.18.0 gem gets a "does not mirror" note any more, and a gem's
  `required_ruby_version` is checked against 3.3.14 or 4.0.10, not the series.
- **README**: linked gems have no gemspec on the canister, so `gem
  "bigdecimal"` raises there.

## 0.9.1: 18 December 2026

Known Releases: 0.13.0 to 0.18.0. Protocol 7, unchanged: nothing to re-run.

- **Gems are checked against the target's Ruby.** `install` refuses a gem
  whose `required_ruby_version` excludes the Ruby the target carries, on your
  machine before anything is sent; where the target may be either Ruby, it
  warns. A lock whose `RUBY VERSION` is of another series than the target's
  gets a `warning:` (`--strict` refuses).
- **Rollback is refused on a canister running 0.18.0 or later.** 0.9.0 let a
  Rollback cross from Ruby 3.3 to 4.0 on one Release, though gems linked on
  one Ruby may not be on the other: the canister's history doesn't record
  the Ruby. Install instead; 0.10.0 records it.
- **`pack` notes the default Ruby.** On a Release that publishes two Rubies
  and a config without `ruby:`, `pack` says it took 3.3, the default, which
  moves to 4.0 in a later minor release (ADR 0006).
- **Pins name their Ruby**: `# full 0.18.0 ruby 3.3, pinned by pack`. A mark
  without one is read as Ruby 3.3's and kept.
- **`RequireRecorder` stays on Object**: a comment and a spec say why (on
  Ruby 4.0, a Kernel alias by RubyGems or Zeitwerk would break a
  Kernel-prepended `require`). No change in behaviour.

## 0.9.0: 18 December 2026

Known Releases: 0.13.0 to 0.18.0. Protocol 7, unchanged: nothing to re-run.

- **ruby_wasm_builder 0.18.0, with Ruby 3.3 and Ruby 4.0 modules.** A new
  `ruby:` setting (and `--ruby`) says which: `3.3`, the default, or `4.0`,
  from 0.18.0. `pack` fetches `ruby-<ruby>-wasm32-unknown-icp-…`, and
  refuses `ruby: 4.0` for a Release before 0.18.0.
- **The Module record is read and wins.** `pack` reads the Base Module's
  `rbicp:build` record and refuses one that says another Build, Release or
  Ruby. `install` and `status` read the record of `packed_module:` (the
  module about to be installed): its Build, Release and Ruby are the target,
  anything declared must agree, and its linked names and versions replace
  this gem's tables, with drift lines. Before `pack`, the canister's own
  record (`icp canister metadata … rbicp:build`) is used when it runs the
  target, and `status` shows its Ruby.
- **0.18.0's rows, from the fork's note.** 3.3 `full` keeps its 26 linked
  names, with `openssl` 4.1.0. 4.0 `full` links 23: no `nkf`, `ripper` or
  `pathname`; `bigdecimal` 4.0.1, `openssl` 4.1.0. `pathname` is part of
  Ruby 4.0, so a locked one is skipped. Versions the note doesn't state are
  left to the record. Prism is refused on 4.0 as on 3.3.
- **`unlinked:` lines.** A gem about to be sent whose `.rb` file requires
  `ripper` on a target that doesn't link it (4.0 `full`, `minimal`) is
  reported: that file raises `LoadError` if loaded. Not a `warning:`, so
  `--strict` doesn't refuse it.

## 0.8.2: 17 December 2026

Known Releases: 0.13.0 to 0.17.2. Protocol 7, unchanged: nothing to re-run.

- **ruby_wasm_builder 0.17.1 and 0.17.2 are Known Releases.** 0.17.1 is
  0.17.0's Ruby 3.3.3 and tables. 0.17.2 carries Ruby 3.3.14 on both
  Builds, and four of `full`'s linked gems move: `cgi` 0.4.2, `json` 2.7.2,
  `openssl` 3.2.4, `zlib` 3.1.2. The 26 linked names, Prism 0.19.0 and the
  encodings are unchanged.
- **The linked tables are keyed by Ruby.** Each Known Release maps to the
  Ruby it carries, and the linked names and versions are looked up by that
  Ruby, so a locked `json 2.7.1` warns on 0.17.2 and not on 0.17.1. With no
  target Release, a version is checked against every Ruby the tables know:
  a version none of them links warns, and one only some link gets a note
  that names each, asking you to declare `release:`.
- **`install` checks the canister's cycles before its first call.** It
  reads the balance, the idle burn and the freezing threshold with
  `icp canister status --json`, and estimates what the plan's calls cost
  (IC fees for a 13-node subnet, plus a generous instruction allowance).
  When the balance can't cover that and the freezing reserve, it refuses
  with nothing sent and says how much to top up. A `--dry-run` warns
  instead. When the balance can't be read (not a controller) it says so and
  sends. `--no-cycles-check` skips the check.

## 0.8.1: 17 December 2026

Known Releases: 0.13.0 to 0.17.0. Protocol 7, unchanged: nothing to re-run.

- **`pack` refuses a Declared Method with no top-level method.** The Base
  Module traps at install when `ic-interface.rb` declares a method that
  `app.rb` doesn't define. `pack` now checks this before packing and names
  every missing method in the Base Module's own words, with how to fix it.
  The declared names come from the packer's `--did`. The defined names are
  the `def name` and `define_method(:name` lines at the start of a line in
  the packed `.rb` files.
- **`defined_at_boot:`** in the config lists methods defined in a way the
  check can't read. `pack` takes them as defined, and notes an entry it
  doesn't need.

## 0.8.0: 13 December 2026

Known Releases: 0.13.0 to 0.17.0. **Protocol 7**: re-run `setup`, pack and
upgrade once. Checking files on arrival needs a ruby_wasm_builder 0.17.0
Base Module; everything else still works on 0.13.0 to 0.16.0.

- **Files are checked on arrival.** `install` sends each file's sha256 with
  its bytes. On a 0.17.0 module the canister half checks it with
  `IC.sha256` and refuses the whole `install_put` call if any file doesn't
  match, so nothing from it is written. `install_put` takes a new type,
  `InstallPutFile` (`sha256: opt blob`). The change is compatible, so the
  upgrade needs no `--allow-breaking`.
- **`installed` reports digests**: `verifies` (whether the module has
  `IC.sha256`) and `digests`, one `<unit> <sha256>` per complete version
  whose files were all checked. `status` counts them. `install` notes an
  installed version whose digest differs from what the lock would send.
- **ruby_wasm_builder 0.17.0 is a Known Release.** It is still Ruby 3.3.3
  with the same linked extensions, so the tables are unchanged. The
  Installer's declared types nest 3 levels deep, well inside the packer's
  new limit of 8. The e2e spec's pin moves to 0.17.0 and asserts the checks.
- **CI runs the specs on Ruby 4.0 too.** They pass on 4.0.10 with
  RubyGems and Bundler 4.0.20, and the lockfile parser reads a Bundler 4
  lock, `CHECKSUMS` included.
- Against a protocol-6 canister half, `install` sends no sha256, as 0.7.x
  did, and asks you to re-run `setup`.

## 0.7.4: 11 December 2026

Known Releases: 0.13.0 to 0.16.0. Protocol 6, unchanged.

- **ruby_wasm_builder 0.16.0 is a Known Release.** Its `full` links the same
  26 extensions from the same Release Bundle (Ruby 3.3.3, Prism 0.19.0), so
  the tables are unchanged. The README says where a Drawn Secret's
  randomness comes from on 0.16.0 and how to rotate one once `raw_rand` has
  reseeded the canister, that a canister environment variable now always
  reaches `ENV` and wins over `env:`, and that an upgrade waits for parked
  handlers.
- **`--allow-breaking`** (`deploy`, and `install` or `rollback` with
  `--upgrade`): `icp deploy`'s Candid check refuses a breaking upgrade unless
  given `--yes`. Without the flag the Installer now stops there, printing
  the method the check named and every method the installed interface has
  that the packed `.did` lacks. With it, it prints the same and deploys
  again with `--yes`, for that upgrade only.
- **`pack` keeps a cached file it has no sum for.** A cached Base Module or
  packer with no pin and no saved `.sha256` (a cache 0.7.0 filled, or one
  filled by hand) was deleted before the Release was asked, so an offline
  `pack` lost it. It is now checked against the Release's `.sha256`, which is
  saved, and removed only when the two disagree.

## 0.7.3: 4 December 2026

Known Releases: 0.13.0 to 0.15.0. Protocol 6, unchanged.

- **`ignore:`** lists files of the Installed Application that `install`
  doesn't send (git pathspec globs, relative to `application:`), without
  `export-ignore`, which also strips them from source archives.
  `export-ignore` still works.
- **`pack` pins what it checked.** On first fetch it writes the files'
  sha256 into the config as `base_sha256:` and `packer_sha256:` when they're
  absent, so the pin is committed with the project and a Release that later
  disagrees is refused. Its own pins are replaced when `build:` or
  `release:` changes; hand-written ones are never touched.

## 0.7.2: 4 December 2026

Known Releases: 0.13.0 to 0.15.0. Protocol 6, unchanged.

- **The salt is text.** `pack` and `deploy` wrote the salt as 32 raw bytes,
  which icp-cli can't read, so every `icp` command in the project failed.
  They now write 64 hex characters, and `pack` replaces a salt that isn't,
  saying so. `deploy` writes a fresh one every time, so it heals too.

## 0.7.1: 30 November 2026

Known Releases: 0.13.0 to 0.15.0. Protocol 6, unchanged: re-run `setup` to
vendor the new canister half, pack, and upgrade once.

- **`Gem` on first use.** The canister half autoloads `Gem` from the Shipped
  library's `rubygems.rb`, so `Gem::Version` and `Gem.loaded_specs` work.
- **`Bundler`.** `require "bundler/setup"` defines a `Bundler` whose
  `require` requires nothing and whose `setup` does nothing.
- **`pack` offline.** A cached file that matches the Release's saved
  `.sha256` or the pin is used without contacting the Release. When the
  Release can't be reached, `pack` says which URL in one line.
- **`deploy`** skips the upgrade when the packed module is the one installed
  and nothing was sent; `--force` upgrades anyway.
- `RubyWasmIcInstaller::Canister.manifest_problems` is public, for host
  tests.

## 0.7.0: 30 November 2026

Known Releases: 0.13.0 to 0.15.0. Protocol 6: `installed` adds `manifest`,
`env`, `secrets`, `shadowed`, `manifest_problems` and `data`, and each
generation that ran adds `manifest` and `secrets`; new methods
`install_secret_put` and `install_secret_remove`; `installed` answers only
controllers unless `status_visibility: public`. Re-run `setup`, pack, and
upgrade once.

- **The Boot Manifest.** `env:`, `secrets:`, `stand_ins:`, `server:` and
  `data:` in the config say what the canister sets up at every boot, before
  its server starts. `pack` (and `setup`) compile them into the Application
  as `boot_manifest.rb`. At boot the canister half sets `ENV`, draws and 
  keeps Drawn Secrets, sets the Provided Secrets sent, answers `require 
  "bundler/setup"` with nothing, and puts the Stand-ins first on the load 
  path.
- **Secrets.** `secrets set CANISTER NAME` sends a Provided Secret from stdin
  or `--from-env`; `secrets remove` removes a kept one. Secrets live in
  `/data/secrets/`. `status` shows names, kinds and states, never values.
- **`export-ignore`.** A file the Installed Application's `.gitattributes`
  marks `export-ignore` is not sent. Rails' keys are
  refused only when they would be sent, and the refusal says to send the
  master key with `secrets set`.
- **`status_visibility:`** `installed` answers controllers only by default
  (it was public); `public` opens it again.
- **`pack APP_DIR`** fetches the config's Build and Release's Base Module and
  packer from the builder's Release, checks them against the Release's
  `.sha256` files (else `base_sha256:`/`packer_sha256:`), caches them, and
  packs into `packed_module:` with a `rand_salt` beside it. `--did` writes
  the Committed interface; `--fetch` fetches and checks only.
- **`deploy CANISTER`** writes a fresh salt, then installs before `icp
  deploy` so one upgrade boots the new module and the new Generation
  together, then verifies; with no canister or an older canister half, it
  deploys first.
- **Rake tasks:** `require "ruby_wasm_ic_installer/tasks"` and
  `RubyWasmIcInstaller::Tasks.new(canister:, app:)` define `ic:setup`,
  `ic:pack`, `ic:did`, `ic:deploy`, `ic:gems`, `ic:secrets:set`,
  `ic:network:start`/`stop` and `ic:logs`.
- `rollback` warns when the generation it restores ran under another Boot
  Manifest, which a Rollback keeps.
- README: the `juggalo_icp` hand-off replaces the hand-written one;
  `ruby_wasm_ic_rack` examples are gone.

## 0.6.0: 29 November 2026

Known Releases: 0.13.0 to 0.15.0. Protocol 5: `installed` adds `history`,
`applications`, `application` and `running_application`, and `InstallSetup`
adds `application`. Re-run `setup` and upgrade once.

- **The Installed Application.** `application: <folder>` in the config names
  one folder of the icp project, beside the Application, that `install`
  sends whole into `/data/application/<digest>/`, as it sends gems. A boot 
  that doesn't report its Boot outcome fails `verify` and `install --upgrade`. 
  Against a protocol 4 canister half, `install` refuses before sending anything.
- **Excluded Gems.** `exclude:` maps gem names to reasons, inline or in a
  file beside the config (each key's `why:`). An Excluded Gem is neither sent
  nor refused, and is reported as `exclude <name-version>: <reason>`. A name
  the lock doesn't hold is a warning, which `--strict` refuses.
- **Generations that ran.** The canister half records the last 20 generations
  an upgrade booted, with the Build and Release each booted under and its Boot
  outcome. `status` shows them.
- **`prune` keeps the last `keep:` (3) generations that ran,** not only the
  running and pending ones, and says which generation keeps what.
- **`rollback CANISTER [GENERATION]`** writes a new generation with the
  contents of one that ran, by default the one before the running one, and
  with `--upgrade` deploys it.
- Against a protocol 4 canister half, `status` asks you to re-run `setup`.

## 0.5.0: 26 November 2026

Known Releases: 0.13.0 to 0.15.0. Protocol 4: `installed` adds `boot`.
Re-run `setup` and upgrade once.

- **The Boot outcome.** An Application can say how its boot ended by calling
  `RubyWasmIcInstaller::Canister.boot_finished(error)` once at its end, with
  nil when it booted. `status` and `verify` show `boot: booted` or `boot:
  failed <class>: <message>`.
- **Load failures read by it.** When the boot reported it booted, they're
  shown as `rescued during boot:` and don't fail `verify` or `install
  --upgrade`. When it reported failing, they're shown under the error as
  `before the failure:`, and the error is what fails. When it reports
  nothing, they count as before.
- **The recorder stops at `boot_finished`:** a failing `require` while
  answering a call is not the boot's.
- Against a protocol 3 canister half, `status` asks you to re-run `setup`.

## 0.4.1: 26 November 2026

Known Releases: 0.13.0 to 0.15.0. Protocol 3, unchanged.

- **Built-in gems:** a locked `prism` is refused on either Build with its own
  message. Ruby 3.3.3 has Prism 0.19.0 built in, which `require "prism"`
  loads, and the lock's version, a different gem with a C extension, can't
  replace it. Before, it got the general "add it to ruby_wasm_builder"
  refusal.
- **Every command works under a US-ASCII locale,** not only `setup`. The lock
  is read as UTF-8, and icp-cli's output is too, so a refusal naming a
  non-ASCII path no longer crashes the Installer. `-EUTF-8:UTF-8` isn't
  needed.

## 0.4.0: 26 November 2026

Known Releases: 0.13.0 to 0.15.0. Protocol 3, unchanged.

- **Known Releases.** The Installer declares the ruby_wasm_builder Releases its
  tables were checked against, and `status` shows them. A target Release
  before 0.13.0 is an error. One newer than 0.15.0 installs with a `warning:`
  that the tables may be out of date, which `--strict` turns into a refusal.
- **Releases before 0.13.0 are refused.** With them, the three-encoding rule
  and its magic-comment rewrites are gone: every Release from 0.13.0 links
  every Ruby 3.3 encoding, so files are sent as written. An encoding Ruby does
  not know, or cannot read source in (UTF-16, UTF-32), is still refused. For
  an older Base Module, use 0.3.x.
- **`ruby_wasm_ic_minimal` before 0.1.5 is refused on `minimal` whatever the
  Release,** including when it isn't declared.
- **Ruby 3.3.3, not 3.3.6,** in the `note:` for gems that are part of Ruby,
  and in the README. The mirrored gem versions were already 3.3.3's.
- **Fixed:** `setup` failed with `invalid byte sequence in US-ASCII` under a
  US-ASCII locale when `app.rb` or `ic-interface.rb` held a non-ASCII
  character. It reads them as UTF-8 now.
- The end-to-end spec runs on either Build (`E2E_BUILD`, or from
  `E2E_BASE`'s name), with a lock per Build.

## 0.3.1: 25 November 2026

Protocol 3. 0.3.0 was not published, and 0.3.1 includes it.

- **Fourteen mirrored versions** of the gems `full` links: `cgi` 0.4.1, `etc`
  1.4.3, `fcntl` 1.1.0, `pathname` 0.3.0 and `zlib` 3.1.1 join the nine from
  0.3.0.
- **Gems that are part of Ruby** (`monitor`, `objspace`, `coverage`,
  `ripper`, `continuation`, `rbconfig`) get a `note:` when a lock pins one,
  never a warning.

## 0.3.0: 25 November 2026 (not published)

Protocol 3: `installed` adds `linked`. Re-run `setup` and upgrade once.

- **Linked gems on `full`.** A locked gem that one of `full`'s 26 linked C
  extensions belongs to is skipped, not refused as compiled. The list comes
  from the canister (`IC::LINKED_EXTENSIONS`, builder 0.14.0) when it runs the
  target, with a `drift:` line if it differs from the Installer's table, and
  from the table otherwise.
- **Version warnings:** a lock pinning another version of a linked gem than
  `full` carries gets a `warning:`.
- **`--strict`** (or `strict: true`) refuses on any `warning:`, and on an
  assumed target, with exit 2 and nothing sent.
- **Magic comments keyed on the Release:** from 0.13.0, any encoding Ruby
  knows is sent as written.
- Release `0.0.0`, a CI dry run's module, counts as no Release.
- `build: full` with a Release before 0.13.0 is an error.

## 0.2.0: 12 November 2026

Protocol 2: `installed` adds `protocol`, `build`, `release` and
`load_failures`, and `install_verify` is new. Re-run `setup` and upgrade once.

- **The target:** a Build (`minimal` or `full`) and Release, from
  `--build` / `--release`, `.ruby_wasm_ic_installer.yml`, the canister's
  report, or else assumed `minimal`, with a line saying so. A move between
  targets shows as a `transition:` line until the upgrade.
- **On `full`,** `ruby_wasm_ic_minimal` is refused before anything is sent.
- **Refusals by target:** `install` refuses, and `status` reports, a gem
  version known to refuse the target (`ruby_wasm_ic_minimal` before 0.1.5 on
  `minimal` 0.13.0 or later).
- **Load failures:** the canister half records a gem whose `require` raised
  at boot, and `status` prints it. `verify` requires the config's `verify:`
  names on the canister. `verify` and `install --upgrade` exit 1 on any
  failure.
- icp-cli's own message is passed through when a call fails.

## 0.1.1: 29 October 2026

- **Three encodings, not twelve.** A `minimal` canister claims UTF-8, US-ASCII
  and ASCII-8BIT. The nine other names it lists have no encoding behind them,
  so a file whose magic comment names one is refused.

## 0.1.0: 28 October 2026

The first release.

- `install` sends a lock's pure-Ruby gems that the canister lacks, through
  calls, into `/data`, and writes the setup file last. The next upgrade loads
  them.
- `setup` wires the canister half into an Application. `status` reports what
  the canister holds, and `prune` removes versions no setup names.
- Gems with a C extension are refused. `ruby_wasm_ic_minimal`'s stand-ins are
  skipped. Magic comments naming an alias are rewritten.
