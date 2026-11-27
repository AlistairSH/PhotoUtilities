# Framewise

Framewise is a native macOS app for reviewing a batch of photos before you edit
or organize them. Choose images from Finder or the Photos library. Framewise
groups related shots and suggests **Top Pick**, **Keep & Review**, or **Possible
Cull** so you can compare alternatives and decide which photos to keep, edit,
or remove.

Framewise runs its analysis locally using Swift, Apple Vision, and OpenCV SIFT.
It needs no Python environment or network service at runtime. Photos may download
selected images from iCloud if they aren’t stored on your Mac.

## Review photos

1. Use **Choose Files…** or **Choose from Photos…** to select up to 500 JPEG,
   HEIC/HEIF, PNG, or single-image TIFF images. **Choose Files…** also accepts PSD
   and RAW images that macOS can decode as a single image.
2. Scanning starts automatically. Framewise saves suggested genres and confident
   quarter-turn alignment to supported originals or editable Photos assets. The
   completion message counts saved, preview-only, and unverified changes. **Stop Scan**
   stops remaining work. Edits already saved stay in the file or Photos library.
   **Scan Again** reruns the selection. **Processing time** shows analysis timing.
3. Open a related set or **Ungrouped** in the sidebar. Use **Subject boxes**,
   focus notes, and **Zoom…** to inspect a photo at full resolution. **Show in
   Finder** reveals a selected file on disk.
4. Click the heart on a card or in **Zoom…** to add or remove a Favorite.
   Framewise embeds Favorites in JPEG, PNG, TIFF and PSD when a lossless update
   can be verified. For HEIC/HEIF, RAW and unsafe layouts, Favorites last for the
   current review. Photos uses the native heart and requires the Photos-enabled build.
5. Click **Save to Photos** on a file card to copy that original into Photos.
   For a RAW+JPEG pair on disk, choose the RAW card to import the RAW by itself.
   This requires the Photos-enabled build and permission to add photos.
6. To remove a photo, click **Delete…** and confirm. Files go to the Mac Trash.
   In the Photos-enabled build below, library items go to **Recently Deleted**
   after macOS grants Photos access. Tier suggestions never remove photos.

Framewise automatically suggests genres locally. A photo can have several
genres, and uncertain photos can stay blank. Use **Add Genre** or the remove
button on a card or in **Zoom…**. Framewise saves genres as embedded keywords in
supported files or as native Photos keywords when it has library access. Keyword
edits on RAW, HEIC/HEIF and unsafe layouts are review-only.
Framewise preserves unrelated keywords. Removing a displayed genre explicitly
removes that genre keyword, including one added by another editor. A failed
removal keeps the saved label visible. Framewise remembers dismissed suggestions
on this device by file location or Photos asset ID. Adding the genre again
clears its dismissal. Favorites come from embedded file metadata or Photos.
External XMP sidecars are ignored.

Review results are held for the current app session. Open **Help → Framewise
Help** to search for topics, or **Window → Show Framewise** to bring back the
review window.

### Scan printed photos

Choose **Scan Photos…** in Framewise for Mac. The **Scan with Image Capture**
menu lists flatbed scanners macOS discovers over USB or the local network.
Output goes to Downloads by default. Use **Change…** to select another folder,
or **Add Saved Sheet…** to process a sheet captured separately. Use **Stop
Capture** to cancel an active scanner job. If a stopped or failed capture left
output, **Reveal Capture Folder** shows where it was retained. Inspect the file
before choosing it explicitly with **Add Saved Sheet…**. Image Capture
connection and SANE discovery time out after 30 seconds. Capture times out after
10 minutes.

Under **Framewise → Settings**, enable external SANE in the local build to
switch the scan button to **Scan with SANE**. It uses installed `scanimage` at
600 dpi, TIFF, and 48-bit color by default. Set the resolution, format, and mode
in Settings. JPEG supports the 8-bit-per-channel modes. Image Capture uses the
color depth exposed by the macOS driver.

Choose **Single photo** for a scan already cropped to one print,
**Separate prints** for spaced prints on a uniform contrasting background, or
**Polaroids** for one to four separated bordered prints. Framewise keeps each
sheet master, saves extracted TIFFs, and keeps uncorrected Polaroid crops alongside
the corrected copies when correction is enabled. Turn off **Apply color
correction to Polaroids** in Settings to keep the extracted colors while
still splitting and rotating the prints. Add more sheets, then choose **Review
Photos** to compare them as one batch of up to 500 photos. Review can save
confident alignment to the extracted prints when the file supports it.

## iPhone and iPad

The universal iOS/iPadOS 27 target uses the native Files and Photos pickers and
omits scanning. Files selections support the same verified embedded Favorite and
genre writes as macOS for JPEG, PNG, single-image TIFF and PSD. File-provider
permissions can prevent saving. RAW, HEIC/HEIF and unsafe layouts keep Favorite
and genre changes for the review. Alignment can be saved separately where a file
supports a verified orientation update, including compatible HEIC/HEIF. Photos
selections use library Favorites, keywords and rotation edits with Photos
permission. See the [mobile build instructions](experiments/apple_native/SIFTBridge/README.md#framewise-for-iphone-and-ipad).

## Build and run

Framewise requires macOS 27 or later and the macOS 27 SDK to build. The local build uses Apple Command Line
Tools and the pinned OpenCV 4.11.0 static libraries. Follow the [OpenCV build
instructions](experiments/apple_native/SIFTBridge/README.md#pin-and-build-the-macos-dependency)
to prepare the dependency. Then run from the repository root:

```sh
OPENCV_ROOT=/absolute/path/to/opencv/install \
  experiments/apple_native/SIFTBridge/build_app.sh --enable-photos-delete \
  "/absolute/path/to/Framewise.app"
open "/absolute/path/to/Framewise.app"
```

Choose a new destination outside the repository. The script builds and
ad-hoc signs a local development bundle. Omit `--enable-photos-delete` for a
bundle that can review Photos selections and move files on disk to Trash.
**Save to Photos** requires this flag and permission to add photos. Native
Photos Favorites require read/write access.

See the [Framewise app notes](experiments/apple_native/UI.md) for packaging and
validation, the [native analysis guide](experiments/apple_native/README.md) for
developer checks, and [PROJECT.md](PROJECT.md) for implementation status.

## Companion tools

- [PhotoUtilities CLI](CLI.md) covers scanner capture, sheet splitting, batch
  reports, Polaroid TIFF processing, SQLite history, and ZIP archive/restore.
- [RestorationLab](RestorationLab/README.md) is a separate film-restoration tool.
