// Sends variants of the app's paste key event to its page through the DevTools protocol and prints what each one did.
const port = process.argv[2];
const version = await (await fetch(`http://127.0.0.1:${port}/json/version`)).json();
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
await evaluate(`window.seenEvents = []; for (const name of ["keydown", "keypress", "paste", "input"]) document.addEventListener(name, event => window.seenEvents.push(name), true); "ok"`);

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
for (const [name, params] of variants) {
    await evaluate(`(() => { const notes = document.querySelector('[data-id="notes"]'); notes.focus(); notes.value = ""; window.seenEvents.length = 0; return "ok"; })()`);
    const reply = await send("Input.dispatchKeyEvent", params);
    await Bun.sleep(1500);
    const value = await evaluate(`document.querySelector('[data-id="notes"]').value`);
    const events = await evaluate(`window.seenEvents.join(",")`);
    let result = "NOTHING";
    if (value === "from the clipboard") result = "PASTED";
    console.log(`VARIANT ${name}: ${result} value=[${value}] page-events=[${events}] reply=${JSON.stringify(reply.error ?? reply.result)}`);
}
socket.close();
