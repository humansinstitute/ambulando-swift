#!/bin/zsh
# Real Git, no build or installation. Stop at the Xcode prerequisite.
set -euo pipefail
repo=${0:A:h:h:h}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME=$tmp GIT_CONFIG_NOSYSTEM=1
mkdir "$tmp/bin"
print -r -- '#!/bin/sh
touch "$HOME/reached-xcode"
exit 1' > "$tmp/bin/xcodebuild"
chmod +x "$tmp/bin/xcodebuild"
export PATH="$tmp/bin:$PATH"
git init -q -b main "$tmp/upstream"
cd "$tmp/upstream"
git config --global user.name Fixture
git config --global user.email fixture@example.org
export AMBULANDO_INSTALL_DIR=$tmp/Applications
mkdir scripts Ambulando.xcodeproj
cat > Ambulando.xcodeproj/project.pbxproj <<'EOF'
isa = XCBuildConfiguration;
CURRENT_PROJECT_VERSION = 40;
PRODUCT_BUNDLE_IDENTIFIER = studio.otherstuff.ambulando.mac;
name = Debug;
isa = XCBuildConfiguration;
CURRENT_PROJECT_VERSION = 41;
PRODUCT_BUNDLE_IDENTIFIER = studio.otherstuff.ambulando.mac;
name = Release;
EOF
cp "$repo/scripts/mac-install.sh" scripts/
print 'build/' > .gitignore
git add .
git commit -qm initial
git clone -q . "$tmp/client"
# Put the marker before the prerequisite exit.
sed -i '' '2i\
print reloaded-installer
' scripts/mac-install.sh
sed -i '' 's/41;/42;/' Ambulando.xcodeproj/project.pbxproj
git commit -qam update
cd "$tmp/client"
attempt() {
    rm -f "$tmp/reached-xcode"
    output=$(zsh scripts/mac-install.sh "$@" 2>&1) && exit 1
    print -r -- "$output"
}
refuse() {
    local before=$(git rev-parse HEAD)
    attempt
    [[ ! -e $tmp/reached-xcode && $(git rev-parse HEAD) == "$before" ]]
}
print edits > local
refuse
[[ $(<local) == edits ]]
git add local
refuse
git rm -qf local
attempt --no-open
[[ -e $tmp/reached-xcode && $output == *reloaded-installer* && $(git rev-parse HEAD) == $(git -C ../upstream rev-parse HEAD) ]]
[[ $output == *"Installed build: not installed"*"Target build: 42"* ]]
mkdir -p "$AMBULANDO_INSTALL_DIR/Ambulando.app/Contents"
/usr/libexec/PlistBuddy -c 'Add :CFBundleVersion string 39' "$AMBULANDO_INSTALL_DIR/Ambulando.app/Contents/Info.plist"
attempt --no-open
[[ $output == *"Installed build: 39"*"Target build: 42"* ]]
git switch -q --detach
refuse
attempt --package --no-install
[[ -e $tmp/reached-xcode ]]
git switch -q main
git commit -qm ahead --allow-empty
refuse
git -C ../upstream commit -qm divergent --allow-empty
refuse
git remote set-url origin "$tmp/missing"
refuse
[[ $output == *"Cannot refresh"* ]]
print "Installer update tests passed"
