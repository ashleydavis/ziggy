// Sends variants of the app's paste key event to its page through the DevTools protocol and prints what each one did.
const port = process.argv[2];
async function readVersion(): Promise<any> {
    for (let attempt = 1; attempt <= 30; attempt++) {
        try {
            return await (await fetch(`http://127.0.0.1:${port}/json/version`)).json();
        }
        catch (error) {
            console.log(`VARIANT port ${port} attempt ${attempt}: ${error}`);
            await Bun.sleep(1000);
        }
    }
    throw new Error("the DevTools port never opened");
}
const version = await readVersion();
console.log(`VARIANT browser ${version.Browser}`);
const targets = await (await fetch(`http://127.0.0.1:${port}/json`)).json();
const page = targets.find((target: any) => target.type === "page" && target.url.includes("ziggy-app.invalid"));
const socket = new WebSocket(page.webSocketDebuggerUrl);
await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = reject; });
let lastId = 0;
const waiting = new Map<number, (message: any) => void>();
socket.onmessage = event => {
    const message = JSON.parse(String(event.data));
    waiting.get(message.id)?.(message);
};
function send(method: string, params: object): Promise<any> {
    const id = ++lastId;
    return new Promise(resolve => {
        waiting.set(id, resolve);
        socket.send(JSON.stringify({ id, method, params }));
    });
}
async function evaluate(expression: string): Promise<string> {
    const reply = await send("Runtime.evaluate", { expression, returnByValue: true });
    if (reply.error || reply.result.exceptionDetails) throw new Error(JSON.stringify(reply));
    return reply.result.result.value;
}
await evaluate(`(() => {
    window.seenEvents = [];
    const describe = element => element ? element.tagName + "#" + (element.dataset ? element.dataset.id : "") : "none";
    for (const name of ["keydown", "keypress", "keyup", "beforeinput", "paste", "input", "focus", "blur", "select"]) {
        for (const phase of [true, false]) {
            window.addEventListener(name, event => {
                const notes = document.querySelector('[data-id="notes"]');
                window.seenEvents.push(Math.round(performance.now() - window.sentAt) + "ms " + name + (phase ? "/capture" : "/bubble") + " target=" + describe(event.target) + " type=" + (event.inputType || "") + " key=" + (event.key || "") + " data=" + (event.clipboardData ? event.clipboardData.getData("text/plain") : event.data) + " prevented=" + event.defaultPrevented + " value=[" + notes.value + "] userActivation=" + navigator.userActivation.isActive);
            }, phase);
        }
    }
    return "ok";
})()`);

const paste = { commands: ["paste"] };
const variants: [string, object][] = [
    ["as-the-app-sends", { type: "keyDown", ...paste }],
    ["raw-key-down-no-key", { type: "rawKeyDown", ...paste }],
    ["with-key", { type: "keyDown", key: "v", ...paste }],
    ["with-code", { type: "keyDown", code: "KeyV", ...paste }],
    ["with-virtual-key", { type: "keyDown", windowsVirtualKeyCode: 86, ...paste }],
    ["with-native-virtual-key", { type: "keyDown", nativeVirtualKeyCode: 86, ...paste }],
    ["with-ctrl", { type: "keyDown", modifiers: 2, ...paste }],
    ["with-all-of-ctrl-v", { type: "keyDown", key: "v", code: "KeyV", windowsVirtualKeyCode: 86, modifiers: 2, ...paste }],
    ["ctrl-v-without-the-command", { type: "keyDown", key: "v", code: "KeyV", windowsVirtualKeyCode: 86, modifiers: 2 }],
    ["as-the-app-sends-again", { type: "keyDown", ...paste }],
];
async function runVariant(name: string, params: object): Promise<void> {
    const before = await evaluate(`(() => { const notes = document.querySelector('[data-id="notes"]'); notes.focus(); notes.value = ""; window.seenEvents.length = 0; window.sentAt = performance.now(); return "hasFocus=" + document.hasFocus() + " active=" + document.activeElement.tagName + " visible=" + document.visibilityState; })()`);
    const reply = await send("Input.dispatchKeyEvent", params);
    const values: string[] = [];
    for (let poll = 0; poll < 6; poll++) {
        await Bun.sleep(300);
        values.push(await evaluate(`document.querySelector('[data-id="notes"]').value`));
    }
    const events = await evaluate(`window.seenEvents.join("\\n")`);
    let result = "NOTHING";
    if (values.at(-1) === "from the clipboard") result = "PASTED";
    console.log(`VARIANT ${name}: ${result} ${before} values=${JSON.stringify(values)} reply=${JSON.stringify(reply.error ?? reply.result)}`);
    for (const line of events.split("\n")) console.log(`VARIANT     ${line}`);
}
// Chromium keeps a user gesture for 5 seconds, so 7 seconds without a key event lets any earlier one run out.
const app = { type: "keyDown", ...paste };
const raw = { type: "rawKeyDown", ...paste };
for (let cycle = 1; cycle <= 3; cycle++) {
    await Bun.sleep(7000);
    await runVariant(`cycle ${cycle} keyDown-with-no-gesture-before`, app);
    await Bun.sleep(7000);
    await runVariant(`cycle ${cycle} rawKeyDown-with-no-gesture-before`, raw);
    await runVariant(`cycle ${cycle} keyDown-2s-after-the-rawKeyDown`, app);
    await Bun.sleep(7000);
    await runVariant(`cycle ${cycle} keyDown-over-7s-after-the-rawKeyDown`, app);
}
socket.close();
