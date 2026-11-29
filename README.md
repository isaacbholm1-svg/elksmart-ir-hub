# ElkSmart IR Hub

Unofficial IR remote for Ocrustar / ElkSmart USB-C IR blasters, right in the browser.

**Live site:** https://isaacbholm1-svg.github.io/elksmart-ir-hub/

- Browse 600+ brands and 3,000+ remotes from the open [IRDB](https://github.com/probonopd/irdb) project.
- **Blast over USB** with an Ocrustar / ElkSmart dongle (USB vendor `045C`) in Chrome on Android:
  plug it in, tap **Connect**, pick the blaster, then tap **Blast** on any button.
- Also works with Chrome / Edge on a computer. On Windows, install the WinUSB driver for the
  blaster first (for example with [Zadig](https://zadig.akeo.ie/)).
- iPhone / iPad browsers can't use USB devices, so there you can only look up and copy codes.
- Optional audio mode for headphone-jack IR blasters (19 kHz half-carrier, stereo inverted).
- Copy any button as Pronto hex or raw timings.

## iPhone / iPad app (sideload with KSign)

`ios/` holds a small native app that wraps this site and blasts through **audio-type**
ElkSmart / Ocrustar blasters (Lightning, USB-C audio or headphone-jack models).

- It shows whether a blaster is plugged in, warns about Bluetooth / AirPlay, and has a
  **Max volume** button (audio blasters only work at 100% volume).
- Sound plays even with the silent switch on.
- **USB-data blasters (the Android WebUSB kind) can't work on iPhone.** iOS gives apps no raw
  USB access, and re-signing doesn't change that. If the app says "No audio blaster detected"
  while yours is plugged in, you have a USB-data model.

**Get the app (free, no Mac):** every push builds an unsigned `IRHub.ipa` on GitHub Actions
(`.github/workflows/ios.yml`). Download it from the
[`ios-latest` release](../../releases/tag/ios-latest) (or the run's artifacts), open it in
KSign, sign it with your certificate, and install.

## 3D Scanner app (`scanner/`)

A separate iPhone / iPad app for making 3D models, built free on GitHub Actions
(`.github/workflows/scanner.yml`). Download `Scanner3D.ipa` from the
[`scanner-latest` release](../../releases/tag/scanner-latest) and sign it with KSign.
Needs iOS 17+.

| Mode | What it makes | Needs |
| --- | --- | --- |
| **Object** | Guided Apple Object Capture, then on-device photogrammetry into a photo-textured model. | LiDAR |
| **Space** | LiDAR mesh of rooms, furniture, cars, buildings, textured from automatically chosen sharp photos. | LiDAR |
| **Room Plan** | RoomPlan scan of one or more rooms: 3D model plus floor plan (PNG + PDF) with wall lengths and per-room areas. | LiDAR |
| **Photo Dataset** | Pose-tracked high-res photos + LiDAR points for Gaussian splats, NeRF or desktop photogrammetry. | Any ARKit iPhone |

**Colour quality (Space mode):** every triangle is textured from the photo that sees it best
(size on screen, viewing angle, sharpness, occlusion checked against LiDAR depth). The choice is
smoothed across neighbours to avoid seams, exposure is balanced between photos, and the patches are
packed into a few texture atlases cut from the full-resolution photos. Blurry frames are rejected
while scanning; optional 12 MP stills. The mesh is welded, smoothed and cleaned of floating bits.
Raw scans are kept, so they can be re-processed later with other settings.

**Exports:** USDZ, GLB/glTF, OBJ + MTL + textures, STL (mm, Z up, for 3D printing), PLY mesh with
vertex colours, coloured PLY point cloud, floor plan PNG/PDF, room JSON, and splat/NeRF datasets in
both nerfstudio (`transforms.json`) and COLMAP (`sparse/0`) formats.

**Library:** thumbnail grid with search, sort and filters; 3D viewer with photo / lit / clay /
wireframe modes, point cloud view, tap-to-measure, auto-rotate, snapshots, full screen and AR Quick
Look. Scans also appear in the Files app under *On My iPhone → 3D Scanner*.

**Tests:** CI builds a synthetic checkerboard room with virtual cameras and LiDAR depth, runs the
whole pipeline, and checks the exported OBJ and USDZ colours against the real ones (median error
about 1.4%), COLMAP poses, raw re-processing, and validates the GLB with the Khronos glTF validator.

USB support is a JavaScript (WebUSB) port of
[elksmart-comm](https://git.janouch.name/p/usb-drivers) by Přemysl Eric Janouch (0BSD).

Not affiliated with Ocrustar or ElkSmart.
