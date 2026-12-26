#!/usr/bin/ruby
# frozen_string_literal: true
require "minitest/autorun"
require_relative "../macOS/scripts/import-prebuilt-host-successor"
require_relative "../macOS/scripts/opensteamer-session-display-physical-trial"

class HostSuccessorContractTest < Minitest::Test
  Engine = OpenSteamerV91Cutover
  Successor = OpenSteamerHostSuccessor

  def setup
    @root = File.realpath(Dir.mktmpdir("successor-contract-", File.expand_path("..", __dir__)))
    @baseline = {
      "schema" => Successor::ReleaseContract::BASELINE_SCHEMA,
      "mode" => Successor::ReleaseContract::MODE, "sourceBuildProvenance" => "unestablished",
      "executableSHA256" => "1" * 64, "frameworkSHA256" => "2" * 64,
      "infoPlistSHA256" => "3" * 64, "executableCDHash" => "4" * 40,
      "designatedRequirement" => Engine::Pins::APPROVED_PREDECESSOR_REFERENCE_DESIGNATED_REQUIREMENT,
      "launchPlistSHA256" => Engine::Pins::LAUNCH_AGENT_SHA256,
      "copyManifest" => descriptor("baseline-manifest", "synthetic baseline manifest"),
      "bundleVerifier" => { "path" => Engine::Pins::TOOLING_ROOT + "/macOS/scripts/verify-beluga-host-bundle.sh",
                            "sha256" => "e8a486a8e7360e5d3c8517e237e046fc21b3ccc2a3eb5e14ccd5d40135742e0c" },
      "observerDirectory" => Engine::Pins::OBSERVER_EVIDENCE
    }
    @profile = {
      "schema" => Successor::ReleaseContract::PROFILE_SCHEMA,
      "namespace" => "host-fixture-001",
      "source" => { "commit" => "a" * 40, "tree" => "b" * 40,
                    "branch" => "fixture/source", "upstream" => "origin/fixture/source" },
      "candidate" => {
        "appPath" => @root + "/Beluga Host.app", "executableSHA256" => "6" * 64,
        "frameworkSHA256" => "7" * 64, "infoPlistSHA256" => "8" * 64,
        "executableCDHash" => "9" * 40, "frameworkCDHash" => "a" * 40,
        "copyManifest" => descriptor("candidate-manifest", "synthetic candidate manifest"),
        "buildEvidence" => descriptor("build-evidence", "synthetic reviewed build evidence")
      },
      "reference" => { "path" => @root + "/reference", "sha256" => Engine::Pins::APPROVED_PREDECESSOR_REFERENCE_SHA256 },
      "launchSnapshot" => { "path" => @root + "/launch.plist", "sha256" => Engine::Pins::LAUNCH_AGENT_SHA256 }
    }
  end

  def teardown
    FileUtils.remove_entry_secure(@root)
  end

  def descriptor(name, bytes)
    path = File.join(@root, name)
    File.write(path, bytes)
    File.chmod(0o600, path)
    { "path" => path, "sha256" => Digest::SHA256.hexdigest(bytes) }
  end

  def contract
    @profile["baseline"] = descriptor("baseline.json", JSON.generate(@baseline))
    @attestation ||= {
      "schema" => Successor::ReleaseContract::BUILD_SCHEMA,
      "review" => "independently-reviewed-source-build",
      "sourceCommit" => @profile["source"]["commit"], "sourceTree" => @profile["source"]["tree"],
      "copyManifestSHA256" => @profile["candidate"]["copyManifest"]["sha256"],
      "buildLog" => descriptor("reviewed-build.log", "synthetic fixture build log")
    }.merge(@profile["candidate"].select { |key, _| %w[executableSHA256 frameworkSHA256 infoPlistSHA256 executableCDHash frameworkCDHash].include?(key) })
    @profile["candidate"]["buildEvidence"] = descriptor("reviewed-build.json", JSON.generate(@attestation)) if @profile["candidate"]["buildEvidence"]
    @profile_descriptor = descriptor("profile.json", JSON.generate(@profile))
    Successor::ReleaseContract.new(@profile_descriptor["path"], @profile_descriptor["sha256"])
  end

  def rejects(pattern, &block)
    assert_match(pattern, assert_raises(Engine::Failure, &block).message)
  end

  def in_child(body)
    value = contract
    entry = File.expand_path("../macOS/scripts/import-prebuilt-host-successor.rb", __dir__)
    code = <<~RUBY
      require #{entry.inspect}
      E = OpenSteamerV91Cutover
      S = OpenSteamerHostSuccessor
      c = S::ReleaseContract.new(#{value.profile_path.inspect}, #{value.profile_sha.inspect})
      #{body}
    RUBY
    output, result = Open3.capture2e("/usr/bin/ruby", "-e", code)
    assert result.success?, output
    JSON.parse(output)
  end

  def controller_subprocess(mode, *arguments)
    value = contract
    entry = File.expand_path("../macOS/scripts/opensteamer-host-v91-cutover-controller.rb", __dir__)
    Open3.capture3({ "OPENSTEAMER_V91_LAUNCHER_ATTESTATION" => nil },
                  "/usr/bin/ruby", "--disable-gems", entry, mode,
                  value.profile_path, value.profile_sha, *arguments)
  end

  def test_direct_controller_prints_exact_successor_tooling_contract_without_reload_warnings
    stdout, stderr, result = controller_subprocess("--print-successor-tooling-contract")
    assert result.success?, stderr
    assert_equal "fixture/source\norigin/fixture/source\n", stdout
    assert_empty stderr
  end

  def test_direct_successor_live_modes_require_launcher_before_any_host_probe
    %w[--verify-successor-cutover-preflight --trial-authorized-successor-display --execute-authorized-successor-cutover].each do |mode|
      stdout, stderr, result = controller_subprocess(mode, File.join(@root, "absent-capsule"), "c" * 64, "d" * 64)
      assert_equal 1, result.exitstatus, "#{mode}: #{stderr}"
      assert_empty stdout
      assert_equal "opensteamer-host-v91-cutover-controller: live V91 modes require the independently pinned launcher\n", stderr
    end
  end

  def test_contract_contains_only_release_specific_pins
    value = contract
    assert_equal Engine::Pins::RELEASE_KEYS.sort, value.pins.keys.sort
    refute value.pins.key?(:LIVE_APP)
    refute value.pins.key?(:LAUNCH_ARGUMENTS)
    refute value.pins.key?(:ROUTES)
    refute value.pins.key?(:TEAM_ID)
    assert value.frozen?
    assert value.pins.frozen?
    assert value.baseline.frozen?
  end

  def trial_client
    {"udid" => "00000000-0000000000000001", "build" => "1"}
  end

  def session_routes
    [ ["input", "opensteamer Virtual Microphone", "99", "com.elamin.opensteamer.virtual-microphone.input"],
      ["output", "Mac mini Speakers", "75", "BuiltInSpeakerDevice"],
      ["system", "Mac mini Speakers", "75", "BuiltInSpeakerDevice"] ].to_h do |type, name, id, uid|
      [type, JSON.generate({name: name, type: type, id: id, uid: uid})]
    end
  end

  def test_session_display_profile_separates_predecessor_and_candidate_and_pins_routes
    @profile.merge!("schema" => Successor::ReleaseContract::SESSION_DISPLAY_SCHEMA,
                    "candidateIdleDisplay" => "sole-apple-headless-1920x1080", "idleAudioRoutes" => session_routes, "trialClient" => trial_client)
    result = in_child(<<~RUBY)
      E::Pins.bind_contract!(c)
      puts JSON.generate([E::Pins.fetch(:LIVE_DISPLAY_MODE), E::Pins.candidate_idle_display_mode, E::Pins.fetch(:ROUTES)])
    RUBY
    assert_equal [Engine::Pins::LIVE_DISPLAY_MODE, Engine::Pins::HEADLESS_DISPLAY_MODE, session_routes], result
    @profile["idleAudioRoutes"]["system"] = @profile["idleAudioRoutes"]["system"].sub("75", "74")
    rejects(/system output device differs/) { contract }
    @profile["idleAudioRoutes"]["input"] = @profile["idleAudioRoutes"]["input"].sub("com.elamin.", "another.")
    rejects(/unrecognized input/) { contract }
    @profile["candidateIdleDisplay"] = "any-landscape"
    rejects(/unsupported candidate idle display/) { contract }
  end

  def test_session_replacement_requires_real_prior_evidence_and_both_headless_probes
    @profile.merge!("schema" => Successor::ReleaseContract::SESSION_REPLACEMENT_SCHEMA,
                    "candidateIdleDisplay" => "sole-apple-headless-1920x1080",
                    "predecessorIdleDisplay" => "sole-apple-headless-1920x1080",
                    "idleAudioRoutes" => session_routes, "trialClient" => trial_client)
    rejects(/committed transaction/) { contract }
    @profile["predecessorIdleDisplay"] = "portrait"
    rejects(/unsupported predecessor idle/) { contract }
    host = Engine::RealHost.new
    calls = []
    host.define_singleton_method(:current_display_mode) { raise "owned-display probe must not run" }
    host.define_singleton_method(:probe_headless_display!) { calls << :headless }
    host.define_singleton_method(:command!) { |*| raise "cannot set mode on a placeholder" }
    Engine::Pins.stub(:predecessor_idle_display_mode, Engine::Pins::HEADLESS_DISPLAY_MODE) do
      host.send(:restore_display_if_needed!)
      assert_equal Engine::Pins::HEADLESS_DISPLAY_MODE, host.send(:current_predecessor_display_mode)
      assert_equal [:headless], calls
      host.define_singleton_method(:probe_headless_display!) { raise Engine::Failure, "display still owned" }
      rejects(/still owned/) { host.send(:current_predecessor_display_mode) }
    end
  end

  def test_retained_commit_requires_matching_generation_manifest_and_terminal_states
    receipt = { "profile" => "e" * 64 }
    candidate = { "executableSHA256" => "a" * 64 }
    states = %w[BEGUN INPUTS_VERIFIED STOP_INTENT INSTALL_HOLDS_VERIFIED PREDECESSOR_STOPPED PREDECESSOR_HELD
                CANDIDATE_PUBLISHED CANDIDATE_BOOTSTRAPPED READY_VERIFIED COMMIT_INTENT CANDIDATE_COMMIT_IRREVERSIBLE COMMITTED_CANDIDATE]
    journal = "OPENSTEAMER_PAIRED_HOST_UPDATE_SUCCESSOR_#{receipt["profile"]}\n" +
              states.map { |s| "2026-11-29T19:16:21Z STATE #{s}\n" }.join
    shared = "pid=123\nnonce=#{'a' * 64}\ntarget=candidate\nselected=#{Engine::Pins::HEADLESS_DISPLAY_MODE}\n" +
             "candidate_executable_sha256=#{'a' * 64}\npayload_manifest_sha256=#{'b' * 64}\nhandoff_sha256=#{'c' * 64}\n"
    result = "result=pending-terminal\nterminal_required=CANDIDATE_COMMIT_IRREVERSIBLE,COMMITTED_CANDIDATE\n" + shared
    safety = "result=success-pending-terminal\nterminal_required=COMMITTED_CANDIDATE\npoint_of_no_return=CANDIDATE_COMMIT_IRREVERSIBLE\n" +
             shared + "route_monitor=RESULT notifications=0 teardown=clean input=com.elamin.opensteamer.virtual-microphone.input " +
             "output=BuiltInSpeakerDevice system=BuiltInSpeakerDevice\n"
    verify = Successor::ReleaseContract.method(:verify_session_commit!)
    assert verify.call(receipt, candidate, journal, result, safety)
    rejects(/journal/) { verify.call(receipt, candidate, journal.lines[0...-1].join, result, safety) }
    rejects(/journal/) { verify.call(receipt, candidate, journal.sub("READY_VERIFIED", "FAILED"), result, safety) }
    rejects(/predecessor result/) { verify.call(receipt, candidate, journal, result.sub("1920x1080", "1080x1920"), safety) }
    rejects(/proof differs/) { verify.call(receipt, candidate, journal, result, safety.sub("pid=123", "pid=124")) }
    rejects(/proof differs/) { verify.call(receipt, candidate, journal, result, safety.sub("notifications=0", "notifications=1")) }
  end

  def test_stability_requires_the_native_headless_probe
    host = Engine::RealHost.new
    host.define_singleton_method(:current_display_mode) { Engine::Pins::LIVE_DISPLAY_MODE }
    host.define_singleton_method(:probe_headless_display!) { raise Engine::Failure, "display still owned" }
    assert_equal Engine::Pins::LIVE_DISPLAY_MODE, host.send(:current_candidate_display_mode)
    rejects(/still owned/) { host.send(:current_candidate_display_mode, Engine::Pins::HEADLESS_DISPLAY_MODE) }
    rejects(/unsupported/) { host.send(:current_candidate_display_mode, "landscape") }
  end

  def test_physical_receipt_requires_both_cycles_real_screen_and_matching_routes
    trial = Engine::SessionDisplayPhysicalTrial
    executable_sha = "1" * 64
    routes = session_routes.transform_values do |raw|
      uid = JSON.parse(raw)["uid"]
      {"uid_hash" => Digest::SHA256.hexdigest(uid), "product_input" => uid.end_with?(".input")}
    end
    landscape = {"id" => 1, "active" => true, "main" => true, "vendor" => 0x756e6b6e,
                 "product" => 0x76697274, "serial" => 0, "logical" => [1920, 1080], "pixels" => [1920, 1080]}
    portrait = landscape.merge("id" => 2, "vendor" => 0x6f73, "product" => 0x1718, "serial" => 1,
                               "logical" => [810, 1440], "pixels" => [810, 1440])
    initial = {"display" => [landscape], "audio_routes" => routes, "display_owner_pids" => []}
    steps = [true, false, true, false].map.with_index do |connected, index|
      before, after = connected ? [trial::CONNECT, trial::DISCONNECT] : [trial::DISCONNECT, trial::CONNECT]
      {"action" => before, "ui_before" => [before], "ui_after" => [after], "audio_routes" => routes,
       "display" => [connected ? portrait : landscape], "display_owner_pids" => connected ? [200 + index] : [],
       "evidence_after_action" => %w[primary_media peer_connected ice_connected control_open media_ended].to_h { |key| [key, true] }}
    end
    counters = [1, 3].map { |n| %w[seq decoded presented contentChanges].to_h { |k| [k, n] }.merge("screenRequestID" => 1) }
    colors = [[255, 0, 0], [0, 255, 0], [0, 0, 255]].map { |rgb| {"mean_rgb" => rgb, "saturated_fraction" => 0.9} }
    shown = {"display" => [portrait], "audio_routes" => routes, "display_owner_pids" => [202]}
    presentation = {"show_request" => 1, "hide_request" => 2, "host_diagnostics" => counters, "device_center_samples" => colors,
                    "shown" => shown, "hidden" => shown}
    %w[capture_started capture_stopped challenge_advanced connected_after_hide].each { |flag| presentation[flag] = true }
    record = {"status" => "pass", "test" => "primary-device-display-cycle", "host_pid" => 123, "host_nonce" => "f" * 64, "iphone_udid" => trial_client.fetch("udid"),
              "ios_build" => trial_client.fetch("build"), "host_sha256" => executable_sha, "launch_label" => "test", "initial" => initial,
              "steps" => steps, "screen_presentation" => presentation}
    Engine::Pins.stub(:fetch, session_routes) do
      assert trial.verify_cycle!(record, executable_sha, "test", 123, "f" * 64, client: trial_client)
      [->(r) { r["host_pid"] += 1 }, ->(r) { r["host_nonce"] = "c" * 64 }, ->(r) { r["iphone_udid"] = "other" }, ->(r) { r["host_sha256"] = "2" * 64 },
       ->(r) { r["steps"].pop }, ->(r) { r["steps"][2]["display_owner_pids"] = [200] },
       ->(r) { r["initial"]["display_owner_pids"] = [234] }, ->(r) { r["screen_presentation"]["hidden"]["display_owner_pids"] = [199] }, ->(r) { r["steps"][2]["evidence_after_action"]["control_open"] = false },
       ->(r) { r["steps"][3]["display"][0]["product"] = 0x1718 }, ->(r) { r["initial"]["audio_routes"]["input"]["uid_hash"] = "f" * 64 },
       ->(r) { r["steps"][0]["display"][0]["logical"] = [1080, 1920] },
       ->(r) { r["steps"][2]["display"][0]["pixels"] = [1080, 1920] },
       ->(r) { r["steps"][1]["display"][0]["pixels"] = [810, 1440] }, ->(r) { r["screen_presentation"]["capture_stopped"] = false },
       ->(r) { r["screen_presentation"]["host_diagnostics"][1]["decoded"] = 1 },
       ->(r) { r["screen_presentation"]["device_center_samples"] = [colors[1]] * 4 }].each do |mutate|
        copy = JSON.parse(JSON.generate(record))
        mutate.call(copy)
        assert_raises(Engine::Failure) { trial.verify_cycle!(copy, executable_sha, "test", 123, "f" * 64, client: trial_client) }
      end
    end
  end

  def test_physical_pairing_allows_only_authenticated_viewer_modification
    trial = Engine::SessionDisplayPhysicalTrial
    success = Struct.new(:success?).new(true)
    date = lambda { |k,d| %(    "#{k}"<timedate>=0x#{(d + "\0").unpack1("H*")}  "#{d}\\000"\n) }
    first = "20260801120000Z"
    last = "20261129120000Z"
    baseline = date.call("cdat",first) + date.call("mdat",first) + %(    "acct"<blob>="item"\n)
    observe = lambda do |viewer,host = "host-record"|
      trial.physical_pairing!(runner: lambda do |args|
        assert_equal ["find-generic-password", "-s", Engine::PairingMetadata::SERVICE, "-a"], args[0...-1]
        [args.last == Engine::PairingMetadata::ACCOUNTS.last ? viewer : host, "", success]
      end)
    end
    old = observe.call(baseline)
    new_record = baseline.sub(date.call("mdat",first)) { date.call("mdat",last) }
    fresh = observe.call(new_record)
    assert trial.pairing_continuity!(old, old, authenticated: -> { raise })
    assert trial.pairing_continuity!(old, fresh, authenticated: -> { 1 })
    rejects(/lacks an authenticated/) { trial.pairing_continuity!(old, fresh, authenticated: -> { 0 }) }
    [observe.call(new_record, "changed-host"), observe.call(new_record.sub('="item"','="other"')),
     observe.call(new_record.sub(date.call("cdat",first)) { date.call("cdat",last) })].each do |tampered|
      rejects(/stable product pairing changed/) { trial.pairing_continuity!(old, tampered, authenticated: -> { 2 }) }
    end
    rejects(/stable product pairing changed/) { trial.pairing_continuity!(fresh, old, authenticated: -> { 2 }) }
    [new_record + date.call("mdat",last), new_record.sub("0x", "0x11"), new_record.sub(last, first), "missing dates"].each do |invalid|
      rejects(/metadata is malformed/) { observe.call(invalid) }
    end
    nonce = "f" * 64
    online = "#{trial::ONLINE}7 nonce=#{nonce}\n"
    event = trial::AUTHENTICATED + "\n"
    assert_equal 2, trial.authenticated_reconnects!(online + event * 2, 7, nonce)
    rejects(/outside its generation/) { trial.authenticated_reconnects!(event + online, 7, nonce) }
    rejects(/another host generation/) { trial.authenticated_reconnects!(online + online + event, 7, nonce) }
    rejects(/another host generation/) { trial.authenticated_reconnects!(online + event, 8, nonce) }
  end

  def test_physical_copy_is_bound_to_unique_transaction_report_manifest_and_file_inodes
    trial = Engine::SessionDisplayPhysicalTrial
    host = trial.new
    tx = File.join(@root, "physical-display-trial-20261129-1234-test")
    Dir.mkdir(tx, 0o700)
    app = File.join(tx, Engine::Pins.candidate_basename)
    exe = File.join(app, "Contents/MacOS/CaptureServer")
    FileUtils.mkdir_p(File.dirname(exe))
    File.write(exe, "fixture")
    report = File.join(tx, "phone-cycle.json")
    copy = {"transaction" => tx, "transactionIdentity" => host.send(:file_identity, tx),
            "appIdentity" => host.send(:file_identity, app), "executableIdentity" => host.send(:file_identity, exe),
            "manifestSHA256" => "a" * 64}
    assert_equal app, trial.trial_app!(@root, copy, report)
    rejects(/outside its trial/) { trial.trial_app!(@root, copy, File.join(@root, "phone-cycle.json")) }
    other = File.join(@root, "physical-display-trial-20261129-1235-test")
    Dir.mkdir(other, 0o700)
    rejects(/identity changed/) { trial.trial_app!(@root, copy.merge("transaction" => other), File.join(other,"phone-cycle.json")) }
    rejects(/outside its trial/) { trial.trial_app!(@root, copy.merge("transaction" => File.join(@root,"sealed-host-capsule")), report) }
    capsule = Struct.new(:payload).new({"candidateAppCopyManifestSHA256" => "b" * 64})
    rejects(/manifest binding changed/) { trial.verify_trial_copy!(capsule, @root, copy, report, published: true) }
    File.rename(exe, exe + ".old")
    File.write(exe, "fixture")
    rejects(/identity changed/) { trial.trial_app!(@root, copy, report) }
  end

  def test_trial_plist_and_private_evidence_have_distinct_directories_on_the_internal_volume
    host = Engine::SessionDisplayPhysicalTrial.new
    host.instance_variable_set(:@transaction, @root)
    bytes = "verified launch fixture"
    host.send(:stage_native_launch_plist!, bytes)
    staged = host.instance_variable_get(:@trial_plist)
    dir = File.dirname(staged)
    assert_equal File.realpath(Engine::Util.capture!("/usr/bin/getconf", "DARWIN_USER_TEMP_DIR").strip), File.dirname(dir)
    assert_equal File.stat("/System/Volumes/Data").dev, File.stat(staged).dev
    assert_equal File.stat(@root).dev, File.stat(staged).dev
    refute_equal File.stat(@root).ino, File.stat(dir).ino
    refute staged.start_with?(@root + "/")
    refute dir.start_with?(Engine::Pins::ARTIFACT_ROOT + "/")
    assert_equal 0o700, File.stat(dir).mode & 0o777
    assert_equal 0o600, File.stat(staged).mode & 0o777
    assert host.send(:verify_native_launch_plist!)
    File.chmod(0o644, staged)
    assert_raises(Engine::Failure) { host.send(:verify_native_launch_plist!) }
    File.chmod(0o600, staged)
    File.write(staged, bytes + "modified")
    assert_raises(Engine::Failure) { host.send(:verify_native_launch_plist!) }
    File.write(staged, bytes)
    File.rename(staged, staged + ".original")
    File.write(staged, bytes)
    File.chmod(0o600, staged)
    assert_raises(Engine::Failure) { host.send(:remove_native_launch_plist!) }
    assert File.file?(staged)
    File.unlink(staged)
    File.rename(staged + ".original", staged)
    host.send(:remove_native_launch_plist!)
    refute File.exist?(dir)
    assert File.file?(File.join(@root, "baseline-manifest"))
  end

  def test_native_launch_logs_are_exclusive_and_archived_from_the_verified_descriptors
    trial = Engine::SessionDisplayPhysicalTrial.new
    trial.instance_variable_set(:@transaction, @root)
    plist = {"Label" => "fixture", "ProgramArguments" => ["/usr/bin/true"]}
    trial.send(:stage_launch_job!, plist)
    dir = trial.instance_variable_get(:@launch_directory)
    stdout = plist.fetch("StandardOutPath")
    stderr = plist.fetch("StandardErrorPath")
    assert_equal [File.join(dir, "trial.stdout"), File.join(dir, "trial.stderr")], [stdout, stderr]
    assert_equal [0o600, 0o600], [stdout, stderr].map { |path| File.stat(path).mode & 0o777 }
    File.write(stdout, "observed")
    File.write(stderr, "stderr")
    trial.instance_variable_set(:@trial_session, Struct.new(:size,:digest).new(8,Digest::SHA256.hexdigest("observed")))
    File.rename(stdout, stdout + ".original")
    File.write(stdout, "observed")
    File.chmod(0o600, stdout)
    rejects(/identity changed/) { trial.send(:archive_native_logs!) }
    File.unlink(stdout)
    File.rename(stdout + ".original", stdout)
    File.write(stdout, "modified")
    rejects(/changed before archiving/) { trial.send(:archive_native_logs!) }
    File.write(stdout, "observed after termination")
    File.write(File.join(@root, "trial.stdout"), "unrelated")
    File.chmod(0o600, File.join(@root, "trial.stdout"))
    rejects(/digest mismatch/) { trial.send(:remove_native_launch_plist!) }
    assert File.exist?(stdout)
    File.unlink(File.join(@root, "trial.stdout"))
    trial.send(:archive_native_logs!)
    trial.send(:remove_native_launch_plist!)
    refute File.exist?(dir)
    assert_equal "observed after termination", File.read(File.join(@root, "trial.stdout"))
    assert_equal "stderr", File.read(File.join(@root, "trial.stderr"))
  end

  def test_trial_watchdog_restores_on_parent_exit_and_releases_only_its_own_lock
    lock = File.join(@root, "trial.lock")
    Dir.mkdir(lock, 0o700)
    restored = File.join(@root, "restored")
    File.write(File.join(@root, "stop-intent.json"), "{}")
    ready_r, ready_w = IO.pipe
    worker = fork do
      ready_r.close
      Engine::Pins.stub(:fetch, lock) do
        trial = Engine::SessionDisplayPhysicalTrial.new
        trial.instance_variable_set(:@transaction, @root)
        trial.instance_variable_set(:@lock_identity, trial.send(:file_identity, lock))
        trial.define_singleton_method(:restore_original!) { File.write(restored, "restored") }
        trial.send(:start_restoration_watchdog!)
        ready_w.write("R")
        ready_w.close
        exit!(91)
      end
    end
    ready_w.close
    assert_equal "R", ready_r.read(1)
    ready_r.close
    _, status = Process.wait2(worker)
    assert_equal 91, status.exitstatus
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
    while File.exist?(lock) && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      sleep 0.02
    end
    assert_equal "restored", File.read(restored)
    refute File.exist?(lock)
  end

  def test_namespaces_and_headers_bind_exact_profile
    value = contract
    assert_includes value.pins.fetch(:V91_UPDATE_ROOT), "paired-host-updates-host-fixture-001"
    assert_includes value.pins.fetch(:V91_JOURNAL_HEADER), value.profile_sha
    refute_equal Engine::Pins::V91_ACTIVE_POINTER, value.pins.fetch(:V91_ACTIVE_POINTER)
  end

  def test_observed_baseline_cannot_claim_historical_source_build_proof
    @baseline["sourceBuildProvenance"] = "220f24"
    rejects(/independently reviewed/) { contract }
  end

  def test_observed_baseline_cannot_be_renamed_committed_receipt
    @baseline["mode"] = "COMMITTED_V91"
    rejects(/independently reviewed/) { contract }
  end

  def test_unknown_baseline_fields_rejected
    @baseline["terminal"] = "COMMITTED_V91"
    rejects(/fields differ/) { contract }
  end

  def test_launch_identity_cannot_be_changed
    @baseline["launchPlistSHA256"] = "0" * 64
    rejects(/launch contract/) { contract }
  end

  def test_signing_requirement_cannot_be_changed
    @baseline["designatedRequirement"] = "anchor trusted"
    rejects(/signing requirement/) { contract }
  end

  def test_arbitrary_verifier_is_not_accepted
    @baseline["bundleVerifier"]["path"] = @root + "/evil-verifier.sh"
    rejects(/reviewed tracked predecessor verifier/) { contract }
  end

  def test_predecessor_verifier_requires_exact_approved_path_and_digest_pair
    @baseline["bundleVerifier"]["sha256"] = "0" * 64
    rejects(/reviewed tracked predecessor verifier/) { contract }
    @baseline["bundleVerifier"]["sha256"] = "8975832e9db849d62b57a2ef25c604afd4e63a8dedd238d62536c01edbe27f20"
    rejects(/reviewed tracked predecessor verifier/) { contract }
    @baseline["bundleVerifier"]["path"] = Engine::Pins::TOOLING_ROOT + "/macOS/scripts/verify-opensteamer-media-v1-predecessor.sh"
    @baseline["bundleVerifier"]["sha256"] = "e8a486a8e7360e5d3c8517e237e046fc21b3ccc2a3eb5e14ccd5d40135742e0c"
    rejects(/reviewed tracked predecessor verifier/) { contract }
  end

  def test_historical_media_v1_predecessor_keeps_exact_bytes_and_strict_candidate_verifier
    path = Engine::Pins::TOOLING_ROOT + "/macOS/scripts/verify-opensteamer-media-v1-predecessor.sh"
    digest = "8975832e9db849d62b57a2ef25c604afd4e63a8dedd238d62536c01edbe27f20"
    assert_equal digest, Digest::SHA256.file(path).hexdigest
    @baseline["bundleVerifier"] = { "path" => path, "sha256" => digest }
    result = in_child(<<~'RUBY')
      E::Pins.bind_contract!(c)
      puts JSON.generate({ predecessor: E::Pins.fetch(:V90_BUNDLE_VERIFIER_SOURCE),
                           predecessorSHA256: E::Pins.fetch(:V90_BUNDLE_VERIFIER_SHA256),
                           toolingMode: E::Pins.fetch(:TOOLING_FILES)["macOS/scripts/verify-opensteamer-media-v1-predecessor.sh"],
                           candidate: E::Pins.candidate_verifier_relative, flags: E::Pins.candidate_verifier_flags })
    RUBY
    assert_equal path, result["predecessor"]
    assert_equal digest, result["predecessorSHA256"]
    assert_equal 0o755, result["toolingMode"]
    assert_equal "macOS/scripts/verify-beluga-host-bundle.sh", result["candidate"]
    assert_equal ["--media-integration-v1"], result["flags"]
  end

  def test_observer_helpers_cannot_be_substituted
    @baseline["observerDirectory"] = @root
    rejects(/trusted observer/) { contract }
  end

  def test_reference_cannot_be_changed
    @profile["reference"]["sha256"] = "0" * 64
    rejects(/compatibility reference/) { contract }
  end

  def test_installed_candidate_cannot_be_imported
    @profile["candidate"]["appPath"] = "/Applications/Beluga Host.app"
    rejects(/approved artifact root/) { contract }
  end

  def test_candidate_and_predecessor_cannot_be_identical
    @profile["candidate"]["executableSHA256"] = @baseline["executableSHA256"]
    rejects(/equals predecessor/) { contract }
  end

  def test_missing_candidate_evidence_rejected
    @profile["candidate"]["buildEvidence"] = nil
    rejects(/buildEvidence is missing/) { contract }
  end

  def test_missing_baseline_cannot_be_filled_by_unknown_receipt
    value = contract
    @profile["baseline"] = nil
    file = descriptor("incomplete.json", JSON.generate(@profile))
    rejects(/baseline is missing/) { Successor::ReleaseContract.new(file["path"], file["sha256"]) }
    assert value.baseline.fetch("sourceBuildProvenance") == "unestablished"
  end

  def test_baseline_evidence_change_rejected_before_any_live_probe
    value = contract
    File.write(@profile["baseline"]["path"], "changed")
    rejects(/digest mismatch/) { value.verify_baseline_evidence! }
  end

  def test_one_time_binding_preserves_invariant_pins
    result = in_child(<<~'RUBY')
      E::Pins.bind_contract!(c)
      again = begin; E::Pins.bind_contract!(c); false; rescue E::Failure; true; end
      puts JSON.generate({ again: again, app: E::Pins.fetch(:LIVE_APP), routes: E::Pins.fetch(:ROUTES),
                           predecessor: E::Pins.fetch(:V90_EXECUTABLE_SHA256), name: E::Pins.release_name })
    RUBY
    assert result["again"]
    assert_equal Engine::Pins::LIVE_APP, result["app"]
    assert_equal Engine::Pins::ROUTES, result["routes"]
    assert_equal @baseline["executableSHA256"], result["predecessor"]
    assert_equal @profile["namespace"], result["name"]
  end

  def test_late_binding_forbidden
    result = in_child(<<~'RUBY')
      E::Pins.fetch(:V90_EXECUTABLE_SHA256)
      failed = begin; E::Pins.bind_contract!(c); false; rescue E::Failure; true; end
      puts JSON.generate(failed)
    RUBY
    assert result
  end

  def test_successor_state_mapping_roundtrip_and_legacy_replay_rejection
    value = contract
    Engine::RealHost::JOURNAL_TRANSITIONS.values.flatten.uniq.each do |state|
      assert_equal state, value.state_in(value.state_out(state))
    end
    rejects(/legacy generation/) { value.state_in("COMMITTED_V91") }
    rejects(/legacy generation/) { value.state_in("ROLLED_BACK_EXACT_V90") }
  end

  def test_proof_record_mapping_does_not_rewrite_unrelated_evidence
    value = contract
    text = "result=pending-terminal\nterminal_required=V91_COMMIT_IRREVERSIBLE,COMMITTED_V91\ntarget=v91\noriginal_error=V91 fake COMMITTED_V91\n"
    external = value.record_out(text)
    assert_includes external, "target=candidate\n"
    assert_includes external, "original_error=V91 fake COMMITTED_V91\n"
    assert_equal text, value.record_in(external)
    rejects(/legacy target/) { value.record_in("target=exact-v90\n") }
  end

  def test_real_journal_roundtrip_preserves_graph_and_irreversibility
    result = in_child(<<~RUBY)
      E::Pins.bind_contract!(c)
      path = #{File.join(@root, "journal.log").inspect}
      File.write(path, E::Pins.fetch(:V91_JOURNAL_HEADER) + "\n")
      File.chmod(0600, path)
      h = E::RealHost.new
      h.instance_variable_set(:@journal, path)
      E::RealHost::SUCCESS_STATES.each { |state| h.journal!(state) }
      bytes = File.read(path)
      states = h.send(:parse_journal_bytes!, bytes)
      replay = begin; h.send(:parse_journal_bytes!, bytes.sub("COMMITTED_CANDIDATE", "COMMITTED_V91")); false; rescue E::Failure; true; end
      puts JSON.generate({ bytes: bytes, states: states, irreversible: h.irreversible_on_disk?, replay: replay })
    RUBY
    assert_equal Engine::RealHost::SUCCESS_STATES, result["states"]
    assert_includes result["bytes"], "STATE COMMITTED_CANDIDATE\n"
    refute_includes result["bytes"], "STATE COMMITTED_V91\n"
    assert result["irreversible"]
    assert result["replay"]
  end

  def test_original_coordinator_order_and_failures_with_bound_successor
    result = in_child(<<~'RUBY')
      E::Pins.bind_contract!(c)
      results = {}
      [nil, :verify_candidate_ready, :journal_irreversible_after_persist, :stop_route_monitor, :final_route_readback].each do |fault|
        host = E::FakeHost.new(fail_at: fault)
        error = begin; E::Coordinator.new(host, E::FakeCapsule.new).execute!; nil; rescue E::Failure => e; e.class.name; end
        results[fault || :success] = { states: host.states.map { |state| E::Pins.state_out(state) },
                                     rollback: host.events.count([:mutate, :rollback_exact_v90]), error: error }
      end
      puts JSON.generate(results)
    RUBY
    assert_equal "COMMITTED_CANDIDATE", result["success"]["states"].last
    assert_equal 1, result["verify_candidate_ready"]["rollback"]
    assert_equal "ROLLED_BACK_EXACT_PREDECESSOR", result["verify_candidate_ready"]["states"].last
    %w[journal_irreversible_after_persist stop_route_monitor final_route_readback].each do |fault|
      assert_equal 0, result[fault]["rollback"]
      assert_equal "COMMITTED_CANDIDATE_UNVERIFIED", result[fault]["states"].last
    end
  end

  def test_successor_staging_paths_and_history_do_not_match_consumed_v91_namespace
    result = in_child(<<~'RUBY')
      E::Pins.bind_contract!(c)
      token = "12345678-1234-4234-8234-123456789abc"
      root = "/Applications/.opensteamer-paired-#{E::Pins.release_name}-install-#{token}"
      h = E::RealHost.new
      h.instance_variable_set(:@token, token)
      h.instance_variable_set(:@staged_root, root)
      h.instance_variable_set(:@staged_app, File.join(root, "Beluga Host.app"))
      accepted = h.send(:verify_staged_install_layout!)
      h.instance_variable_set(:@staged_root, root.sub(E::Pins.release_name, "v91"))
      refused = begin; h.send(:verify_staged_install_layout!); false; rescue E::Failure; true; end
      history = E::RollbackHistory.new(root: E::Pins.fetch(:V91_UPDATE_ROOT), application_parent: "/Applications",
                                      launch_parent: File.dirname(E::Pins::LAUNCH_AGENT))
      puts JSON.generate({ accepted: accepted, refused: refused, paths: history.paths(token) })
    RUBY
    assert result["accepted"]
    assert result["refused"]
    assert result["paths"].all? { |path| path.include?(@profile["namespace"]) && !path.include?("v91") }
  end

  def test_importer_refuses_existing_or_installed_destination_before_operations
    importer = Successor::PrebuiltCapsuleImporter.new(contract)
    rejects(/already consumed/) { importer.import!(@root) }
    rejects(/installed\/runtime/) { importer.import!("/Applications/new-capsule") }
  end

  def test_payload_metadata_and_sidecar_roundtrip_without_build_or_launch
    result = in_child(<<~RUBY)
      E::Pins.bind_contract!(c)
      root = #{File.join(@root, "synthetic-capsule").inspect}
      FileUtils.mkdir_p(File.join(root, "v91-screen-oracle-handoff"))
      %w[v91-source-export-tree-manifest.txt v91-candidate-app-tree-manifest.txt v91-candidate-app-copy-manifest.txt].each do |name|
        File.write(File.join(root, name), "synthetic manifest")
      end
      importer = S::PrebuiltCapsuleImporter.new(c)
      importer.instance_variable_set(:@root, root)
      importer.instance_variable_set(:@tooling, { commit: "b" * 40, tree: "c" * 40,
        blobs: { "macOS/scripts/import-prebuilt-host-successor.rb" => "d" * 40 } })
      payload = importer.send(:make_payload, root)
      importer.send(:write_metadata!, payload)
      handoff = File.join(root, payload.fetch("handoffRelativePath"))
      E::Util.sidecar!(handoff, handoff + ".sha256", payload.fetch("handoffSHA256"), "fixture handoff")
      puts JSON.generate({ keys: payload.keys.sort, schema: payload["schema"], app: payload["candidateAppRelativePath"],
                           profile: payload["successorProfileSHA256"], manifest: JSON.parse(File.read(handoff)) })
    RUBY
    assert_equal (Engine::Pins::PAYLOAD_KEYS + %w[successorProfileSHA256 artifactBuildEvidenceSHA256 artifactBuildLogSHA256]).sort, result["keys"]
    assert_equal "opensteamer.prebuilt-host-successor-payload.v1", result["schema"]
    assert_equal "candidate/Beluga Host.app", result["app"]
    assert_equal @profile["candidate"]["executableSHA256"], result["manifest"]["candidateExecutableSHA256"]
  end

  def test_artifact_roots_and_case_or_firmlink_aliases_rejected_before_reads
    importer = Successor::PrebuiltCapsuleImporter.new(contract)
    ["/Applications", "/applications", "/applications/new-capsule", "/System/Volumes/Data/Applications/new-capsule",
     Engine::Pins::RUNTIME_ROOT, Engine::Pins::RUNTIME_ROOT.downcase + "/new-capsule", "/Volumes/t7"].each do |path|
      rejects(/approved artifact root/) { importer.import!(path) }
      rejects(/approved artifact root/) { Successor::Checks.artifact_path!(path, "input") }
    end
    alias_path = File.join(@root, "alias")
    File.symlink("/Applications", alias_path)
    rejects(/alias/) { importer.import!(alias_path + "/new-capsule") }
    refute File.exist?(File.join(alias_path, "new-capsule"))
  end

  def test_artifact_ancestor_inode_alias_rejected_before_content_reads
    real_lstat = File.method(:lstat)
    protected = File.stat("/Applications")
    fake = Struct.new(:dev, :ino) { def symlink?; false; end }.new(protected.dev, protected.ino)
    File.stub(:lstat, ->(path) { path == @root ? fake : real_lstat.call(path) }) do
      rejects(/aliases an installed/) { Successor::Checks.artifact_path!(@root + "/future", "destination") }
    end
  end

  def test_profile_and_descriptors_cannot_point_to_installed_aliases
    rejects(/approved artifact root/) { Successor::ReleaseContract.new("/applications/unread-profile", "0" * 64) }
    @profile["candidate"]["copyManifest"]["path"] = "/System/Volumes/Data/Applications/unread-manifest"
    rejects(/approved artifact root/) { contract }
  end

  def test_reviewed_build_attestation_rejects_every_source_and_artifact_mismatch
    contract
    %w[sourceCommit sourceTree executableSHA256 frameworkSHA256 infoPlistSHA256 executableCDHash frameworkCDHash copyManifestSHA256].each do |key|
      original = @attestation[key]
      @attestation[key] = "0" * original.length
      rejects(/build attestation differs/) { contract }
      @attestation[key] = original
    end
    @attestation["review"] = "imported-opaque-log"
    rejects(/independent source-build review/) { contract }
  end

  def test_build_log_and_attestation_bytes_remain_bound
    value = contract
    File.write(@attestation["buildLog"]["path"], "changed log")
    rejects(/digest mismatch/) { value.verify_candidate_evidence! }
    File.write(@profile["candidate"]["buildEvidence"]["path"], "opaque log")
    rejects(/digest mismatch/) { value.verify_candidate_evidence! }
  end

  def test_payload_cannot_substitute_other_valid_signed_candidate_or_review
    value = contract
    candidate = @profile.fetch("candidate")
    payload = { "successorProfileSHA256" => value.profile_sha,
                "artifactBuildEvidenceSHA256" => candidate["buildEvidence"]["sha256"],
                "artifactBuildLogSHA256" => @attestation["buildLog"]["sha256"],
                "candidateExecutableSHA256" => candidate["executableSHA256"],
                "candidateMediaFrameworkExecutableSHA256" => candidate["frameworkSHA256"],
                "candidateInfoPlistSHA256" => candidate["infoPlistSHA256"],
                "candidateAppCopyManifestSHA256" => candidate["copyManifest"]["sha256"] }
    identity = { "executableCDHash" => candidate["executableCDHash"], "mediaFrameworkExecutableCDHash" => candidate["frameworkCDHash"] }
    assert value.validate_payload_binding!(payload, identity: identity)
    payload.each do |key, original|
      rejects(/differs from approved/) { value.validate_payload_binding!(payload.merge(key => "0" * 64)) }
    end
    identity.each_key do |key|
      rejects(/code identity differs/) { value.validate_payload_binding!(payload, identity: identity.merge(key => "0" * 40)) }
    end
  end

  def test_successor_rollback_history_requires_exact_terminal_and_clean_monitor
    result = in_child(<<~RUBY)
      E::Pins.bind_contract!(c)
      transaction = #{File.join(@root, "rollback-proof").inspect}
      Dir.mkdir(transaction, 0700)
      states = %w[BEGUN INPUTS_VERIFIED STOP_INTENT INSTALL_HOLDS_VERIFIED V90_STOPPED V90_HELD V91_PUBLISHED V91_BOOTSTRAPPED ROLLBACK_STARTED V91_STOPPED FAILED_V91_ARCHIVED V90_RESTORED V90_BOOTSTRAPPED ROLLED_BACK_EXACT_V90]
      records = {
        "journal.log" => E::Pins.fetch(:V91_JOURNAL_HEADER) + "\n" + states.map { |s| "2026-09-30T00:00:00Z STATE " + E::Pins.state_out(s) + "\n" }.join,
        "rollback-result.txt" => E::Pins.record_out("result=pending-terminal\nterminal_required=ROLLED_BACK_EXACT_V90\npid=1\nnonce=" + "a" * 64 + "\ntarget=exact-v90\nselected=" + E::Pins.fetch(:LIVE_DISPLAY_MODE) + "\n"),
        "sticky-coreaudio-route-monitor.stdout" => E::Pins.fetch(:ROUTE_MONITOR_READY) + "\n" + E::Pins.fetch(:ROUTE_MONITOR_RESULT) + "\n",
        "sticky-coreaudio-route-events.log" => "", "sticky-coreaudio-route-monitor.stderr" => ""
      }
      records.each { |name, bytes| File.write(File.join(transaction, name), bytes); File.chmod(0600, File.join(transaction, name)) }
      history = E::RollbackHistory.new(root: File.dirname(transaction), application_parent: #{ @root.inspect }, launch_parent: #{ @root.inspect })
      history.send(:verify_terminal_proof!, transaction)
      failures = []
      mutations = [
        ["journal.log", records["journal.log"].sub(E::Pins.fetch(:V91_JOURNAL_HEADER), "OPENSTEAMER_PAIRED_HOST_UPDATE_V91")],
        ["journal.log", records["journal.log"].sub("ROLLED_BACK_EXACT_PREDECESSOR", "ROLLED_BACK_EXACT_V90")],
        ["rollback-result.txt", records["rollback-result.txt"].sub("exact-predecessor", "exact-v90")],
        ["sticky-coreaudio-route-events.log", "route changed\n"],
        ["sticky-coreaudio-route-monitor.stdout", E::Pins.fetch(:ROUTE_MONITOR_READY) + "\n"]
      ]
      mutations.each do |name, bytes|
        File.write(File.join(transaction, name), bytes)
        failures << (begin; history.send(:verify_terminal_proof!, transaction); false; rescue E::Failure; true; end)
        File.write(File.join(transaction, name), records.fetch(name))
      end
      puts JSON.generate(failures)
    RUBY
    assert_equal [true] * 5, result
  end
end
