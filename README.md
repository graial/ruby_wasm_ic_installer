# ruby_wasm_ic_installer

Install pure-Ruby gems into a Ruby canister on the Internet Computer, through
calls, after it is deployed: the **Installer** for canisters packed by
[ruby_wasm_builder](https://gitlab.com/phrug/ruby_wasm_builder).

A packed Application carries its code in a 1 MiB buffer. Gems installed with
this gem live in the canister's `/data` instead, so neither the buffer nor the
module's size bounds them: Rack and Roda whole are 224 files and 1.1 MB, sent
in one or a few calls, and the canister boots them within 2% of the same
Application packed (measured on PocketIC; ruby_wasm_builder's W28).

```bash
ruby_wasm_ic_installer setup my_app        # once: wire the Installer into the Application
ruby_wasm_ic_installer pack my_app         # pack it on the Build and Release the config pins
ruby_wasm_ic_installer deploy my_app       # install the lock's gems, deploy, verify: one upgrade
```

It can install the app's own code too, the **Installed
Application** into `/data` beside the gems (see
[Installing the Application](#installing-the-application)), and set up the
canister's environment, secrets and load path at every boot, the **Boot
Manifest** (see [The Boot Manifest](#the-boot-manifest)).

## What it does

**Off chain,** `install` reads the Application's `Gemfile.lock` with Bundler's
own parser (it resolves nothing: the lock is yours) and, for each locked gem:

- fetches its `.gem` for platform `ruby` with `gem fetch` into a cache
  (`~/.cache/ruby_wasm_ic_installer`), checking it against the lock's
  `CHECKSUMS` when the lock has them;
- **refuses** it if it has a C extension, or is locked only for a native
  platform: a canister cannot load compiled code, so only pure Ruby can be
  installed;
- **skips** it, saying so, if the target already has it: on `minimal`, when
  `ruby_wasm_ic_minimal` is in the lock and stands in for it (`stringio`,
  `strscan`, `date`); on `full`, when one of the extensions it links belongs
  to it (`json`, `psych`, `date`, `bigdecimal`, `openssl`, `zlib`, `stringio`
  and the rest: see [Linked gems](#linked-gems-on-full));
- opens only its `require_paths` (normally `lib/`);
- checks each file's **magic comment**. Every Release this Installer knows
  links every Ruby 3.3 encoding on both Builds, so any encoding Ruby knows is
  sent as written; a name Ruby does not know, or an encoding Ruby cannot read
  source in (UTF-16, UTF-32), is **refused**.

It asks the canister what it has (`installed`), and sends **only the gem
versions it lacks**, packed into calls of up to 2,000,000 bytes (the IC's
ingress limit is 2 MiB). Then it writes the canister's **setup file**, last.
Nothing changes what the canister runs until the **next upgrade**, which loads
the new setup file; `install` says so and does not upgrade for you.

**On the canister,** the canister half keeps one directory per gem version:

```
/data/gems/<name>-<version>/lib/...       a complete version
/data/gems/.partial/<name>-<version>/     a version still arriving
/data/application/<digest>/...            an Installed Application version, complete
/data/application/.partial/<digest>/      one still arriving
/data/setup.rb                            the setup file: a generation number, the load paths,
                                          and the Installed Application
/data/history                             the generations that ran
```

**The Installer owns these paths; everything else in `/data` is the
Application's** (its own data files, say). A reinstall wipes `/data`, and
everything installed with it.

A version arrives into `.partial` and is renamed into place when complete, so
a run that stops half way leaves nothing half-installed (the next run clears
it and sends the version again). The setup file puts each gem's load path on
`$LOAD_PATH` at boot, in the lock's order, after `/app` (so anything you pack
still wins) and before Ruby's own library.

**Generations.** Each setup file is a numbered **generation**. A
generation **ran** once an upgrade booted it, and the canister half records
the last 20 that ran, each with the Build and Release it booted under and its
Boot outcome. `status` shows them:

```
ruby_wasm_ic_installer status <container-name> 

generations that ran: 9 (full 0.15.0, booted), 8 (full 0.15.0, booted), 7 (full 0.14.0, failed LoadError: ...)
```

**Removing** a version is never automatic. `prune` removes every version that
neither the running boot nor the pending setup file names, nor the last
`keep:` generations that ran (3 unless the config says otherwise), and says
which generation keeps each one it keeps. The canister refuses to remove one
the running or pending setup needs (Rack loads files lazily, through
`autoload`, long after boot).

**Rollback.** `rollback CANISTER [GENERATION]` writes a new generation with
the contents of one that ran before, by default the immediately previous one;
it takes effect at the next upgrade, or at once with `--upgrade`. It is
refused for a generation that ran on another Build or Release, and on a
canister running a Release that publishes two Rubies (0.18.0 on), since the
canister's history doesn't say which Ruby a generation ran on: install
instead. 0.10.0 records the Ruby, and allows a Rollback within one.
`status`. A rollback changes neither the packed Application (that is an 
`icp deploy` of an older module) nor the Application's own data in `/data`: 

**Only the canister's controllers** may install, commit or remove.

## Wiring it into an Application: `setup`

```bash
ruby_wasm_ic_installer setup my_app [--yes | --check]
```

`setup` makes four changes, three of them between marker comments
(`# >>> ruby_wasm_ic_installer` … `# <<< ruby_wasm_ic_installer`):

- in **`ic-interface.rb`**, the Installer's seven Declarations and their
  types (`install_put`, `install_commit`, `install_remove`,
  `install_secret_put`, `install_secret_remove`, `install_verify`,
  `installed`; see `RubyWasmIcInstaller::AppSetup::INTERFACE`);
- at the top of **`app.rb`** (after any shebang and magic comments), the
  load of the compiled Boot Manifest and the `require` of the canister half,
  which defines those methods and, at every boot, loads `/data/setup.rb` if
  there is one and carries out the Boot Manifest;
- the canister half itself, copied to **`vendor/ruby_wasm_ic_installer/`**.
  It uses only core Ruby and ruby_wasm_builder's `IC`, and loads on `minimal`;
- **`boot_manifest.rb`**, the Boot Manifest compiled from the config.
  Generated, so it is written without asking; `pack` rewrites it.

Running it again changes nothing. If the lines between the markers, or the
vendored file, differ from what `setup` would write (your edit, or an older
version's), it shows the diff and asks before writing; with no terminal it
aborts unless `--yes`. If the Installer's names are already declared or
defined outside the markers, it stops and shows where. `--check` prints the
diffs and exits 1 if anything would change (for CI).

Other tools can tell the Installer is wired in by the
`# >>> ruby_wasm_ic_installer` line in `app.rb`.

The Application needs an `ic-interface.rb` already (one with no Interface file
is served `run` alone). Pack and deploy it again after `setup`.

Then require your installed gems in `app.rb` as usual, after the Installer's
block. Before the first install and upgrade they are not there yet, so an
Application that should boot either way rescues `LoadError`:

```ruby
APP = begin
  require "ruby_wasm_ic_minimal"   # first, on minimal: the Encoding constants and stand-ins
  require "roda"
  # ... your Roda app ...
rescue LoadError
  nil
end
```

A packed server such as `juggalo_icp` is vendored in the Application, not
installed, so it is not a gem `install` sends and doesn't belong in `verify:`.

## Installing the Application

Name one folder of the icp project in `.ruby_wasm_ic_installer.yml`, and
`install` sends it, whole, as the **Installed Application**:

```yaml
application: rails      # relative to this file; for a Rails app, the Rails root
```

```
my_project/
├── backend/            the Application: packed, as before, but small
│   ├── app.rb
│   ├── ic-interface.rb
│   └── vendor/ruby_wasm_ic_installer/
└── rails/              the Installed Application: sent by install
    ├── app/  config/  lib/  config.ru  Gemfile  Gemfile.lock
```

- **It sits beside the Application, not inside it,** because the packer packs
  the Application's folder whole. A folder holding `app.rb`, or inside a
  folder that does, is refused.
- **What is sent is what git tracks** (`git ls-files --cached --others
  --exclude-standard`): tracked files, and new ones `.gitignore` doesn't
  exclude, less the host-only ones you list in `ignore:`, as git pathspec
  globs relative to `application:`:

  ```yaml
  application: rails
  ignore: [test, storage/**]
  ```

  A file `.gitattributes` marks `export-ignore` isn't sent either, but
  `export-ignore` also leaves it out of the repository's source archives
  (GitHub's and GitLab's downloads), so prefer `ignore:`, and never mark the
  `exclude:` file. `config/master.key` and `config/credentials/*.key` are
  refused if they would be sent, even when git tracks them: send the master
  key as a [Provided Secret](#secrets) instead. `install --dry-run` lists
  every file it would send, and each it leaves unsent.
- **`.rb` files get the same magic-comment check as gems;** everything else
  is sent as bytes. A single file must fit in one call.


**Loading it** is the server's job, or your `app.rb`'s.
`RubyWasmIcInstaller::Canister.application_dir` is the running generation's
folder, or nil before the first install. With a packed server such as
`juggalo_icp`, its own `setup` writes the hand-off, which reads like this:

```ruby
# >>> juggalo_icp (written by `juggalo_icp setup`; edit outside these lines)
$LOAD_PATH.unshift(File.join(__dir__, "vendor/juggalo_icp"))
require "juggalo_icp/server"
SERVER = JuggaloIcp::Server.boot(
  root: RubyWasmIcInstaller::Canister.application_dir,       # nil: "nothing installed yet"
  settings: RubyWasmIcInstaller::Canister.server_settings,   # the Boot Manifest's server:
) { |error| RubyWasmIcInstaller::Canister.boot_finished(error) }
def http_request(req) = SERVER.query(req)
def http_request_update(req) = SERVER.update(req)
# <<< juggalo_icp
```

So `boot_finished` is always called, with nil or the boot's error. With
`application:` in the config, a boot that doesn't call it **fails** `verify`
and `install --upgrade`: without it, nothing says whether the app loaded.
On the canister, `require "bundler/setup"` does nothing (the setup file has
put the gems on `$LOAD_PATH` already), so a stock `config/boot.rb` loads
unchanged. `Bundler.require` requires nothing: require your gems by name.

`Gem` is there when first used (`Gem::Version`, `Gem.loaded_specs`): the
first use loads RubyGems, once a boot, and an app that never uses it pays
nothing. Linked gems have no gemspec on the canister, on either Ruby
(the builder's note on 0.18.0): `require "bigdecimal"` works, but
`gem "bigdecimal"` and `Gem::Specification.find_by_name("bigdecimal")` raise
`Gem::MissingSpecError`, so an app shouldn't call them for a linked gem.

**Please avoid writing into the app files in production.** Changes will be
overwritten during upgrades. Write to `/data` outside the Installer's paths
(`gems/`, `application/`, `setup.rb`, `history`, `secrets/`; name yours as
[Data paths](#the-boot-manifest)), and keep Rails' `log/` and `tmp/` out of
it (log to stdout).

`status` shows `application: running <digest>; pending <digest> (takes
effect at the next upgrade)`, and `prune` removes versions as it does gems.

## The Boot Manifest

What the canister sets up at every boot, before its server starts, is
declared in `.ruby_wasm_ic_installer.yml` and names no server, so the server
can be swapped and the rest kept:

```yaml
env:                                # plain values, as written
  STORAGE_DIR: /data/storage
secrets:                            # names and kinds, never values
  SECRET_KEY_BASE: { drawn: hex64 } # a Drawn Secret: 64 random bytes, as hex
  RAILS_MASTER_KEY: provided        # a Provided Secret: you send it
stand_ins: lib/stand_ins            # relative to application:
server:                             # the Server settings: passed to the server, unread
  rackup: config.ru
  warm_up: /
data:                               # Data paths: your own files under /data
  visits: visits
status_visibility: controllers      # or public: who may call `installed`
```

**At every boot,** before `app.rb`'s own lines, the canister half:

1. loads the setup file (the gems' load paths, `application_dir`);
2. sets `ENV`: the plain values, then each Drawn Secret, then each 
   Provided Secret that has been sent. IcInstaller will not overwrite
   a previously set environment variable. `status`, `verify` 
   and `install --upgrade` will display them as **shadowed**;
3. answers `require "bundler/setup"` with nothing, and puts the Installed
   Application's `stand_ins:` folder first on `$LOAD_PATH`.

`RubyWasmIcInstaller::Canister.server_settings` gives the `server:` map, and
`RubyWasmIcInstaller::Canister.data_path(:visits)`. A Data path that is, or lies in, one of the Installer's own is refused.

**Nothing here raises.** What the canister half can't set up (a Drawn
Secret format it doesn't know, a missing `stand_ins:` folder) is a
**Manifest problem**: the boot goes on, `status` lists it, and `verify` and
`install --upgrade` fail while there is one. In a host test,
`RubyWasmIcInstaller::Canister.manifest_problems` lists them.

**Changing a plain value without a new module:** set a canister environment
variable of the same name (`icp canister settings update`), then upgrade 
the same module. From ruby_wasm_builder 0.16.0 the module itself puts every
canister environment variable in `ENV` at every boot, before `app.rb` loads
(but never `RAND_SALT` or the Fiber stack sizes, which are the builder's
own), so when one names the same variable as `env:` or `secrets:`, the
canister environment variable wins and `status` shows the name as shadowed. But `icp deploy` resets a canister's environment variables
to what the project's config lists, so a variable set by hand lasts only
until the next `icp deploy` unless it is also in the config.

## Secrets

A **Drawn Secret** (`{ drawn: hex64 }`) the canister draws for itself at the
first boot that declares it, and keeps across upgrades and Rollbacks until a
reinstall or `secrets remove` (then it is drawn afresh: that is how to rotate
one). A **Provided Secret** (`provided`) you send:

```bash
ruby_wasm_ic_installer secrets set my_app RAILS_MASTER_KEY < rails/config/master.key
ruby_wasm_ic_installer secrets set my_app STRIPE_KEY --from-env STRIPE_KEY   # e.g. in CI
ruby_wasm_ic_installer secrets remove my_app STRIPE_KEY
```

**Where a Drawn Secret's randomness comes from.** It is drawn during a boot,
where ruby_wasm_builder always allows a draw. On builder 0.16.0 a boot draws
from the canister's Carried entropy, folded with the salt (`rand_salt`, which
`pack` and `deploy` write) and the boot's time; the IC's own `raw_rand`
arrives a few rounds after each boot and is folded in from then on. So a
Drawn Secret drawn at the first install is as unguessable as the salt file is
private: keep `rand_salt` out of git, as `pack` says. To have one drawn from
entropy that includes `raw_rand`, rotate it once the canister has been
seeded: `icp canister call CANISTER __ruby_wasm_seeded '()'` answers `true`,
then `secrets remove` and upgrade.

It is read from stdin or a host environment variable, never from a file of
the Installer's, and only a name the config declares `provided` is accepted.
It takes effect at the next boot. Secrets belong to no Generation: a Rollback
never brings back a revoked key, or changes `secret_key_base`.

`status` shows each secret's name, kind and state (drawn, sent, missing,
shadowed, or kept but no longer declared), never a value. **What this keeps
a secret from:** git, `status`, logs and `icp canister status`. Not from the
subnet's node providers, who can read canister state: a Provided Secret is as
private as the canister's heap, no more. A canister environment variable is
no better, and `icp canister status` prints its value.

## Packing and deploying

```yaml
build: full
release: 0.16.0                     # the only pin of the Build and Release
ruby: "3.3"                         # the Base Module's Ruby: 3.3 (the default) or, from 0.18.0, 4.0
packed_module: deploy/backend.wasm  # in a folder of its own: the packer writes canister.yaml there
```

`ruby_wasm_ic_installer pack APP_DIR` compiles the Boot Manifest, fetches
that Release's Base Module and packer into the cache, and runs the packer 
with `--rand-salt-file`. The salt file is `rand_salt` beside the packed 
module, 64 hex characters, created when missing (and replaced when icp-cli
couldn't read it); keep it out of git. `--did` writes the 
Committed interface (`ic-interface.did`); `--fetch` fetches and checks only.

The Base Module is `ruby-<ruby>-wasm32-unknown-icp-<build>-<release>.wasm`.
From 0.18.0 a Release publishes Ruby 3.3 and 4.0 modules; `ruby:` picks one,
and a Release known not to publish it is refused before anything is fetched.
Once checked, `pack` reads the module's own **Module record** (its public
`rbicp:build` section, from 0.15.0) and refuses, with nothing packed, when
it says another Build, Release or Ruby; it prints what it read
(`module record: full 0.18.0 ruby 4.0.x`).

Once cached, a file whose sha256 matches the Release's (saved beside it) or
the pin (`base_sha256:`, `packer_sha256:`) is used without contacting the
Release, so `pack` works offline. A cached file with neither (one 0.7.0
fetched, or one copied in by hand) is kept and checked against the Release's
`.sha256`, which is then saved beside it; it is fetched again only when the
two disagree, and stays in the cache when the Release can't be reached.

The first time `pack` checks a file, it writes its sha256 into the config as
`base_sha256:` or `packer_sha256:`, marked `# full 0.18.0 ruby 4.0, pinned by pack`
(the packer's with its Release alone). A mark without a Ruby, which `pack`
wrote before 0.9.1, is read as Ruby 3.3's and kept.
Commit them: a Release whose files later change is then refused. When you
change `build:` or `release:`, `pack` replaces its own pins; it never
changes one you wrote.

Before it packs, `pack` checks that every method `ic-interface.rb` declares
has a top-level method in the packed code. The Base Module makes the same
check when the module is installed, and traps if one is missing, which on
mainnet costs a module upload. So `pack` refuses first, in the Base Module's
words, naming every missing method:

```
ic-interface.rb declares icrc37_approve_tokens, and app.rb defines no top-level method icrc37_approve_tokens
nothing was packed: the Base Module would trap installing this module (1 Declared Method(s) with no top-level method). ...
```

It doesn't matter who writes the method: you, a Server's `setup`, or the
Installer's own block. The declared names are the packer's own (`--did`), so
`http_gateway`'s two count and a Callee's methods don't. The defined names
are read, not run: `def name` or `define_method(:name` at the start of a
line in any packed `.rb` file. An indented `def` or a `def self.name` is not
a top-level method, and the Base Module would trap on it too.

A method defined some other way (`define_method` in a loop, say) is missed.
List it in the config, and `pack` takes it as defined. The Base Module still
checks it at install:

```yaml
defined_at_boot: [icrc7_name, icrc7_symbol]
```

`pack` notes an entry it doesn't need (one it found a `def` for, or one
nothing declares), so the list doesn't hide a later mistake.

`ruby_wasm_ic_installer deploy CANISTER` writes a fresh salt, then runs 
`install` and then `icp deploy`, then `verify`. When the packed module is
the one installed and nothing was sent, it skips the upgrade; `--force`
upgrades anyway. Before it sends anything, it checks that the canister can
pay for the install and the upgrade after it (see "The canister's cycles").
`--cycles N` is only what a canister `deploy` creates starts with: it never
tops up a canister that exists. Use `icp canister top-up` for that.

In a Rakefile:

```ruby
require "ruby_wasm_ic_installer/tasks"
RubyWasmIcInstaller::Tasks.new(canister: "backend", app: "backend")
```

defines:
- `ic:setup`
- `ic:pack`
- `ic:did`
- `ic:deploy[env]`
- `ic:gems[env]`
- `ic:secrets:set[name,env]`
- `ic:network:start`
- `ic:network:stop`
- `ic:logs[env]`
each call the command of the same name

## Excluded Gems

A locked gem the canister doesn't need can be **excluded**: neither sent nor
refused, and reported as `exclude nokogiri-1.16.7: <reason>`.

```yaml
exclude:
  nokogiri: HTML parsing isn't used on the canister
# or a file beside this one, each top-level key a gem, its why: the reason
# (other keys, such as blocks: or stand_in:, are ignored)
exclude: excluded_gems.yml
```

A name the lock doesn't hold gets a `warning:`, which `--strict` turns into a
refusal. The Installer traces no dependencies: if something sent still
requires an Excluded Gem, that shows as a load failure at boot.

## The target: Build and Release

What a gem needs depends on the module the canister runs: its **Build**
(`minimal` or `full`) and ruby_wasm_builder **Release**. Declare it in
`.ruby_wasm_ic_installer.yml`, in the icp project root (or `--config PATH`):

```yaml
build: full          # minimal | full
release: 0.15.0
ruby: "4.0"          # 3.3 | 4.0: needed only where a Release publishes both (0.18.0 on); or --ruby
verify: [rack, roda]                 # require names `verify` checks on the canister
strict: true         # refuse, not warn (see below); or --strict
application: rails   # the Installed Application (see above)
exclude: excluded_gems.yml           # Excluded Gems (see above)
keep: 3              # prune keeps what the last 3 generations that ran name
```

Every key is optional. A canister reporting Release `0.0.0` runs a CI dry 
run's module, which is no Release: it sets no Release and shows no
transition. The file is the desired state and the canister the observed
one; the Installer keeps no state of its own, so a move from one Build or
Release to another shows as a **transition** line until the canister has been
upgraded.

**The Module record wins.** Once `pack` has written `packed_module:`, the
module about to be installed says what it is: its record's Build, Release
and Ruby are the target, and a `build:`, `release:` or `ruby:` you declared
(or a flag) that disagrees is an error ("pack again"). Its linked names and
versions replace this gem's tables, with a **drift** line where a table row
for that Release and Ruby differs. Before then, when the canister already
runs the target, the canister's own record
(`icp canister metadata <canister> rbicp:build`) is used the same way, and
`status` shows its Ruby on the `canister:` line.

**Known Releases.** This Installer knows ruby_wasm_builder 0.13.0 to 0.18.0,
which `status` shows. A target Release before 0.13.0 is an error, and so is
`ruby: 4.0` on a Release before 0.18.0. One newer
than 0.18.0 installs with a `warning:` that this gem's tables may be out of
date, which `--strict` turns into a refusal. The Installer's own version
number says nothing about which Releases it knows.

On the target, `install` and `status`:

- on `full`, skip the gems it links (below), and **refuse**
  `ruby_wasm_ic_minimal` by name ("remove it from the Gemfile: `full` links
  the real extensions") before anything is sent;
- refuse a gem version known to refuse the target (`ruby_wasm_ic_minimal`
  before 0.1.5 on `minimal`). `install` checks the lock;
  `status` checks what the pending and running setups would load.
- refuse a locked **built-in gem**: Ruby 3.3 (3.3.3 and 3.3.14) has Prism 0.19.0 built in, and
  Ruby 4.0.10 has Prism 1.8.2, on both Builds, and `require "prism"` loads it; the lock's `prism`, a
  different gem with a C extension, can't replace it.
- refuse any other compiled gem: add it to ruby_wasm_builder, not here.
- refuse a gem whose `required_ruby_version` excludes the Ruby the target
  carries (the Module record's, such as 4.0.10; else the table's, or the
  series as `<series>.0` where no row says). The canister loads gems by load path, so nothing there
  would check it. When the target may be either Ruby (0.18.0 without
  `ruby:`), a gem that excludes only one gets a `warning:` instead. A lock
  whose `RUBY VERSION` is of another series than the target's gets a
  `warning:` too: lock again on the target's Ruby. All of this runs on your
  machine, before anything is sent.

The tables behind this are in this gem (`Rules`); a new row is a release.
They have a row per Ruby a Release carries: 3.3.3 from 0.13.0 to 0.17.1,
3.3.14 on 0.17.2, and on 0.18.0 one for 3.3.14 and one for 4.0.10. When the
target has no Release (none declared, and the canister doesn't report one),
or 0.18.0 without `ruby:`, the Installer checks against every row it could
be, and a linked version that differs between them names each.

`install` also reads the `.rb` files of the gems it is about to send, and
when one requires `ripper` on a target that doesn't link it (`full` on Ruby
4.0, and `minimal`), says so on an `unlinked:` line: that file raises
`LoadError` if it is loaded. It is not a `warning:`, so `--strict` doesn't
refuse it: the require may sit on a path the app never takes. Current Haml,
IRB and ViewComponent use `prism` instead.

### Linked gems on `full`

`full` links 26 C extensions, named by require name: `bigdecimal`,
`cgi/escape`, `continuation`, `coverage`, `date_core`, `digest` and
`digest/*`, `etc`, `fcntl`, `json/ext/generator`, `json/ext/parser`,
`monitor`, `nkf`, `objspace`, `openssl`, `pathname`, `psych`,
`rbconfig/sizeof`, `ripper`, `stringio`, `strscan`, `zlib`. Each maps to a
gem by its first segment (`json/ext/parser` to `json`), and `date_core` to
`date`; a locked gem of one of those names is skipped.

`full` on Ruby 4.0 (0.18.0 on) links 23: the same but `nkf`, `pathname`
and `ripper`. `pathname` is part of Ruby 4.0 itself, so a locked
`pathname` and `set` are skipped there too ("part of Ruby 4.0.10"). 4.0's
`cgi.rb` is a stub that loads only `cgi/escape` (no `CGI.new`, `CGI::Cookie`
or `CGI::Session`), so on 4.0 `full` a locked `cgi` is a **partly linked
gem**: its Ruby files are sent and its extension left out, and its `cgi.rb`
comes before the stub on the load path. On 4.0 `minimal`, which links no
`cgi/escape`, it is refused as compiled. 4.0 ships no `ostruct`: lock it if
your app or a gem needs it. Its Ruby half (`json.rb`,
`psych.rb` …) is the module's own Ruby's, shipped in the module.

Where the list comes from: the canister reports it (`IC::LINKED_EXTENSIONS`,
from builder 0.14.0) when it already runs the target's Build and Release, and
the Installer uses that, printing a **drift** line if it differs from this
gem's table. Otherwise, and that is the usual case when you send gems first,
the canister runs the old module, so the Installer uses its table.

**What loads is the module's version, not the lock's.** Skipping a locked
`json 2.9.1` on 0.17.1 gives the Application the `json` Ruby 3.3.3 ships,
2.7.1, and `install` says so:

```
warning: json-2.9.1 is locked; full links json 2.7.1, which is what will load
note: monitor-0.3.0 is locked; full carries monitor as part of Ruby 3.3.3, not as a gem
```

The versions mirrored are ruby_wasm_builder's, from each Ruby's default
gemspecs:

| gem | Ruby 3.3.3 (0.13.0 to 0.17.1) | Ruby 3.3.14 (0.17.2) | Ruby 3.3.14 (0.18.0) | Ruby 4.0.10 (0.18.0) |
| --- | --- | --- | --- | --- |
| `bigdecimal` | 3.1.5 | 3.1.5 | 3.1.5 | 4.0.1 |
| `cgi` | 0.4.1 | 0.4.2 | 0.4.2 | (`cgi/escape` only: the lock's is sent) |
| `date` | 3.3.4 | 3.3.4 | 3.3.4 | 3.5.1 |
| `digest` | 3.1.1 | 3.1.1 | 3.1.1 | 3.2.1 |
| `etc` | 1.4.3 | 1.4.3 | 1.4.3 | 1.4.6 |
| `fcntl` | 1.1.0 | 1.1.0 | 1.1.0 | 1.3.0 |
| `json` | 2.7.1 | 2.7.2 | 2.7.2 | 2.18.3 |
| `nkf` | 0.1.3 | 0.1.3 | 0.1.3 | (not linked) |
| `openssl` | 3.2.0 | 3.2.4 | 4.1.0 | 4.1.0 |
| `pathname` | 0.3.0 | 0.3.0 | 0.3.0 | (part of Ruby) |
| `psych` | 5.1.2 | 5.1.2 | 5.1.2 | 5.3.1 |
| `stringio` | 3.1.1 | 3.1.1 | 3.1.1 | 3.2.0 |
| `strscan` | 3.0.9 | 3.0.9 | 3.0.9 | 3.1.6 |
| `zlib` | 3.1.1 | 3.1.2 | 3.1.2 | 3.2.3 |

On 0.18.0, `openssl` 4.1.0 runs on a trimmed OpenSSL 3.5.10: no DH, DSA,
3DES, the old or regional ciphers, SLH-DSA, CMS, OCSP or timestamping. The
Module record, when there is one, wins over every row.

`monitor`, `objspace`, `coverage`, `ripper`, `continuation` and
`rbconfig` are part of Ruby there, not gems: a lock that pins one gets a
`note:`, as does a linked gem the canister reports that this table lacks.

**`--strict`** (or `strict: true`) turns each `warning:` into a refusal (exit
2, nothing sent), and refuses an **assumed** target too: one no flag, config
or canister report names. A `note:` never refuses.

**Gems first, then the module.** A new setup file takes effect at the next
upgrade, **whatever module that upgrade brings**: the canister half boots
`/data/setup.rb` as it finds it. So to move a canister to a new Release,
`install` first (to the canister still running the old one), then upgrade to
the new module. This is guaranteed and has a spec.

## Checked on arrival

From 0.8.0 (protocol 7), `install` sends each file with its sha256, because base_modules 0.17.0 on, are able to check hashes in canister with `IC.sha256` and refuse the whole `install_put` call if any file doesn't match.
Nothing from a refused call is written. The report says so with a `check:`
line.

The canister keeps each complete version's sums in `/data/sums/`. When `install` finds a version already installed whose digest
differs from what the lock would send now, it prints a `note:` and keeps it
as it is: another Installer version may have prepared it differently (a
rewritten magic comment, say), or it changed.

## The canister's cycles

Every `install_put` and `install_commit` is an ingress message the canister
pays for when it arrives. A canister that runs out partway is left with the
calls before paid for and a half-sent version in `.partial`. From 0.8.2,
before its first call, `install` reads the canister's balance with
`icp canister status --json`. If that balance can't pay for every call and
still keep what its freezing threshold needs, `install` refuses (exit 2,
nothing sent) and says by how much to top up:

```
cycles: the canister has 40_000_000_000; this install's calls cost about 51_286_800_000 (14 calls, 20_200_000 bytes), and 2_592_000_000 must stay above its freezing threshold
refused: nothing was sent: the canister is 13_878_800_000 cycles short of this install: top it up by at least 13_878_800_000 cycles (icp canister top-up <canister> --amount 13878800000), or pass --no-cycles-check
```

The estimate uses the IC's fees for a 13-node application subnet: 5,000,000
per update message, 1,200,000 per ingress message and 2,000 per byte. It adds
a generous allowance for the canister half's work, 500 instructions per byte
and 50,000,000 per call, so it errs high. A `--dry-run` reports the same
estimate and warns instead of refusing. Only a controller can read the
balance. When `icp canister status` gives none, `install` says it didn't check
and sends. A run that sends no files isn't checked. `--no-cycles-check` skips
the check.

**The upgrade after the install.** `deploy` and `install --upgrade` send the
install, then upgrade. From 0.9.4 they count the upgrade too, whenever there
will be one, and refuse before sending anything when the canister can't pay
for both. Before 0.9.4, a refused upgrade left the install sent, its
generation pending on the old module. The upgrade costs:

- **the module's upload:** `icp deploy` uploads it in 1 MiB chunks, each an
  ingress message the canister pays for (2,000 cycles a byte), then calls
  `install_chunked_code`. A refused upgrade still pays for this: about 52
  billion cycles for a 26 MB `full` module.
- **install_code's instructions, in hand:** before `install_code` starts,
  the IC takes the cost of its whole instruction limit, 300 billion
  instructions at 1 cycle each, and gives back what the upgrade doesn't
  use. So the canister needs about 300 billion above its freezing reserve
  after the upload, although a real upgrade spends far less.

```
cycles: the canister has 200_000_000_000; this install's calls cost about 1_156_100_000 (3 calls, 395_000 bytes), and 2_592_000_000 must stay above its freezing threshold
cycles: the upgrade after it uploads the module (26_000_000 bytes, 25 chunks) for about 52_161_200_000, and install_code needs 300_005_000_000 in hand before it starts (its 300_000_000_000 instructions, prepaid; what the upgrade doesn't use comes back)
refused: nothing was sent: the canister is 155_914_300_000 cycles short of this install and the upgrade after it: top it up by at least 155_914_300_000 cycles (icp canister top-up <canister> --amount 155914300000), or pass --no-cycles-check
```

The module's size is the packed module's (`--out`, else `packed_module:`);
when it can't be read, 32 MB is assumed and the line says so.

**Room left after the upgrade.** After a boot, the builder's reseed calls
`raw_rand`, and an outgoing call needs more room above the freezing
threshold than an ingress message does. On the Rails quickstart it was
refused at about 55 B above the threshold and went through at about 95 B.
Until it goes through, nothing that draws randomness works (`juggalo_icp`
answers 503). From 0.9.5 the check warns when the upgrade would leave less
than 100 B above the threshold, and gives the top-up. When the canister's
Module record names another Ruby series than the target, the warning counts
the threshold doubled: a 3.3 → 4.0 upgrade took that canister from 333 MB to
633 MB, and its threshold from about 281 B to about 511 B. The figure comes
before what the upgrade's boot spends, so leave more.

If an upgrade is refused anyway after the install was sent (a Candid break,
say), `deploy` says that the new generation is pending on the module the
canister runs now. Run `deploy` again once the cause is dealt with: install
sends nothing new. Or step back with `rollback <canister> <running
generation>`, which from 0.9.4 accepts the running generation when another
is pending, so that a later upgrade of the old module loads what it ran.

## Verifying a boot

The canister half wraps `require` and records each error that escapes an
outermost `require` from an installed gem (name, version, the error's first
line; at most 50 a boot). A gem's own `rescue LoadError` around an optional
require is nested, so it is not recorded; an Application that rescues
`LoadError` itself for a deliberately optional gem will see it listed.
`status` prints them as `load failure:`.

**The Boot outcome.** Only the Application knows where its boot ends, and
what failed it: an error something rescued, such as TZInfo's `require
"tzinfo/data"`, still escapes a `require`, and an error that isn't a
`require`'s is never recorded. So the Application can say how its boot
ended, once, at its end:

```ruby
APP = MyBoot.run                                            # rescues, and keeps the error
RubyWasmIcInstaller::Canister.boot_finished(MyBoot.error)   # nil when it booted
```

`installed` then reports `boot` (protocol 4), and the load failures read
by it:

| Boot outcome | `status` and `verify` show | `verify` and `--upgrade` fail on |
| --- | --- | --- |
| booted | `boot: booted`, and each load failure as `rescued during boot:` | the `verify:` names only |
| failed | `boot: failed <class>: <message>`, and each load failure as `before the failure:` | the boot's error |
| not reported | `load failure:`, as before; `status` says how to report it | each load failure |

Nothing is recorded after `boot_finished`: a failing `require` while
answering a call is that call's error, not the boot's. An Application whose
boot can raise should rescue it, as a raise at `app.rb`'s top level traps
the install or upgrade, and the Installer's methods with it.

`verify` goes further: it calls `install_verify` (a query, so it changes
nothing) with the names in `verify:`, which `require`s each on the canister
and answers `ok` or the error. It takes names, never code. `verify-init`
writes a first list: the require name each locked gem's gemspec points at
(`autorequire`, else a file named for the gem under its `require_paths`),
from the gemspec's file list alone, with no gem code run; it names the gems it
found nothing for.

**What a `verify` call costs.** `install_verify` is one query, and a query
may spend 5 B instructions. A name the boot already loaded costs almost
nothing; one it did not pays for its first `require`, about 0.84 B for Rack
(ruby_wasm_builder's W47). A list naming several gems the boot did not load
can pass the limit, and that shows as a failed call, not a `FAIL` row: keep
`verify:` to what `app.rb` requires at boot, or split a long list across
config files run with `--config`.

`install --upgrade` sends, runs `icp deploy <canister> --mode upgrade`, and
verifies, exiting 1 if anything failed to load. A CI job can filter on
`Gemfile*` and pass `--upgrade` only then. `icp deploy` builds and installs
the project's module as well, so the new module lands in the same step.

**An upgrade that breaks the interface.** `icp deploy --mode upgrade` checks
the new module's Candid interface against the installed one and stops at a
breaking change (a method removed, or a type that no longer fits) unless
given `--yes`. `install --upgrade`, `rollback --upgrade` and `deploy` never
pass `--yes` on their own: they stop with nothing upgraded, print what
icp-cli's check named and, when they can read both interfaces (the installed
`candid:service` and the `.did` beside `packed_module:`), every method the
installed one has that the packed one lacks, since icp-cli names only the
first. If the break is meant, run the same command again with
`--allow-breaking`: it prints the same lines, then runs `icp deploy` again
with `--yes`, for that upgrade only. The Rake tasks don't pass it, so a
breaking upgrade is always a choice made on the command line.

**Stopping first.** From ruby_wasm_builder 0.16.0 a canister refuses an
upgrade while a handler that awaits another canister is parked, and `icp
deploy` stops the canister before it upgrades it, so the upgrade waits for
those handlers (at most a call's bounded wait, 300 s by default). Every
upgrade the Installer makes goes through `icp deploy`. Until the IC's
`raw_rand` reseeds the canister, a few rounds after the boot, `SecureRandom`
refuses in updates as well as queries.

## Commands

```
ruby_wasm_ic_installer install CANISTER [--lock Gemfile.lock] [--dry-run] [--upgrade [--allow-breaking]] [icp options]
ruby_wasm_ic_installer status  CANISTER [icp options]
ruby_wasm_ic_installer verify  CANISTER [icp options]
ruby_wasm_ic_installer verify-init [--lock Gemfile.lock] [--yes]
ruby_wasm_ic_installer prune   CANISTER [--dry-run] [icp options]
ruby_wasm_ic_installer rollback CANISTER [GENERATION] [--dry-run] [--upgrade [--allow-breaking]] [icp options]
ruby_wasm_ic_installer setup   APP_DIR  [--yes | --check]
ruby_wasm_ic_installer pack    APP_DIR  [--out WASM | --did | --fetch]
ruby_wasm_ic_installer deploy  CANISTER [--lock Gemfile.lock] [--out WASM] [--cycles N] [--force] [--allow-breaking] [icp options]
ruby_wasm_ic_installer secrets set    CANISTER NAME [--from-env VAR] [icp options]
ruby_wasm_ic_installer secrets remove CANISTER NAME [icp options]
```

`CANISTER` is the canister's name in your `icp.yaml`, or its principal. icp
options pass through to `icp canister call`: `-e/--environment`,
`-n/--network`, `--identity`, `--project-root` (icp's
`--project-root-override`) and `--icp PATH`. Other options: `--cache DIR`,
`--budget BYTES`, `--build`, `--release`, `--config PATH`, `--strict`.

An icp-cli error (a project that will not load, say, or a missing file icp
reads) is printed as icp-cli's own message under a header saying so, so it does
not look like an Installer fault.

Every call goes through `icp canister call <canister> <method> --args-file
<file> --args-format bin -o hex`, so it needs [icp-cli](https://cli.internetcomputer.org)
1.6 or later. The gem encodes and decodes its few Candid types itself; it
holds no keys and picks no network.

Exit status: 0 done, 1 refused (by the canister, or by `setup`'s questions) or
a verify that failed, 2 a usage error, a gem it cannot install, or a gem the
target refuses.

## Limits

- **Pure Ruby only.** A gem with a C extension reaches a canister only linked
  into its Base Module.
- **Gems from a gem server only;** a `git` or `path` source in the lock is
  refused.
- **A single file larger than one call** (about 2 MB) cannot be sent.
- **The cycles estimate assumes a 13-node subnet.** On a larger subnet the
  fees scale with the node count (a 34-node subnet costs about 2.6 times as
  much). An estimate that's too low can still leave an install half-sent.
  The upgrade's 300 billion instructions are the IC's limit for
  `install_code` on an application subnet as of December 2026.
- **ruby_wasm_builder 0.13.0 or later.** For an older Base Module, use
  ruby_wasm_ic_installer 0.3.x.
- **The encoding check runs on your machine's Ruby,** which knows the same
  encodings as the canister's Ruby 3.3.
- **Two halves, one version.** The canister half is vendored into the
  Application, so it can be older than this gem. `installed` reports a
  `protocol` number (3 from 0.3.0, 4 from 0.5.0, 5 from 0.6.0, 6 from
  0.7.0, 7 from 0.8.0). Against protocol 6 it installs as 0.7.x did, sending
  no sha256, and asks you to re-run `setup`. Against protocol 5 it installs as 0.6.0 did, keeps no secrets, and
  says the canister half carries no Boot Manifest. Against
  protocol 4 the Installer installs gems but no Application, and records no
  generations that ran, so `prune` keeps only what the running and pending
  setups name and `rollback` is refused. Against protocol 3 the
  Installer reads no Boot outcome and `status` asks you to re-run `setup`.
  Against protocol 2 it still installs, from its own table of linked
  extensions, and `status` asks you to re-run `setup`; against protocol 1 it still installs, says the canister half
  reports no Build and no load failures, and `verify` asks you to re-run
  `setup`.
- **Every upgrade uploads the whole module again.** icp-cli 1.9.0's `icp
  deploy` installs without comparing module hashes, and the Installer can't
  upgrade from stored chunks through icp-cli. Installing the Application takes
  its code out of the module, not that upload out of each change.

## Development

```bash
bundle install
bundle exec rake          # every spec on MRI, no network; fails below 95% line coverage (CI: Ruby 3.3, 3.4 and 4.0)

# to run e2e a local ic network must be running
E2E_BASE=<path-to-wasm-release>/ruby-3.3-wasm32-unknown-icp-<full-or-minimal>-<version>.wasm E2E_PACKER=$PWD/<path-to-packer>packer-<version> bundle exec rake e2e      # the end-to-end spec on a local icp-cli network

```

The specs run the real canister half on MRI over a temporary `/data`, behind
the same seam the command uses to call icp-cli, with real `.gem` files built
by the specs and a stand-in for ruby_wasm_builder's `IC`. The Candid encoder
is held byte for byte to what `@dfinity/didc` encodes for the same values
(`spec/fixtures/didc-vectors.json`).

`rake e2e` needs `E2E_BASE` (a published Base Module, 0.13.0 or later; 0.17.0
or later for the checks on arrival, which it then asserts) and
`E2E_PACKER` (that Release's unpacked packer), icp-cli as `icp` or `E2E_ICP`,
and rubygems.org. It runs `setup` on a Roda Application, packs and deploys it,
installs Rack, Roda and the two `ruby_wasm_ic` gems from a real lock, upgrades,
serves a page through them, and checks that a second install sends nothing.
If icp-cli cannot fetch its network launcher, download it by tag from
`dfinity/icp-cli-network-launcher`'s releases and set
`ICP_CLI_NETWORK_LAUNCHER_PATH`. Its network runs on a free port (or
`E2E_PORT`), so another project's network on 8000 can stay up.

## Versions

See [CHANGELOG.md](CHANGELOG.md): what each version changes, the builder
Releases it knows, and its protocol.

MIT licensed.
