# PDF2Img

[简体中文](./README.md)

One-click local offline PDF-to-image conversion right from the macOS Finder context menu: pure native Swift, zero third-party dependencies, zero background memory usage, and a universal archive of roughly 320 KB.

## Why PDF2Img

Converting invoices, contracts, or scanned PDFs into images for messaging apps or documents shouldn't require uploading sensitive files to online tools or installing heavy desktop suites. PDF2Img ships as a native macOS Finder Quick Action: it uses no memory when idle, triggers from a single right-click, renders crisp pages in a fraction of a second, and saves the results neatly next to the original file.

## Highlights

- **100% Local & Zero Dependencies**: Built directly on macOS native `PDFKit` and `CoreGraphics`—no uploads, no network access, and no Homebrew, Python, or Poppler required.
- **Crisp High-DPI Rendering**: Renders at **3.5x (252 DPI)** by default with high-quality JPEG encoding (`0.94`), white background fill, and subpixel font smoothing so fine print and stamps stay sharp.
- **Smart Non-Destructive Output**:
  - **Single-page PDF**: Exports directly next to the original file (`filename.jpg`, auto-numbered on collision).
  - **Multi-page PDF**: Automatically creates a dedicated subfolder alongside the PDF and writes zero-padded page images (`01.jpg`, `02.jpg`, …) so your desktop stays clean.
- **Native macOS Experience**: Written in pure Swift/AppKit with a non-activating floating frosted-glass HUD, live per-page progress, hover-to-pause auto-dismiss, and a one-click Reveal in Finder button.
- **Safe & Concurrent**: Renders multi-page PDFs across 4 concurrent workers with per-page memory pooling, automatic 8192 px maximum-edge protection for oversized blueprints, and graceful handling of password-protected PDFs.

## Requirements

- **Tested**: Apple Silicon (M1 / M2 / M3 / M4) Macs running macOS 15 (Sequoia) or later.

> [!WARNING]
> **⚠️ Untested**: The prebuilt archive ships as an Apple Silicon + Intel universal binary targeting macOS 13+, but **Intel Macs** and **macOS 13 / 14** have not been tested on physical hardware. If you run into issues on those setups, please build locally from source below.

## Installation

1. Download the latest `PDF2Img-macOS-universal.zip` from the **Releases** page.
2. **Unzip the archive completely** (do not run scripts from inside an archive preview).
3. Open the extracted `PDF2Img-macOS` folder and double-click the install script (`*.command`) to copy the Quick Action into `~/Library/Services/`, clear the quarantine flag, enable it in Finder Quick Actions, and refresh the services cache.

### Bypassing macOS Gatekeeper on First Launch

Because this is an independent open-source project without a paid Apple Developer notarization certificate, macOS may warn that the developer cannot be verified. You can allow it in either of two ways:

- **Via System Settings (Recommended)**: Right-click the install script and choose **Open**. If still blocked, open **System Settings → Privacy & Security**, scroll to the bottom, and click **Open Anyway**.
- **Via Terminal**: Remove the quarantine attribute from the extracted folder before running the installer:
  ```bash
  xattr -dr com.apple.quarantine ~/Downloads/PDF2Img-macOS
  ```
  (Replace the path with your actual extracted folder location.)

## Usage

1. Select one or more PDF files in **Finder**.
2. Right-click → **Quick Actions** → select the PDF2Img Quick Action.
3. Watch the floating HUD in the top-right corner, then click **Reveal in Finder** when done.
   - If the action or icon does not appear immediately, check **Quick Actions → Customize…**, or hold `Option`, right-click Finder in the Dock, and choose **Relaunch**.

## Uninstall

Double-click the included uninstall script, or simply remove the workflow bundle from `~/Library/Services/`.

---

## Architecture & Building from Source

### Project Layout

```text
pdf2img/
├── src/
│   ├── PDF2Img.swift               # Core PDFKit renderer, CLI runner, and native HUD
│   └── generate_icon.swift          # Programmatic high-resolution icon generator
├── workflow/                        # Automator Quick Action template
├── installer/                       # Install/uninstall scripts and offline guide
└── scripts/
    └── build.sh                     # End-to-end universal binary & icon packaging script
```

### Build Locally

Requires Xcode Command Line Tools (`xcode-select --install`). No third-party packages are needed.

```bash
git clone https://github.com/iamvicliu/pdf2img.git
cd pdf2img
./scripts/build.sh
```

The script compiles an `arm64 + x86_64` universal binary, generates the custom `.icns` menu icon, and outputs `dist/PDF2Img-macOS-universal.zip`.

### Headless CLI Mode

You can invoke the compiled binary directly from scripts without the HUD and customize format, scale, or JPEG quality:

```bash
"$HOME/Library/Services/<workflow-name>.workflow/Contents/Resources/PDF2Img" \
  --no-hud \
  --format png \
  --scale 3.0 \
  /path/to/document.pdf
```

Options:
- `--no-hud`: Disable the floating HUD and print the summary to stdout
- `--format jpg|png`: Output format (default: `jpg`)
- `--scale <float>`: Render scale factor between `0.2` and `6.0` (default: `3.5`, i.e. 252 DPI)
- `--quality <float>`: JPEG quality between `0.1` and `1.0` (default: `0.94`)

Execution logs are written to `~/Library/Logs/pdf2img.log` with automatic size capping (~200 KB).

## License

Released under the [MIT License](./LICENSE).
