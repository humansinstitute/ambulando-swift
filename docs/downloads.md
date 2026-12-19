# File downloads

File detail Download is an explicit save action. On Mac it copies checked bytes to the system Downloads
folder with the Downloads read/write sandbox entitlement. It never replaces an existing file: duplicate
names receive a numbered suffix before the extension. Completion shows the actual filename and Reveal in Finder.
On iPhone/iPad the same action opens the system file exporter and reports success only after its callback.
Cancelling the save dialog does not claim a save. Preview, Share and Mac Save As retain their existing uses.

A standard channel listing may include the current version ID but omit its size and SHA-256.
When Download needs those fields, the sync engine reads just that file's details and checks the
workspace, channel, file, object, version and revision against the listing. The signed channel
object route returns binary ranges. Each response must match the requested interval, total
size and expected digest. The assembled file must pass SHA-256 verification before cache admission.
A changed version requires a refresh. The original listing still identifies the cache entry. When the listing lacks a digest,
the cache saves the verified SHA-256 beside the file, keyed to the object and revision.
Missing checksums and corrupt payloads trigger a fresh download.

The older typed object route uses a JSON envelope and has a 100 MiB limit. A missing channel
object route (HTTP 404) permits a fallback within that limit. The returned file must
match the selected object, channel, revision, version, size and digest. Encrypted workspaces
keep their protected file path. On iOS, large files and files of unknown size use the disk export
picker and a two-hour transfer deadline. Known small files use the two-minute deadline.

Download integrity and playback support are separate checks. An MP4 container can hold video
that the device cannot decode. Check the video and audio codecs before replacing a valid file.

Verification:

```sh
swift test --package-path AmbulandoCore --scratch-path tmp/build/download-core --filter 'DownloadCopyTests|ChannelFileDownloadTests'
xcodebuild -project Ambulando.xcodeproj -scheme AmbulandoMacTest -destination 'platform=macOS' \
  -derivedDataPath tmp/build/download-mac -skipPackagePluginValidation ARCHS=arm64 build
# Dedicated sample app; never launches or replaces the normal app:
 'tmp/build/download-mac/Build/Products/Test/Ambulando Test.app/Contents/MacOS/Ambulando Test' \
  -AmbulandoMacThreadRegression -AmbulandoMacDownloadCheck
```

The real-window Mac check saves synthetic binary bytes through File detail into the sandbox-authorized Downloads
folder, compares exact bytes, repeats for collision handling, injects an HTTP failure, checks busy cleanup and retries.
It removes only its uniquely named test files. Core checks cover failed authenticated reads, cache corruption,
byte preservation, collision handling and disk failures. The focused iPhone simulator UI test `WorkFlowUITests/testFilesDownloadAndPreview` opens the real system save
picker, saves, waits for success, and returns to preview. The exported `sync-results.txt` retains its name and
matches the verified cache bytes outside the app's sandbox cache. Cancelling the iPhone picker remains a separate
manual check; an initial automation attempt selected a hidden accessibility element and did not dismiss the picker.
These checks do not establish real-account native interaction or physical-device installation.
