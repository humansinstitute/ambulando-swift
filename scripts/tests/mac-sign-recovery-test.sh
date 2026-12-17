#!/bin/zsh
set -eu -o pipefail
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
# Replace the absolute executables before any PTY can submit consent.
sed -e 's|/usr/bin/security|stub_security|g' -e 's|/bin/launchctl|stub_manager|g' \
    "${1:-${0:A:h:h}/mac-dp-keychain-sign.sh}" > "$dir/sign"
! grep -q '/usr/bin/security' "$dir/sign" || exit 1
cat > "$dir/run" <<'RUN'
set -eu -o pipefail
cd "${0:A:h}"
unset CI SSH_TTY SSH_CLIENT SSH_CONNECTION
mode=$1
[[ $mode == background || $mode == aqua ]] || export SSH_CONNECTION=test
[[ $mode != ci ]] || export CI=true
[[ $mode != batch ]] || exec </dev/null
source ./sign
sleep() { :; }
stub_manager() { if [[ $mode == background ]]; then print Background; else print Aqua; fi }
stub_security() {
    [[ -t 0 && -t 1 && -t 2 && $# == 2 && $1 == unlock-keychain && $2 == "$HOME/Library/Keychains/login.keychain-db" ]] || return 2
    print native-prompt
    IFS= read -r token
    [[ $token == stub && $mode != failure ]]
}
codesign() {
    if [[ $1 == --verify ]]; then
        [[ $2 == --strict && -f $3 ]] || return 1
        print verified
        return 0
    fi
    print -r -- "$@" >> "$mode.calls"
    if [[ $mode == timestamp ]]; then print -u2 "timestamp service unavailable"; return 1; fi
    [[ $(wc -l < "$mode.calls") -ge 3 && $mode != persistent ]] && return 0
    if [[ $mode == background || $mode == batch || $mode == ci ]]; then print -u2 "OSStatus -25308"; else print -u2 "node: errSecInternalComponent"; fi
    return 1
}
if [[ $mode == probe ]]; then
    mac_probe_signing pinned --timestamp 2>&1 | tee "$mode.log" && print continued
    exit
fi
print node | while read -r leaf; do
    if mac_sign --timestamp --sign pinned "$leaf" 2>&1 | tee "$mode.log"; then
        print continued
    fi
done
RUN
cd "$dir"
/usr/bin/expect <<'EXPECT'
set timeout 4
log_user 0
foreach mode {probe success decline empty failure persistent background aqua ci batch timestamp} {
    puts "Checking $mode"
    spawn /bin/zsh run $mode
    set prompts 0
    set unlocks 0
    set continued 0
    expect {
        -exact {[y/N]} {
            incr prompts
            switch $mode {
                decline {send "n\r"}
                empty {send "\r"}
                default {send "yes\r"}
            }
            exp_continue
        }
        native-prompt {incr unlocks; send "stub\r"; exp_continue}
        continued {incr continued; exp_continue}
        timeout {exit 1}
        eof {}
    }
    set interactive [expr {$mode ni {ci batch timestamp}}]
    set retry [expr {$mode in {probe success persistent background aqua}}]
    if {$prompts != $interactive || $unlocks != ($mode in {probe success failure persistent background}) ||
        $continued != ($retry && $mode ne "persistent")} {exit 1}
    set calls [split [string trim [read [open $mode.calls]]] "\n"]
    if {[llength $calls] != ($mode in {timestamp batch ci} ? 1 : 2+$retry) ||
        [llength [lsort -unique $calls]] != 1} {exit 1}
    set output [read [open $mode.log]]
    if {$mode eq "probe"} {
        if {![string match {--force --options runtime --timestamp --sign pinned */probe} [lindex $calls 0]] ||
            ![string match {*verified*} $output]} {exit 1}
    } elseif {[lindex $calls 0] ne {--timestamp --sign pinned node}} {exit 1}
    if {$mode in {batch ci} && ![string match {*SSH or non-Aqua*No unlock attempted*} $output]} {exit 1}
    if {[regexp {native-prompt|stub|y/N} [read [open $mode.log]]]} {exit 1}
}
EXPECT
