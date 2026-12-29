# Root cause of the smoke-tests-windows failure

## The failure

- Run: [CI run 52473460243](https://github.com/ashleydavis/ziggy/actions/runs/52473460243/job/162356485132), commit `2a24dd576ea3c30c36d39a0b1197b5f1642d0841`, 29 December 2026.
- Job and step: `smoke-tests-windows`, "Run the smoke tests (desktop)".
- Scenario: `13-menu-edit`. Every other scenario passed.
- Failing line: `FAILED: notes never held "hello world". It held: `
- [CI run 48425803159](https://github.com/ashleydavis/ziggy/actions/runs/48425803159) failed on the same line. It was the first run after commit `e64e3d4` moved the Windows jobs from `windows-latest` to `windows-2022`.

## The root cause

The Windows app performs the Edit menu's Paste by sending the page a DevTools key event of type `keyDown`, in `pasteClipboard` in `packages/ziggy/native/windows/src/lib/native-app.zig`. WebView2 131 pastes an empty clipboard for that event unless a `rawKeyDown` came a few seconds before it. Paste from the menu therefore inserts no text on that WebView2 version.

The `windows-2022` image carries WebView2 131.0.2903.86. The `windows-latest` image carried 158.0.4370.61, which pastes for the event as the app sends it. The move to `windows-2022` exposed the fault in the app.

## The proof

[Experiment run 52485365499](https://github.com/ashleydavis/ziggy/actions/runs/52485365499), job `app`: two builds of the app on `windows-2022`, both with WebView2 131.0.2903.86, running the unmodified `13-menu-edit`. The builds differ in one word, the type of the paste event.

| Paste event type | Result |
| --- | --- |
| `keyDown` (the cause present) | 3 of 3 runs failed, with the failing line above |
| `rawKeyDown` (the cause removed) | 0 of 3 runs failed |

The `gesture` job of the same run sent both events to the app's page, three cycles, with the same result each cycle:

| Event | Result |
| --- | --- |
| `keyDown`, no key event for 7 seconds before it | Empty paste |
| `rawKeyDown`, no key event for 7 seconds before it | Pasted |
| `keyDown`, 2 seconds after the `rawKeyDown` | Pasted |
| `keyDown`, over 7 seconds after the `rawKeyDown` | Empty paste |

[Experiment run 52483757817](https://github.com/ashleydavis/ziggy/actions/runs/52483757817) shows the part the WebView2 version plays. On `windows-2022` with the app unchanged, WebView2 131.0.2903.86 failed 3 of 3 runs and WebView2 159.0.4402.78 failed 0 of 3.

## Ruled out

- **The clipboard:** it held `hello world` when the paste failed (experiment 1).
- **Timing:** a second paste ten seconds later was empty too (experiment 1).
- **The foreground window:** the runner agent's console was in the foreground both when the paste failed and when it worked with the updated WebView2 (experiment 2).
- **The event's other fields:** adding a key, a code or a modifier made no difference (experiment 4).

## Inference and gaps

- The pattern fits Chromium's rule that a page reads the clipboard only during a user gesture, which lasts 5 seconds. That WebView2 131 counts `rawKeyDown` and leaves out `keyDown` is inferred from the results. Chromium's source was not read.
- The WebView2 version between 131 and 158 where the behaviour changed was not looked for.
- Experiments 1 and 2 used a shortened scenario that stops at the first paste. Experiment 5 used the unmodified one.
- These arms gave no result, because their setup failed: `app-in-foreground` and `other-in-foreground` in experiment 2, and the updated WebView2 arm in experiments 3 and 4.

## Files

| File | What it shows |
| --- | --- |
| `logs/failure-run-52473460243.log` | The failure under investigation. |
| `logs/failure-run-48425803159.log` | The earlier failure on the same line. |
| `logs/last-pass-run-48403826651.log` | The last pass before the image changed. |
| `logs/experiment-1-*.log` | [Run 52483280413](https://github.com/ashleydavis/ziggy/actions/runs/52483280413): the paste on both images, with the clipboard, foreground window and WebView2 version. |
| `logs/experiment-2-*.log` | [Run 52483757817](https://github.com/ashleydavis/ziggy/actions/runs/52483757817): `unchanged-no` is WebView2 131 and `unchanged-yes` is the updated WebView2. |
| `logs/experiment-3-*.log` | [Run 52484253136](https://github.com/ashleydavis/ziggy/actions/runs/52484253136): the first run of the event variants. |
| `logs/experiment-4-*.log` | [Run 52484766862](https://github.com/ashleydavis/ziggy/actions/runs/52484766862): every page event of each variant, with the empty clipboard data. |
| `logs/experiment-5-app-keyDown.log` | The proof, cause present. |
| `logs/experiment-5-app-rawKeyDown.log` | The proof, cause removed. |
| `logs/experiment-5-gesture.log` | The timing of `keyDown` and `rawKeyDown`. |
| `probe.ps1`, `set-foreground.ps1`, `dispatch-variants.ts` | The scripts the experiments ran. |
| `../.github/workflows/experiment.yml` | The workflow of experiment 5. Earlier versions are in the branch's commits. |
