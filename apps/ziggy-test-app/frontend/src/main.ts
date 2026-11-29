import type { IJsonValue, IMenuEvent } from "ziggy";
import { formatConfigProblem, formatPingReply, formatSettingValue, IPingReply } from "./lib/format-reply";
import { applyJobProgress, applyTaskCompleted, clearFinishedJobs, emptyJobList, IJobList, IJobProgressEvent } from "./lib/job-list";
import { makeLargePayload } from "./lib/large-payload";
import { crc32 } from "./lib/crc32";
import { ITestCommand, performDropFileCommand, performInsertCommand, performTestCommand, performViewportCommand, testResultToJson } from "./lib/test-commands";
import { aboutText, buttonForMenuAction, formatActionList, sayActionText } from "./lib/menu-actions";
import { formatPicked } from "./lib/picked-paths";
import { installSplashScreen } from "./lib/splash";

const splash = installSplashScreen(document, {
    background: "#1B1035",
    minimumDisplayMilliseconds: 2000,
    fadeDurationMilliseconds: 2000,
    // The native app fades the splash colour over its menu bar with the overlay.
    onFadeStart: durationMilliseconds => window.ziggy.splashFading(durationMilliseconds),
});
window.ziggy.onEvent((event: { type?: string } | null) => {
    if (event !== null && event.type === "frontend-visible") {
        splash.remove();
    }
});

//
// An event that tells the frontend the media server is listening.
//
interface IMediaServerEvent {
    // Always "media-server".
    type: "media-server";

    // The loopback port the server listens on.
    port: number;
}

//
// An event whose text the frontend shows in its output area.
//
interface IOutputEvent {
    // Always "output".
    type: "output";

    // The text to show.
    text: string;
}

//
// The message response of the payload-stats message.
//
interface IPayloadStats {
    // The length in bytes of the text that arrived.
    length: number;

    // The CRC-32 of those bytes.
    crc32: number;
}

//
// The message response of the file-roundtrip message.
//
interface IFileRoundtrip {
    // The file that was written.
    path: string;

    // What was read back from it.
    text: string;
}
//
// The app event the backend's task observers send: "task-ended" when a task has ended and "task-event-sent" when a task has sent an
// event, with the task's id.
//
interface IObservedEvent {
    // "task-ended" or "task-event-sent", or the type of another app event, which the counts ignore.
    type: string;

    // The task the observer was called for.
    taskId: string;
}

//
// What the backend's app event carries: its type, "queued-from-app", and the id of a task the app's own code queued.
//
interface IAppEvent {
    // The event's type: always "queued-from-app" in the test app.
    type: string;

    // The task the app queued.
    queued: string;
}

//
// The app event the Send Event From Zig menu item's Zig function sends.
//
interface IMenuZigEvent {
    // Always "menu-zig-event".
    type: "menu-zig-event";
}

//
// The app event the Read Config menu item's Zig function sends.
//
interface IConfigFromMenuEvent {
    // Always "config-from-menu".
    type: "config-from-menu";

    // The value the config file holds at test.value, or null when it holds none.
    value: IJsonValue;
}

function element(dataId: string): HTMLElement {
    const found = document.querySelector<HTMLElement>(`[data-id="${dataId}"]`);
    if (!found) {
        throw new Error(`The UI has no element with the data-id ${dataId}.`);
    }
    return found;
}

function appendTo(dataId: string, text: string): void {
    const target = element(dataId);
    target.textContent = `${target.textContent}${text}\n`;
    target.scrollTop = target.scrollHeight;
}

let jobList: IJobList = emptyJobList();
let nextTaskNumber = 1;

function renderJobs(): void {
    const list = element("jobs");
    list.textContent = "";
    for (const job of jobList.jobs) {
        const item = document.createElement("li");
        item.textContent = `${job.name}${job.finished ? " (finished)" : ""}: ${job.progressMessage ?? ""}`;
        list.appendChild(item);
    }
}

function queueTask(taskType: string, source: string, data: IJsonValue): string {
    const taskId = `${taskType}-${nextTaskNumber++}`;
    window.ziggy.addTask({
        taskId,
        taskType,
        source,
        data,
        priority: "background",
    });
    return taskId;
}

function jobTag(name: string, source: string): IJsonValue {
    return {
        id: `job-${nextTaskNumber}`,
        name,
        cancelSource: source,
    };
}

async function showReply(): Promise<void> {
    // A line from the page, which the backend writes to its log files.
    window.ziggy.log("info", "the page sent a ping");
    const reply = await window.ziggy.invoke<IPingReply>("ping", {
        greeting: "hello from the UI",
    });
    element("reply").textContent = formatPingReply(reply);
}

function startTasks(): void {
    element("start-short").addEventListener("click", () => {
        queueTask("hello-short", "short-source", { job: jobTag("Short job", "short-source") });
    });
    element("start-long").addEventListener("click", () => {
        const children = Number((element("child-count") as HTMLInputElement).value);
        const durationMs = Number((element("long-duration") as HTMLInputElement).value);
        queueTask("hello-long", "long-source", {
            durationMs,
            stepMs: 100,
            children,
            job: jobTag("Long job", "long-source"),
        });
    });
    // Each of the three runs for twenty seconds, so they are still running when a scenario cancels one. At three seconds, the
    // Android smoke job of the v0.0.20 Release run failed 5-cancel-one-of-several-sources: on the slow CI emulator the scenario's
    // three waits for the tasks' first events and its click took longer than that, every task had completed as succeeded, and the
    // cancel had nothing left to cancel.
    // Each takes a step a second. At a step every 100 ms, the three tasks wrote over 1,000 lines (100 KB and more) to the event
    // log, and every get-text of it sent the whole log back over adb as one packet. The Android emulator sometimes drops its adb
    // connection while forwarding a packet that large: the Android smoke job of CI run 45080262385 failed
    // 5-cancel-one-of-several-sources with "get-text event-log failed: AppDisconnected" and the device offline.
    element("start-many").addEventListener("click", () => {
        for (let index = 1; index <= 3; index++) {
            const source = `many-${index}`;
            queueTask("hello-long", source, {
                durationMs: 20000,
                stepMs: 1000,
                children: 0,
                job: jobTag(`Many job ${index}`, source),
            });
        }
    });
    // A finished job stays in the list until this button clears it. The Android smoke job of CI run 46063440409 failed
    // 3-long-task-with-children with "jobs never showed Long job": the slow emulator showed the task's events late, the
    // three-second task and its job were over before the scenario first read the list, and the list was empty.
    element("clear-jobs").addEventListener("click", () => {
        jobList = clearFinishedJobs(jobList);
        renderJobs();
    });
    element("cancel-source").addEventListener("click", () => {
        window.ziggy.cancelTasks("long-source");
    });
    element("cancel-many-first").addEventListener("click", () => {
        window.ziggy.cancelTasks("many-1");
    });
    element("start-fail").addEventListener("click", () => {
        queueTask("hello-fail", "fail-source", null);
    });
    // The two background tasks count in a file in the app's data directory for fifteen seconds. The keep-alive one keeps the app
    // running when its window is closed or it leaves the foreground, and the normal one does not.
    element("start-keep-alive").addEventListener("click", () => {
        queueTask("background-keep-alive", "keep-alive-source", { file: "keep-alive.txt", durationMs: 15000 });
    });
    element("start-background-normal").addEventListener("click", () => {
        queueTask("background-normal", "background-normal-source", { file: "normal.txt", durationMs: 15000 });
    });
    element("os-version").addEventListener("click", () => {
        queueTask("os-version", "os-source", null);
    });
}

function startEdgeChecks(): void {
    const result = element("edge-result");
    element("send-large").addEventListener("click", async () => {
        const text = makeLargePayload(5 * 1024 * 1024);
        const stats = await window.ziggy.invoke<IPayloadStats>("payload-stats", {
            text,
        });
        const expectedLength = new TextEncoder().encode(text).length;
        const matches = stats.length === expectedLength && stats.crc32 === crc32(text);
        result.textContent = matches ? `large payload ok: ${stats.length} bytes` : `large payload WRONG: sent ${expectedLength} bytes, core saw ${stats.length}`;
    });
    element("send-unicode").addEventListener("click", async () => {
        const text = "say \"hi\"\nline two é 世界 😀";
        const stats = await window.ziggy.invoke<IPayloadStats>("payload-stats", {
            text,
        });
        const matches = stats.length === new TextEncoder().encode(text).length && stats.crc32 === crc32(text);
        result.textContent = matches ? "unicode ok" : "unicode WRONG";
    });
    element("file-roundtrip").addEventListener("click", async () => {
        const text = "written by Zig é 世界";
        const reply = await window.ziggy.invoke<IFileRoundtrip>("file-roundtrip", {
            text,
        });
        result.textContent = reply.text === text ? "file ok" : "file WRONG";
    });
    element("invoke-fail").addEventListener("click", async () => {
        try {
            await window.ziggy.invoke<IJsonValue>("fail", null);
            result.textContent = "failing message did not fail";
        }
        catch (error) {
            result.textContent = `error reply: ${(error as Error).message}`;
        }
    });
}
//
// What the app's own code in the backend does: an error whose text it sets, a task that reads its own context, a task that runs children one
// after another, tasks queued and cancelled from the app's code, the tasks the app observes ending and sending events, and an
// event the app sends that the frontend stops listening for.
//
function startAppOwnCode(): void {
    const result = element("app-result");
    element("app-refuse").addEventListener("click", async () => {
        try {
            await window.ziggy.invoke<IJsonValue>("refuse", null);
            result.textContent = "the refuse message did not fail";
        }
        catch (error) {
            result.textContent = `error reply: ${(error as Error).message}`;
        }
    });
    element("app-describe").addEventListener("click", () => {
        queueTask("describe-self", "describe-source", null);
    });
    element("app-run-in-turn").addEventListener("click", () => {
        queueTask("run-in-turn", "run-in-turn-source", { children: 3 });
    });
    element("app-queue").addEventListener("click", async () => {
        const taskId = await window.ziggy.invoke<string>("queue-from-app", {
            source: "app-source",
        });
        appendTo("app-result", `queued by the app: ${taskId}`);
    });
    element("app-start-long").addEventListener("click", () => {
        queueTask("hello-long", "app-cancel-source", { durationMs: 60000, stepMs: 100, children: 0 });
    });
    element("app-cancel").addEventListener("click", async () => {
        await window.ziggy.invoke<IJsonValue>("cancel-from-app", {
            source: "app-cancel-source",
        });
    });
    let tasksEnded = 0;
    let eventsSent = 0;
    window.ziggy.onEvent<IObservedEvent>(event => {
        if (event.type === "task-ended") {
            tasksEnded += 1;
        }
        else if (event.type === "task-event-sent") {
            eventsSent += 1;
        }
    });
    element("app-stats").addEventListener("click", () => {
        result.textContent = `tasks ended ${tasksEnded}, events sent ${eventsSent}`;
    });
    const onAppEvent = (event: IAppEvent) => {
        if (event.type === "queued-from-app") {
            appendTo("event-log", `app-event queued ${event.queued}`);
        }
    };
    element("app-stop-listening").addEventListener("click", () => {
        window.ziggy.removeEventListener(onAppEvent);
        appendTo("app-result", "stopped listening for app events");
    });
    window.ziggy.onEvent<IAppEvent>(onAppEvent);
}

//
// The file and folder pickers. Each is a message to the backend of the type the Electron app's channel for it is named, and the
// message response is shown in the frontend. A cancelled dialog replies null.
//
function startPickers(): void {
    const picked = element("picked");
    element("pick-files").addEventListener("click", async () => {
        picked.textContent = "pick-files: waiting for the dialog";
        // Lets a test's click get its reply before the dialog is requested: while a dialog is open the backend waits on it.
        await new Promise(resolve => setTimeout(resolve, 0));
        const paths = await window.ziggy.invoke<string[] | null>("pick-files", {
            title: "Select files",
        });
        picked.textContent = formatPicked("pick-files", paths);
    });
    element("pick-folder").addEventListener("click", async () => {
        const path = await window.ziggy.invoke<string | null>("pick-folder", {
            title: "Select folder",
        });
        picked.textContent = formatPicked("pick-folder", path);
    });
    element("pick-file").addEventListener("click", async () => {
        const path = await window.ziggy.invoke<string | null>("pick-file", {
            name: "example.txt",
        });
        picked.textContent = formatPicked("pick-file", path);
    });
}


//
// Loads the test app image and video from the media server on the loopback port, and fetches a range of bytes
// with a request from the frontend's script, which the browser lets through only because the server allows the
// frontend's origin. The status shows what each of the three did.
//
function showMedia(port: number): void {
    const base = `http://127.0.0.1:${port}`;
    const image = element("media-image") as HTMLImageElement;
    const video = element("media-video") as HTMLVideoElement;
    image.addEventListener("load", () => {
        appendTo("media-status", `image loaded ${image.naturalWidth}x${image.naturalHeight}`);
    });
    image.addEventListener("error", () => {
        appendTo("media-status", "image failed");
    });
    video.addEventListener("loadedmetadata", () => {
        appendTo("media-status", `video loaded ${video.duration.toFixed(1)}s`);
    });
    video.addEventListener("error", () => {
        appendTo("media-status", `video failed ${video.error?.message ?? ""}`);
    });
    image.src = `${base}/example.png`;
    video.src = `${base}/example.mp4`;
    fetch(`${base}/example.mp4`, { headers: { Range: "bytes=0-9" } })
        .then(async response => {
            const bytes = await response.arrayBuffer();
            appendTo("media-status", `range fetch ${response.status} ${bytes.byteLength} bytes`);
        })
        .catch(error => {
            appendTo("media-status", `range fetch failed ${(error as Error).message}`);
        });
}

function startMedia(): void {
    element("start-media").addEventListener("click", () => {
        queueTask("media-server", "media-source", null);
    });
    element("cancel-media").addEventListener("click", () => {
        window.ziggy.cancelTasks("media-source");
    });
}

//
// Files dropped on the drop zone, written the way a frontend written for Electron would: for each File of the drop it calls
// window.ziggy.getPathForFile for the real path. A drop anywhere else does nothing, rather than the web view navigating to the file.
//
function startDrop(): void {
    const zone = element("drop-zone");
    document.addEventListener("dragover", event => event.preventDefault());
    document.addEventListener("drop", event => event.preventDefault());
    zone.addEventListener("drop", event => {
        event.preventDefault();
        const files = Array.from(event.dataTransfer?.files ?? []);
        if (files.length === 0) {
            appendTo("drop-result", "dropped: no files");
        }
        for (const file of files) {
            appendTo("drop-result", `dropped: ${window.ziggy.getPathForFile(file) ?? "no path"}`);
        }
    });
}

//
// The value the storage buttons write, which has non-ASCII characters so the round trip through storage is checked too.
//
const storedValue = "kept é 世界 😀";

//
// Opens the test app's IndexedDB database, creating its one store the first time.
//
function openDatabase(): Promise<IDBDatabase> {
    return new Promise((resolve, reject) => {
        const request = indexedDB.open("ziggy-test-app", 1);
        request.onupgradeneeded = () => {
            request.result.createObjectStore("values");
        };
        request.onsuccess = () => resolve(request.result);
        request.onerror = () => reject(request.error);
    });
}

//
// Runs one request against the store and resolves with its result once the transaction has committed.
//
async function useStore<TResult>(mode: IDBTransactionMode, makeRequest: (store: IDBObjectStore) => IDBRequest<TResult>): Promise<TResult> {
    const database = await openDatabase();
    try {
        return await new Promise<TResult>((resolve, reject) => {
            const transaction = database.transaction("values", mode);
            const request = makeRequest(transaction.objectStore("values"));
            transaction.oncomplete = () => resolve(request.result);
            transaction.onerror = () => reject(transaction.error);
            transaction.onabort = () => reject(transaction.error);
        });
    }
    finally {
        database.close();
    }
}

//
// Writes a value to localStorage and to IndexedDB, and reads both back, so a smoke test can quit the app, start it again and
// see whether the web view kept them.
//
function startStorage(): void {
    const status = element("storage-status");
    element("storage-write").addEventListener("click", async () => {
        localStorage.setItem("ziggy-test-app-value", storedValue);
        await useStore("readwrite", store => store.put(storedValue, "ziggy-test-app-value"));
        status.textContent = "written";
    });
    element("storage-read").addEventListener("click", async () => {
        const fromDatabase = await useStore<string | undefined>("readonly", store => store.get("ziggy-test-app-value"));
        status.textContent = `localStorage: ${localStorage.getItem("ziggy-test-app-value") ?? "none"}; indexedDB: ${fromDatabase ?? "none"}`;
    });
}

//
// Runs a check and gives what it found, or "failed: " and the error when it throws.
//
async function describeCheck(check: () => Promise<string>): Promise<string> {
    try {
        return await check();
    }
    catch (error) {
        return `failed: ${(error as Error).message}`;
    }
}

//
// Loads one of the frontend's own files with XMLHttpRequest and gives its status and text.
//
function loadWithXhr(url: string): Promise<{ status: number; text: string }> {
    return new Promise((resolve, reject) => {
        const request = new XMLHttpRequest();
        request.open("GET", url);
        request.addEventListener("load", () => resolve({ status: request.status, text: request.responseText }));
        request.addEventListener("error", () => reject(new Error(`XMLHttpRequest of ${url} failed`)));
        request.send();
    });
}

//
// Shows the address the frontend is served from and what the web view gives that address: a secure context,
// localStorage, IndexedDB, and fetch and XMLHttpRequest of the frontend's own files.
//
function startAddressCheck(): void {
    element("address-check").addEventListener("click", async () => {
        element("address-status").textContent = "checking";
        element("address-href").textContent = `href: ${window.location.href}`;
        element("address-origin").textContent = `origin: ${window.location.origin}`;
        element("address-secure").textContent = `secure context: ${window.isSecureContext}`;
        element("address-local-storage").textContent = `localStorage: ${await describeCheck(async () => {
            localStorage.setItem("ziggy-test-app-address", storedValue);
            return localStorage.getItem("ziggy-test-app-address") === storedValue ? "kept" : "lost";
        })}`;
        element("address-indexeddb").textContent = `indexedDB: ${await describeCheck(async () => {
            await useStore("readwrite", store => store.put(storedValue, "ziggy-test-app-address"));
            const read = await useStore<string | undefined>("readonly", store => store.get("ziggy-test-app-address"));
            return read === storedValue ? "kept" : "lost";
        })}`;
        element("address-fetch").textContent = `fetch: ${await describeCheck(async () => {
            const response = await fetch("index.html");
            const text = await response.text();
            return `${response.status} ${text.includes("Ziggy test app") ? "has the UI" : "not the UI"}`;
        })}`;
        element("address-xhr").textContent = `xhr: ${await describeCheck(async () => {
            const { status, text } = await loadWithXhr("index.html");
            return `${status} ${text.includes("Ziggy test app") ? "has the UI" : "not the UI"}`;
        })}`;
        element("address-status").textContent = "checked";
    });
}

function listenForEvents(): void {
    window.ziggy.onTaskEvent<IOutputEvent | IJobProgressEvent | IMediaServerEvent>(event => {
        appendTo("event-log", `task-event ${event.taskId} ${JSON.stringify(event.data)}`);
        if (event.data.type === "output") {
            appendTo("output", event.data.text);
        }
        else if (event.data.type === "job-progress") {
            jobList = applyJobProgress(jobList, event.taskId, event.data);
            renderJobs();
        }
        else if (event.data.type === "media-server") {
            showMedia(event.data.port);
        }
    });
    window.ziggy.onTaskCompleted(event => {
        appendTo("event-log", `task-completed ${event.taskId} ${event.result.status}${event.result.errorMessage ? ` ${event.result.errorMessage}` : ""}`);
        jobList = applyTaskCompleted(jobList, event.taskId);
        renderJobs();
        if (event.taskId.startsWith("os-version") && event.result.status === "succeeded") {
            element("edge-result").textContent = `operating system: ${String(event.result.outputs)}`;
        }
        if ((event.taskId.startsWith("describe-self") || event.taskId.startsWith("run-in-turn")) && event.result.status === "succeeded") {
            appendTo("app-result", `${event.result.type}: ${JSON.stringify(event.result.outputs)}`);
        }
        if (event.taskId.startsWith("read-config") && event.result.status === "succeeded") {
            element("config-result").textContent = formatSettingValue("task config", event.result.outputs);
        }
    });
}

//
// Carries out the menu items that run in the frontend, which arrive as menu events. It also logs the event the Send Event From Zig
// item's function sends. A task item presses the same button the frontend shows. This is a listener of its own, apart from the one
// the section for the app's own code can remove, so the menu keeps working after that button is pressed.
//
function listenForMenuEvents(): void {
    window.ziggy.onEvent<IMenuEvent | IMenuZigEvent | IConfigFromMenuEvent>(event => {
        if (event.type === "menu-zig-event") {
            appendTo("event-log", "menu-zig-event");
            return;
        }
        if (event.type === "config-from-menu") {
            element("config-result").textContent = formatSettingValue("menu config", event.value);
            return;
        }
        if (event.type !== "menu") {
            return;
        }
        appendTo("event-log", `menu-action ${event.item}`);
        const buttonId = buttonForMenuAction(event.item);
        if (buttonId !== null) {
            element(buttonId).click();
        }
        else if (event.item === "about") {
            element("edge-result").textContent = aboutText;
        }
        else {
            throw new Error(`The UI does not know the menu item ${event.item}.`);
        }
    });
}

//
// The handler of the test app's action say-action, which its Example menu item, its shortcut and the "Run the say action" button all
// run: it writes a fixed line a smoke test looks for.
//
function sayFromAction(): void {
    element("action-result").textContent = sayActionText;
}

//
// The handler of the test app's action new-window: opens another window at the size its action gives it, and writes why when it does
// not open.
//
function openNewWindow(): Promise<void> {
    return window.ziggy.newWindow(["-geometry=640x480"]).catch((error: Error) => {
        element("action-result").textContent = `the new window did not open: ${error.message}`;
    });
}

//
// Registers the handler of say-action, has the "Run the say action" button run it by name, and has the "List the actions" button
// show every action listActions gives. It also registers the handlers of the actions whose shortcuts have no Ctrl, Alt or Cmd and of
// Show Help on ?: each writes its name to key-log, so a smoke test can see which key press ran which action.
//
function startActions(): void {
    window.ziggy.registerAction("say-action", sayFromAction);
    window.ziggy.registerAction("escape-action", () => {
        appendTo("key-log", "escape-action");
    });
    window.ziggy.registerAction("enter-action", () => {
        appendTo("key-log", "enter-action");
    });
    window.ziggy.registerAction("down-action", () => {
        appendTo("key-log", "down-action");
    });
    window.ziggy.registerAction("show-help", () => {
        appendTo("key-log", "show-help");
    });
    window.ziggy.registerAction("new-window", openNewWindow);
    element("run-say-action").addEventListener("click", () => {
        window.ziggy.runAction("say-action").catch((error: Error) => {
            element("action-result").textContent = `the action did not run: ${error.message}`;
        });
    });
    element("list-actions").addEventListener("click", async () => {
        element("action-result").textContent = formatActionList(await window.ziggy.listActions());
    });
}

//
// Handles the commands the remote control connection forwards. It does nothing unless the native app started the frontend
// in test mode, which it does only when the app was started with --remote-control, and it tells the backend when it is listening so that no
// command is sent before it can be heard.
//
function listenForTestCommands(): void {
    if (new URLSearchParams(window.location.search).get("testMode") !== "1") {
        return;
    }
    window.ziggy.onTestCommand<ITestCommand>(async event => {
        const finder = {
            find: (dataId: string) => document.querySelector<HTMLElement>(`[data-id="${dataId}"]`) as HTMLInputElement | null,
        };
        const result = event.command.command === "viewport"
            ? performViewportCommand(window.innerWidth, window.innerHeight)
            : event.command.command === "insert"
                ? performInsertCommand(finder, event.command, text => document.execCommand("insertText", false, text))
                : event.command.command === "drop-file"
                ? performDropFileCommand(finder, event.command, (fileName, fileSize) => {
                    const transfer = new DataTransfer();
                    transfer.items.add(new File([new Uint8Array(fileSize)], fileName));
                    return new DragEvent("drop", {
                        dataTransfer: transfer,
                        bubbles: true,
                        cancelable: true,
                    });
                })
                : performTestCommand(finder, event.command);
        await window.ziggy.sendTestResult(event.requestId, testResultToJson(result));
    });
    window.ziggy.testUiReady();
}

//
// Wires the buttons that read and write the app's config and state files, through window.ziggy and through the backend's own message and
// task.
//
function startTheme(): void {
    element("first-media-theme").textContent = `first media theme: ${document.documentElement.dataset.firstMediaTheme ?? "unknown"}`;
    const mediaTheme = window.matchMedia("(prefers-color-scheme: dark)");
    const select = element("theme-select") as HTMLSelectElement;
    const showMediaTheme = () => {
        element("media-theme").textContent = `media theme: ${mediaTheme.matches ? "dark" : "light"}`;
        showSetting().catch((error: Error) => {
            element("theme").textContent = `setting theme: ${error.message}`;
        });
    };
    const showSetting = async () => {
        const setting = await window.ziggy.getConfig<string>("theme");
        const current = setting === "light" || setting === "dark" ? setting : "system";
        select.value = current;
        const system = await window.ziggy.getSystemTheme();
        const effective = current === "system" ? system : current;
        document.documentElement.dataset.themeSetting = effective;
        document.documentElement.style.colorScheme = effective;
        element("theme").textContent = `setting theme: ${setting ?? "system"} ${effective}`;
        element("theme-background").textContent = `theme background: ${effective}`;
    };
    showMediaTheme();
    mediaTheme.addEventListener("change", showMediaTheme);
    window.ziggy.onConfigChanged(event => {
        if (event.path === "theme") {
            showSetting().catch((error: Error) => {
                element("theme").textContent = `setting theme: ${error.message}`;
            });
        }
    });
    const setTheme = (setting: string) => {
        window.ziggy.setConfig("theme", setting).catch((error: Error) => {
            element("theme").textContent = `theme not set: ${error.message}`;
        });
    };
    // The test driver's type command sets the value and sends an input event, so the dropdown answers that as it answers a
    // change a user makes.
    const applySelectedTheme = () => setTheme(select.value);
    select.addEventListener("change", applySelectedTheme);
    select.addEventListener("input", applySelectedTheme);
}

function startConfig(): void {
    const input = element("config-input") as HTMLInputElement;
    const result = element("config-result");
    element("config-set").addEventListener("click", async () => {
        try {
            await window.ziggy.setConfig("test.value", input.value);
            result.textContent = "config saved";
        }
        catch (error) {
            result.textContent = `config not saved: ${(error as Error).message}`;
        }
    });
    element("config-get").addEventListener("click", async () => {
        result.textContent = formatSettingValue("config", await window.ziggy.getConfig("test.value"));
    });
    element("state-set").addEventListener("click", async () => {
        await window.ziggy.setState("test.value", input.value);
        result.textContent = "state saved";
    });
    element("state-get").addEventListener("click", async () => {
        result.textContent = formatSettingValue("state", await window.ziggy.getState("test.value"));
    });
    element("config-problem").addEventListener("click", async () => {
        result.textContent = formatConfigProblem(await window.ziggy.getConfigProblem());
    });
    element("config-from-backend").addEventListener("click", async () => {
        const reply = await window.ziggy.invoke<string | null>("read-config", null);
        result.textContent = formatSettingValue("backend config", reply);
    });
    element("config-from-task").addEventListener("click", () => {
        queueTask("read-config", "config-source", null);
    });
}

//
// Opens each kind of external link the smoke scenario checks. The remote control's click runs inside a script the native app
// evaluates, which WebKit runs as a user gesture (webkit_web_view_evaluate_javascript passes ForceUserGesture::Yes), and WebKit
// carries a gesture through a timer for only 1 s (UserGestureToken::maximumIntervalForUserGestureForwarding). So only an open
// that comes from a 1.5 s timer has no user gesture behind it, which is the case the popup blocker drops.
//
function startExternalLinks(): void {
    element("new-window-later").addEventListener("click", () => {
        setTimeout(() => {
            element("link-new-window").click();
        }, 1500);
    });
    element("open-window-later").addEventListener("click", () => {
        setTimeout(() => {
            window.open("https://window-open.example.com/ziggy-external-link", "_blank");
        }, 1500);
    });
}

listenForEvents();
listenForMenuEvents();
listenForTestCommands();
startExternalLinks();
startConfig();
startTheme();
startTasks();
startEdgeChecks();
startAppOwnCode();
startPickers();
startMedia();
startStorage();
startAddressCheck();
startDrop();
startActions();
window.ziggy.frontendReady();
showReply().catch(error => {
    element("reply").textContent = `The Zig core did not answer: ${(error as Error).message}`;
});
