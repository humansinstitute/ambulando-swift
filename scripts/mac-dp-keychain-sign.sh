#!/bin/zsh
# Shared helper sourced by scripts/mac-install.sh and scripts/build-local-agent-runtime.sh to resolve, validate,
# and independently verify macOS Data Protection Keychain signing prerequisites (stable signing identity +
# bundle-isolated provisioning profile and entitlements) without mutating committed Config/*.entitlements files.
#
# Sets (from dpk_prepare_bundle):
#   DPK_MODE               "enabled" | "unavailable"
#   DPK_ENTITLEMENTS_FILE  path to entitlements plist to pass to codesign (either temp merged plist or base plist)
#   DPK_TEMP_ENTITLEMENTS  temp file path to clean up after signing (empty if none)
#   DPK_ACCESS_GROUP       "<TeamID>.<BundleID>" when enabled, empty otherwise
#   DPK_REASON             human-readable explanation when unavailable

# Creates a randomized temporary file safely on macOS BSD mktemp (trailing X's only, no suffix).
dpk_mktemp() {
    local prefix=${1:-ambulando-dpk}
    local tmp_base=${${TMPDIR:-/tmp}%/}
    mktemp "${tmp_base}/${prefix}.XXXXXXXXXX"
}

# Scans a PEM certificate stream for the exact public certificate matching want_sha (40-char uppercase hex SHA-1)
# and prints its 10-character Apple Team ID from the X.509 Subject OU field.
# Never reads or exports private keys.
# Returns:
#   0  matched exact certificate and extracted unique 10-character Team ID from Subject OU
#   1  certificate matching want_sha was not present in the stream
#   2  matched exact certificate, but Subject OU did not contain a unique 10-character Apple Team ID
_dpk_team_from_pem_stream() {
    local want_sha=${(U)1} pem_stream=$2
    local line pem="" in_cert=0 info fp_hex info_line ou_val
    local -a team_ous=()

    for line in ${(f)pem_stream}; do
        line=${line%$'\r'}
        if [[ $line == "-----BEGIN CERTIFICATE-----" ]]; then
            pem="$line"$'\n'
            in_cert=1
            continue
        fi
        if (( in_cert )); then
            pem+="$line"$'\n'
            if [[ $line == "-----END CERTIFICATE-----" ]]; then
                in_cert=0
                info=$(print -rn -- "$pem" | openssl x509 -noout -fingerprint -sha1 -subject -nameopt sep_multiline,sname 2>/dev/null || true)
                pem=""
                [[ -n $info ]] || continue
                fp_hex=""
                team_ous=()
                for info_line in ${(f)info}; do
                    info_line=${info_line%$'\r'}
                    if [[ $info_line =~ '^[[:space:]]*[Ss][Hh][Aa]-?1[[:space:]]+[Ff]ingerprint=(.+)$' ]]; then
                        fp_hex=${match[1]//:/}
                        fp_hex=${fp_hex//[[:space:]]/}
                        fp_hex=${(U)fp_hex}
                    elif [[ $info_line =~ '^[[:space:]]*OU[[:space:]]*=[[:space:]]*([A-Z0-9]{10})[[:space:]]*$' ]]; then
                        ou_val=$match[1]
                        (( ${team_ous[(Ie)$ou_val]} )) || team_ous+=("$ou_val")
                    fi
                done
                if [[ $fp_hex == $want_sha ]]; then
                    if (( ${#team_ous} == 1 )); then
                        print -r -- "${team_ous[1]}"
                        return 0
                    fi
                    return 2
                fi
            fi
        fi
    done
    return 1
}

# Derives the 10-character Apple Team ID from the Subject OU of the exact public signing certificate
# matching the given 40-character SHA-1 fingerprint (via security find-certificate + openssl x509).
# Does NOT parse the display name suffix (Apple Development display names end in a User ID, not Team ID).
dpk_team_from_cert_sha1() {
    local want_sha=${(U)1} cert_name=${2:-}
    [[ $want_sha =~ '^[0-9A-F]{40}$' ]] || return 1

    local pem_stream="" team="" rc=1
    if [[ -n $cert_name ]]; then
        pem_stream=$(security find-certificate -a -c "$cert_name" -p 2>/dev/null || true)
        if [[ -n $pem_stream ]]; then
            rc=0
            team=$(_dpk_team_from_pem_stream "$want_sha" "$pem_stream") || rc=$?
            if (( rc == 0 )); then
                print -r -- "$team"
                return 0
            fi
            (( rc == 2 )) && return 1
        fi
    fi

    pem_stream=$(security find-certificate -a -p 2>/dev/null || true)
    [[ -n $pem_stream ]] || return 1
    if team=$(_dpk_team_from_pem_stream "$want_sha" "$pem_stream"); then
        print -r -- "$team"
        return 0
    fi
    return 1
}

# Resolves a non-ad-hoc signing identity (40-hex SHA-1 hash or display name) via security find-identity.
# Prints "<SHA1>|<DISPLAY_NAME>|<TEAM_ID>" on stdout and returns 0; prints diagnostic on stderr and returns 1 otherwise.
dpk_resolve_identity() {
    local identity=$1 identity_name=${2:-}
    if [[ -z $identity || $identity == - ]]; then
        print -u2 "ad-hoc signing is not a stable signing identity"
        return 1
    fi
    local raw_identities
    if ! raw_identities=$(security find-identity -v -p codesigning 2>&1); then
        print -u2 "could not inspect codesigning identities in keychain: $raw_identities"
        return 1
    fi

    local -a exact_sha=() exact_name=() sub_sha=() sub_name=()
    local line sha name
    local is_sha=0 want_sha=""
    if [[ $identity =~ '^[0-9A-Fa-f]{40}$' ]]; then
        is_sha=1
        want_sha=${(U)identity}
    fi

    for line in ${(f)raw_identities}; do
        if [[ $line =~ '^[[:space:]]*[0-9]+\)[[:space:]]+([0-9A-Fa-f]{40})[[:space:]]+"([^"]+)"' ]]; then
            sha=${(U)match[1]}
            name=$match[2]
            if (( is_sha )); then
                if [[ $sha == $want_sha ]]; then
                    exact_sha+=("$sha")
                    exact_name+=("$name")
                fi
            else
                if [[ $name == $identity ]]; then
                    exact_sha+=("$sha")
                    exact_name+=("$name")
                elif [[ $name == *"$identity"* ]]; then
                    sub_sha+=("$sha")
                    sub_name+=("$name")
                fi
            fi
        fi
    done

    local matched_sha="" matched_name=""
    if (( ${#exact_sha} == 1 )); then
        matched_sha=${exact_sha[1]}
        matched_name=${exact_name[1]}
    elif (( ${#exact_sha} > 1 )); then
        print -u2 "signing identity '$identity' is ambiguous (${#exact_sha} valid certificates share that name); set AMBULANDO_SIGN_IDENTITY to its 40-character SHA-1 hash (security find-identity -v -p codesigning)"
        return 1
    elif (( ! is_sha && ${#sub_sha} == 1 )); then
        matched_sha=${sub_sha[1]}
        matched_name=${sub_name[1]}
    elif (( ! is_sha && ${#sub_sha} > 1 )); then
        print -u2 "signing identity '$identity' matched ${#sub_sha} certificates; set AMBULANDO_SIGN_IDENTITY to the exact name or 40-character SHA-1 hash"
        return 1
    else
        print -u2 "signing identity '$identity' was not found among valid codesigning identities in your keychain (run: security find-identity -v -p codesigning)"
        return 1
    fi

    local team=""
    team=$(dpk_team_from_cert_sha1 "$matched_sha" "$matched_name" || true)
    if [[ ! $team =~ '^[A-Z0-9]{10}$' ]]; then
        print -u2 "could not determine 10-character Apple Team ID from Subject OU of signing certificate '$matched_name' ($matched_sha)"
        return 1
    fi

    print -r -- "${matched_sha}|${matched_name}|${team}"
    return 0
}

# Validates one candidate .provisionprofile for expected bundle_id, expected_team, and optional expected_cert_sha1.
# Prints "<team>|<app_id>" on stdout and returns 0 if valid; prints diagnostic reason on stderr and returns 1 otherwise.
dpk_validate_profile() {
    local profile=$1 expected_bundle=$2 expected_team=$3 expected_cert_sha1=${4:-}
    [[ -f "$profile" ]] || { print -u2 "provisioning profile not found: $profile"; return 1; }

    local decoded
    decoded=$(dpk_mktemp "ambulando-profile") || { print -u2 "could not create temporary file for profile validation"; return 1; }
    {
        if ! security cms -D -i "$profile" >"$decoded" 2>/dev/null; then
            print -u2 "could not decode CMS provisioning profile: $profile"
            return 1
        fi

        local team ent_team app_id
        team=$(/usr/libexec/PlistBuddy -c "Print :TeamIdentifier:0" "$decoded" 2>/dev/null || true)
        if [[ ! $team =~ '^[A-Z0-9]{10}$' ]]; then
            print -u2 "provisioning profile is missing a valid 10-character TeamIdentifier: $profile"
            return 1
        fi
        if [[ -n $expected_team && $team != $expected_team ]]; then
            print -u2 "provisioning profile TeamIdentifier '$team' does not match signing identity team '$expected_team': $profile"
            return 1
        fi

        ent_team=$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.developer.team-identifier" "$decoded" 2>/dev/null || true)
        if [[ -n $ent_team && $ent_team != $team ]]; then
            print -u2 "provisioning profile Entitlements:com.apple.developer.team-identifier '$ent_team' does not match TeamIdentifier '$team': $profile"
            return 1
        fi

        # If Platform is declared, require macOS (OSX) so iOS profiles are rejected.
        local plat_idx=0 plat_val has_osx=0
        if plutil -extract Platform.0 raw -o - "$decoded" >/dev/null 2>&1; then
            while plat_val=$(plutil -extract "Platform.$plat_idx" raw -o - "$decoded" 2>/dev/null); do
                [[ $plat_val == OSX ]] && has_osx=1
                (( plat_idx++ ))
            done
            if (( ! has_osx )); then
                print -u2 "provisioning profile is not a macOS (OSX) profile: $profile"
                return 1
            fi
        fi

        app_id=$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.application-identifier" "$decoded" 2>/dev/null || true)
        local expected_app_id="${team}.${expected_bundle}"
        if [[ $app_id != $expected_app_id ]]; then
            print -u2 "provisioning profile application-identifier '$app_id' does not match required '$expected_app_id': $profile"
            return 1
        fi

        # Strictly require a parseable future ExpirationDate (fail closed on missing or unparseable dates).
        local exp_iso exp_core exp_epoch now_epoch
        if ! exp_iso=$(plutil -extract ExpirationDate raw -o - "$decoded" 2>/dev/null) || [[ -z $exp_iso ]]; then
            print -u2 "provisioning profile is missing ExpirationDate: $profile"
            return 1
        fi
        if [[ $exp_iso =~ '^([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(\.[0-9]+)?Z$' ]]; then
            exp_core="${match[1]}Z"
        else
            print -u2 "provisioning profile has unreadable ExpirationDate '$exp_iso': $profile"
            return 1
        fi
        exp_epoch=$(LC_ALL=C TZ=UTC date -jf "%Y-%m-%dT%H:%M:%SZ" "$exp_core" +%s 2>/dev/null || true)
        if [[ ! $exp_epoch =~ '^[0-9]+$' ]]; then
            print -u2 "could not parse provisioning profile ExpirationDate '$exp_iso': $profile"
            return 1
        fi
        now_epoch=$(date +%s)
        if (( exp_epoch <= now_epoch )); then
            print -u2 "provisioning profile is expired ($exp_iso): $profile"
            return 1
        fi

        # Verify DeveloperCertificates is non-empty and includes expected_cert_sha1 when provided.
        local cert_idx=0 cert_b64 cert_sha1 cert_matched=0
        local want_cert_sha1=${(U)expected_cert_sha1}
        while cert_b64=$(plutil -extract "DeveloperCertificates.$cert_idx" raw -o - "$decoded" 2>/dev/null); do
            cert_sha1=$(print -rn -- "$cert_b64" | base64 -d 2>/dev/null | shasum -a 1 | awk '{print toupper($1)}')
            if [[ -n $want_cert_sha1 && $cert_sha1 == $want_cert_sha1 ]]; then
                cert_matched=1
            fi
            (( cert_idx++ ))
        done
        if (( cert_idx == 0 )); then
            print -u2 "provisioning profile has no DeveloperCertificates: $profile"
            return 1
        fi
        if [[ -n $want_cert_sha1 ]] && (( ! cert_matched )); then
            print -u2 "provisioning profile DeveloperCertificates does not include signing certificate $want_cert_sha1: $profile"
            return 1
        fi

        # Device-limited development profiles must admit this Mac. Apple
        # Silicon provisioning UDIDs differ from the hardware UUID.
        if plutil -extract ProvisionedDevices xml1 -o - "$decoded" >/dev/null 2>&1; then
            local mac_udid device device_idx=0 registered=0
            mac_udid=$(system_profiler SPHardwareDataType -json 2>/dev/null |
                plutil -extract SPHardwareDataType.0.provisioning_UDID raw -o - - 2>/dev/null) || mac_udid=""
            while device=$(plutil -extract "ProvisionedDevices.$device_idx" raw -o - "$decoded" 2>/dev/null); do
                if [[ -n $mac_udid && ${(U)device} == ${(U)mac_udid} ]]; then
                    registered=1
                    break
                fi
                (( ++device_idx ))
            done
            if (( ! registered )); then
                print -u2 "cannot confirm this Mac's provisioning UDID in profile for $expected_bundle. Register this Mac and refresh its profile."
                return 1
            fi
        fi

        # Strictly verify Entitlements:keychain-access-groups by exact element match (never substring match).
        local grp_idx=0 grp_val grp_ok=0
        while grp_val=$(plutil -extract "Entitlements.keychain-access-groups.$grp_idx" raw -o - "$decoded" 2>/dev/null); do
            if [[ $grp_val == $expected_app_id || $grp_val == "${team}.*" ]]; then
                grp_ok=1
            fi
            (( grp_idx++ ))
        done
        if (( grp_idx == 0 )); then
            print -u2 "provisioning profile is missing Entitlements:keychain-access-groups: $profile"
            return 1
        fi
        if (( ! grp_ok )); then
            print -u2 "provisioning profile keychain-access-groups does not authorize '$expected_app_id': $profile"
            return 1
        fi

        print -r -- "${team}|${expected_app_id}"
        return 0
    } always {
        rm -f "$decoded"
    }
}

# Finds and validates a provisioning profile for bundle_id, team, and signing cert SHA-1.
# Prints "<profile_path>|<team>|<app_id>" on stdout and returns 0; prints diagnostic on stderr and returns 1 otherwise.
dpk_find_profile() {
    local bundle_id=$1 expected_team=$2 expected_cert_sha1=$3 explicit_profile=${4:-}
    local validation_out=""
    if [[ -n $explicit_profile ]]; then
        if ! validation_out=$(dpk_validate_profile "$explicit_profile" "$bundle_id" "$expected_team" "$expected_cert_sha1" 2>&1); then
            print -u2 "$validation_out"
            return 1
        fi
        print -r -- "${explicit_profile}|${validation_out}"
        return 0
    fi

    local dir cand
    for dir in \
        "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles" \
        "$HOME/Library/MobileDevice/Provisioning Profiles"; do
        [[ -d "$dir" ]] || continue
        for cand in "$dir"/*.provisionprofile(N); do
            if validation_out=$(dpk_validate_profile "$cand" "$bundle_id" "$expected_team" "$expected_cert_sha1" 2>/dev/null); then
                print -r -- "${cand}|${validation_out}"
                return 0
            fi
        done
    done

    print -u2 "no matching valid macOS provisioning profile found for $bundle_id (expected ${expected_team}.${bundle_id}, unexpired, including signing certificate ${expected_cert_sha1})"
    return 1
}

# Prepares Data Protection Keychain entitlements and embedded.provisionprofile for one .app bundle.
# Usage:
#   dpk_prepare_bundle <app_bundle> <bundle_id> <base_entitlements> <identity> <identity_name> <explicit_profile> <require_dpk>
dpk_prepare_bundle() {
    local app_bundle=$1 bundle_id=$2 base_entitlements=$3 identity=$4 identity_name=$5 explicit_profile=$6 require_dpk=$7

    DPK_MODE="unavailable"
    DPK_ENTITLEMENTS_FILE="$base_entitlements"
    DPK_TEMP_ENTITLEMENTS=""
    DPK_ACCESS_GROUP=""
    DPK_REASON=""

    rm -f "$app_bundle/Contents/embedded.provisionprofile"

    if [[ ${AMBULANDO_DISABLE_DP_KEYCHAIN:-0} == 1 ]] && (( ! require_dpk )); then
        DPK_REASON="Data Protection Keychain disabled for consistent non-provisioned build"
        return 0
    fi

    if [[ -z $identity || $identity == - ]]; then
        DPK_REASON="ad-hoc signing cannot authorize macOS Data Protection Keychain access groups for $bundle_id"
        if (( require_dpk )); then
            print -u2 "error: Data Protection Keychain required, but $DPK_REASON."
            print -u2 "       Sign with a stable Developer ID Application or Apple Development identity and provide matching provisioning profiles."
            return 1
        fi
        return 0
    fi

    local resolved_id=""
    if ! resolved_id=$(dpk_resolve_identity "$identity" "$identity_name" 2>&1); then
        DPK_REASON="$resolved_id"
        if (( require_dpk )) || [[ -n $explicit_profile ]]; then
            print -u2 "error: signing identity validation failed for $bundle_id: $resolved_id"
            return 1
        fi
        return 0
    fi

    local cert_sha1=${resolved_id%%|*}
    local resolved_rest=${resolved_id#*|}
    local expected_team=${resolved_rest#*|}

    local found_out=""
    if ! found_out=$(dpk_find_profile "$bundle_id" "$expected_team" "$cert_sha1" "$explicit_profile" 2>&1); then
        DPK_REASON="$found_out"
        if [[ -n $explicit_profile ]]; then
            print -u2 "error: invalid provisioning profile for $bundle_id: $found_out"
            return 1
        fi
        if (( require_dpk )); then
            print -u2 "error: Data Protection Keychain required, but $found_out."
            print -u2 "       Provide AMBULANDO_MAC_PROVISIONING_PROFILE, AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE and AMBULANDO_ROUTINE_PROVISIONING_PROFILE or install matching profiles in Xcode."
            return 1
        fi
        return 0
    fi

    local chosen_profile=${found_out%%|*}
    local found_rest=${found_out#*|}
    local prof_team=${found_rest%%|*}
    local prof_app_id=${found_rest#*|}

    local merged
    merged=$(dpk_mktemp "ambulando-entitlements") || { print -u2 "error: could not create temporary entitlements file"; return 1; }
    if ! cp "$base_entitlements" "$merged"; then
        rm -f "$merged"
        print -u2 "error: could not copy base entitlements: $base_entitlements"
        return 1
    fi
    /usr/libexec/PlistBuddy -c "Delete :com.apple.application-identifier" "$merged" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Delete :com.apple.developer.team-identifier" "$merged" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Delete :keychain-access-groups" "$merged" 2>/dev/null || true
    if ! /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $prof_app_id" "$merged" >/dev/null \
        || ! /usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $prof_team" "$merged" >/dev/null \
        || ! /usr/libexec/PlistBuddy -c "Add :keychain-access-groups array" "$merged" >/dev/null \
        || ! /usr/libexec/PlistBuddy -c "Add :keychain-access-groups:0 string $prof_app_id" "$merged" >/dev/null; then
        rm -f "$merged"
        print -u2 "error: failed to construct Data Protection Keychain entitlements for $bundle_id"
        return 1
    fi

    cp "$chosen_profile" "$app_bundle/Contents/embedded.provisionprofile"

    DPK_MODE="enabled"
    DPK_ENTITLEMENTS_FILE="$merged"
    DPK_TEMP_ENTITLEMENTS="$merged"
    DPK_ACCESS_GROUP="$prof_app_id"
    DPK_REASON=""
    return 0
}

# Independently verifies an already-signed .app bundle for Data Protection Keychain readiness before packaging/installing.
# Usage:
#   dpk_verify_signed_bundle <app_bundle> <expected_bundle_id> <expected_team> <expected_cert_sha1> [deep]
dpk_verify_signed_bundle() {
    local app_bundle=$1 expected_bundle_id=$2 expected_team=$3 expected_cert_sha1=$4 deep=${5:-0}
    local expected_app_id="${expected_team}.${expected_bundle_id}"

    [[ -d "$app_bundle" ]] || { print -u2 "bundle not found: $app_bundle"; return 1; }

    local actual_bundle_id
    actual_bundle_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$app_bundle/Contents/Info.plist" 2>/dev/null || true)
    if [[ $actual_bundle_id != $expected_bundle_id ]]; then
        print -u2 "$app_bundle Info.plist CFBundleIdentifier '$actual_bundle_id' does not match expected '$expected_bundle_id'"
        return 1
    fi

    local embedded="$app_bundle/Contents/embedded.provisionprofile"
    if [[ ! -f "$embedded" ]]; then
        print -u2 "$app_bundle is missing Contents/embedded.provisionprofile"
        return 1
    fi
    local prof_out
    if ! prof_out=$(dpk_validate_profile "$embedded" "$expected_bundle_id" "$expected_team" "$expected_cert_sha1" 2>&1); then
        print -u2 "$app_bundle embedded provisioning profile is invalid: $prof_out"
        return 1
    fi

    local -a verify_flags=(--verify --strict)
    (( deep )) && verify_flags+=(--deep)
    local verify_out
    if ! verify_out=$(codesign "${verify_flags[@]}" "$app_bundle" 2>&1); then
        print -u2 "$app_bundle failed codesign verification: $verify_out"
        return 1
    fi

    local sig_info
    if ! sig_info=$(codesign -dvv "$app_bundle" 2>&1); then
        print -u2 "could not inspect code signature of $app_bundle: $sig_info"
        return 1
    fi
    if [[ $sig_info == *"Signature=adhoc"* ]]; then
        print -u2 "$app_bundle is signed ad-hoc; Data Protection Keychain requires a stable signing identity"
        return 1
    fi
    local sig_team="" sig_id="" has_authority=0 line
    for line in ${(f)sig_info}; do
        case $line in
            TeamIdentifier=*) sig_team=${line#TeamIdentifier=} ;;
            Identifier=*) sig_id=${line#Identifier=} ;;
            Authority=*)
                [[ ${line#Authority=} != "(unavailable)" && -n ${line#Authority=} ]] && has_authority=1
                ;;
        esac
    done
    if [[ $sig_team != $expected_team ]]; then
        print -u2 "$app_bundle code signature TeamIdentifier '$sig_team' does not match expected '$expected_team'"
        return 1
    fi
    if (( ! has_authority )); then
        print -u2 "$app_bundle code signature has no signing Authority"
        return 1
    fi
    if [[ $sig_id != $expected_bundle_id ]]; then
        print -u2 "$app_bundle code signature Identifier '$sig_id' does not match expected '$expected_bundle_id'"
        return 1
    fi

    if ! codesign --verify --strict -R "=anchor apple generic and certificate leaf = H\"$expected_cert_sha1\"" "$app_bundle" >/dev/null 2>&1; then
        print -u2 "$app_bundle was not signed by the selected Apple certificate."
        return 1
    fi
    local ent_tmp
    ent_tmp=$(dpk_mktemp "ambulando-verify-ent") || { print -u2 "could not create temporary file for entitlements verification"; return 1; }
    {
        if ! codesign -d --entitlements - --xml "$app_bundle" >"$ent_tmp" 2>/dev/null; then
            print -u2 "could not read signed entitlements from $app_bundle"
            return 1
        fi
        if [[ $expected_bundle_id == studio.otherstuff.ambulando.mac.routines ]]; then
            if [[ $(/usr/libexec/PlistBuddy -c "Print :com.apple.security.app-sandbox" "$ent_tmp" 2>/dev/null) != true ]] ||
               /usr/libexec/PlistBuddy -c "Print :com.apple.security.cs.disable-library-validation" "$ent_tmp" >/dev/null 2>&1; then
                print -u2 "Routine service requires the sandbox and library validation."
                return 1
            fi
        fi
        if [[ $expected_bundle_id != studio.otherstuff.ambulando.mac.agent-host ]] &&
           /usr/libexec/PlistBuddy -c "Print :com.apple.security.get-task-allow" "$ent_tmp" >/dev/null 2>&1; then
            print -u2 "$app_bundle carries get-task-allow and cannot authenticate Routine XPC."
            return 1
        fi
        local ent_app_id ent_team ent_grp0 ent_grp1
        ent_app_id=$(/usr/libexec/PlistBuddy -c "Print :com.apple.application-identifier" "$ent_tmp" 2>/dev/null || true)
        ent_team=$(/usr/libexec/PlistBuddy -c "Print :com.apple.developer.team-identifier" "$ent_tmp" 2>/dev/null || true)
        ent_grp0=$(/usr/libexec/PlistBuddy -c "Print :keychain-access-groups:0" "$ent_tmp" 2>/dev/null || true)
        ent_grp1=$(/usr/libexec/PlistBuddy -c "Print :keychain-access-groups:1" "$ent_tmp" 2>/dev/null || true)
        if [[ $ent_app_id != $expected_app_id ]]; then
            print -u2 "$app_bundle signed entitlement com.apple.application-identifier '$ent_app_id' does not match expected '$expected_app_id'"
            return 1
        fi
        if [[ $ent_team != $expected_team ]]; then
            print -u2 "$app_bundle signed entitlement com.apple.developer.team-identifier '$ent_team' does not match expected '$expected_team'"
            return 1
        fi
        if [[ $ent_grp0 != $expected_app_id || -n $ent_grp1 ]]; then
            print -u2 "$app_bundle signed keychain-access-groups must be strictly isolated to ['$expected_app_id'] (got '$ent_grp0'${ent_grp1:+, '$ent_grp1'})"
            return 1
        fi
    } always {
        rm -f "$ent_tmp"
    }

    return 0
}

# Returns 0 if an existing .app bundle (or its nested AmbulandoAgentHost.app) uses Data Protection Keychain
# provisioning/entitlements, or 1 if it is an ad-hoc / unprovisioned bundle.
dpk_bundle_uses_dpk() {
    local app_bundle=$1
    [[ -d "$app_bundle" ]] || return 1

    local helper_bundle="$app_bundle/Contents/Helpers/AmbulandoAgentHost.app"
    local routine_bundle="$app_bundle/Contents/XPCServices/studio.otherstuff.ambulando.mac.routines.xpc"
    if [[ -f "$routine_bundle/Contents/embedded.provisionprofile" || -f "$app_bundle/Contents/embedded.provisionprofile" || -f "$helper_bundle/Contents/embedded.provisionprofile" ]]; then
        return 0
    fi

    local target ent_tmp ent_app_id ent_grp0
    for target in "$app_bundle" "$helper_bundle" "$routine_bundle"; do
        [[ -d "$target" ]] || continue
        ent_tmp=$(dpk_mktemp "ambulando-check-dpk") || return 1
        {
            if codesign -d --entitlements - --xml "$target" >"$ent_tmp" 2>/dev/null; then
                ent_app_id=$(/usr/libexec/PlistBuddy -c "Print :com.apple.application-identifier" "$ent_tmp" 2>/dev/null || true)
                ent_grp0=$(/usr/libexec/PlistBuddy -c "Print :keychain-access-groups:0" "$ent_tmp" 2>/dev/null || true)
                if [[ -n $ent_app_id || -n $ent_grp0 ]]; then
                    return 0
                fi
            fi
        } always {
            rm -f "$ent_tmp"
        }
    done
    return 1
}

# Independently verifies an ad-hoc or unprovisioned .app bundle so no stale provisioning profile or
# unprovisioned Data Protection Keychain entitlements (which would cause macOS AMFI to kill the process) remain.
# Usage:
#   dpk_verify_non_dpk_bundle <app_bundle> <expected_bundle_id> [deep]
dpk_verify_non_dpk_bundle() {
    local app_bundle=$1 expected_bundle_id=$2 deep=${3:-0}

    [[ -d "$app_bundle" ]] || { print -u2 "bundle not found: $app_bundle"; return 1; }

    local actual_bundle_id
    actual_bundle_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$app_bundle/Contents/Info.plist" 2>/dev/null || true)
    if [[ $actual_bundle_id != $expected_bundle_id ]]; then
        print -u2 "$app_bundle Info.plist CFBundleIdentifier '$actual_bundle_id' does not match expected '$expected_bundle_id'"
        return 1
    fi

    if [[ -f "$app_bundle/Contents/embedded.provisionprofile" ]]; then
        print -u2 "$app_bundle unexpectedly contains Contents/embedded.provisionprofile in non-provisioned mode"
        return 1
    fi

    local -a verify_flags=(--verify --strict)
    (( deep )) && verify_flags+=(--deep)
    local verify_out
    if ! verify_out=$(codesign "${verify_flags[@]}" "$app_bundle" 2>&1); then
        print -u2 "$app_bundle failed codesign verification: $verify_out"
        return 1
    fi

    local sig_info
    if ! sig_info=$(codesign -dvv "$app_bundle" 2>&1); then
        print -u2 "could not inspect code signature of $app_bundle: $sig_info"
        return 1
    fi
    local sig_id="" line
    for line in ${(f)sig_info}; do
        case $line in
            Identifier=*) sig_id=${line#Identifier=} ;;
        esac
    done
    if [[ -n $sig_id && $sig_id != $expected_bundle_id ]]; then
        print -u2 "$app_bundle code signature Identifier '$sig_id' does not match expected '$expected_bundle_id'"
        return 1
    fi

    local ent_tmp
    ent_tmp=$(dpk_mktemp "ambulando-verify-ent") || { print -u2 "could not create temporary file for entitlements verification"; return 1; }
    {
        if ! codesign -d --entitlements - --xml "$app_bundle" >"$ent_tmp" 2>/dev/null; then
            print -u2 "could not read signed entitlements from $app_bundle"
            return 1
        fi
        local ent_app_id ent_grp0
        ent_app_id=$(/usr/libexec/PlistBuddy -c "Print :com.apple.application-identifier" "$ent_tmp" 2>/dev/null || true)
        ent_grp0=$(/usr/libexec/PlistBuddy -c "Print :keychain-access-groups:0" "$ent_tmp" 2>/dev/null || true)
        if [[ -n $ent_app_id || -n $ent_grp0 ]]; then
            print -u2 "$app_bundle carries unprovisioned Data Protection Keychain entitlements (app-id='$ent_app_id', group='$ent_grp0')"
            return 1
        fi
    } always {
        rm -f "$ent_tmp"
    }

    return 0
}

# Capture before the runtime's find loop replaces stdin with a filename pipe.
mac_sign_terminal=0
[[ -t 0 ]] && mac_sign_terminal=1

_mac_sign_recover() (
    unsetopt multios
    local answer manager unlock=0
    manager=$(/bin/launchctl managername 2>/dev/null) || manager=""
    if [[ -n ${SSH_CONNECTION:-}${SSH_CLIENT:-}${SSH_TTY:-} ||
          ( -n $manager && $manager != Aqua ) ]]; then
        unlock=1
        print -u2 "SSH or non-Aqua session detected. Retry from an interactive login shell or the unlocked Mac desktop."
    else
        print -u2 "Check signing access in Terminal on the unlocked Mac desktop."
    fi
    if [[ $mac_sign_terminal != 1 || -n ${CI:-} ]]; then
        print -u2 "No unlock attempted. Noninteractive builds need signing access before startup."
        return 1
    fi
    exec </dev/tty >/dev/tty 2>&1 || return 1
    if (( unlock )); then
        print "This session may lack signing access. Only macOS security should ask for a password."
        print -n "Unlock the login keychain with /usr/bin/security and retry this signature? [y/N] "
    else
        print "If locked, unlock the signing keychain in Keychain Access. Never type a password here."
        print -n "Retry the same signature now? [y/N] "
    fi
    # Consume the whole confirmation line before handing the terminal to security.
    IFS= read -r -t 120 answer || return 1
    [[ ${(L)answer} == y || ${(L)answer} == yes ]] || return 1
    if (( unlock )); then
        /usr/bin/security unlock-keychain "$HOME/Library/Keychains/login.keychain-db" || {
            print -u2 "Login keychain unlock failed."
            return 1
        }
    fi
)

# A listed certificate does not prove this session can use its private key.
# Keep the target and options identical on every Security retry.
mac_sign() {
    local signer=${argv[-2]} output rc attempt diagnostic
    for attempt in 1 2 3; do
        if output=$(codesign "$@" 2>&1); then
            [[ -z $output ]] || print -u2 -r -- "$output"
            return 0
        else
            rc=$?
        fi
        print -u2 -r -- "$output"
        [[ $signer != - ]] || return "$rc"
        diagnostic=${output##*$'\n'}
        diagnostic=${diagnostic#"$argv[-1]: "}
        if [[ ${(L)diagnostic} == *timestamp* || ${(L)diagnostic} == *"time stamp"* ]]; then
            print -u2 "Signing timestamp failed. Check connectivity to Apple's timestamp service."
            return "$rc"
        fi
        if [[ $output == *errSecInteractionNotAllowed* || $diagnostic == *-25308* ||
              ${(L)output} == *"user interaction is not allowed"* ]]; then
            # An explicit interaction denial cannot be answered in batch mode.
            if [[ $mac_sign_terminal != 1 || -n ${CI:-} ]]; then
                _mac_sign_recover || true
                break
            fi
        elif [[ $output != *": errSecInternalComponent" ]]; then
            break
        fi
        if (( attempt == 1 )); then
            print -u2 "Retrying codesign once with the same identity ($signer)."
            sleep 2
            continue
        fi
        print -u2 "macOS may need keychain interaction. Check the matching private key in Keychain Access → My Certificates."
        if (( attempt == 2 )) && _mac_sign_recover; then
            continue
        fi
        break
    done
    print -u2 "Signing failed with $signer. Check the matching private key. Test with ./scripts/mac-install.sh --check-signing."
    return "$rc"
}

mac_probe_signing() (
    local dir
    dir=$(mktemp -d "${TMPDIR:-/tmp}/ambulando-sign.XXXXXXXX") || exit 1
    trap 'rm -rf "$dir"' EXIT
    cp /usr/bin/true "$dir/probe" || exit 1
    mac_sign --force --options runtime "$2" --sign "$1" "$dir/probe" || exit 1
    codesign --verify --strict "$dir/probe"
)
