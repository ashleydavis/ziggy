# Messages

Terms are defined in the [glossary](../glossary.md).

A message is how the frontend asks the backend for something. The frontend sends a message with a name and any JSON data, the backend runs the Zig function registered for that name (the message's handler) and sends back a message response. The backend can also send the frontend an event when something happens. All of it passes inside the app, through the native app: there is no HTTP and no network.

This guide is about app messages and app events, the app's own. Every app message has a message name, a string that names what the message is for, such as `hello-world`. The app registers one handler for each name. Ziggy parses the message's data into the type the handler takes and turns what the handler returns into the message response.

The `/ziggy:add-message` Claude Code command adds a message to an app by following this guide.

## Registering message handlers

The app registers a handler for each of its messages in the `.messages` field of its [app declaration](app-declaration.md), `ziggy.core.App` in `backend/src/app.zig` in the template. Each field is a message name and its handler, in any of the forms under "What a handler returns" below. This is the template's:

```zig
pub const app = ziggy.core.App(.{
    // Each message name the frontend sends, with the function that handles it.
    .messages = .{
        .@"hello-world" = hello_world.helloWorldHandler,
    },
    // ...
});
```

## A message handler

A message handler takes the [standard arguments](app-declaration.md#handler-arguments) (the handler services, the timers, the Io, an allocator), then the message, and returns a `ziggy.core.HandlerOutcome`. This is the template's, in `backend/src/lib/hello-world.zig`:

```zig
//
// The data of the frontend's hello-world message.
//
pub const HelloWorldRequest = struct {
    // Who to greet.
    name: []const u8,
};

//
// The message response to the hello-world message.
//
pub const HelloWorldResponse = struct {
    // The greeting, naming the platform the app runs on.
    greeting: []const u8,
};

//
// Handles the frontend's hello-world message: returns a greeting for the name in the message's data, naming the platform the app runs on.
//
pub fn helloWorldHandler(services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, message: ziggy.core.Message, reply: ?ziggy.core.ReplyTarget) !ziggy.core.HandlerOutcome {
    _ = timers;
    _ = io;
    _ = reply;
    const parsed = try ziggy.core.parsePayload(HelloWorldRequest, allocator, message.data);
    defer parsed.deinit();
    const payload = switch (parsed) {
        .parsed => |value| value.value,
        .invalid => |text| return .{
            .invalid_data = try allocator.dupe(u8, text),
        },
    };
    const greeting = try std.fmt.allocPrint(allocator, "Hello {s}, from Zig on {s}", .{
        payload.name,
        @tagName(builtin.os.tag),
    });
    return .{
        .result = .{
            .response = try std.json.Stringify.valueAlloc(allocator, HelloWorldResponse{
                .greeting = greeting,
            }, .{ .emit_null_optional_fields = false }),
        },
    };
}
```

- The handler parses the message's data itself, with `ziggy.core.parsePayload`. The payload can be a struct or any other type `std.json` can parse into, such as `[]const u8` for a bare string.
- Fields of the data that the payload type does not have are ignored. Data that is null is parsed as an empty object when the payload is a struct, so a payload with no fields, or with every field optional or given a default, needs no data.
- Data that does not fit comes back as `.invalid`, and the handler returns its text in `.invalid_data`; Ziggy sends that text as the error response.
- The response text is allocated with `allocator`. Ziggy frees it after sending the response.
- Define the payload and result types beside the handler, so the handler is where its data is described.
- The handler runs on the backend's main thread on every platform, a thread Ziggy starts apart from the native app's UI thread, which handles every message from the frontend in the order the messages arrived (in dev mode too). It must be quick, because every message after it waits while it runs. Anything slow, such as reading many files, hashing or waiting on the network, is a task instead. A task never touches the state the main thread keeps: see [Threads and state](tasks.md#threads-and-state).

## What a handler returns

A message handler always has this shape:

```zig
fn (services: ziggy.core.HandlerServices, timers: ziggy.timers.Timers, io: std.Io, allocator: std.mem.Allocator, message: ziggy.core.Message, reply: ?ziggy.core.ReplyTarget) anyerror!ziggy.core.HandlerOutcome
```

What it returns decides the message response:

- `.{ .result = .{ .response = text } }`: the message response, sent at once. `text` is the JSON of the response, allocated with `allocator`, and Ziggy frees it after sending.
- `.{ .result = .none }`: there is nothing to send back. A message with an id still gets a successful message response holding null.
- `.{ .result = .{ .task = .{ .task_type = "...", .data = json_text } } }`: a task of that type is queued with `data` as its input. The task's result is the message response. See "A message whose response is a task's result" below.
- `.{ .result = .later }`: the response is sent afterwards through the reply (see "Sending the response later" below).
- `.{ .invalid_data = text }`: the message's data did not fit the handler's payload type, and `text` describes how. It is sent as the error response.

## Sending the response later

A handler sends its response later through the `reply` target it is given. It builds the reply handle, keeps it and returns `.{ .result = .later }`. Here `startLookUp` stands for the app's own code, which keeps the reply and sends the response with it when the look-up ends:

```zig
pub fn lookUpHandler(services: ziggy.core.HandlerServices, timers: ziggy.timers.Timers, io: std.Io, allocator: std.mem.Allocator, message: ziggy.core.Message, reply: ?ziggy.core.ReplyTarget) !ziggy.core.HandlerOutcome {
    _ = services;
    _ = io;
    _ = allocator;
    _ = allocator;
    const handle: ziggy.core.Reply(LookUpResponse) = .{
        .target = reply.?,
    };
    try startLookUp(timers, handle);
    return .{
        .result = .later,
    };
}
```

- The reply is a small value that can be copied and stored anywhere. It sends the response once, from any thread, with `handle.send(io, allocator, value)` or with `handle.fail(io, allocator, text)`, which gives an error response whose text is `text`. The allocator is the calling thread's own and is used only during the call.
- A second response is reported as a `core-error` system event naming `MessageAlreadyAnswered`, and is not sent.
- A message whose reply never sends a response is reported, when the backend shuts down, as a `core-error` system event naming `MessageNotAnswered` and the message's name. The reply must not be used after that.
- A handler that may send later may still return a response at once, and then must not use the reply.

## Taking the message unparsed

A handler gets the message as Ziggy received it, and can use it without parsing the data, as Ziggy's test app does for its `ping` message in `apps/ziggy-test-app/backend/src/lib/handlers.zig`:

- `message.name` is the message name the frontend sent.
- `message.data` is the data the frontend sent, as a `std.json.Value`, null when it sent none.
- `message.id` is the message's id, which the message response carries back to the frontend. It is null for a message sent with `send`.

A handler that does not parse the data returns its response directly:

- `.{ .result = .{ .response = json_text } }`: the JSON text of the message response, allocated with `allocator`. It is sent when the message has an id.
- `.{ .result = .none }`: as nothing above.
- `.{ .result = .{ .task = .{ .task_type = "...", .data = json_text } } }`: a task whose result is the message response. A message sent with `send` has no response, so it is refused with `MessageHasNoId` and nothing is queued.

## Sending a message from the frontend

The frontend sends a message with `window.ziggy.invoke(name, data)`, which resolves with the data of the message response. Both arguments are required: pass `null` as the data when there is none.

```ts
const response = await window.ziggy.invoke<IHelloWorldResponse>("hello-world", {
    name: "world",
});
```

`window.ziggy.send(name, data)` sends a message that gets no message response, and takes the same arguments. The types of `window.ziggy` come from the `ziggy` package.

## When a handler fails

A handler that fails returns a Zig error. `invoke` then rejects with an `Error` whose message is the error's name, such as `ExampleFailure`, because a Zig error carries no text of its own. A message sent with `send` that fails has no message response to carry the error, so it is reported as a `core-error` event (see "Ziggy's own calls" below).

Ziggy refuses these before any handler runs. They fail the same way as a handler error: `invoke` rejects, and a message sent with `send` gives a `core-error` event.

- `MissingMessageName`: the message's name is missing, empty or not a string.
- `UnknownMessageName`: no message is registered under the name.
- `InvalidMessageData`: the data does not fit the handler's request type. The error describes how: `InvalidMessageData: the data is not an object`, `InvalidMessageData: the field "name" is missing`, `InvalidMessageData: the field "name" does not fit (<error>)`, or for a request that is not a struct, `InvalidMessageData: <error>`, where `<error>` is the name of the error `std.json` gave.

A handler says what went wrong and what to do by setting the text of its error response with `fail_with(text)` on its services, on the line that returns the error. A message handler calls it on its handler services and a task's handler on its task services. The text is used in place of the error's name when the handler then returns an error, and is ignored when it returns a result. It must stay valid until the handler returns: a literal, or text allocated with the allocator the handler was given. This is the test app's:

```zig
pub fn refuseHandler(services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, payload: NoRequest) !void {
    _ = timers;
    _ = io;
    _ = allocator;
    _ = payload;
    services.fail_with("The test app refused, as the request told it to.");
    return error.Refused;
}
```

A handler that sets no text and returns an error thrown with `ziggy.utils.errors.throwError` gets the message it was thrown with. Any other error is sent by its name.


## A message whose response is a task's result

A message whose message response takes time has a task's result as its response, so it does not hold up the other messages: the handler returns `.{ .task = ... }`. The [Tasks](tasks.md#a-message-whose-response-is-a-tasks-result) guide explains how.

## Sending an event to the frontend

The backend sends an app event with the handler services' `sendEvent(io, allocator, data_json)`, where `data_json` is the JSON text of the event's data. Like a message, an event's data is the app's to lay out, and the template gives it a `type` field. Events have no message name. Here a handler tells the frontend it queued a task:

```zig
try services.sendEvent(io, allocator, try ziggy.json.stringify(allocator, .{
    .type = "queued-from-app",
    .queued = task_id,
}));
```

The frontend listens for every app event with `window.ziggy.onEvent`, and stops with `window.ziggy.removeEventListener(callback)`. The listener decides what an event means from its data:

```ts
//
// The event the handler above sends when it queues a task.
//
interface IQueuedFromAppEvent {
    // The event's type.
    type: "queued-from-app";
    // The id of the task queued.
    queued: string;
}

window.ziggy.onEvent<IQueuedFromAppEvent>(event => {
    if (event.type === "queued-from-app") {
        ...
    }
});
```

Ziggy sends one app event of its own: when the user chooses a menu item that runs in the frontend (a `.ui` item), the `onEvent` listeners receive `{"type": "menu", "item": "<name>"}`, typed as `IMenuEvent` in `ziggy`, where `item` is the item's `.name`. An app must not send an event of its own with `type` set to `"menu"`. See [Menus](menus.md).

## Ziggy's own calls

Ziggy's own messages and events, the system messages and system events, are separate from the app's. The frontend reaches what they do only through Ziggy's own calls on `window.ziggy`, typed and described in `packages/ziggy/frontend/src/ziggy-bridge.ts`. [Tasks](tasks.md), [Actions](actions.md) and [Testing your app](testing.md) describe them. Each `on...` call has a `remove...Listener` call beside it that takes the same callback.

The app's config and state files are read and written with `window.ziggy.getConfig`, `setConfig`, `getState`, `setState` and `getConfigProblem`. See [the config file](config-file.md) and [the state file](state-file.md).

## See also

- [Tasks](tasks.md): slow work, and a message whose response is a task's result.
- [The message bridge](../development/architecture.md#the-message-bridge): how a message and its message response travel between the frontend and the backend, and what they look like on the way.
- [Claude Code commands](claude-code-commands.md): `/ziggy:add-message`.
