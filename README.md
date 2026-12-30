# Miniature Cam

Native iOS tilt-shift camera: a sharp band, blurred everywhere else, so streets and crowds look like toy towns.

- Live Metal preview; drag to move the band, pinch to resize it
- Lens buttons (0.5x / 1x / tele / selfie, only those your phone has); 4K30 or 1080p60
- Tap to focus, long-press to lock AE/AF
- Photo (HEIC) and video; 1x keeps sound, 2x to 16x are sped-up time-lapse at 30 fps

Roadmap: phase 1 band blur (this), phase 2 LiDAR / dual-camera depth blur, phase 3 (this) Core ML depth and editing library videos.

## Build

    brew install xcodegen
    xcodegen
    open MiniatureCam.xcodeproj

Pick your own signing team in Xcode. CI (`.github/workflows/ios.yml`) runs the unit tests and uploads an unsigned IPA.

MIT licensed.
