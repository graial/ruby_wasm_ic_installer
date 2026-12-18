# ruby_wasm_ic_installer

Installs pure-Ruby gems into a deployed Ruby canister (packed by ruby_wasm_builder) through calls, so they live in the canister's `/data`, not in its packed Application.

## Language

### The module a canister runs

**Build**:
Which variant of ruby_wasm_builder's Base Module a canister runs: `minimal` or `full`.
_Avoid_: flavour, edition, Profile (the builder's own word for it)

**Release**:
The ruby_wasm_builder version a module was published as. `0.0.0` (a CI dry run's module) is not a Release.
_Avoid_: builder version

**Target**:
The Build, Release and Ruby series an install is for. When the module about to be installed has a Module record, the Target is what that record says, and every declared Build, Release or Ruby series must agree with it. Otherwise the Target is what the developer declared, or else what the canister reports, or else assumed `minimal`.
_Avoid_: environment, platform

**Ruby series**:
The major and minor version of the Ruby a Base Module carries (`3.3`, `4.0`). A Release may publish one Base Module per Build and Ruby series, and the developer picks the series, never a patch level.
_Avoid_: Ruby version (that is the patch level, such as `4.0.1`, which a Module record reports and nobody declares)

**Default series**:
The Ruby series assumed when none is declared, on a Release that publishes it. It belongs to the Installer's version, not to the Release, so changing `release:` never changes the Ruby series.
_Avoid_: default Ruby, recommended Ruby

**Module record**:
What a Base Module from Release 0.15.0 on records about itself, readable without booting it: its Build and Release, its Ruby version, its Linked extensions with their gems and versions, and its encodings.
_Avoid_: manifest, build info, pack metadata

**Known Releases**:
The range of Releases, from oldest to newest, whose facts the Installer's tables were checked against. It is declared as data, and the Installer's own version number doesn't encode it. A Target below the oldest is refused. A Target above the newest gets a warning, which strict mode turns into a refusal.
_Avoid_: supported versions, compatible builders

**Transition**:
A Target that differs from the Build, Release or Ruby series the canister runs now, until the canister is upgraded.

**Linked extension**:
A C extension compiled into a Build's module, named by its require name (`json/ext/parser`, `date_core`). A gem whose name a linked extension maps to is a **linked gem**.
_Avoid_: built-in, bundled extension

**Partly linked gem**:
A linked gem whose Ruby library the target doesn't carry, only a stub that loads the Linked extension (`cgi` on Ruby 4.0, whose `cgi.rb` loads only `cgi/escape`). Its Ruby files are sent and its extension is left out, so its own library shadows the stub.
_Avoid_: half-linked, stub gem

**Built-in gem**:
A gem whose code is compiled into the Ruby a Build carries, not linked in as an extension, such as Prism 0.19.0. `require` finds it, but a locked version of the gem with a C extension is still refused, because it is a different gem from the one that would load.
_Avoid_: bundled gem, default gem (Ruby's own words for other things)

**Drift**:
A difference between the Installer's table of Linked extensions and the list a canister running the Target reports.

### What happens to a locked gem

**Skip**:
Leaving a locked gem unsent because the Target already has it: as a Linked gem, or through a Stand-in.

**Stand-in**:
A pure-Ruby replacement for a gem the canister can't load. Either `ruby_wasm_ic_minimal` ships it, and the Installer Skips the gem, or the Application carries it, and the developer makes the gem an Excluded Gem.

**Excluded Gem**:
A locked gem the developer says the canister doesn't need, so the Installer neither sends nor refuses it.
_Avoid_: ignored gem, Canister Lock (the quickstart's word for a lock without them)

**Refuse**:
Stopping an install, before anything is sent, because of a gem the canister cannot load.

### What a canister loads

**Application**:
What ruby_wasm_builder's packer packs into a module under `/app`, with `app.rb` as its entry point. It is there before anything is installed.

**Declared Method**:
A method the Application's `ic-interface.rb` declares, as the packer's `--did` lists it: `http_gateway`'s two included, a Callee's methods not. The Base Module needs a **top-level method** of the same name for each (a private method of `Object`, which a `def` at the start of a line in a loaded file defines), and traps at install without one.
_Avoid_: endpoint, handler (a Server's word)

**Defined at boot**:
Said of a Declared Method the developer lists in `defined_at_boot:` because its top-level method is defined in a way `pack` can't read. `pack` takes it as defined; the Base Module still checks it.

**Installed Application**:
One folder of the icp project, outside the Application's folder, that the Installer sends whole into `/data` instead of the packer packing it, and that the Application loads at boot, as it loads its installed gems. For Rails it is the Rails root.
_Avoid_: app files, installed app

**Generation**:
A numbered setup naming the gem versions and the Installed Application a canister loads at its next boot. Numbers only rise. A generation **ran** once an upgrade booted it.
_Avoid_: deploy, release (a Release is the builder's)

**Rollback**:
A new Generation with the same contents as one that ran before. It changes neither the packed Application nor the Application's own data. It is refused when that Generation was resolved for another Build or Ruby series than the canister's, since what was Skipped there may not be linked here.

### What a canister sets up at boot

**Boot Manifest**:
What a canister sets up at every boot before its server starts, declared in `.ruby_wasm_ic_installer.yml`: its environment, its secrets, its load path, and the settings handed to the server. It names no server, so the server can be swapped and the Boot Manifest kept. The Installer carries it out, and makes no promise about what any server does with it.
_Avoid_: boot config, environment (alone), declared environment

**Drawn Secret**:
A secret the canister makes for itself at its first boot and keeps until it is removed or the canister is reinstalled. It belongs to no Generation, so a Rollback keeps it.
_Avoid_: generated secret, random key

**Provided Secret**:
A secret the developer names and sends to the canister on purpose, such as a Rails master key. It is kept out of git, logs and `status`, but not away from the subnet's node providers.
_Avoid_: credential, env secret

**Shadowed**:
Said of a name the Boot Manifest declares when a value is already in the canister's environment at boot (a canister environment variable): the existing value wins.

**Data path**:
A name the Boot Manifest gives to a file or folder of the app's own under `/data`, so packed and installed code find it by name. It may not be, or lie inside, one of the Installer's own paths.
_Avoid_: storage key, data dir (the whole of `/data`)

**Status visibility**:
Who may read what the Canister half reports about itself (`installed`): the canister's controllers, or anyone. Compiled with the Boot Manifest but not part of it, since it changes no boot.

**Manifest problem**:
Something the Installer could not set up at boot as the Boot Manifest asks, recorded while the boot goes on. It is not a Boot outcome, which only the app reports. A Provided Secret not yet sent is not one.
_Avoid_: boot error (that's the app's), manifest failure

**Server settings**:
The part of the Boot Manifest the Installer passes to the server unread. The server it is meant for checks it.
_Avoid_: server config

### The two halves

**Canister half**:
The part of the Installer vendored into an Application, which runs on the canister and answers its calls.
_Avoid_: server side, on-chain half

**Boot outcome**:
How the Application's boot ended, as the Application itself reports it: *booted*, *failed* (with the error), or *unreported* when the Application doesn't report it.
_Avoid_: boot result, boot status, health

**Protocol**:
The version of the Canister half's interface, which `installed` reports. It can be older than the Installer, because the Canister half is vendored.

**Checked on arrival**:
Said of a file whose bytes the Canister half hashed with `IC.sha256` when `install_put` brought them, and found to match the sha256 sent with them. A call with any file that doesn't match is refused whole. Only a module from Release 0.17.0 on can check.
_Avoid_: verified (that's `verify`, which requires names), validated

**Digest**:
The sha256 of a unit's sums: one `<sha256>  <path>` line per file, sorted by path. `installed` reports one for each complete gem version or Installed Application version all of whose files were Checked on arrival. It is not the Installed Application's own digest, which names its folder.
_Avoid_: checksum (the lock's, of a `.gem` file), hash
