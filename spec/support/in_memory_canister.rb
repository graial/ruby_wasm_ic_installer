# frozen_string_literal: true

# A canister held in memory behind the Runner seam (W29, Q13 and Q18): the
# real canister half, on MRI, over a temporary IC::DATA_DIR. It decodes each
# call's Candid as the canister's Codec would hand it to a handler (records
# as Symbol-keyed Hashes), calls the handler, and encodes the reply, so the
# off-chain half is exercised end to end with no icp-cli and no network.
#
# Like the IC, a call that refuses changes nothing: the data directory is
# restored from a copy taken before the call. A message over 2 MiB is refused
# before it runs, as at ingress. `upgrade!` boots the canister half again
# with a fresh $LOAD_PATH, as a new heap would.
class InMemoryCanister
  C = RubyWasmIcInstaller::Candid
  INGRESS_LIMIT = 2 * 1024 * 1024

  attr_reader :dir, :calls, :deploys

  # What the canister reports of its module, as the builder does from 0.14.0
  # (IC::BUILD, IC::RELEASE, IC::LINKED_EXTENSIONS); nil reports nothing.
  # `protocol_one!` answers as the 0.1.x canister half did: no new fields, no
  # install_verify. `protocol_two!` answers as 0.2.x's did: no `linked`.
  # `protocol_three!` answers as 0.3.x and 0.4.x's did: no `boot`.
  # `protocol_four!` answers as 0.5.x's did: no `history`.
  # `protocol_five!` answers as 0.6.x's did: no Boot Manifest fields.
  # `protocol_six!` answers as 0.7.x's did: no verifies or digests, and
  # install_put takes no sha256.
  attr_accessor :build, :release, :linked

  # What `icp canister metadata <canister> rbicp:build` prints: the
  # module's record (JSON), or nil, as for a module before 0.15.0.
  attr_accessor :record

  def metadata(name) = name == "rbicp:build" ? @record : nil

  # What `icp canister status` reports as the installed module's hash (hex), or nil.
  attr_accessor :module_hash

  # What `icp canister status` reports of the balance (Cycles::Status), or
  # nil, as when the caller is not a controller.
  attr_accessor :cycles_status

  def protocol_one! = @protocol = 1
  def protocol_two! = @protocol = 2
  def protocol_three! = @protocol = 3
  def protocol_four! = @protocol = 4
  def protocol_five! = @protocol = 5
  def protocol_six! = @protocol = 6

  def initialize(dir)
    @dir = dir
    @calls = []
    @deploys = 0
    @fail_after = nil
    RubyWasmIcInstaller::Canister.data_dir = dir
    upgrade!
  end

  # The next `n` calls succeed, and the one after raises as a lost call would.
  def fail_after(n) = @fail_after = n

  # `icp deploy --mode upgrade`: the module is installed again, so it boots.
  def deploy(**)
    @deploys += 1
    upgrade!
  end

  def upgrade!
    @base_load_path ||= $LOAD_PATH.reject { _1 == "/app" }
    $LOAD_PATH.replace(["/app", *@base_load_path])
    RubyWasmIcInstaller::Canister.boot!
  end

  def call(method, args, query: false)
    @calls << [method, args.bytesize, query]
    if @fail_after
      raise RubyWasmIcInstaller::Runner::CallError, "#{method}: the connection was lost" if @fail_after.zero?

      @fail_after -= 1
    end
    raise RubyWasmIcInstaller::Runner::CallError, "#{method}: message larger than the max allowed" if args.bytesize > INGRESS_LIMIT

    values = C.decode(args)
    snapshot = File.join(File.dirname(@dir), "snapshot")
    FileUtils.rm_rf(snapshot)
    FileUtils.cp_r(@dir, snapshot)
    begin
      reply(method, handle(method, values))
    rescue IC::Refusal => e
      FileUtils.rm_rf(@dir)
      FileUtils.mv(snapshot, @dir)
      raise RubyWasmIcInstaller::Runner::CallError.new("#{method}: refused: #{e.message}", refusal: e.message)
    end
  end

  private

  def handle(method, values)
    case method
    when "install_put"
      files = values.first.map do |r|
        f = C.record(r, :path, :body)
        sum = r[C.idl_hash(:sha256)]
        raise ArgumentError, "install_put takes no sha256 before protocol 7" if sum && @protocol
        f.merge(sha256: sum)
      end
      install_put(files)
    when "install_commit"
      r = C.record(values.first, :gems, :setup)
      r[:setup] &&= C.record(r[:setup], :generation, :load_paths, :application)
      install_commit(r)
    when "install_remove" then install_remove(values.first)
    when "install_secret_put"
      raise ArgumentError, "no method install_secret_put" if @protocol && @protocol < 6

      install_secret_put(values.first.map { |r| C.record(r, :path, :body) })
    when "install_secret_remove"
      raise ArgumentError, "no method install_secret_remove" if @protocol && @protocol < 6

      install_secret_remove(values.first)
    when "install_verify"
      raise ArgumentError, "no method install_verify" if @protocol == 1

      install_verify(values.first)
    when "installed" then installed.merge(build: build, release: release, linked: linked)
    else raise ArgumentError, "no method #{method}"
    end
  end

  def reply(method, value)
    return C.text_arg(value) unless %w[installed install_verify].include?(method)
    return verify_reply(value) if method == "install_verify"

    opt = ->(n) { n.nil? ? "\x00".b : "\x01".b + C.nat64_value(n) }
    opt_text = ->(t) { t.nil? ? "\x00".b : "\x01".b + C.text_value(t) }
    fields = [["running", C.sleb(1)], ["pending", C.sleb(1)], ["gems", C.sleb(2)], ["partial", C.sleb(2)],
              ["load_paths", C.sleb(2)], ["running_paths", C.sleb(2)]]
    values = { "running" => opt.(value[:running]), "pending" => opt.(value[:pending]),
               "gems" => C.texts_value(value[:gems]), "partial" => C.texts_value(value[:partial]),
               "load_paths" => C.texts_value(value[:load_paths]),
               "running_paths" => C.texts_value(value[:running_paths]) }
    unless @protocol == 1
      fields += [["protocol", C.sleb(C::NAT64)], ["build", C.sleb(3)], ["release", C.sleb(3)],
                 ["load_failures", C.sleb(2)]]
      values.merge!("protocol" => C.nat64_value(@protocol || value[:protocol]), "build" => opt_text.(value[:build]),
                    "release" => opt_text.(value[:release]), "load_failures" => C.texts_value(value[:load_failures]))
    end
    unless @protocol && @protocol < 3
      fields << ["linked", C.sleb(4)]
      values["linked"] = value[:linked].nil? ? "\x00".b : "\x01".b + C.texts_value(value[:linked])
    end
    unless @protocol && @protocol < 4
      fields << ["boot", C.sleb(3)]
      values["boot"] = opt_text.(value[:boot])
    end
    six = @protocol.nil? || @protocol >= 6
    seven = @protocol.nil?
    unless @protocol && @protocol < 5
      fields += [["history", C.sleb(6)], ["applications", C.sleb(2)], ["application", C.sleb(3)],
                 ["running_application", C.sleb(3)]]
      values.merge!("applications" => C.texts_value(value[:applications]), "application" => opt_text.(value[:application]),
                    "running_application" => opt_text.(value[:running_application]))
      values["history"] = C.leb(value[:history].size) + value[:history].map do |h|
        ran_values = { "generation" => C.nat64_value(h[:generation]), "build" => opt_text.(h[:build]),
                       "release" => opt_text.(h[:release]), "boot" => opt_text.(h[:boot]),
                       "load_paths" => C.texts_value(h[:load_paths]), "application" => opt_text.(h[:application]) }
        ran_values.merge!("manifest" => opt_text.(h[:manifest]), "secrets" => C.texts_value(h[:secrets])) if six
        C.record_value(ran_values)
      end.join.b
    end
    if six
      fields += [["manifest", C.sleb(3)], ["env", C.sleb(2)], ["secrets", C.sleb(2)], ["shadowed", C.sleb(2)],
                 ["manifest_problems", C.sleb(2)], ["data", C.sleb(2)]]
      values.merge!("manifest" => opt_text.(value[:manifest]),
                    **%w[env secrets shadowed manifest_problems data].to_h { [_1, C.texts_value(value[_1.to_sym])] })
    end
    ran_fields = [["generation", C.sleb(C::NAT64)], ["build", C.sleb(3)], ["release", C.sleb(3)],
                  ["boot", C.sleb(3)], ["load_paths", C.sleb(2)], ["application", C.sleb(3)]]
    ran_fields += [["manifest", C.sleb(3)], ["secrets", C.sleb(2)]] if six
    ran = C.record_type(ran_fields)
    table = C.types(C.record_type(fields), "\x6e".b + C.sleb(C::NAT64), "\x6d".b + C.sleb(C::TEXT),
                    "\x6e".b + C.sleb(C::TEXT), "\x6e".b + C.sleb(2), ran, "\x6d".b + C.sleb(5))
    if seven
      fields += [["verifies", C.sleb(C::BOOL)], ["digests", C.sleb(2)]]
      values.merge!("verifies" => value[:verifies] ? "\x01".b : "\x00".b, "digests" => C.texts_value(value[:digests]))
      table = C.types(C.record_type(fields), "\x6e".b + C.sleb(C::NAT64), "\x6d".b + C.sleb(C::TEXT),
                      "\x6e".b + C.sleb(C::TEXT), "\x6e".b + C.sleb(2), ran, "\x6d".b + C.sleb(5))
    end
    body = C.record_value(values)
    C::MAGIC + table + C.leb(1) + C.sleb(0) + body
  end

  def verify_reply(lines)
    C::MAGIC + C.types("\x6d".b + C.sleb(C::TEXT)) + C.leb(1) + C.sleb(0) + C.texts_value(lines)
  end
end
