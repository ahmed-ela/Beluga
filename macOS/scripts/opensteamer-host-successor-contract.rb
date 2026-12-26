# frozen_string_literal: true
require_relative "opensteamer-host-successor-inputs"

module OpenSteamerHostSuccessor
  Legacy = OpenSteamerV91Cutover
  Checks = OpenSteamerHostSuccessorInputs::Checks
  Util = Legacy::Util

  class ReleaseContract
    PROFILE_SCHEMA = "opensteamer.reviewed-host-successor-profile.v1"
    SESSION_DISPLAY_SCHEMA = "opensteamer.reviewed-host-successor-profile.v2"
    SESSION_REPLACEMENT_SCHEMA = "opensteamer.reviewed-host-successor-profile.v3"
    BASELINE_SCHEMA = "opensteamer.independently-reviewed-current-host-baseline.v1"
    COMMITTED_BASELINE_SCHEMA = "opensteamer.independently-reviewed-current-host-baseline.v3"
    PROVEN_BASELINE_SCHEMA = "opensteamer.independently-reviewed-current-host-baseline.v2"
    BUILD_SCHEMA = "opensteamer.independently-reviewed-prebuilt-host.v1"
    MODE = "independently-reviewed-current-baseline"
    PREDECESSOR_VERIFIERS = {
      "macOS/scripts/verify-beluga-host-bundle.sh" => "e8a486a8e7360e5d3c8517e237e046fc21b3ccc2a3eb5e14ccd5d40135742e0c",
      "macOS/scripts/verify-opensteamer-media-v1-predecessor.sh" => "8975832e9db849d62b57a2ef25c604afd4e63a8dedd238d62536c01edbe27f20"
    }.freeze
    STATE_NAMES = {
      "V90_STOPPED" => "PREDECESSOR_STOPPED", "V90_HELD" => "PREDECESSOR_HELD",
      "V91_PUBLISHED" => "CANDIDATE_PUBLISHED", "V91_BOOTSTRAPPED" => "CANDIDATE_BOOTSTRAPPED",
      "V91_COMMIT_IRREVERSIBLE" => "CANDIDATE_COMMIT_IRREVERSIBLE", "COMMITTED_V91" => "COMMITTED_CANDIDATE",
      "COMMITTED_V91_UNVERIFIED" => "COMMITTED_CANDIDATE_UNVERIFIED",
      "V91_STOPPED" => "CANDIDATE_STOPPED", "FAILED_V91_ARCHIVED" => "FAILED_CANDIDATE_ARCHIVED",
      "V90_RESTORED" => "PREDECESSOR_RESTORED", "V90_BOOTSTRAPPED" => "PREDECESSOR_BOOTSTRAPPED",
      "ROLLED_BACK_EXACT_V90" => "ROLLED_BACK_EXACT_PREDECESSOR"
    }.freeze
    TOOL_FILES = Legacy::Pins::TOOLING_FILES.merge(
      "macOS/scripts/opensteamer-host-successor-inputs.rb" => 0o644,
      "macOS/scripts/opensteamer-host-successor-contract.rb" => 0o644,
      "macOS/scripts/import-prebuilt-host-successor.rb" => 0o644,
      "macOS/scripts/verify-beluga-host-bundle.sh" => 0o755,
      "macOS/scripts/verify-opensteamer-media-v1-predecessor.sh" => 0o755
    ).freeze
    attr_reader :profile, :baseline, :build_attestation, :pins, :namespace, :profile_sha, :profile_path
    alias data profile
    alias sha256 profile_sha

    def initialize(path, expected_sha)
      Checks.artifact_path!(path, "profile path")
      Checks.hash!(expected_sha, 64, "profile approval digest")
      @profile_path = path.dup.freeze
      @profile_sha = expected_sha.dup.freeze
      @profile = read_record!({ "path" => path, "sha256" => expected_sha }, "successor profile")
      keys = %w[schema namespace source candidate baseline reference launchSnapshot]
      case @profile["schema"]
      when SESSION_DISPLAY_SCHEMA, SESSION_REPLACEMENT_SCHEMA
        if session_predecessor?
          keys << "predecessorIdleDisplay"
          Util.fail!("unsupported predecessor idle display contract") unless
            @profile["predecessorIdleDisplay"] == "sole-apple-headless-1920x1080"
        end
        keys += %w[candidateIdleDisplay idleAudioRoutes trialClient]
        client = @profile["trialClient"]
        Checks.shape!(client, %w[udid build], "physical trial client")
        Util.fail!("invalid physical trial client") unless client["udid"].is_a?(String) &&
          client["udid"].match?(/\A[0-9A-F]{8}-[0-9A-F]{16}\z/) && client["build"].is_a?(String) &&
          client["build"].match?(/\A[1-9][0-9]{0,8}\z/)
        Util.fail!("unsupported candidate idle display contract") unless
          @profile["candidateIdleDisplay"] == "sole-apple-headless-1920x1080"
      when PROFILE_SCHEMA
        # Existing releases own the portrait display for their entire host lifetime.
      else
        Util.fail!("successor profile schema differs")
      end
      Checks.shape!(@profile, keys, "successor profile")
      @namespace = @profile.fetch("namespace")
      Util.fail!("successor namespace is malformed") unless @namespace.is_a?(String) &&
        @namespace.match?(/\Ahost-[a-z0-9]+(?:-[a-z0-9]+)*\z/) && @namespace.bytesize <= 64
      source = @profile.fetch("source")
      Checks.shape!(source, %w[commit tree branch upstream], "source")
      %w[commit tree].each { |key| Checks.hash!(source[key], 40, "source #{key}") }
      %w[branch upstream].each { |key| Checks.text!(source[key], "source #{key}") }
      Util.fail!("source upstream differs") unless source["upstream"] == "origin/#{source['branch']}"
      candidate = @profile.fetch("candidate")
      Checks.shape!(candidate, %w[appPath executableSHA256 frameworkSHA256 infoPlistSHA256 executableCDHash frameworkCDHash copyManifest buildEvidence], "candidate")
      Checks.artifact_path!(candidate["appPath"], "candidate app")
      Util.fail!("candidate must be a private prebuilt Beluga app") unless
        File.basename(candidate["appPath"]) == "Beluga Host.app" &&
        !candidate["appPath"].start_with?("/Applications/", Legacy::Pins::RUNTIME_ROOT + "/")
      %w[executableSHA256 frameworkSHA256 infoPlistSHA256].each { |key| Checks.hash!(candidate[key], 64, key) }
      %w[executableCDHash frameworkCDHash].each { |key| Checks.hash!(candidate[key], 40, key) }
      %w[copyManifest buildEvidence].each { |key| require_descriptor!(candidate[key], "candidate #{key}") }
      %w[baseline reference launchSnapshot].each { |key| require_descriptor!(@profile[key], key) }
      Util.fail!("compatibility reference differs") unless
        @profile["reference"]["sha256"] == Legacy::Pins::APPROVED_PREDECESSOR_REFERENCE_SHA256
      Util.fail!("launch contract differs") unless
        @profile["launchSnapshot"]["sha256"] == Legacy::Pins::LAUNCH_AGENT_SHA256
      @baseline = read_record!(@profile.fetch("baseline"), "reviewed current baseline")
      validate_baseline!
      Util.fail!("candidate equals predecessor") if candidate["executableSHA256"] == @baseline["executableSHA256"]
      @build_attestation = read_record!(candidate.fetch("buildEvidence"), "reviewed candidate build attestation")
      validate_build_attestation!
      @pins = build_pins
      Checks.freeze_tree(@profile)
      Checks.freeze_tree(@baseline)
      Checks.freeze_tree(@build_attestation)
      Checks.freeze_tree(@pins)
      freeze
    end

    def session_scoped_display?
      @profile.fetch("schema") == SESSION_DISPLAY_SCHEMA || session_predecessor?
    end

    def session_predecessor?
      @profile.fetch("schema") == SESSION_REPLACEMENT_SCHEMA
    end

    def self.reviewed_routes!(observations)
      Checks.shape!(observations, %w[input output system], "reviewed idle audio routes")
      approved = {
        "input" => ["opensteamer Virtual Microphone", "com.elamin.opensteamer.virtual-microphone.input"],
        "output" => ["Mac mini Speakers", "BuiltInSpeakerDevice"],
        "system" => ["Mac mini Speakers", "BuiltInSpeakerDevice"]
      }
      approved.each do |type, (name, uid)|
        raw = observations.fetch(type)
        Util.fail!("invalid measured #{type} audio route") unless raw.is_a?(String) && raw.bytesize <= 256
        observed = JSON.parse(raw, object_class: Util::DuplicateRejectingHash)
        Checks.shape!(observed, %w[name type id uid], "#{type} route")
        Util.fail!("unrecognized #{type} audio route") unless observed.values_at("name", "uid", "type") == [name, uid, type] &&
          observed["id"].is_a?(String) && observed["id"].match?(/\A[1-9][0-9]{0,9}\z/)
      end
      Util.fail!("system output device differs from default output") unless
        JSON.parse(observations.fetch("system")).fetch("id") == JSON.parse(observations.fetch("output")).fetch("id")
      observations
    rescue JSON::ParserError => error
      Util.fail!("invalid measured audio route: #{error.message}")
    end

    def verify_candidate_evidence!
      Checks.file!(@profile.fetch("candidate").fetch("buildEvidence"), "reviewed candidate build attestation", mode: 0o600)
      Checks.file!(@build_attestation.fetch("buildLog"), "reviewed candidate build log", mode: 0o600)
      true
    end

    def verify_baseline_evidence!
      Checks.file!({ "path" => @profile_path, "sha256" => @profile_sha }, "successor profile", mode: 0o600)
      Checks.file!(@profile.fetch("baseline"), "reviewed current baseline", mode: 0o600)
      verify_committed_session_baseline! if session_predecessor?
      if @baseline["schema"] == PROVEN_BASELINE_SCHEMA
        prior_build = read_record!(@baseline.fetch("reviewedBuildEvidence"), "predecessor build evidence")
        Checks.file!(prior_build.fetch("buildLog"), "prior build log", mode: 0o600)
      end
      Checks.file!(@baseline.fetch("copyManifest"), "reviewed predecessor copy manifest", mode: 0o600)
      Checks.file!(@baseline.fetch("bundleVerifier"), "reviewed predecessor verifier", mode: 0o755)
      Util.directory!(@baseline.fetch("observerDirectory"), "reviewed predecessor observer directory", mode: 0o700, owner: Process.euid)
      Legacy::Pins::V90_HELPERS.each do |name, digest|
        Util.exact_file!(File.join(@baseline.fetch("observerDirectory"), name), digest,
                         "trusted predecessor observer #{name}", mode: 0o500, owner: Process.euid)
      end
      true
    end

    def validate_payload_binding!(payload, identity: nil)
      candidate = @profile.fetch("candidate")
      {
        "successorProfileSHA256" => @profile_sha,
        "artifactBuildEvidenceSHA256" => candidate.fetch("buildEvidence").fetch("sha256"),
        "artifactBuildLogSHA256" => @build_attestation.fetch("buildLog").fetch("sha256"),
        "candidateExecutableSHA256" => candidate.fetch("executableSHA256"),
        "candidateMediaFrameworkExecutableSHA256" => candidate.fetch("frameworkSHA256"),
        "candidateInfoPlistSHA256" => candidate.fetch("infoPlistSHA256"),
        "candidateAppCopyManifestSHA256" => candidate.fetch("copyManifest").fetch("sha256")
      }.each do |key, value|
        Util.fail!("sealed artifact differs from approved successor profile: #{key}") unless payload[key] == value
      end
      if identity
        Util.fail!("sealed code identity differs from approved successor profile") unless
          identity["executableCDHash"] == candidate.fetch("executableCDHash") &&
          identity["mediaFrameworkExecutableCDHash"] == candidate.fetch("frameworkCDHash")
      end
      true
    end

    def state_out(state)
      STATE_NAMES.fetch(state, state)
    end

    def state_in(state)
      Util.fail!("successor journal contains a legacy generation label") if STATE_NAMES.key?(state)
      STATE_NAMES.key(state) || state
    end

    def record_out(text)
      map_record(text, true)
    end

    def record_in(text)
      map_record(text, false)
    end

    private

    # This explicit review attestation is not manufactured by the importer. Its
    # approved digest binds the review; the underlying build log stays separately
    # retained. Neither an opaque log nor later sealing-tool provenance establishes
    # which source produced already-built bytes.
    def validate_build_attestation!
      Checks.shape!(@build_attestation, %w[schema review sourceCommit sourceTree executableSHA256 frameworkSHA256 infoPlistSHA256 executableCDHash frameworkCDHash copyManifestSHA256 buildLog], "reviewed candidate build attestation")
      Util.fail!("candidate build attestation lacks independent source-build review") unless
        @build_attestation["schema"] == BUILD_SCHEMA &&
        @build_attestation["review"] == "independently-reviewed-source-build"
      candidate = @profile.fetch("candidate")
      expected = { "sourceCommit" => @profile.fetch("source").fetch("commit"),
                   "sourceTree" => @profile.fetch("source").fetch("tree"),
                   "copyManifestSHA256" => candidate.fetch("copyManifest").fetch("sha256") }
      %w[executableSHA256 frameworkSHA256 infoPlistSHA256 executableCDHash frameworkCDHash].each do |key|
        expected[key] = candidate.fetch(key)
      end
      expected.each do |key, value|
        Util.fail!("candidate build attestation differs from approved source/artifact: #{key}") unless @build_attestation[key] == value
      end
      require_descriptor!(@build_attestation["buildLog"], "reviewed candidate build log")
      verify_candidate_evidence!
    end

    def require_descriptor!(value, label)
      Util.fail!("#{label} is missing") unless value
      Checks.descriptor!(value, label)
    end

    def read_record!(descriptor, label)
      path = Checks.file!(descriptor, label, mode: 0o600)
      bytes = File.binread(path, 65_537)
      Util.fail!("#{label} exceeds 64 KiB") if bytes.bytesize > 65_536
      Util.fail!("#{label} changed while reading") unless Digest::SHA256.hexdigest(bytes) == descriptor.fetch("sha256")
      JSON.parse(bytes, object_class: Util::DuplicateRejectingHash)
    rescue JSON::ParserError => error
      Util.fail!("#{label} is malformed JSON: #{error.message}")
    end

    # The prior build volume may no longer exist. Bind the retained local commit proof,
    # sealed profile and full app inventory without treating them as a new build log.
    def verify_committed_session_baseline!
      receipt = @baseline.fetch("transaction")
      fields = %w[namespace pointer profile journal result safety sourceCommit sourceTree]
      Checks.shape!(receipt, fields, "committed session receipt")
      namespace = receipt.fetch("namespace")
      Util.fail!("invalid prior session namespace") unless namespace.is_a?(String) && namespace != @namespace &&
        namespace.match?(/\Ahost-[a-z0-9]+(?:-[a-z0-9]+)*\z/) && namespace.bytesize <= 64
      %w[pointer profile journal result safety].each { |k| Checks.hash!(receipt[k], 64, k) }
      %w[sourceCommit sourceTree].each { |k| Checks.hash!(receipt[k], 40, k) }
      root = Legacy::Pins::RUNTIME_ROOT
      read = lambda do |path, sha|
        Util.fail!("aliased predecessor evidence") unless File.realpath(path) == path
        Util.exact_file!(path, sha, "committed predecessor evidence", mode: 0o600, owner: Process.euid)
        bytes = File.binread(path, 65_537)
        Util.fail!("predecessor evidence changed or oversized") unless bytes.bytesize <= 65_536 &&
          Digest::SHA256.hexdigest(bytes) == sha
        bytes
      end
      pointer = File.join(root, "active-paired-host-update-#{namespace}")
      directory = read.call(pointer, receipt.fetch("pointer")).chomp
      Util.fail!("unexpected predecessor transaction path") unless
        File.dirname(directory) == File.join(root, "paired-host-updates-#{namespace}") &&
        File.basename(directory).match?(/\Apaired-#{Regexp.escape(namespace)}-update-[a-z0-9-]+\z/) &&
        File.realpath(directory) == directory
      Util.directory!(directory, "committed predecessor transaction", mode: 0o700, owner: Process.euid)
      bytes = read.call(File.join(directory, "successor-profile.json"), receipt.fetch("profile"))
      prior = JSON.parse(bytes, object_class: Util::DuplicateRejectingHash)
      candidate = prior.fetch("candidate")
      Util.fail!("committed predecessor profile differs") unless
        [SESSION_DISPLAY_SCHEMA, SESSION_REPLACEMENT_SCHEMA].include?(prior["schema"]) &&
        prior["namespace"] == namespace && prior["candidateIdleDisplay"] == "sole-apple-headless-1920x1080" &&
        prior.fetch("source").values_at("commit", "tree") == receipt.values_at("sourceCommit", "sourceTree") &&
        %w[executableSHA256 frameworkSHA256 infoPlistSHA256 executableCDHash].all? { |k| candidate[k] == @baseline[k] } &&
        prior.fetch("launchSnapshot").fetch("sha256") == @baseline["launchPlistSHA256"] &&
        candidate.fetch("copyManifest").fetch("sha256") == @baseline.fetch("copyManifest").fetch("sha256")
      read.call(File.join(directory, "v91-candidate-app-copy-manifest.txt"), candidate.fetch("copyManifest").fetch("sha256"))
      journal = read.call(File.join(directory, "journal.log"), receipt.fetch("journal"))
      result = read.call(File.join(directory, "result.txt"), receipt.fetch("result"))
      safety = read.call(File.join(directory, "commit-safety-proof.txt"), receipt.fetch("safety"))
      self.class.verify_session_commit!(receipt, candidate, journal, result, safety)
    rescue JSON::ParserError, KeyError, Errno::ENOENT, TypeError
      Util.fail!("incomplete committed predecessor evidence")
    end

    def self.verify_session_commit!(receipt, candidate, journal, result, safety)
      lines = journal.lines.map(&:chomp)
      order = %w[BEGUN INPUTS_VERIFIED STOP_INTENT INSTALL_HOLDS_VERIFIED PREDECESSOR_STOPPED PREDECESSOR_HELD
                 CANDIDATE_PUBLISHED CANDIDATE_BOOTSTRAPPED READY_VERIFIED COMMIT_INTENT
                 CANDIDATE_COMMIT_IRREVERSIBLE COMMITTED_CANDIDATE]
      Util.fail!("incomplete predecessor journal") unless
        lines.shift == "OPENSTEAMER_PAIRED_HOST_UPDATE_SUCCESSOR_#{receipt.fetch('profile')}" &&
        lines.map { |line| line[/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ STATE ([A-Z_]+)\z/, 1] } == order
      shared = result.lines.drop(2)
      Util.fail!("invalid predecessor result") unless result.lines.first(2).map(&:chomp) == [
        "result=pending-terminal", "terminal_required=CANDIDATE_COMMIT_IRREVERSIBLE,COMMITTED_CANDIDATE"
      ] && shared.size == 7 && shared[0].match?(/\Apid=[1-9][0-9]*\n\z/) &&
        shared[1].match?(/\Anonce=[a-f0-9]{64}\n\z/) && shared[2] == "target=candidate\n" &&
        shared[3] == "selected=#{Legacy::Pins::HEADLESS_DISPLAY_MODE}\n" &&
        shared[4] == "candidate_executable_sha256=#{candidate.fetch('executableSHA256')}\n" &&
        shared[5].match?(/\Apayload_manifest_sha256=[a-f0-9]{64}\n\z/) && shared[6].match?(/\Ahandoff_sha256=[a-f0-9]{64}\n\z/)
      routes = "input=com.elamin.opensteamer.virtual-microphone.input output=BuiltInSpeakerDevice system=BuiltInSpeakerDevice"
      Util.fail!("predecessor safety proof differs") unless safety ==
        "result=success-pending-terminal\nterminal_required=COMMITTED_CANDIDATE\n" +
        "point_of_no_return=CANDIDATE_COMMIT_IRREVERSIBLE\n" + shared.join +
        "route_monitor=RESULT notifications=0 teardown=clean #{routes}\n"
      true
    end

    def validate_baseline!
      keys = %w[schema mode sourceBuildProvenance executableSHA256 frameworkSHA256 infoPlistSHA256 executableCDHash designatedRequirement launchPlistSHA256 copyManifest bundleVerifier observerDirectory]
      Util.fail!("expected an independently reviewed baseline") unless @baseline["mode"] == MODE
      Util.fail!("session predecessors require a committed transaction") unless
        session_predecessor? == (@baseline["schema"] == COMMITTED_BASELINE_SCHEMA)
      case @baseline["schema"]
      when COMMITTED_BASELINE_SCHEMA
        keys << "transaction"
        Util.fail!("invalid committed baseline provenance") unless @baseline["sourceBuildProvenance"] == "retained-committed-session"
      when BASELINE_SCHEMA
        Util.fail!("baseline source provenance was not independently reviewed") unless @baseline["sourceBuildProvenance"] == "unestablished"
      when PROVEN_BASELINE_SCHEMA
        keys << "reviewedBuildEvidence"
        Util.fail!("known baseline lacks source build evidence") unless @baseline["sourceBuildProvenance"] == "independently-reviewed-source-build"
        require_descriptor!(@baseline["reviewedBuildEvidence"], "predecessor build evidence")
        build = read_record!(@baseline.fetch("reviewedBuildEvidence"), "predecessor build evidence")
        Checks.shape!(build, %w[schema review sourceCommit sourceTree executableSHA256 frameworkSHA256 infoPlistSHA256 executableCDHash frameworkCDHash copyManifestSHA256 buildLog], "predecessor build evidence")
        %w[sourceCommit sourceTree].each { |k| Checks.hash!(build[k], 40, "predecessor #{k}") }
        Util.fail!("baseline does not match the reviewed predecessor build") unless
          build["schema"] == BUILD_SCHEMA && build["review"] == @baseline["sourceBuildProvenance"] &&
          %w[executableSHA256 frameworkSHA256 infoPlistSHA256 executableCDHash].all? { |k| build[k] == @baseline[k] } &&
          build.fetch("copyManifestSHA256") == @baseline.fetch("copyManifest").fetch("sha256")
        require_descriptor!(build["buildLog"], "prior build log")
        Checks.file!(build.fetch("buildLog"), "prior build log", mode: 0o600)
      else
        Util.fail!("unrecognized reviewed baseline schema")
      end
      Checks.shape!(@baseline, keys, "baseline")
      %w[executableSHA256 frameworkSHA256 infoPlistSHA256 launchPlistSHA256].each do |key|
        Checks.hash!(@baseline[key], 64, "baseline #{key}")
      end
      Checks.hash!(@baseline["executableCDHash"], 40, "baseline CDHash")
      Util.fail!("baseline changed the preserved signing requirement") unless
        @baseline["designatedRequirement"] == Legacy::Pins::APPROVED_PREDECESSOR_REFERENCE_DESIGNATED_REQUIREMENT
      Util.fail!("baseline changed the preserved launch contract") unless
        @baseline["launchPlistSHA256"] == Legacy::Pins::LAUNCH_AGENT_SHA256
      %w[copyManifest bundleVerifier].each { |key| require_descriptor!(@baseline[key], "baseline #{key}") }
      verifier = @baseline.fetch("bundleVerifier")
      Util.fail!("baseline verifier must match an exact reviewed tracked predecessor verifier") unless
        PREDECESSOR_VERIFIERS.any? do |relative, digest|
          verifier["path"] == File.join(Legacy::Pins::TOOLING_ROOT, relative) && verifier["sha256"] == digest
        end
      Checks.absolute!(@baseline["observerDirectory"], "baseline observer directory")
      Util.fail!("baseline observer directory differs from immutable trusted observer evidence") unless
        @baseline["observerDirectory"] == Legacy::Pins::OBSERVER_EVIDENCE
      verify_committed_session_baseline! if session_predecessor?
    end

    def build_pins
      source = @profile.fetch("source")
      runtime = Legacy::Pins::RUNTIME_ROOT
      route_pins = {}
      if session_scoped_display?
        routes = self.class.reviewed_routes!(@profile.fetch("idleAudioRoutes"))
        route_names = %w[input output system].map { |type| "#{type}=#{JSON.parse(routes.fetch(type)).fetch('uid')}" }.join(" ")
        route_pins = { ROUTES: routes, ROUTE_MONITOR_READY: "READY #{route_names}",
                       ROUTE_MONITOR_RESULT: "RESULT notifications=0 teardown=clean #{route_names}" }
      end
      {
        SOURCE_BRANCH: source.fetch("branch"), SOURCE_UPSTREAM: source.fetch("upstream"),
        SOURCE_COMMIT: source.fetch("commit"), SOURCE_TREE: source.fetch("tree"),
        TOOLING_FILES: session_scoped_display? ? TOOL_FILES.merge("macOS/scripts/opensteamer-session-display-physical-trial.rb" => 0o644) : TOOL_FILES,
        V90_CDHASH: @baseline.fetch("executableCDHash"),
        V90_DESIGNATED_REQUIREMENT: @baseline.fetch("designatedRequirement"),
        V90_EXECUTABLE_SHA256: @baseline.fetch("executableSHA256"),
        V90_FRAMEWORK_SHA256: @baseline.fetch("frameworkSHA256"),
        V90_INFO_PLIST_SHA256: @baseline.fetch("infoPlistSHA256"),
        V90_APP_MANIFEST_SHA256: @baseline.fetch("copyManifest").fetch("sha256"),
        V90_BUNDLE_VERIFIER_SOURCE: @baseline.fetch("bundleVerifier").fetch("path"),
        V90_BUNDLE_VERIFIER_SHA256: @baseline.fetch("bundleVerifier").fetch("sha256"),
        V90_COMMITTED_COPY_MANIFEST: @baseline.fetch("copyManifest").fetch("path"),
        OBSERVER_EVIDENCE: @baseline.fetch("observerDirectory"), V90_HELPERS: Legacy::Pins::V90_HELPERS,
        V91_UPDATE_ROOT: "#{runtime}/paired-host-updates-#{@namespace}",
        V91_PENDING_POINTER: "#{runtime}/pending-paired-host-update-#{@namespace}",
        V91_ACTIVE_POINTER: "#{runtime}/active-paired-host-update-#{@namespace}",
        V91_LOCK: "#{runtime}/paired-host-update-#{@namespace}.lock",
        V91_JOURNAL_HEADER: "OPENSTEAMER_PAIRED_HOST_UPDATE_SUCCESSOR_#{@profile_sha}",
        PAYLOAD_SCHEMA: "opensteamer.prebuilt-host-successor-payload.v1",
        PAYLOAD_KEYS: Legacy::Pins::PAYLOAD_KEYS + %w[successorProfileSHA256 artifactBuildEvidenceSHA256 artifactBuildLogSHA256]
      }.merge(route_pins)
    end

    def map_record(text, outgoing)
      text.lines.map do |line|
        key, value = line.chomp.split("=", 2)
        next line unless value
        translated = case key
        when "terminal_required", "point_of_no_return"
          value.split(",", -1).map { |state| outgoing ? state_out(state) : state_in(state) }.join(",")
        when "target"
          mapping = { "v91" => "candidate", "exact-v90" => "exact-predecessor" }
          if outgoing
            mapping.fetch(value, value)
          else
            Util.fail!("successor proof contains legacy target") if mapping.key?(value)
            mapping.key(value) || value
          end
        else value
        end
        "#{key}=#{translated}#{line.end_with?("\n") ? "\n" : ""}"
      end.join
    end
  end
end
