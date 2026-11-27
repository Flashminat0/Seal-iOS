<p align="center">
  <img src="Seal/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="112" alt="Seal app icon">
</p>

<h1 align="center">Seal for iPhone</h1>

<p align="center">
  Download YouTube and Instagram videos straight into Photos.<br>
  A small SwiftUI app for iOS 26, inspired by <a href="https://github.com/JunkFood02/Seal">Seal for Android</a>.
</p>

<p align="center">
  <img src="docs/screenshots/01-downloads.jpg" width="200" alt="Downloads list">
  <img src="docs/screenshots/02-parts.jpg" width="200" alt="Choosing chapters">
  <img src="docs/screenshots/03-quality.jpg" width="200" alt="Choosing quality">
  <img src="docs/screenshots/04-done.jpg" width="200" alt="Saved to Photos">
</p>

## What it does

Share a link to Seal from the YouTube or Instagram app (or paste it), and Seal saves the video to a **Seal** album in Photos.

- **YouTube:** pick the whole video, one or more chapters, or your own time ranges, then a quality: 360p, 480p, 720p, 1080p, or audio only. Each part is saved as its own video.
- **Dubbed videos:** when a YouTube video has several audio tracks, Seal uses the original language and lets you pick another.
- **Instagram:** reels and videos download in their original quality. Photo posts with a song become a swipe video of up to a minute with the song (this needs you to sign in to Instagram in Settings, because Instagram only shares the song with signed-in accounts). Posts without a song save their photos.
- **Split for WhatsApp:** cut any saved video into 1-minute parts for status updates, or cut out just the parts you want.
- **Audio** goes to Files › On My iPhone › Seal, because Photos can't hold audio.
- **Keeps itself current:** yt-dlp can be updated from Settings, without a new build of the app.

Only the finished result is saved: when you cut a part or make a swipe video, the full download and the separate pieces are thrown away.

## How to use it

1. In the YouTube or Instagram app, tap **Share** and choose **Seal** (or copy the link and tap **Paste** in Seal).
2. For YouTube, choose the part (full video, chapters, or a range), then the quality, and tap **Download**.
3. Keep Seal open until it says **Saved to Photos**. iOS pauses downloads soon after you leave an app.
4. Your downloads are listed in Seal. Tap one to play it; swipe right on it for **Cut** and **Split**, or left to delete it (from the list and from Photos or Files).

<p align="center">
  <img src="docs/screenshots/05-swipe.jpg" width="200" alt="Cut and Split swipe actions">
  <img src="docs/screenshots/06-player.jpg" width="200" alt="Playing a download">
  <img src="docs/screenshots/07-settings.jpg" width="200" alt="Settings with the yt-dlp updater">
  <img src="docs/screenshots/08-dark.jpg" width="200" alt="Dark mode">
</p>

## Install

There is no App Store version and no prebuilt download: you build Seal yourself and sign it with your own Apple ID.

Requirements: a Mac with **Xcode 26** or later, **[XcodeGen](https://github.com/yonaskolb/XcodeGen)**, and an iPhone on **iOS 26** or later.

```bash
brew install xcodegen
git clone https://github.com/Flashminat0/Seal-iOS.git
cd Seal-iOS
./scripts/fetch_dependencies.sh   # Python for iOS and yt-dlp, checked against pinned SHA-256s
xcodegen generate
open Seal.xcodeproj
```

Then in Xcode:

1. Change the bundle IDs to your own (`com.yourname.seal` and `com.yourname.seal.share`). The easiest way is to edit `bundleIdPrefix` and the two `PRODUCT_BUNDLE_IDENTIFIER` lines in `project.yml`, then run `xcodegen generate` again.
2. Under **Signing & Capabilities**, pick your team for both the **Seal** and **SealShare** targets.
3. Choose your iPhone and press **Run**.

With a free Apple ID, apps you install yourself stop opening after 7 days; run it from Xcode again to renew it.

## How it works

- **[yt-dlp](https://github.com/yt-dlp/yt-dlp)** does the reading and downloading. It runs inside the app on an embedded **[Python](https://www.python.org)** interpreter (from BeeWare's [Python-Apple-support](https://github.com/beeware/Python-Apple-support)). Swift talks to it through a small bridge, `Seal/Python/seal_bridge.py`.
- YouTube's JavaScript challenges are solved with Apple's **JavaScriptCore**, since iOS apps can't run Node or Deno (`Seal/Python/seal_jsc.py`).
- Apple's **AVFoundation** joins video and audio, cuts parts exactly, splits videos into minutes, and renders the Instagram swipe videos. There is no FFmpeg.
- **PhotoKit** saves to the Seal album, and the Downloads list follows what you delete in Photos or Files.
- The yt-dlp updater downloads yt-dlp's official release from GitHub, checks it against the release's published SHA-256, and swaps it into the running Python. The version built into the app is always kept to fall back on.

## Credits

- **[Seal](https://github.com/JunkFood02/Seal)** by JunkFood02: the idea, the name and the icon come from this Android app. Seal for iPhone is a separate app written from scratch in SwiftUI.
- **[yt-dlp](https://github.com/yt-dlp/yt-dlp)** and its contributors, which do the hard part.
- **[Python](https://www.python.org)** and **[BeeWare's Python-Apple-support](https://github.com/beeware/Python-Apple-support)**, which make Python run on iOS.
- **Apple's AVFoundation, JavaScriptCore, PhotoKit and SwiftUI.**
- The screenshots show **[Big Buck Bunny](https://peach.blender.org)** and **[Sintel](https://durian.blender.org)**, © Blender Foundation, licensed under [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/).

## License

Seal for iPhone is licensed under the [GNU General Public License v3.0](LICENSE), the same license as Seal for Android. yt-dlp, Python and the other components keep their own licenses.

This is a personal project. It isn't affiliated with Seal for Android, YouTube, Instagram or Apple. Only download videos you have the right to save, and follow each site's terms.
