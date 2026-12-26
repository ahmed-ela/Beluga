#!/bin/zsh
# Pinned entry point for V91 deployment attempts using a reusable sealed build.
# Live modes remain gated by the exact compiled predecessor-reference digest and clean tooling.
set -euo pipefail
umask 077

readonly SCRIPT_NAME='run-opensteamer-host-v91-cutover'
readonly ARTIFACT_ROOT='/Users/ahmed/Library/Developer/BelugaHostReleases'
readonly TOOLING_ROOT="${ARTIFACT_ROOT}/source"
readonly DATA_DEVICE=$(/usr/bin/stat -f '%d' /System/Volumes/Data)
typeset TOOLING_BRANCH='fix/screen-quality-small-step'
typeset TOOLING_UPSTREAM='origin/fix/screen-quality-small-step'
readonly TOOLING_REMOTE_URL='https://github.com/ahmed-ela/Beluga.git'
readonly EXPECTED_SCRIPT_DIRECTORY="${TOOLING_ROOT}/macOS/scripts"
readonly LAUNCHER_BASENAME='run-opensteamer-host-v91-cutover.sh'
readonly CONTROLLER_BASENAME='opensteamer-host-v91-cutover-controller.rb'
readonly MONITOR_BASENAME='opensteamer-v91-coreaudio-route-monitor.swift'
readonly ASSEMBLER_BASENAME='assemble-v91-sealed-host-oracle-capsule.sh'
readonly PREPARER_BASENAME='prepare-v91-sealed-host-oracle-handoff.sh'
readonly READINESS_BASENAME='verify-v91-secondary-viewer-readiness.sh'
readonly V90_BUNDLE_VERIFIER_BASENAME='verify-mac-host-bundle.sh'
readonly CONTROLLER_SHA256='4336a931a3b55980bf0ec69bd4efcda0e109981553cf4d76b5abbf3512fb4c2b'
readonly MONITOR_SHA256='b7ffc3c939ff2b19d1f85305335b3363555a967a76b38b034db377209f88bf86'
readonly V90_BUNDLE_VERIFIER_SHA256='02a348a88d25b76ab95d45620d823339212bb53ee0f39bfb3a52f04240d3d745'
readonly RUBY='/usr/bin/ruby'
readonly RUBY_SHA256='9d6ff3e289c7d908e3c785e0bedd6692d1d6a3377965c88c04d847104b7c892c'
readonly SWIFTC='/Library/Developer/CommandLineTools/usr/bin/swiftc'
readonly SWIFTC_TARGET='swift-frontend'
readonly SWIFTC_SHA256='f0bce5c648dcd580f0016ebd49c7a4db1cd501fe2b357b75e60dbe5667851e1e'
readonly SWIFTC_IDENTITY="${DATA_DEVICE}:7277952"
readonly MACOS_SDK='/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk'
readonly MACOS_SDK_TARGET='MacOSX26.5.sdk'
readonly MACOS_SDK_IDENTITY="${DATA_DEVICE}:7281185"
readonly MACOS_SDK_SETTINGS_SHA256='f8d005f09381389167f9e0aeaa169bc9e7dff162ef22ca2fd8e98df7ff1acafe'
readonly APPROVED_PREDECESSOR_REFERENCE_SHA256='553892526e1f9de1e6d67b5556b3c2c008d9b48bbd553eb799c2260ee184ac66'
readonly LAUNCHER_ATTESTATION='opensteamer-v91-pinned-launcher-v1'
readonly SUCCESSOR_INPUTS_SHA256='58f523daf6789119f7a1ecb7091230617b62018fd9a6142e1fec1ee7b2ced539'
readonly SUCCESSOR_CONTRACT_SHA256='c163bab42edd9a5c0570f1724b39fbd77e3f2019b9895b3ecb5c4b776c906eaa'
readonly SESSION_DISPLAY_TRIAL_SHA256='60092827fecee7167f3646a317fab89de758a630ac3bfd6cdbc16a4341c395ab'
readonly SUCCESSOR_IMPORTER_SHA256='bb7d70ad42388627d7680dc85a06136c3cd32f420da27bf120cad28a95556e3c'

fail() {
    print -u2 -- "${SCRIPT_NAME}: $*"
    exit 1
}

sha256_file() {
    /usr/bin/shasum -a 256 "$1" | /usr/bin/awk '
        {
            candidate=substr($0, 1, 64)
            separator=substr($0, 65, 2)
            if (length(candidate) == 64 && candidate ~ /^[0-9a-f]+$/ &&
                separator ~ /^[[:space:]][ *]$/) {
                value=candidate
                count++
            }
        }
        END { if (count != 1) exit 1; print value }
    '
}

assert_no_acl_or_xattrs() {
    local path=$1 label=$2 mode attributes
    mode=$(/bin/ls -lde "$path" | /usr/bin/awk 'NR == 1 { print $1 }') \
        || fail "could not inspect ${label} ACL"
    [[ "$mode" != *+* ]] || fail "${label} has an ACL"
    attributes=$(/usr/bin/xattr "$path" 2>/dev/null) \
        || fail "could not inspect ${label} xattrs"
    [[ -z "$attributes" ]] || fail "${label} has extended attributes"
}

verify_regular_file() {
    local path=$1 digest=$2 owner=$3 mode=$4 flags=$5 label=$6 metadata
    verify_regular_metadata "$path" "$owner" "$mode" "$flags" "$label"
    [[ "$(sha256_file "$path")" == "$digest" ]] || fail "${label} digest changed"
}

verify_regular_metadata() {
    local path=$1 owner=$2 mode=$3 flags=$4 label=$5 metadata
    [[ -f "$path" && ! -L "$path" ]] || fail "${label} is not a real file"
    metadata=$(/usr/bin/stat -f '%u:%Lp:%l:%f' "$path") \
        || fail "could not stat ${label}"
    [[ "$metadata" == "${owner}:${mode}:1:${flags}" ]] \
        || fail "${label} metadata changed"
    assert_no_acl_or_xattrs "$path" "$label"
}

verify_directory_metadata() {
    local path=$1 owner=$2 mode=$3 flags=$4 label=$5 metadata
    [[ -d "$path" && ! -L "$path" ]] || fail "${label} is not a real directory"
    metadata=$(/usr/bin/stat -f '%u:%Lp:%f' "$path") \
        || fail "could not stat ${label}"
    [[ "$metadata" == "${owner}:${mode}:${flags}" ]] \
        || fail "${label} metadata changed"
    assert_no_acl_or_xattrs "$path" "$label"
}

git_value() {
    /usr/bin/git -C "$TOOLING_ROOT" "$@" \
        || fail "Git tooling proof failed: git $*"
}

verify_clean_remote_tooling() {
    local root branch upstream fetch_urls push_urls head tree upstream_head worktree_status remote_record
    local relative path tracked working_blob head_blob mode

    root=$(git_value rev-parse --show-toplevel)
    [[ "$root" == "$TOOLING_ROOT" && "${root:A}" == "$TOOLING_ROOT" ]] \
        || fail 'tooling Git root is not the canonical reviewed worktree'
    verify_directory_metadata "$root" 501 755 0 'V91 tooling root'
    branch=$(git_value symbolic-ref --short HEAD)
    upstream=$(git_value rev-parse --abbrev-ref --symbolic-full-name '@{u}')
    [[ "$branch" == "$TOOLING_BRANCH" ]] || fail 'tooling branch differs from pinned V91 branch'
    [[ "$upstream" == "$TOOLING_UPSTREAM" ]] || fail 'tooling upstream differs from pinned V91 upstream'

    fetch_urls=$(git_value remote get-url --all origin)
    push_urls=$(git_value remote get-url --push --all origin)
    [[ "$fetch_urls" == "$TOOLING_REMOTE_URL" ]] || fail 'tooling origin fetch URL differs'
    [[ "$push_urls" == "$TOOLING_REMOTE_URL" ]] || fail 'tooling origin push URL differs'

    head=$(git_value rev-parse HEAD)
    tree=$(git_value rev-parse 'HEAD^{tree}')
    upstream_head=$(git_value rev-parse '@{u}')
    [[ "$head" =~ ^[0-9a-f]{40}$ && "$tree" =~ ^[0-9a-f]{40}$ ]] \
        || fail 'tooling HEAD/tree identity is malformed'
    [[ "$head" == "$upstream_head" ]] || fail 'tooling HEAD differs from local upstream'
    worktree_status=$(git_value status --porcelain=v1 --untracked-files=all)
    [[ -z "$worktree_status" ]] || fail 'tooling worktree is not clean'
    remote_record=$(git_value ls-remote --exit-code --refs --heads origin "refs/heads/${branch}")
    [[ "$remote_record" == "${head}"$'\t'"refs/heads/${branch}" ]] \
        || fail 'fresh remote branch tip differs from exact tooling HEAD'

    for relative in \
        "macOS/scripts/${ASSEMBLER_BASENAME}" \
        "macOS/scripts/${CONTROLLER_BASENAME}" \
        "macOS/scripts/${MONITOR_BASENAME}" \
        "macOS/scripts/${PREPARER_BASENAME}" \
        "macOS/scripts/${READINESS_BASENAME}" \
        "macOS/scripts/${V90_BUNDLE_VERIFIER_BASENAME}" \
        "macOS/scripts/opensteamer-host-successor-inputs.rb" \
        "macOS/scripts/opensteamer-session-display-physical-trial.rb" \
        "macOS/scripts/opensteamer-host-successor-contract.rb" \
        "macOS/scripts/import-prebuilt-host-successor.rb" \
        "macOS/scripts/verify-beluga-host-bundle.sh" \
        "macOS/scripts/${LAUNCHER_BASENAME}"
    do
        case "$relative" in
            */opensteamer-host-successor-inputs.rb|*/opensteamer-session-display-physical-trial.rb|*/opensteamer-host-successor-contract.rb|*/import-prebuilt-host-successor.rb|*/verify-beluga-host-bundle.sh)
                [[ "${1:-}" == successor ]] || continue ;;
        esac
        path="${TOOLING_ROOT}/${relative}"
        case "$relative" in
            *"/${ASSEMBLER_BASENAME}"|*"/${PREPARER_BASENAME}"|*"/${LAUNCHER_BASENAME}"|*"/${READINESS_BASENAME}"|*"/${V90_BUNDLE_VERIFIER_BASENAME}"|*/verify-beluga-host-bundle.sh) mode=755 ;;
            *) mode=644 ;;
        esac
        verify_regular_metadata "$path" 501 "$mode" 0 "tracked V91 tooling file ${relative}"
        tracked=$(git_value ls-files --error-unmatch -- "$relative")
        [[ "$tracked" == "$relative" ]] || fail "V91 tooling file is not uniquely tracked: ${relative}"
        working_blob=$(git_value hash-object --no-filters -- "$relative")
        head_blob=$(git_value rev-parse "HEAD:${relative}")
        [[ "$working_blob" =~ ^[0-9a-f]{40}$ && "$working_blob" == "$head_blob" ]] \
            || fail "V91 tooling bytes differ from tracked HEAD: ${relative}"
        case "$relative" in
            *"/${ASSEMBLER_BASENAME}") TOOLING_ASSEMBLER_BLOB=$head_blob ;;
            *"/${LAUNCHER_BASENAME}") TOOLING_LAUNCHER_BLOB=$head_blob ;;
        esac
    done
    TOOLING_COMMIT=$head
    TOOLING_TREE=$tree
}

readonly LAUNCHER=${0:A}
readonly SCRIPT_DIRECTORY=${LAUNCHER:h}
[[ "$SCRIPT_DIRECTORY" == "$EXPECTED_SCRIPT_DIRECTORY" ]] \
    || fail 'launcher is not running from the authoritative reviewed worktree'
[[ "$LAUNCHER" == "${EXPECTED_SCRIPT_DIRECTORY}/${LAUNCHER_BASENAME}" ]] \
    || fail 'launcher path differs from the canonical reviewed path'
readonly CONTROLLER="${SCRIPT_DIRECTORY}/${CONTROLLER_BASENAME}"
readonly MONITOR="${SCRIPT_DIRECTORY}/${MONITOR_BASENAME}"
readonly V90_BUNDLE_VERIFIER="${SCRIPT_DIRECTORY}/${V90_BUNDLE_VERIFIER_BASENAME}"

[[ "${ARTIFACT_ROOT:A}" == "$ARTIFACT_ROOT" && "$(/usr/bin/stat -f '%d' "$ARTIFACT_ROOT")" == "$DATA_DEVICE" ]] \
    || fail 'artifact root is not on the internal data volume'
verify_directory_metadata "$ARTIFACT_ROOT" 501 700 0 'private internal artifact root'
verify_regular_metadata "$LAUNCHER" 501 755 0 'V91 launcher'

verify_regular_file "$CONTROLLER" "$CONTROLLER_SHA256" 501 644 0 'controller source'
verify_regular_file "$MONITOR" "$MONITOR_SHA256" 501 644 0 'route-monitor source'
verify_regular_file \
    "$V90_BUNDLE_VERIFIER" "$V90_BUNDLE_VERIFIER_SHA256" 501 755 0 \
    'V90-compatible bundle verifier'
verify_regular_file "$RUBY" "$RUBY_SHA256" 0 555 524320 'system Ruby'

[[ -L "$SWIFTC" && "$(/usr/bin/readlink "$SWIFTC")" == "$SWIFTC_TARGET" ]] \
    || fail 'pinned swiftc link changed'
readonly SWIFTC_REAL=${SWIFTC:A}
verify_regular_file "$SWIFTC_REAL" "$SWIFTC_SHA256" 0 755 32 'swiftc executable'
/usr/bin/codesign --verify --strict -R='anchor apple' "$SWIFTC_REAL" || fail 'invalid Apple compiler signature'
[[ "$(/usr/bin/stat -f '%d:%i' "$SWIFTC_REAL")" == "$SWIFTC_IDENTITY" ]] \
    || fail 'swiftc filesystem identity changed'

[[ -L "$MACOS_SDK" && "$(/usr/bin/readlink "$MACOS_SDK")" == "$MACOS_SDK_TARGET" ]] \
    || fail 'pinned macOS SDK link changed'
readonly MACOS_SDK_REAL=${MACOS_SDK:A}
[[ -d "$MACOS_SDK_REAL" && ! -L "$MACOS_SDK_REAL" \
    && "$(/usr/bin/stat -f '%u:%Lp:%d:%i:%f' "$MACOS_SDK_REAL")" \
        == "0:755:${MACOS_SDK_IDENTITY}:0" ]] \
    || fail 'pinned macOS SDK identity changed'
assert_no_acl_or_xattrs "$MACOS_SDK_REAL" 'macOS SDK'
verify_regular_file \
    "${MACOS_SDK}/SDKSettings.json" "$MACOS_SDK_SETTINGS_SHA256" 0 644 0 \
    'macOS SDK settings'

(( $# >= 1 )) || fail \
    'usage: launcher --self-test-v91-cutover | --verify-v91-cutover-preflight <capsule> <handoff-sha256> <payload-sha256> | --execute-authorized-v91-cutover <capsule> <handoff-sha256> <payload-sha256>'
readonly MODE=$1
typeset -g TOOLING_COMMIT=''
typeset -g TOOLING_TREE=''
typeset -g TOOLING_LAUNCHER_BLOB=''
typeset -g TOOLING_ASSEMBLER_BLOB=''
case "$MODE" in
    --self-test-v91-cutover)
        (( $# == 1 )) || fail 'self-test accepts no arguments'
        ;;
    --verify-v91-cutover-preflight|--execute-authorized-v91-cutover)
        (( $# == 4 )) || fail 'live mode requires capsule root and exactly two external digests'
        [[ "$APPROVED_PREDECESSOR_REFERENCE_SHA256" =~ ^[0-9a-f]{64}$ ]] \
            || fail 'compiled approved predecessor-reference digest is invalid'
        verify_clean_remote_tooling
        ;;
    --trial-authorized-successor-display|--verify-successor-cutover-preflight|--execute-authorized-successor-cutover)
        (( $# == 6 )) || fail 'successor mode requires profile/digest and capsule/two digests'
        verify_regular_file "${SCRIPT_DIRECTORY}/opensteamer-host-successor-inputs.rb" \
            "$SUCCESSOR_INPUTS_SHA256" 501 644 0 'successor inputs'
        verify_regular_file "${SCRIPT_DIRECTORY}/opensteamer-session-display-physical-trial.rb" \
            "$SESSION_DISPLAY_TRIAL_SHA256" 501 644 0 'session display trial'
        verify_regular_file "${SCRIPT_DIRECTORY}/opensteamer-host-successor-contract.rb" \
            "$SUCCESSOR_CONTRACT_SHA256" 501 644 0 'successor contract'
        verify_regular_file "${SCRIPT_DIRECTORY}/import-prebuilt-host-successor.rb" \
            "$SUCCESSOR_IMPORTER_SHA256" 501 644 0 'successor importer'
        profile_tooling=$(/usr/bin/env -i HOME=/Users/ahmed PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C \
            "$RUBY" --disable-gems "$CONTROLLER" --print-successor-tooling-contract "$2" "$3") \
            || fail 'successor profile failed strict validation'
        profile_lines=("${(@f)profile_tooling}")
        (( ${#profile_lines} == 2 )) || fail 'successor profile tooling contract is ambiguous'
        TOOLING_BRANCH=$profile_lines[1]
        TOOLING_UPSTREAM=$profile_lines[2]
        verify_clean_remote_tooling successor
        ;;
    *)
        fail 'unknown V91 controller mode'
        ;;
esac

exec /usr/bin/env -i \
    HOME=/Users/ahmed \
    USER=ahmed \
    LOGNAME=ahmed \
    PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    TMPDIR=/private/tmp \
    LC_ALL=C \
    OPENSTEAMER_V91_LAUNCHER_ATTESTATION="$LAUNCHER_ATTESTATION" \
    OPENSTEAMER_V91_LAUNCHER_PATH="$LAUNCHER" \
    OPENSTEAMER_V91_TOOLING_COMMIT="$TOOLING_COMMIT" \
    OPENSTEAMER_V91_TOOLING_TREE="$TOOLING_TREE" \
    OPENSTEAMER_V91_LAUNCHER_BLOB="$TOOLING_LAUNCHER_BLOB" \
    OPENSTEAMER_V91_ASSEMBLER_BLOB="$TOOLING_ASSEMBLER_BLOB" \
    "$RUBY" --disable-gems "$CONTROLLER" "$@"
