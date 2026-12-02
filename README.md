# Silent Command

A standalone macOS 14+ prototype for recognizing a small vocabulary from AirPods motion. It keeps the dataset and models under `~/Library/Application Support/Silent Command/`.

## Run

Requires macOS 14+ and the Swift toolchain (Xcode or the Command Line Tools). Run the commands from the repository root. The build ad-hoc signs the app unless `SILENT_COMMAND_SIGNING_IDENTITY` names a certificate; building prints a few compiler warnings that do not affect the app.

```sh
./scripts/build.sh
open "dist/Silent Command.app"
```

Always launch the app with `open` or from Finder. Run directly from a terminal, macOS stops it when it asks for motion access. The `--probe-motion` check works the same way: `open -W -n --stdout "$(tty)" "dist/Silent Command.app" --args --probe-motion`.

Wear your AirPods, connect them to the Mac, and select them as sound output. The app enables recording after it receives a live motion stream and shows the observed sample rate. Allow Motion & Fitness access if macOS asks. The first spoken take also needs microphone access. After granting it, press Space again when you are ready. Spoken takes use the Mac’s default input from Sound settings.

The **Live motion** sidebar shows the last three seconds of rotation rate and user acceleration on the X, Y, and Z axes. The sidebar button in the header toggles it. The plots update whenever motion is streaming, including between takes.

## Collect, train, and evaluate

- Press **Space** to start and **Space** again to stop. **Esc** cancels the current take. Say the phrase once, then mouth the same phrase silently on the next take. The app advances after completing the pair.
- The six phrases are editable. Each starts with five pair slots. Changing a phrase gives that phrase a fresh set of slots and retains the earlier recordings in the archive. Review a completed pair from the sidebar or **Review last pair** and choose **Redo spoken** or **Redo silent**.
- Review the Whistle transcript after each spoken take. The displayed phrase is the label. Silent takes and controls never open the microphone. The four training controls include two idle and two ordinary head-movement takes.
- **Train** fits two motion-only template classifiers. One uses the spoken examples and the other adds their paired silent examples, giving silent examples more weight. Both compare time-normalized motion shapes with banded dynamic time warping and use the recorded controls to filter idle and head motion. The app automatically retrains a current model from existing takes when upgrading from the original classifier.
- **Try it** runs a fresh silent take through the combined model. Weak matches appear as **Best guess**, with a second phrase if it scored closely. **Evaluate** saves a shuffled round with two fresh silent takes per phrase and four controls. Both models score the same trials. Results include phrase accuracy, controls rejected, and confusions. Evaluation and practice recordings stay outside training.

Recordings include the original Core Motion timestamps and rotation rate (rad/s) and user acceleration (g) on all three axes. Spoken captures also store mono 16-bit, 16 kHz WAV files and the host uptime when audio recording started. Phase labels, pair slots, superseded takes, transcripts, sample rates, and evaluation results are in `dataset.json`. Use **Local recordings** to find them. The app resumes incomplete pairs and evaluation rounds after relaunch.

## Listen (daily use)

After training, open the **Listen** tab or press **Control-Option-Space** from any app (also in the menu bar item, the waveform icon). Silently mouth a trained phrase. The app finds the burst of motion on its own, with no key press, and sends the phrase where you choose:

- **Type into the active app** sends the phrase and a trailing space as keystrokes. macOS requires Accessibility access (System Settings → Privacy & Security → Accessibility). Until you allow it, phrases are copied to the clipboard instead. A rebuilt app that is only ad-hoc signed may need that permission granted again.
- **Copy to clipboard**, or **Only show it** for testing.

Choose the output on the Listen tab or from the menu bar item. The menu bar item also starts and stops listening, shows the last detection and AirPods status, opens the window, and quits. The Listen tab keeps the last 30 detections and shows a live motion level. Data lives in `~/Library/Application Support/Silent Command/`, which is also where `--cross-validate` reads when you pass no folder.

Only confident matches are sent. A close call appears as a best guess in the overlay and the Listen history and is never sent. Head movement and idle motion are rejected by the controls you recorded. Recording and training are paused while listening. It recognizes only the phrases you trained, not free-form speech.

## If motion never starts

Run `open -W -n --stdout "$TMPDIR/diag.txt" --stderr "$TMPDIR/diag.txt" "dist/Silent Command.app" --args --diagnose-motion; cat "$TMPDIR/diag.txt"` with your AirPods in your ears. It reports Core Motion's authorization, whether motion is available and active, and whether it ever sees the headphones connect. Common causes:

- The AirPods are not the Mac's **sound output** (System Settings → Sound), often because they are connected to an iPhone.
- Motion & Fitness was never granted or was forgotten after a rebuild. `scripts/build.sh` pins the signing requirement to the bundle ID so grants persist. If it still shows `notDetermined`, run `tccutil reset Motion com.silentcommand.app` and relaunch.

## Transcripts

Spoken takes are transcribed only so you can check their labels; recording never waits for it. The app uses a local Memo Agent Whistle install when one is present (Python runtime and `whistle.cact` weights under `~/dev/memo-agent/state/`, or `SILENT_COMMAND_WHISTLE_PYTHON` and `SILENT_COMMAND_WHISTLE_WEIGHTS` (the older `SILENT_DICTATION_*` names still work)). Otherwise it uses Apple's speech recognizer, on device when supported, after you allow Speech Recognition.

## Offline accuracy check

Estimate accuracy from the takes you have already recorded, without a new evaluation round:

```sh
"dist/Silent Command.app/Contents/MacOS/SilentCommand" --cross-validate
```

Each phrase pair is held out in turn and its silent take is scored by both models trained on the rest; each training control is held out the same way and counts as correct when rejected. Evaluation takes are scored by a model trained on all training takes. Add `--sweep` to rank 54 classifier settings, or pass a dataset folder after `--cross-validate`.

Takes are cropped to the span with clear motion before matching, so a slow start or stop no longer stretches the phrase. Models trained before this change keep their original features and are retrained automatically on launch.

## Tests

```sh
./scripts/test.sh
```
