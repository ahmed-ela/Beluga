# frozen_string_literal: true

# Reversible on-device verification. The production bundle and both of its launch
# plists remain in place. The sole worldwide host lock is never shared by the two
# processes. Only a successful physical trial followed by exact restoration
# publishes the receipt accepted by the separate production cutover.
module OpenSteamerV91Cutover
  class SessionDisplayPhysicalTrial < RealHost
    DOMAIN = "gui/501"
    RECEIPT = "verified-session-display-trial.json"
    CONNECT = "Connect to Paired Mac"
    DISCONNECT = "Disconnect Remote Mac"

    AUTHENTICATED = "[info] A fresh encrypted media rendezvous is ready for the paired iPhone"
    ONLINE = "[info] Worldwide paired-device availability is online pid="
    PAIRING_CONTINUITY = {"stablePairingAttributes" => true, "authenticatedPhysicalReconnects" => 2}.freeze

    # The signed host rewrites only the viewer's replay high-water mark before
    # sending an authenticated reconnect response. `security` returns attributes
    # only. Preserve every byte of both attribute records except that one date.
    def self.physical_pairing!(runner: nil)
      viewer = nil
      strict = PairingMetadata.observe!(runner: runner) do |account, bytes|
        viewer = bytes if account == PairingMetadata::ACCOUNTS.last
      end
      timestamp = lambda do |tag|
        lines = viewer.lines.select { |line| line.include?(%("#{tag}"<)) }
        date = /\A    "#{tag}"<timedate>=0x([0-9A-Fa-f]{32})  "(\d{14}Z)\\000"\n\z/.match(lines.first.to_s)
        Util.fail!("viewer pairing date metadata is malformed") unless lines.size == 1 && date &&
          [date[1]].pack("H*") == date[2] + "\0"
        [lines.first, date[2]]
      end
      created = timestamp.call("cdat").last
      line, modified = timestamp.call("mdat")
      Util.fail!("viewer pairing modification precedes creation") if modified < created
      stable = [strict.fetch("attributeDigests").first, Digest::SHA256.hexdigest(viewer.sub(line, "    viewer-modification-date\n"))]
      {strict: strict, stable: stable, modified: modified}
    end

    def self.authenticated_reconnects!(bytes, pid, nonce)
      online = "#{ONLINE}#{pid} nonce=#{nonce}"
      lines = bytes.lines.map(&:chomp)
      Util.fail!("trial log belongs to another host generation") unless
        lines.select { |line| line.start_with?(ONLINE) } == [online]
      after = lines.drop(lines.index(online) + 1)
      Util.fail!("trial log has an authentication outside its generation") unless lines.count(AUTHENTICATED) == after.count(AUTHENTICATED)
      after.count(AUTHENTICATED)
    end

    def self.pairing_continuity!(before, after, authenticated:)
      Util.fail!("stable product pairing changed during the physical trial") unless
        before.fetch(:stable) == after.fetch(:stable) && after.fetch(:modified) >= before.fetch(:modified)
      return true if before.fetch(:strict) == after.fetch(:strict)
      Util.fail!("viewer modification lacks an authenticated physical reconnect") unless
        after.fetch(:modified) > before.fetch(:modified) && authenticated.call.positive?
      true
    end

    def self.verify_cycle!(record, candidate, job, pid, nonce, client: Pins.contract.profile.fetch("trialClient"))
      Util.fail!("physical cycle source or session differs") unless record.is_a?(Hash) &&
        record["status"] == "pass" && record["test"] == "primary-device-display-cycle" &&
        record["iphone_udid"] == client.fetch("udid") && record["ios_build"] == client.fetch("build") && record["host_sha256"] == candidate &&
        nonce.is_a?(String) && nonce.match?(/\A[a-f0-9]{64}\z/) && record["host_nonce"] == nonce &&
        record["host_pid"] == pid && record["launch_label"] == job &&
        record["steps"].is_a?(Array) && record["steps"].map { |s| s.fetch("action") } == [CONNECT, DISCONNECT, CONNECT, DISCONNECT]
      initial = record.fetch("initial")
      initial_display = exact_display!(initial, false)
      owners = []
      Util.fail!("unexpected idle display owner") unless initial["display_owner_pids"] == []
      initial_routes = initial.fetch("audio_routes")
      expected_routes = Pins.fetch(:ROUTES).transform_values do |raw|
        uid = JSON.parse(raw).fetch("uid")
        {"uid_hash" => Digest::SHA256.hexdigest(uid), "product_input" => uid == "com.elamin.opensteamer.virtual-microphone.input"}
      end
      Util.fail!("physical microphone or speaker routes differ") unless initial_routes == expected_routes
      portrait = nil
      record.fetch("steps").each_with_index do |step, index|
        connected = index.even?
        display = exact_display!(step, connected)
        Util.fail!("phone UI did not confirm the requested action") unless
          step.fetch("ui_before").include?(connected ? CONNECT : DISCONNECT) &&
          step.fetch("ui_after").include?(connected ? DISCONNECT : CONNECT)
        pids = step.fetch("display_owner_pids")
        if connected
          Util.fail!("missing fresh connected display owner") unless pids.is_a?(Array) && pids.size == 1 &&
            pids.first.is_a?(Integer) && pids.first.positive? && pids.first != pid && !owners.include?(pids.first)
          owners << pids.first
          observed = display.reject { |key, _| key == "id" }
          portrait ||= observed
          Util.fail!("reconnected portrait differs") unless portrait == observed
          %w[primary_media peer_connected ice_connected control_open].each do |key|
            Util.fail!("missing connection evidence: #{key}") unless step.fetch("evidence_after_action")[key] == true
          end
        else
          Util.fail!("desktop, audio routes, or disconnect proof differed") unless
            pids == [] && display.reject { |k, _| k == "id" } == initial_display.reject { |k, _| k == "id" } &&
            step.fetch("audio_routes") == initial_routes && step.fetch("evidence_after_action")["media_ended"] == true
        end
      end
      screen = record.fetch("screen_presentation")
      verify_screen!(screen, portrait, initial_routes)
      Util.fail!("screen visibility replaced the display owner") unless
        %w[shown hidden].all? { |key| screen.fetch(key)["display_owner_pids"] == [owners.last] }
      true
    rescue KeyError, TypeError => error
      Util.fail!("physical evidence is incomplete: #{error.message}")
    end

    def self.verify_screen!(proof, portrait, routes)
      Util.fail!("phone screen show or hide was unverified") unless
        %w[capture_started capture_stopped challenge_advanced connected_after_hide].all? { |k| proof[k] == true } &&
        proof["show_request"].is_a?(Integer) && proof["show_request"] > 0 &&
        proof["hide_request"].is_a?(Integer) && proof["hide_request"] > proof["show_request"]
      %w[shown hidden].each do |key|
        checkpoint = proof.fetch(key)
        Util.fail!("screen visibility changed the desktop or routes") unless
          exact_display!(checkpoint, true).reject { |k, _| k == "id" } == portrait && checkpoint["audio_routes"] == routes
      end
      samples = proof.fetch("host_diagnostics")
      keys = %w[seq decoded presented contentChanges]
      Util.fail!("physical renderer progress was not observed") unless samples.is_a?(Array) && samples.size == 2 &&
        samples.all? { |row| row["screenRequestID"] == proof["show_request"] &&
          keys.all? { |k| row[k].is_a?(Integer) && row[k] >= 0 } } &&
        keys.all? { |k| samples.last[k] > samples.first[k] }
      pixels = proof.fetch("device_center_samples")
      Util.fail!("iPhone capture challenge did not visibly change") unless pixels.is_a?(Array) && (3..8).cover?(pixels.size) &&
        pixels.all? { |sample| sample["saturated_fraction"].is_a?(Numeric) && (0.2..1).cover?(sample["saturated_fraction"]) &&
          sample["mean_rgb"].is_a?(Array) && sample["mean_rgb"].size == 3 &&
          sample["mean_rgb"].all? { |v| v.is_a?(Integer) && (0..255).cover?(v) } } &&
        pixels.drop(1).any? { |sample| sample["mean_rgb"].zip(pixels.first["mean_rgb"]).any? { |a, b| (a - b).abs >= 24 } }
    end

    def self.exact_display!(step, connected)
      displays = step.fetch("display")
      Util.fail!("physical record lacks a sole active main display") unless
        displays.is_a?(Array) && displays.size == 1 && displays.first.is_a?(Hash) &&
        displays.first["main"] == true && displays.first["active"] == true
      display = displays.first
      dimensions = connected ? [1080, 1920] : [1920, 1080]
      identity = connected ? [0x6f73, 0x1718] : [0x756e6b6e, 0x76697274]
      Util.fail!("physical display geometry or identity differs") unless
        display["logical"] == dimensions && display["pixels"] == dimensions &&
        display.values_at("vendor", "product") == identity && (!connected || display["serial"] == 1)
      display
    end

    def self.trial_app!(parent, copy, report_path)
      tx = copy.fetch("transaction")
      OpenSteamerHostSuccessor::Checks.artifact_path!(tx, "physical transaction")
      Util.fail!("physical report is outside its trial") unless File.dirname(tx) == parent &&
        File.basename(tx).match?(/\Aphysical-display-trial-[0-9]{8}-[0-9]+-[a-z0-9]+(?:-[0-9]+)?\z/) &&
        report_path == File.join(tx, "phone-cycle.json") && File.realpath(tx) == tx
      Util.directory!(tx, "physical transaction", owner: Process.euid, mode: 0o700)
      app = File.join(tx, Pins.candidate_basename)
      exe = File.join(app, "Contents/MacOS/CaptureServer")
      {tx => "transactionIdentity", app => "appIdentity", exe => "executableIdentity"}.each do |path, key|
        st = File.lstat(path)
        Util.fail!("physical trial identity changed: #{key}") unless File.realpath(path) == path &&
          [st.dev, st.ino, st.ftype] == copy.fetch(key)
      end
      app
    end

    def self.verify_trial_copy!(capsule, parent, copy, report_path, published:)
      app = trial_app!(parent, copy, report_path)
      digest = capsule.payload.fetch("candidateAppCopyManifestSHA256")
      Util.fail!("physical trial copy manifest binding changed") unless copy.fetch("manifestSHA256") == digest
      manifest = capsule.paths.fetch(:candidate_copy_manifest)
      Util.exact_file!(manifest, digest, "sealed copy manifest", mode: 0o600, owner: Process.euid)
      attrs = published ? CopyManifest.capture_published_root_xattrs!(app) : {}
      CopyManifest.new(app, allowed_root_xattrs: attrs).verify!(manifest)
      Util.exact_file!(File.join(app, "Contents/MacOS/CaptureServer"), capsule.payload.fetch("candidateExecutableSHA256"),
                       "physical trial executable", mode: 0o755, owner: Process.euid)
      if published
        # The full original manifest includes every signature and signed byte.
        # --installed-runtime is reserved for the canonical /Applications path.
        Util.capture!("/usr/bin/codesign", "--verify", "--deep", "--strict", app)
      else
        verifier = File.join(capsule.root, "source", Pins.candidate_verifier_relative)
        Util.capture!("/usr/bin/env", "OPENSTEAMER_EXPECTED_ARCHITECTURES=arm64", verifier,
                      *Pins.candidate_verifier_flags, app, Pins.fetch(:TEAM_ID), capsule.paths.fetch(:reference))
      end
      trial_app!(parent, copy, report_path)
    end

    def self.verify_promotion!(capsule)
      profile = Pins.contract
      path = File.join(File.dirname(profile.profile_path), RECEIPT)
      Util.regular_file!(path, "restored physical trial receipt", owner: Process.euid, mode: 0o600, links: 1)
      r = JSON.parse(File.read(path), object_class: Util::DuplicateRejectingHash)
      Util.fail!("physical receipt is for a different candidate, profile, capsule, or predecessor") unless
        r["label"].is_a?(String) && r["label"].match?(/\Aorg\.example\.opensteamer\.session-display-trial-[a-f0-9-]{36}\z/) &&
        r["trialPID"].is_a?(Integer) && r["trialPID"].positive? &&
        r["schema"] == "beluga.session-display-reversible-trial.v4" && r["restored"] == true && r["pairingContinuity"] == PAIRING_CONTINUITY &&
        r["profileSHA256"] == profile.profile_sha && r["payloadSHA256"] == Util.sha256(File.join(capsule.root, "v91-deployment-payload-manifest.json")) &&
        r["predecessorSHA256"] == Pins.fetch(:V90_EXECUTABLE_SHA256)
      app = verify_trial_copy!(capsule, File.dirname(profile.profile_path), r.fetch("trialCopy"), r.fetch("report").fetch("path"), published: true)
      logs = r.fetch("launchLogs")
      Util.fail!("trial output archives are incomplete") unless logs.keys.sort == %w[stderr stdout]
      logs.each do |stream, descriptor|
        Util.fail!("trial output archive path differs") unless descriptor["path"] == File.join(r.fetch("trialCopy").fetch("transaction"), "trial.#{stream}")
        OpenSteamerHostSuccessor::Checks.file!(descriptor, "archived launch #{stream}", mode: 0o600)
      end
      observed = r.fetch("finalSession")
      length = observed["size"]
      Util.fail!("archived stdout lost the verified session prefix") unless length.is_a?(Integer) &&
        length.positive? && length <= File.size(logs.fetch("stdout").fetch("path")) && length <= 64 * 1024 * 1024 &&
        observed["sha256"].is_a?(String)
      bytes = File.binread(logs.fetch("stdout").fetch("path"), 64 * 1024 * 1024 + 1)
      Util.fail!("archived trial lacks two authenticated physical reconnects") unless
        bytes.bytesize <= 64 * 1024 * 1024 && Digest::SHA256.hexdigest(bytes) == logs.fetch("stdout").fetch("sha256") &&
        Digest::SHA256.hexdigest(bytes.byteslice(0,length)) == observed["sha256"] &&
        authenticated_reconnects!(bytes.byteslice(0,length), r.fetch("trialPID"), r.fetch("trialNonce")) == 2 &&
        authenticated_reconnects!(bytes, r.fetch("trialPID"), r.fetch("trialNonce")) == 2
      report = OpenSteamerHostSuccessor::Checks.file!(r.fetch("report"), "physical cycle", mode: 0o600)
      report_bytes = File.binread(report, 131_073)
      Util.fail!("physical report changed while reading") unless report_bytes.bytesize <= 131_072 &&
        Digest::SHA256.hexdigest(report_bytes) == r.fetch("report").fetch("sha256")
      cycle = JSON.parse(report_bytes, object_class: Util::DuplicateRejectingHash)
      verify_cycle!(cycle, profile.profile.fetch("candidate").fetch("executableSHA256"), r.fetch("label"), r.fetch("trialPID"), r.fetch("trialNonce"))
      Util.fail!("physical evidence refers to another app") unless cycle["candidate_executable"] == File.join(app, "Contents/MacOS/CaptureServer")
      true
    end

    def run_trial!(capsule)
      Util.fail!("session-scoped display contract required") unless Pins.contract.session_scoped_display?
      @capsule = capsule
      @parent = File.dirname(Pins.contract.profile_path)
      Util.directory!(@parent, "private trial parent", mode: 0o700, owner: Process.euid)
      @receipt_path = File.join(@parent, RECEIPT)
      Util.fail!("verified trial already exists") if File.exist?(@receipt_path) || File.symlink?(@receipt_path)
      Coordinator.new(self, capsule).preflight!
      @transaction = Dir.mktmpdir("physical-display-trial-", @parent)
      stage_post_stop_evidence!(capsule)
      @label = "org.example.opensteamer.session-display-trial-#{SecureRandom.uuid.downcase}"
      @job = "#{DOMAIN}/#{@label}"
      @result_path = File.join(@transaction, "phone-cycle.json")
      @candidate_app = File.join(@transaction, Pins.candidate_basename)
      @candidate_executable = File.join(@candidate_app, "Contents/MacOS/CaptureServer")
      FileUtils.cp_r(capsule.paths.fetch(:candidate), @candidate_app, preserve: true)
      @trial_copy = { "transaction" => @transaction, "transactionIdentity" => file_identity(@transaction),
                      "appIdentity" => file_identity(@candidate_app), "executableIdentity" => file_identity(@candidate_executable),
                      "manifestSHA256" => capsule.payload.fetch("candidateAppCopyManifestSHA256") }
      self.class.verify_trial_copy!(capsule, @parent, @trial_copy, @result_path, published: false)
      prior = registration!(Pins.fetch(:LAUNCH_LABEL))
      @restore_plist = prior.fetch(:path)
      Util.fail!("unrecognized predecessor launch directory") unless
        File.dirname(@restore_plist) == File.dirname(Pins.fetch(:LAUNCH_AGENT))
      verify_restore_plist!
      @original_plist_identity = file_identity(@restore_plist)
      original = @predecessor_runtime
      completed = false
      begin
        write_trial_plist!
        create_owned_directory!(Pins.fetch(:V91_LOCK), 0o700, "test/production exclusion") { |id| @lock_identity = id }
        verify_retry_namespace_after_lock!
        start_route_monitor!
        capsule.verify!
        verify_post_stop_evidence!(capsule)
        self.class.verify_trial_copy!(capsule, @parent, @trial_copy, @result_path, published: false)
        @session = verify_live_v90!(@session)
        @physical_pairing = self.class.physical_pairing!
        PairingMetadata.assert_same!(@pairing_metadata, @physical_pairing.fetch(:strict))
        verify_native_launch_plist!
        verify_native_logs!
        route_monitor_clean!
        # The watchdog is active before the first potentially partial launchd request.
        Thread.handle_interrupt(Interrupt => :never) { start_restoration_watchdog! }
        @may_have_stopped = true
        write_json!("stop-intent.json", { "pid" => original.pid, "originalPlist" => @restore_plist, "originalPlistIdentity" => @original_plist_identity, "lockIdentity" => @lock_identity })
        command!("/bin/launchctl", "bootout", Pins.fetch(:LAUNCH_LABEL))
        wait_until!(22, "predecessor failed to release its lock and desktop") { runtime_absent? }
        route_monitor_clean!
        verify_native_launch_plist!
        verify_native_logs!
        command!("/bin/launchctl", "bootstrap", DOMAIN, @trial_plist)
        verify_native_launch_plist!
        wait_until!(95, "trial candidate did not become available with a landscape desktop") do
          begin
            @trial_pid = trial_identity!
            @trial_nonce = strict_lock_record.fetch(:nonce)
            SessionFence.observe!(@trial_log, @trial_pid, @trial_nonce)
            current_candidate_display_mode == Pins.candidate_idle_display_mode
          rescue Failure
            false
          end
        end
        route_monitor_clean!
        ready = { "logDirectory" => @launch_directory, "logDirectoryIdentity" => @launch_directory_identity,
                  "logIdentity" => @native_logs.fetch("stdout"), "errorLog" => File.join(@launch_directory, "trial.stderr"),
                  "errorLogIdentity" => @native_logs.fetch("stderr"), "pid" => @trial_pid, "label" => @label, "executable" => @candidate_executable, "log" => @trial_log,
                  "candidateSHA256" => @candidate_executable_sha, "nonce" => @trial_nonce, "result" => @result_path }
        write_json!("trial.ready.json", ready)
        puts "physical_trial_ready=#{File.join(@transaction, 'trial.ready.json')}"
        STDOUT.flush
        verified_report_sha = verified_report_identity = nil
        wait_until!(300, "physical verification did not finish before the trial deadline", interval: 1) do
          if File.exist?(@result_path)
            Util.regular_file!(@result_path, "phone evidence", mode: 0o600, owner: Process.euid, links: 1)
            Util.fail!("phone evidence exceeds limit") if File.size(@result_path) > 131_072
            report_bytes = File.binread(@result_path, 131_073)
            Util.fail!("phone evidence exceeds limit") if report_bytes.bytesize > 131_072
            record = JSON.parse(report_bytes, object_class: Util::DuplicateRejectingHash)
            Util.fail!("physical test reported failure") if record["status"] == "failed"
            if record["status"] == "pass"
              self.class.verify_cycle!(record, @candidate_executable_sha, @label, @trial_pid, @trial_nonce)
              Util.fail!("physical evidence executable changed") unless record["candidate_executable"] == @candidate_executable
              verified_report_sha = Digest::SHA256.hexdigest(report_bytes)
              verified_report_identity = file_identity(@result_path)
              next true
            end
          end
          false
        end
        Util.fail!("trial host generation changed") unless trial_identity! == @trial_pid && strict_lock_record.fetch(:nonce) == @trial_nonce
        @trial_session = SessionFence.observe!(@trial_log, @trial_pid, @trial_nonce)
        probe_headless_display!
        verify_native_launch_plist!
        verify_native_logs!
        route_monitor_clean!
        verify_pairing_metadata!
        Util.fail!("trial lacks two authenticated physical reconnects") unless observed_authentications! == 2
        @post_trial_pairing = @latest_physical_strict
        completed = true
      ensure
        Thread.handle_interrupt(Interrupt => :never) do
          restored = !@may_have_stopped
          begin
            restore_original! if @may_have_stopped
            restored = true
          ensure
            begin
              stop_route_monitor! if @route_monitor
            ensure
              begin
                if restored && @lock_identity
                  remove_empty_directory_exact!(Pins.fetch(:V91_LOCK), @lock_identity)
                  @lock_identity = nil
                end
                remove_native_launch_plist! if restored
              ensure
                finish_watchdog!
              end
            end
          end
        end
      end
      if completed
        capsule.verify!
        self.class.verify_trial_copy!(capsule, @parent, @trial_copy, @result_path, published: true)
        assert_identity!(@result_path, verified_report_identity, "verified physical cycle")
        Util.exact_file!(@result_path, verified_report_sha, "original verified physical cycle", mode: 0o600, owner: Process.euid, links: 1)
        proof = { "schema" => "beluga.session-display-reversible-trial.v4",  "restored" => true, "pairingContinuity" => PAIRING_CONTINUITY, "trialCopy" => @trial_copy, "launchLogs" => @archived_logs,
                  "finalSession" => { "size" => @trial_session.size, "sha256" => @trial_session.digest },
                  "profileSHA256" => Pins.contract.profile_sha, "payloadSHA256" => Util.sha256(File.join(capsule.root, "v91-deployment-payload-manifest.json")),
                  "predecessorSHA256" => Pins.fetch(:V90_EXECUTABLE_SHA256), "label" => @label, "trialPID" => @trial_pid, "trialNonce" => @trial_nonce,
                  "report" => { "path" => @result_path, "sha256" => verified_report_sha } }
        write_durable(@receipt_path, JSON.generate(proof) + "\n", 0o600, exclusive: true)
        self.class.verify_promotion!(capsule)
        puts "physical_trial_verified=#{@receipt_path}"
      end
    end

    private

    def write_json!(name, obj)
      write_durable(File.join(@transaction, name), JSON.generate(obj) + "\n", 0o600, exclusive: true)
    end

    def registration!(job)
      text = Util.capture!("/bin/launchctl", "print", job)
      paths = text.scan(/^\s*path = (\/[^\n]+)$/).flatten
      Util.fail!("ambiguous launchd pathname") unless paths.length == 1
      pids = text.scan(/^\s*pid = ([1-9][0-9]*)\s*$/).flatten.map(&:to_i)
      Util.fail!("ambiguous launchd PID") if pids.length > 1
      {path: paths.first, pid: pids.first,
       stdout: text.scan(/^\s*stdout path = (\/[^\n]+)$/).flatten,
       stderr: text.scan(/^\s*stderr path = (\/[^\n]+)$/).flatten}
    end

    def present?(job)
      _out, err, status = Open3.capture3("/bin/launchctl", "print", job)
      return true if status.success?
      Util.fail!("could not determine launchd registration") unless status.exitstatus == 113 && err.include?("Could not find service")
      false
    end

    def verify_restore_plist!
      Util.exact_file!(@restore_plist, Pins.fetch(:LAUNCH_AGENT_SHA256), "original launch plist", mode: 0o600, owner: Process.euid)
      assert_identity!(@restore_plist, @original_plist_identity, "original launch plist") if @original_plist_identity
    end

    def write_trial_plist!
      parsed = JSON.parse(Util.capture!("/usr/bin/plutil", "-convert", "json", "-o", "-", @restore_plist))
      parsed["Label"] = @label
      parsed.fetch("ProgramArguments")[0] = @candidate_executable
      parsed["KeepAlive"] = false
      stage_launch_job!(parsed)
    end

    def stage_launch_job!(parsed)
      create_native_launch_directory!
      @native_logs = {}
      {"stdout" => "StandardOutPath", "stderr" => "StandardErrorPath"}.each do |stream, key|
        path = File.join(@launch_directory, "trial.#{stream}")
        write_durable(path, "", 0o600, exclusive: true) { |id| @native_logs[stream] = id }
        parsed[key] = path
      end
      @trial_log = parsed.fetch("StandardOutPath")
      verify_native_logs!
      plist = Util.capture!("/usr/bin/plutil", "-convert", "xml1", "-o", "-", "-", stdin_data: JSON.generate(parsed))
      stage_native_launch_plist!(plist)
    end

    # launchd checks the owner from its own context. On a noowners external
    # volume the same file can appear owned by the caller to our user process.
    def native_launch_parent!
      dir = File.realpath(Util.capture!("/usr/bin/getconf", "DARWIN_USER_TEMP_DIR").strip)
      Util.fail!("launchd staging requires the system-provided native user temp directory") unless
        dir.match?(%r{\A/private/var/folders/[a-z0-9_]{2}/[a-z0-9_]+/T\z}) &&
        File.stat(dir).dev == File.stat("/System/Volumes/Data").dev
      # macOS owns the metadata format of this parent (com.apple.rootless and
      # SF_NOUNLINK); only the freshly created child must have empty metadata.
      st = File.lstat(dir)
      Util.fail!("native temp directory permissions changed") unless st.directory? &&
        st.uid == Process.euid && (st.mode & 0o7777) == 0o700 &&
        !Util.capture!("/bin/ls", "-lde", dir).lines.first.to_s.split.first.to_s.include?("+")
      dir
    end

    def create_native_launch_directory!
      @launch_parent = native_launch_parent!
      @launch_parent_identity = file_identity(@launch_parent)
      @launch_directory = File.join(@launch_parent, "beluga-trial-launch-#{SecureRandom.uuid}")
      create_owned_directory!(@launch_directory, 0o700, "private native launch directory") { |id| @launch_directory_identity = id }
    end

    def stage_native_launch_plist!(bytes)
      create_native_launch_directory! unless @launch_directory_identity
      @trial_plist = File.join(@launch_directory, "candidate.plist")
      @trial_plist_sha = Digest::SHA256.hexdigest(bytes)
      write_durable(@trial_plist, bytes, 0o600, exclusive: true) { |id| @trial_plist_identity = id }
      verify_native_launch_plist!
    end

    def verify_native_launch_directory!
      Util.fail!("native launch parent changed") unless @launch_parent == native_launch_parent! &&
        File.dirname(@launch_directory) == @launch_parent && File.realpath(@launch_directory) == @launch_directory
      assert_identity!(@launch_parent, @launch_parent_identity, "native launch parent")
      assert_identity!(@launch_directory, @launch_directory_identity, "private launch directory")
      Util.directory!(@launch_directory, "private launch directory", owner: Process.euid, mode: 0o700)
    end

    def verify_native_launch_plist!
      verify_native_launch_directory!
      Util.fail!("trial launch plist escaped its private directory") unless
        @trial_plist == File.join(@launch_directory, "candidate.plist") && File.realpath(@trial_plist) == @trial_plist
      assert_identity!(@trial_plist, @trial_plist_identity, "trial launch plist")
      Util.exact_file!(@trial_plist, @trial_plist_sha, "trial launch plist", owner: Process.euid, mode: 0o600, links: 1)
      true
    end

    def verify_native_logs!
      verify_native_launch_directory!
      @native_logs.each do |stream, identity|
        path = File.join(@launch_directory, "trial.#{stream}")
        Util.regular_file!(path, "trial #{stream}", mode: 0o600, owner: Process.euid, links: 1)
        assert_identity!(path, identity, "trial #{stream}")
      end
    end

    # Called only after the trial job is absent (or never launched). Keep the
    # native files when a failed archive may contain the only intact evidence.
    def archive_native_logs!
      verify_native_logs!
      @archived_logs = {}
      @native_logs.each do |stream, identity|
        path = File.join(@launch_directory, "trial.#{stream}")
        bytes = File.open(path, File::RDONLY | File::NOFOLLOW) do |io|
          before = io.stat
          Util.fail!("native trial log changed on open") unless
            [before.dev, before.ino, before.ftype] == identity && before.uid == Process.euid &&
            (before.mode & 0o7777) == 0o600 && before.nlink == 1 && before.size <= 64 * 1024 * 1024
          data = io.read(before.size)
          after = io.stat
          Util.fail!("native trial log changed during archive") unless data.bytesize == before.size &&
            [after.size, after.mtime, after.ctime] == [before.size, before.mtime, before.ctime]
          data
        end
        if stream == "stdout" && @trial_session
          Util.fail!("final verified stdout changed before archiving") unless bytes.bytesize >= @trial_session.size &&
            Digest::SHA256.hexdigest(bytes.byteslice(0, @trial_session.size)) == @trial_session.digest
        end
        destination = File.join(@transaction, "trial.#{stream}")
        digest = Digest::SHA256.hexdigest(bytes)
        write_durable(destination, bytes, 0o600, exclusive: true) unless path_present?(destination)
        Util.exact_file!(destination, digest, "archived trial #{stream}", mode: 0o600, owner: Process.euid, links: 1)
        @archived_logs[stream] = {"path" => destination, "sha256" => digest}
      end
      verify_native_logs!
    end

    def remove_native_launch_plist!
      return unless @launch_directory_identity
      verify_native_launch_directory!
      if @native_logs
        archive_native_logs!
        @native_logs.each { |stream, id| unlink_exact!(File.join(@launch_directory, "trial.#{stream}"), id) }
      end
      if @trial_plist_identity
        verify_native_launch_plist!
        unlink_exact!(@trial_plist, @trial_plist_identity)
      end
      remove_empty_directory_exact!(@launch_directory, @launch_directory_identity)
    end

    def trial_identity!
      state = registration!(@job)
      verify_native_logs!
      Util.fail!("trial launch registration differs") unless state[:path] == @trial_plist && state[:pid] &&
        state[:stdout] == [@trial_log] && state[:stderr] == [File.join(@launch_directory, "trial.stderr")]
      pid = state.fetch(:pid)
      Util.fail!("trial generation lock differs") unless strict_lock_record.fetch(:pid) == pid
      verify_dynamic_process!(pid, expected_cdhash: @candidate_cdhash, app: @candidate_app)
      pid
    end

    def observed_authentications!
      # A parent-death watchdog inherits the file identities before launch. The
      # READY record supplies the new generation after launch, tied to that same
      # private stdout inode and transaction-specific launch label and bundle.
      verify_native_logs!
      ready_path = File.join(@transaction, "trial.ready.json")
      Util.regular_file!(ready_path, "physical readiness", mode: 0o600, owner: Process.euid, links: 1)
      ready = JSON.parse(File.binread(ready_path, 16_385), object_class: Util::DuplicateRejectingHash)
      pid, nonce = ready.values_at("pid", "nonce")
      Util.fail!("reconnect readiness belongs to another trial") unless ready["label"] == @label &&
        ready["executable"] == @candidate_executable && ready["candidateSHA256"] == @candidate_executable_sha &&
        ready["log"] == @trial_log && ready["logIdentity"] == @native_logs.fetch("stdout") &&
        pid.is_a?(Integer) && pid.positive? && nonce.is_a?(String) && nonce.match?(/\A[0-9a-f]{64}\z/) &&
        (!@trial_pid || @trial_pid == pid) && (!@trial_nonce || @trial_nonce == nonce)
      File.open(@trial_log, File::RDONLY | File::NOFOLLOW) do |io|
        st = io.stat
        Util.fail!("physical auth log identity differs") unless [st.dev, st.ino, st.ftype] == @native_logs.fetch("stdout") &&
          st.size <= 64 * 1024 * 1024 && st.uid == Process.euid && (st.mode & 0o7777) == 0o600 && st.nlink == 1
        self.class.authenticated_reconnects!(io.read(st.size), pid, nonce)
      end
    end

    def verify_pairing_metadata!
      return super unless @physical_pairing
      current = self.class.physical_pairing!
      self.class.pairing_continuity!(@physical_pairing, current, authenticated: method(:observed_authentications!))
      @latest_physical_strict = current.fetch(:strict)
      PairingMetadata.assert_same!(@post_trial_pairing, @latest_physical_strict) if @post_trial_pairing
      true
    end

    def restore_original!
      if present?(@job)
        state = registration!(@job)
        Util.fail!("trial job no longer belongs to this run") unless state[:path] == @trial_plist
        # A replaced file cannot establish job ownership. A running job can still
        # be identified independently so restoring the original remains possible.
        begin
          verify_native_launch_plist!
        rescue Failure, Errno::ENOENT
          raise unless state[:pid]
          verify_dynamic_process!(state[:pid], expected_cdhash: @candidate_cdhash, app: @candidate_app)
        end
        command!("/bin/launchctl", "bootout", @job)
      end
      verify_restore_plist!
      verify_installed_v90_bytes!
      production_present = present?(Pins.fetch(:LAUNCH_LABEL))
      if production_present
        Util.fail!("unexpected replacement production registration") unless registration!(Pins.fetch(:LAUNCH_LABEL))[:path] == @restore_plist
      else
        wait_until!(35, "trial did not release host lock and desktop") { runtime_absent? }
      end
      # Read after the trial exits and keep restoration independent of whether
      # the metadata can be verified. Sampling failures prevent a success receipt.
      begin
        post_trial_pairing = self.class.physical_pairing!.fetch(:strict)
      ensure
        command!("/bin/launchctl", "bootstrap", DOMAIN, @restore_plist) unless production_present
      end
      # The new generation necessarily has a different PID/nonce; rebind independently.
      original = @predecessor_runtime
      @predecessor_runtime = nil
      Util.fail!("could not freeze end-of-trial pairing metadata") unless post_trial_pairing
      PairingMetadata.assert_same!(@post_trial_pairing, post_trial_pairing) if @post_trial_pairing
      @post_trial_pairing ||= post_trial_pairing
      wait_until!(95, "restored predecessor failed identity, pairing, idle, route, or desktop verification") do
        begin
          observed = capture_predecessor_runtime_snapshot!
          if original && observed.pid != original.pid
            original.fresh_generation!(observed.pid, observed.nonce)
            SessionFence.observe!(Pins.fetch(:LAUNCH_STDOUT), observed.pid, observed.nonce, prior: @session, fresh_generation: true)
          else
            original.assert_same!(observed) if original
          end
          verify_live_v90!(nil)
          true
        rescue Failure
          false
        end
      end
    end

    # launchd bootout is ephemeral, but a killed testing shell should also restore
    # the production host without waiting for another login. The child takes over
    # only on EOF, never while the live controller is completing its own cleanup.
    def start_restoration_watchdog!
      rd, wr = IO.pipe
      @watchdog = fork do
        wr.close
        @route_monitor.fetch(:stdin).close if @route_monitor
        %w[INT TERM HUP].each { |s| Signal.trap(s, "IGNORE") }
        clean = rd.read == "DONE"
        unless clean
          if File.exist?(File.join(@transaction, "stop-intent.json"))
            restore_original!
          end
          remove_empty_directory_exact!(Pins.fetch(:V91_LOCK), @lock_identity) if File.directory?(Pins.fetch(:V91_LOCK))
          remove_native_launch_plist!
        end
        exit!(0)
      rescue Exception => error
        warn "physical trial restoration watchdog: #{error.message}"
        exit!(1)
      end
      rd.close
      @guard_writer = wr
    end

    def finish_watchdog!
      return unless @guard_writer
      # If normal cleanup failed, let the independent watchdog retry restoration.
      @guard_writer.write("DONE") unless @lock_identity
      @guard_writer.close
      _, status = Process.wait2(@watchdog)
      Util.fail!("physical trial watchdog could not confirm recovery") unless status.success?
    end
  end
end
