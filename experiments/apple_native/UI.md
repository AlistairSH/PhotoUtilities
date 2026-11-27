# Framewise macOS app

Framewise is the SwiftUI app built on NativePhotoAnalysis. See the
[project README](../../README.md) for a quick start.

## Current experience

Use **Choose Files…** or **Choose from Photos…** to select up to 500 JPEG,
HEIC/HEIF, PNG or single-image TIFF images. The file picker also accepts PSD and
RAW images that macOS can decode as a single image. Scanning starts when you
confirm the selection. Framewise automatically saves initial genre suggestions
and confident quarter-turn alignment where supported. **Stop Scan** stops
remaining work. Committed edits stay saved, and the status reports completed
saves, preview-only changes and changes that could not be verified. Results show related sets and an ungrouped set in the sidebar, tier totals, ordered photo
cards, focus notes, positive and advisory reasons, applied rotations and ranks
within displayed sets. Subject boxes can be toggled with the accepted legend.
Show in Finder reveals the original for selections made through the file picker.

The macOS system Photos picker supplies only explicitly selected items. Framewise
requests their current image representations. The app loads
these in selection order, stages byte-for-byte copies for the same analysis
coordinator, and keeps the copies available for review previews. Staged copies
are removed on replacement selection or normal app exit. A failed or cancelled
load discards the new batch and leaves the previous selection or review available.
The Photos picker may need to retrieve an image that is stored in iCloud.

Previews are bounded to 640 pixels, loaded off MainActor through a serial thumbnail
actor, with a 64 MiB cost-limited cache. Their embedded orientation and the analysis
quarter-turn are applied for display. This cache limit is not a bound on the whole
analysis engine's memory or a guaranteed process memory ceiling.

The MainActor view model owns one coordinator actor and one cancellable Task.
Progress is forwarded to MainActor and gated by run identity/running state so
late callbacks cannot overwrite a completed result. File selection and analysis
options are disabled during a run. Security-scoped URL access is retained until
replacement selection or application exit. Results live in memory only.

**Zoom…** on each card opens a full-resolution preview
with Fit, 100%, 200% and 400% views. Scroll to inspect different parts of the
image. The app decodes one full-resolution preview at a time.

### Favorites

Click the heart on a review card or in **Zoom…**. A filled heart means the image
is a Favorite. Both views share the same state. Framewise reads existing Favorites
when it opens a review; analysis never chooses Favorites. A failed save leaves the
previous state intact and reports the error.

| Source | Where the Favorite is kept |
| --- | --- |
| JPEG, PNG, single-image classic TIFF, PSD | Embedded `Framewise:Favorite` in XMP; existing IPTC keywords are recognized and the exact Favorite is also removed from IPTC when clearing it. |
| HEIC/HEIF, RAW, or a layout that cannot be updated safely | In this review only, including **Scan Again**. Hover over the heart for details. |
| Apple Photos library | Native Photos Favorite via PhotoKit, with the Photos-enabled build and library access. |

For disk files, Framewise uses Image I/O to read and verify metadata. It edits
only the container records for XMP and legacy IPTC, leaving encoded image data,
profiles, EXIF and other records in place. In TIFF, a growing packet can be appended
and the active directory entry updated without relocating image data. Unsupported
layouts, such as JPEG with extended XMP, fall back to the review. JPEGs with
an MPF index can use an existing writable XMP packet if the edit fits in its
reserved space. This keeps the HDR gain map and other indexed images in place.
A supported file must be writable, and macOS must allow staging and replacing it
on the same volume. A failed write leaves the original intact.

Framewise reads file Favorites from embedded metadata. External XMP sidecars
are ignored. A disk Favorite does not set the native Photos Favorite when the
file is imported into the Photos library.

A removed genre is excluded from automatic suggestions in future reviews on
this device. Dismissals follow the file location or Photos asset ID. Adding the
genre manually clears the dismissal. If storage refuses removal, an existing
saved label stays visible. Supported TIFF and PSD files also remove the exact
genre from embedded IPTC records. Other keywords and encoded pixels are preserved.

For alignment, Framewise saves the orientation of supported JPEG, PNG, TIFF,
HEIC and HEIF files only when ImageIO can copy the source without re-encoding and
verify the resulting orientation. Some layouts and provider permissions prevent
saving. Editable Photos assets use a PhotoKit content adjustment that retains
the library original. Live Photos and denied edits keep preview alignment only.

**Save to Photos** copies the original file on a disk review card to the Photos
library after macOS grants permission to add photos. Each click imports one
file, so an ORF can be added by itself even when a matching JPEG is on disk.
Photos receives the file as it exists on disk, including any saved rotation.
The card shows **Saved to Photos** after a successful import and keeps that
status through **Scan Again** in the same review.

**Delete…** asks for confirmation. A file selection goes to the Mac Trash
after a coordinated file operation checks that its identity stays stable and its
contents match the reviewed version.
The remaining cards keep their analysis and update their displayed counts and
ranks. Click **Scan Again** to recompute the review for the remaining photos.
In the Photos-enabled build, **Delete…** moves the confirmed asset to Recently
Deleted using its Photos identifier and macOS authorization. Restore library
items in Photos or use **Put Back** in Finder for files moved to Trash.

Open **Help → Framewise Help** to search topics inside the app. The Help menu also
lists individual topics. Use **Window → Show Framewise** to restore the main
review window after it has been minimized, hidden or closed.

## Scanner recovery

Use **Stop Capture** during an active scanner job. Image Capture connection and
SANE discovery have a 30-second timeout. Capture has a 10-minute timeout. If a
stopped or failed scan may have left files, **Reveal Capture Folder** shows the
recovery directory. Inspect the output and use **Add Saved Sheet…** if it is
suitable for review. Failed captures leave the queued sheets available.

## Build

Follow the [project build instructions](../../README.md#build-and-run).
`build_app.sh` packages the SwiftPM `Framewise` executable and generates
`AppIcon.icns` from the approved `Resources/AppIcon.png`. The bundle identifier
is `local.photoutilities.review`. The `--enable-photos-delete` option adds the
Photos usage descriptions and Photos-library entitlement when signing. It enables
adding disk originals, native Photos Favorites, rotation saves, and confirmed deletion.

The script requires a new absolute `.app` path and refuses occupied paths.
Use a destination outside Git and iCloud. The script removes inherited metadata
from the newly generated bundle before signing and verifying it. This is a local
development build. Full Xcode remains necessary for device and distribution work.

The installed Command Line Tools SDK declares both a State macro and the standard
State property wrapper but lacks the SwiftUIMacros compiler plugin. The app's
`ViewState` type alias explicitly selects the standard property wrapper.

## Validation

Run `SIFTBridge/check_favorites.sh` to check file metadata on disposable JPEG,
TIFF, PNG and PSD fixtures. Pass sample paths as optional arguments to verify
on copies. The checks cover encoded image bytes, preservation of unrelated
keywords, permissions, source-version checks, reopening and ignored sidecars.
HEIC/HEIF Favorite and genre writes are review-only. Orientation uses a
separate verified path.

For a live PhotoKit check in a disposable test library, mark one fixture as a
Favorite in Photos and leave a second fixture unmarked. Review both in the
Photos-enabled build and verify the initial hearts, then toggle each from the
card or **Zoom…**. Check that both views and Photos agree, and reselect the
fixtures to verify persistence. Run **Scan Again** and confirm the flags stay
unchanged. With Photos access denied, review a picker selection and verify that
the heart explains why the flag is unavailable.


The macOS app compiles and its ad-hoc signature verifies. Native UI inspection
covers the empty screen, file selection, live progress, cancellation returning to
a rerunnable state, successful photo review, tier totals, subject-box toggle and
set navigation. Visual inspection caught and corrected vertical alignment of
mixed-aspect photo cards. UI processing uses disposable, checksum-identical copies
of real samples in `../IntegrationChecks/20261103-native-ui/samples`; source and
copy checksums are verified separately. That initial run was a small UI smoke test. The later full 151-photo timing
investigation is recorded below; device validation remains open. The coordinator's earlier full 151-photo
parity result remains documented in COORDINATOR.md.

The arm64 iOS Simulator build passed. Saved reviews and physical-device memory
and thermal validation remain open.

For version 0.3, the signed app opened the system picker and displayed its
selected-items privacy notice. A local file-provider test transferred five
disposable JPEG and HEIC fixtures through the app's transfer representation.
The staged bytes matched the source bytes, and all five review results and ten
pair records matched direct-file analysis after normalizing paths and excluding
timings. The test also checked staging cleanup, unreadable-file rejection and a
cancelled staging task.

A live six-photo review produced the expected two groups. The four runner
photos delivered by the picker were Display P3 HEIC files. Their corresponding
disk files were JPEGs with the Apple Wide Color Sharing Profile. A replay in
the same input order reproduced one additional Possible Cull on the HEIC
representation. The difference came from a peer crossing the 1.5× threshold
on both subject-detail measures. For a parity check, compare the same image
representation in the same order and with the same auto-rotate setting. A follow-up
using HEIF exports matched the Photos picker results for all six images. The user
also confirmed the zoom, deletion, and equal-height card tests.

## November 3 progress and timing investigation

The original prototype displayed the matching phase as “Comparing photos” while
its counter actually represented pairs. For 151 selected photos, the engine checks
151 × 150 / 2 = **11,325 pairs**. No additional files are discovered or scanned
in that phase. Its bar also restarted at each phase without a visible step number.

The updated UI explicitly identifies all five steps, uses “selected photos” for
file counts and “pairs across 151 selected photos” for matching, and labels the bar
as progress for the current step. It shows live elapsed time, completed-run time
and a Processing time disclosure with the five phase durations. Durations are
recorded in memory as part of AnalysisResult, using a monotonic clock in the
coordinator; there are no new routine logs, sidecars or database writes.

The earlier roughly 39–41 second SIFT benchmark consumed frozen pixels and Vision
distances. It excluded live decoding, orientation, Vision and full image analysis.
The original complete 151-photo coordinator run took 160.99 seconds. Neither test
by itself measures a user's app session. A separately named Photo Review Diagnostics
bundle preserves the user's existing app/review while exercising this change;
it differs in bundle identifier/display name but uses the same updated executable.

The analysis Task explicitly uses user-initiated priority and brackets the finite
operation with `ProcessInfo.beginActivity(.userInitiatedAllowingIdleSystemSleep)`.
`defer` ends that activity on success, cancellation and failure. This tells macOS
about the requested work without disabling normal idle sleep or changing system
settings. A runtime stack sample before this addition already showed the worker
on a user-initiated cooperative queue, so priority alone is not claimed as the
cause of the reported slowdown. The one-second sample found substantial active
focus-measurement work while MainActor was idle; it is a snapshot, not a complete
CPU attribution or proof of App Nap. Timing comparisons below remain empirical.

The file picker now sorts selected URLs by path (UTF-8 lexical order), matching
the accepted CLI sample order instead of inheriting Finder's current display
order. The earlier native coordinator preserved caller order; comparisons using
different input orders are not exact replays of the accepted fixture. No metric,
matching threshold or ranking rule is retuned by this change.

### Measured UI results after the correction

| Run | Analyze photos | Compare pairs | Total |
| --- | ---: | ---: | ---: |
| Original scheduling / Finder order | 5m 8s | 1m 51s | 7m 3s |
| Scoped user activity / CLI-compatible path order | 2m 10s | 32s | 2m 45s |
| Earlier full coordinator test | Not recorded separately | Not recorded separately | 160.99s |

Both UI runs selected exactly 151 files and checked 11,325 pairs with auto-rotation
enabled. These are observed runs, not a controlled speedup estimate: input order,
cache state and operating-system scheduling were not varied independently. The
updated app is close to the earlier complete test time. No inference, focus,
matching or ranking algorithm was changed.

The updated UI returned the accepted counts: 23 groups, 86 ungrouped, 12 Top Pick,
112 Keep & Review and 27 Possible Cull. Before canonical ordering, the picker-order
run returned 85 ungrouped and 12/110/29 tiers; that is not presented as an exact
replay of the accepted path-ordered fixture. The raw coordinator comparison below
checks all evidence/decisions with exactly matched input order.

Private timing records and the stack sample are retained outside Git under
`../IntegrationChecks/20261103-native-progress/`. The diagnostics app is version
0.2. Existing user reviews in the original app were not closed or overwritten.

The final path-ordered 151-photo / 11,325-pair CLI replay passed with **zero**
differences in decisions, pair levels/evidence, keypoints, rotations, focus flags,
tiers and UI summary ranks. Original checksums were unchanged. This fresh run
took 160.79 seconds including comparison overhead, independently confirming the
updated UI's 2m 45s result is near the complete native engine's current runtime.
Per-phase timings are validated as finite/nonnegative complete phase data in the
comparison harness; the private summary retains the exact phase durations.

## iPhone and iPad file metadata

The mobile target uses the native Files picker and the same verified embedded
Favorite and genre writer as macOS for supported JPEG, PNG, single-image TIFF and
PSD originals. Saving coordinates with the file provider, preserves unrelated
keywords and other metadata, verifies unchanged image data and checks for source
changes before atomic replacement. RAW, HEIC/HEIF, unsafe layouts and unavailable
write access keep Favorite and genre changes review-only. Compatible HEIC/HEIF
files can still save orientation separately. A failed removal keeps the last
known saved genre visible. Photos selections use native PhotoKit Favorites,
keywords and rotation edits with permission.

The filesystem checks run the shared byte-preserving XMP parser and container
writer against generated fixtures. Device checks should include On My iPhone/iPad,
iCloud Drive and a read-only provider, reopening files after changing Favorites
and genres, saving automatic alignment, and denying Photos access.
