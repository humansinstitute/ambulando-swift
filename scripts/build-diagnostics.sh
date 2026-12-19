#!/bin/zsh
# Evidence-based build diagnostics for scripts/mac-install.sh and scripts/build-local-agent-runtime.sh.
# Reports only observed compiler/linker actions and verified input-stamp changes; never guesses causes.

diag_tree_hash() {
    local root=$1
    shift
    local -a paths=()
    local rel
    for rel in "$@"; do
        [[ -e "$root/$rel" ]] && paths+=("$rel")
    done
    if (( ${#paths} == 0 )); then
        print -r -- "absent"
        return 0
    fi
    (
        cd "$root"
        find $paths -type f ! -name '.DS_Store' -print0 | LC_ALL=C /usr/bin/sort -z | /usr/bin/xargs -0 /usr/bin/shasum -a 256
    ) | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}'
}

diag_read_stamp() {
    local file=$1 key=$2
    [[ -f $file ]] || return 1
    awk -F'\t' -v k="$key" '$1 == k { print $2; found=1; exit } END { exit(found ? 0 : 1) }' "$file"
}

diag_stamp_changed() {
    local prev=$1 curr=$2 key=$3
    local old_val new_val
    old_val=$(diag_read_stamp "$prev" "$key" 2>/dev/null) || return 1
    new_val=$(diag_read_stamp "$curr" "$key" 2>/dev/null) || return 1
    [[ $old_val != $new_val ]]
}

diag_write_companion_stamps() {
    local root=$1 out=$2
    mkdir -p "${out:h}"
    {
        printf 'manifest\t%s\n' "$(diag_tree_hash "$root" AmbulandoLocalAgent/Package.swift AmbulandoLocalAgent/Package.resolved AmbulandoCore/Package.swift AmbulandoCore/Package.resolved)"
        printf 'AmbulandoSyncCrypto\t%s\n' "$(diag_tree_hash "$root" AmbulandoCore/Sources/AmbulandoSyncCrypto)"
        printf 'AmbulandoCore\t%s\n' "$(diag_tree_hash "$root" AmbulandoCore/Sources/AmbulandoCore)"
        printf 'FxProtocol\t%s\n' "$(diag_tree_hash "$root" AmbulandoLocalAgent/Sources/FxProtocol)"
        printf 'AmbulandoLocalAgent\t%s\n' "$(diag_tree_hash "$root" AmbulandoLocalAgent/Sources/AmbulandoLocalAgent)"
        printf 'AmbulandoFxHelper\t%s\n' "$(diag_tree_hash "$root" AmbulandoLocalAgent/Sources/AmbulandoFxHelper)"
        printf 'AmbulandoRoutineService\t%s\n' "$(diag_tree_hash "$root" AmbulandoLocalAgent/Sources/AmbulandoRoutineService)"
        printf 'AmbulandoAgentHost\t%s\n' "$(diag_tree_hash "$root" AmbulandoLocalAgent/Sources/AmbulandoAgentHost)"
    } >| "$out"
}

diag_write_xcode_stamps() {
    local root=$1 out=$2
    mkdir -p "${out:h}"
    {
        printf 'project\t%s\n' "$(diag_tree_hash "$root" Ambulando.xcodeproj/project.pbxproj AmbulandoCore/Package.swift AmbulandoCore/Package.resolved AmbulandoLocalAgent/Package.swift AmbulandoLocalAgent/Package.resolved)"
        printf 'AmbulandoSyncCrypto\t%s\n' "$(diag_tree_hash "$root" AmbulandoCore/Sources/AmbulandoSyncCrypto)"
        printf 'AmbulandoCore\t%s\n' "$(diag_tree_hash "$root" AmbulandoCore/Sources/AmbulandoCore)"
        printf 'FxProtocol\t%s\n' "$(diag_tree_hash "$root" AmbulandoLocalAgent/Sources/FxProtocol)"
        printf 'AmbulandoLocalAgent\t%s\n' "$(diag_tree_hash "$root" AmbulandoLocalAgent/Sources/AmbulandoLocalAgent)"
        printf 'AmbulandoMac\t%s\n' "$(diag_tree_hash "$root" AmbulandoMac Ambulando Config)"
    } >| "$out"
}

diag_reason_for_module() {
    local mod=$1 cold=$2 prev=$3 curr=$4 root_key=$5
    shift 5
    local -a upstreams=("$@")
    if (( cold )); then
        print -r -- "cold cache"
        return 0
    fi
    if [[ ! -f $prev ]]; then
        print -r -- "no prior diagnostic baseline"
        return 0
    fi
    if diag_stamp_changed "$prev" "$curr" "$mod"; then
        print -r -- "inputs changed"
        return 0
    fi
    if diag_stamp_changed "$prev" "$curr" "$root_key"; then
        print -r -- "$root_key changed"
        return 0
    fi
    local -a changed_up=()
    local u
    for u in $upstreams; do
        if diag_stamp_changed "$prev" "$curr" "$u"; then
            changed_up+=("$u")
        fi
    done
    if (( ${#changed_up} )); then
        print -r -- "upstream ${(j:+:)changed_up} changed"
        return 0
    fi
    print -r -- "not evidenced in tracked inputs"
}

diag_summarize_swiftpm() {
    local log=$1 arch=$2 elapsed=$3 cold=$4 prev=$5 curr=$6
    [[ -f $log ]] || return 0

    local parsed
    parsed=$(/usr/bin/awk '
        function add_sample(arr_c, arr_s, key, val) {
            arr_c[key]++
            if (arr_c[key] <= 3) {
                arr_s[key] = (arr_s[key] == "" ? val : arr_s[key] "," val)
            }
        }
        /^\[[0-9]+\/[0-9]+\] Compiling plugin / {
            sub(/^\[[0-9]+\/[0-9]+\] Compiling plugin /, "")
            gsub(/[[:space:]]+$/, "")
            if (!seen_plugin[$0]++) plugins = (plugins == "" ? $0 : plugins "," $0)
            next
        }
        /^\[[0-9]+\/[0-9]+\] Compiling / {
            line = $0
            sub(/^\[[0-9]+\/[0-9]+\] Compiling /, "", line)
            gsub(/[[:space:]]+$/, "", line)
            n = split(line, parts, /[[:space:]]+/)
            if (n == 1 && parts[1] ~ /\.(c|cc|cpp|m|mm|S)$/) {
                c_count++
                if (c_count <= 4) c_samples = (c_samples == "" ? parts[1] : c_samples "," parts[1])
            } else if (n >= 2 && parts[n] ~ /\.(c|cc|cpp|m|mm|S)$/) {
                c_count++
                if (c_count <= 4) c_samples = (c_samples == "" ? parts[1] ":" parts[n] : c_samples "," parts[1] ":" parts[n])
            } else if (n >= 2) {
                mod = parts[1]
                file = parts[n]
                mod_count[mod]++
                if (mod_count[mod] <= 3) mod_samples[mod] = (mod_samples[mod] == "" ? file : mod_samples[mod] "," file)
            }
            next
        }
        /^\[[0-9]+\/[0-9]+\] Linking / {
            sub(/^\[[0-9]+\/[0-9]+\] Linking /, "")
            gsub(/[[:space:]]+$/, "")
            if (!seen_link[$0]++) links = (links == "" ? $0 : links "," $0)
            next
        }
        /^Build complete! \(/ {
            if (match($0, /\([^)]+\)/)) {
                spm_time = substr($0, RSTART + 1, RLENGTH - 2)
            }
        }
        END {
            printf "SPM_TIME\t%s\n", spm_time
            printf "PLUGINS\t%s\n", plugins
            printf "C_COUNT\t%d\n", c_count + 0
            printf "C_SAMPLES\t%s\n", c_samples
            printf "LINKS\t%s\n", links
            for (m in mod_count) {
                printf "MOD\t%s\t%d\t%s\n", m, mod_count[m], mod_samples[m]
            }
        }
    ' "$log")

    local spm_time="" plugins="" c_count=0 c_samples="" links=""
    typeset -A mod_counts mod_samples
    local kind a b c
    while IFS=$'\t' read -r kind a b c; do
        case $kind in
            SPM_TIME) spm_time=$a ;;
            PLUGINS) plugins=$a ;;
            C_COUNT) c_count=$a ;;
            C_SAMPLES) c_samples=$a ;;
            LINKS) links=$a ;;
            MOD) mod_counts[$a]=$b; mod_samples[$a]=$c ;;
        esac
    done <<< "$parsed"

    local header="==> Companion build diagnostics ($arch, ${elapsed}s"
    [[ -n $spm_time ]] && header+=", SwiftPM $spm_time"
    header+="):"
    print -r -- "$header"

    if [[ -n $plugins ]]; then
        print -r -- "    plugin: $plugins (SwiftPM build-tool plugin, not C)"
    else
        print -r -- "    plugin: reused (no plugin compilation logged)"
    fi

    if (( c_count > 0 )); then
        local c_reason
        c_reason=$(diag_reason_for_module "_c" "$cold" "$prev" "$curr" manifest)
        print -r -- "    C (libsecp256k1): compiled ($c_count .c files: $c_samples; reason: $c_reason)"
    else
        print -r -- "    C (libsecp256k1): reused (0 .c files compiled)"
    fi

    if (( ${mod_counts[P256K]:-0} > 0 )); then
        local p_reason
        p_reason=$(diag_reason_for_module "_p256k" "$cold" "$prev" "$curr" manifest)
        print -r -- "    wrapper (P256K): compiled (${mod_counts[P256K]} Swift step: ${mod_samples[P256K]}; reason: $p_reason)"
    else
        print -r -- "    wrapper (P256K): reused"
    fi

    local -a tracked=(AmbulandoSyncCrypto FxProtocol AmbulandoLocalAgent AmbulandoAgentHost AmbulandoRoutineService AmbulandoFxHelper)
    local -a mod_parts=()
    local m reason
    for m in $tracked; do
        if (( ${mod_counts[$m]:-0} > 0 )); then
            case $m in
                AmbulandoSyncCrypto) reason=$(diag_reason_for_module "$m" "$cold" "$prev" "$curr" manifest) ;;
                FxProtocol) reason=$(diag_reason_for_module "$m" "$cold" "$prev" "$curr" manifest) ;;
                AmbulandoLocalAgent) reason=$(diag_reason_for_module "$m" "$cold" "$prev" "$curr" manifest AmbulandoSyncCrypto FxProtocol) ;;
                AmbulandoFxHelper) reason=$(diag_reason_for_module "$m" "$cold" "$prev" "$curr" manifest FxProtocol) ;;
                AmbulandoRoutineService|AmbulandoAgentHost) reason=$(diag_reason_for_module "$m" "$cold" "$prev" "$curr" manifest AmbulandoLocalAgent AmbulandoSyncCrypto FxProtocol) ;;
                *) reason=$(diag_reason_for_module "$m" "$cold" "$prev" "$curr" manifest) ;;
            esac
            mod_parts+=("$m=compiled (${mod_counts[$m]} step: ${mod_samples[$m]}; reason: $reason)")
        else
            mod_parts+=("$m=reused")
        fi
    done
    print -r -- "    modules: ${(j:, :)mod_parts}"

    local core_status="not built" crypto_status="not built"
    (( ${mod_counts[AmbulandoCore]:-0} > 0 )) && core_status="compiled (${mod_counts[AmbulandoCore]} step)"
    (( ${mod_counts[CryptoSwift]:-0} > 0 )) && crypto_status="compiled (${mod_counts[CryptoSwift]} step)"
    print -r -- "    excluded from companion: AmbulandoCore=$core_status, CryptoSwift=$crypto_status"
    print -r -- "    linked: ${links:-none}"
}

diag_summarize_xcode() {
    local log=$1 archs=$2 elapsed=$3 cold=$4 prev=$5 curr=$6
    [[ -f $log ]] || return 0

    local parsed
    parsed=$(/usr/bin/awk '
        function extract_target(line,    m, s) {
            if (match(line, /\(in target '\''[^'\'']+'\''/)) {
                s = substr(line, RSTART + 12, RLENGTH - 13)
                return s
            }
            return ""
        }
        /^Build Timing Summary$/ {
            in_summary = 1
            next
        }
        in_summary && /\|/ {
            if (summary_count < 5) {
                line = $0
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
                gsub(/[[:space:]]*\|[[:space:]]*/, "=", line)
                summary = (summary == "" ? line : summary "; " line)
                summary_count++
            }
            next
        }
        in_summary && /^\*\* BUILD / {
            in_summary = 0
            next
        }
        /^SwiftCompile / {
            t = extract_target($0)
            if (t != "") swift_compile[t]++
            next
        }
        /^CompileSwiftSources / {
            t = extract_target($0)
            if (t != "") swift_sources[t]++
            next
        }
        /^SwiftEmitModule / {
            t = extract_target($0)
            if (t != "") swift_emit[t]++
            next
        }
        /^CompileC / {
            t = extract_target($0)
            if (t != "") {
                c_compile[t]++
                c_total++
            }
            next
        }
        /^SwiftDriver / {
            last_driver_target = extract_target($0)
            in_driver = (last_driver_target != "")
            next
        }
        in_driver && /(swiftc|swift-frontend)[[:space:]]/ {
            mode = ""
            opt = ""
            if ($0 ~ /-whole-module-optimization/) mode = "wmo"
            else if ($0 ~ /-incremental/) mode = "singlefile"
            if ($0 ~ /(^|[[:space:]])-O([[:space:]]|$)/) opt = "-O"
            else if ($0 ~ /-Onone/) opt = "-Onone"
            else if ($0 ~ /-Osize/) opt = "-Osize"
            if (mode != "" || opt != "") {
                val = (mode != "" && opt != "") ? (mode " " opt) : (mode opt)
                driver_mode[last_driver_target] = val
            }
            in_driver = 0
            next
        }
        in_driver && /^[A-Z][A-Za-z0-9]+ / {
            in_driver = 0
        }
        END {
            printf "C_TOTAL\t%d\n", c_total + 0
            printf "SUMMARY\t%s\n", summary
            for (t in c_compile) printf "C_MOD\t%s\t%d\n", t, c_compile[t]
            for (t in swift_compile) seen[t] = 1
            for (t in swift_sources) seen[t] = 1
            for (t in swift_emit) seen[t] = 1
            for (t in driver_mode) seen[t] = 1
            for (t in seen) {
                printf "S_MOD\t%s\t%d\t%d\t%d\t%s\n", t, swift_compile[t] + 0, swift_sources[t] + 0, swift_emit[t] + 0, driver_mode[t]
            }
        }
    ' "$log")

    local c_total=0 summary=""
    typeset -A c_mods s_compile s_sources s_emit s_mode
    local kind a b c d e
    while IFS=$'\t' read -r kind a b c d e; do
        case $kind in
            C_TOTAL) c_total=$a ;;
            SUMMARY) summary=$a ;;
            C_MOD) c_mods[$a]=$b ;;
            S_MOD) s_compile[$a]=$b; s_sources[$a]=$c; s_emit[$a]=$d; s_mode[$a]=$e ;;
        esac
    done <<< "$parsed"

    print -r -- "==> Xcode build diagnostics (${archs// /+}, ${elapsed}s):"

    if (( ${s_compile[SharedSourcesPlugin]:-0} > 0 || ${s_sources[SharedSourcesPlugin]:-0} > 0 || ${s_emit[SharedSourcesPlugin]:-0} > 0 )); then
        print -r -- "    plugin (SharedSourcesPlugin): compiled (SwiftPM build-tool plugin, not C)"
    else
        print -r -- "    plugin (SharedSourcesPlugin): reused"
    fi

    if (( c_total > 0 )); then
        local -a c_parts=()
        local cm
        for cm in ${(ok)c_mods}; do
            c_parts+=("$cm=${c_mods[$cm]} files")
        done
        print -r -- "    C (CompileC): compiled ($c_total tasks: ${(j:, :)c_parts})"
    else
        print -r -- "    C (CompileC / libsecp256k1): reused (0 CompileC tasks)"
    fi

    if (( ${s_compile[P256K]:-0} > 0 || ${s_sources[P256K]:-0} > 0 || ${s_emit[P256K]:-0} > 0 )); then
        local pm="compiled (${s_compile[P256K]:-0} SwiftCompile"
        [[ -n ${s_mode[P256K]:-} ]] && pm+="; ${s_mode[P256K]}"
        pm+=")"
        print -r -- "    wrapper (P256K): $pm"
    else
        print -r -- "    wrapper (P256K): reused"
    fi

    local -a tracked=(AmbulandoSyncCrypto AmbulandoCore FxProtocol AmbulandoLocalAgent AmbulandoMac CryptoSwift)
    local -a parts=()
    local m cnt emit mode reason detail
    for m in $tracked; do
        cnt=$(( ${s_compile[$m]:-0} + ${s_sources[$m]:-0} ))
        emit=${s_emit[$m]:-0}
        mode=${s_mode[$m]:-}
        if (( cnt > 0 || emit > 0 )); then
            case $m in
                AmbulandoSyncCrypto) reason=$(diag_reason_for_module "$m" "$cold" "$prev" "$curr" project) ;;
                AmbulandoCore) reason=$(diag_reason_for_module "$m" "$cold" "$prev" "$curr" project AmbulandoSyncCrypto) ;;
                FxProtocol) reason=$(diag_reason_for_module "$m" "$cold" "$prev" "$curr" project) ;;
                AmbulandoLocalAgent) reason=$(diag_reason_for_module "$m" "$cold" "$prev" "$curr" project AmbulandoSyncCrypto FxProtocol) ;;
                AmbulandoMac) reason=$(diag_reason_for_module "$m" "$cold" "$prev" "$curr" project AmbulandoCore AmbulandoSyncCrypto AmbulandoLocalAgent FxProtocol) ;;
                *) reason=$(diag_reason_for_module "$m" "$cold" "$prev" "$curr" project) ;;
            esac
            detail="${s_compile[$m]:-0} SwiftCompile"
            (( ${s_sources[$m]:-0} > 0 )) && detail+=", ${s_sources[$m]} CompileSwiftSources"
            (( emit > 0 )) && detail+=", ${emit} EmitModule"
            [[ -n $mode ]] && detail+="; mode: $mode"
            detail+="; reason: $reason"
            parts+=("$m=compiled ($detail)")
        else
            parts+=("$m=reused")
        fi
    done
    print -r -- "    modules: ${(j:, :)parts}"
    if [[ -n $summary ]]; then
        print -r -- "    timing summary: $summary"
    fi
}
