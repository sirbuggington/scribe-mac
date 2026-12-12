# Scribe for Mac

Local voice dictation for Apple Silicon Macs running macOS 15 or later. This is a source distribution. It includes the app, its speech server, and tests. Model weights download separately during setup.

## Install with T3 Code

Open this repository in T3 Code and ask it to run the first-install steps below. You need full Xcode with its first-launch setup complete, Git, Python 3.13, and several GB of disk space. Homebrew users can install Python with `brew install python@3.13`.

From the repository root, run

```bash
./scripts/install.sh
```

The script builds the app, installs its Python dependencies in a dedicated environment, downloads the Cohere 2B and Nano models from Hugging Face, and launches Scribe from your user Applications folder. It stops if Scribe is already installed. The app uses a local signing identity when available. With ad hoc signing, macOS may request permissions again after rebuilds.

Allow **Microphone** and **Accessibility** in **System Settings → Privacy & Security**. Check your shortcut in Scribe, then try dictation in a blank note. If the app launches quietly, open it again from Applications to see settings.

## Privacy and troubleshooting

Dictation history and models live in `~/Library/Application Support/Cadence`. Speech recognition runs locally. The optional Hex cleanup model downloads separately. Cloud cleanup requires separate configuration. Whisper fallback is optional and not installed by this script.

Run `"$HOME/Applications/Scribe.app/Contents/MacOS/cadencectl" status` to check that both Cohere models are ready. For the Swift tests, run `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test`.
