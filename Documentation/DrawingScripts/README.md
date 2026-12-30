# Paint Anytime drawing API

Real brush operations through `CanvasController`, with a compact geometry format
and an interactive iPhone ↔ Apple Watch transport. No synthetic touch injection,
image insertion, or executable code. The existing document format is unchanged.

## Try the live connection without a model

1. On Apple Watch open **More → Drawing Scripts** and enable **Live Connection**.
2. On the paired iPhone open **More → Live Drawing**.
3. Tap **Draw Example Curve**. The curve is transmitted directly and drawn on the
   watch; there is no JSON file import in this flow.
4. After it finishes, tap **Refresh Canvas** to see a snapshot returned by the watch.
5. Undo and Stop are available on both screens. Save on the watch to keep an
   editable drawing in the normal gallery. Save before leaving the watch screen.

Keep the watch screen active. Leaving/backgrounding disconnects the live API and
cancels the current stroke; completed strokes remain while the screen exists.
New Canvas starts a separate canvas and changes its session ID. Imported scripts
remain available with Live Connection switched off. Your normal canvas and saved
brush preferences are separate from this workspace.

The app does not yet contain an AI provider, API keys, an internet endpoint or an
MCP server. `PhoneDrawingLiveClient.call` is the integration point for a model
adapter running in the iPhone app. This implementation completes the drawing and
feedback transport, not a hosted autonomous artist.

## Model/tool adapter loop

1. Send `status` and keep `sessionID` and `revision`.
2. Submit a small batch (up to 100 commands) with those values and a fresh request UUID.
3. `accepted` means validated and started, not completed. Poll `status` while it is
   `running` (e.g. once per second; do not poll every frame). `activeRequestID`
   identifies the last accepted mutation, and `completed` counts finished commands
   in the latest batch. Cancellation can leave a partial batch of completed strokes.
4. After completion, call `get_canvas` with the latest session ID/revision. Its
   `image` is JPEG data (base64 when represented as JSON), no larger than 192 px on
   the longest side. Supply this to the model as an image, not text tokens.
5. Let the model plan the next batch or request `undo`. Repeat from the current
   revision. Every batch supplies its own initial `set_brush`.

Swift adapter example:

```swift
let client = PhoneDrawingLiveClient()
let state = try await client.call(.init(action: "status"))
let request = DrawingLiveProtocol.Request(
    action: "submit", sessionID: state.sessionID,
    revision: state.revision, batch: batch)
let accepted = try await client.call(request)
// Inspect accepted.status/error, poll status, then request get_canvas.
// Retain request.id if the transport fails: delivery may already have occurred.
```

The wire envelope is a versioned WatchConnectivity dictionary key `drawingLiveV1`
containing encoded request/response data. Requests are limited to 48 KiB. Supported
actions: `status`, `submit`, `get_canvas`, `undo`, `stop`. All except status require
the current session ID; submit/get_canvas/undo also require the current revision.

The watch rejects edits while drawing or saving, and allows one snapshot render
at a time. Snapshots capture an immutable document and report its revision. If a
local edit happens during rendering, that image is still explicitly tied to the
captured revision. Unchanged snapshots reuse the cached JPEG. No image is sent
with ordinary command acknowledgments or status responses.

## Delivery, retries and cancellation

- Failed/uncertain delivery must not be retried with a new mutation ID. Retry the
  exact same request ID and content while the same connection/session is active.
- The watch remembers accepted mutations: repeating one returns its original
  acknowledgment without drawing it again. Equivalent JSON key ordering is allowed;
  changed content under the same ID is rejected. Poll status for current progress.
- Opening a new canvas or re-enabling the connection changes the session token.
  Old commands are rejected; never automatically replay them onto the new canvas.
- The client has one request in flight per instance. It uses WCSession's reply/error
  completion, without automatic retries. Cancelling the awaiting Swift task cannot
  retract a delivered command; cancellation is observed after the transport callback.
  Send `stop` or use the watch's Stop button to cancel playback. `stopping` is an
  acknowledgment; poll for `cancelled`/`completed`.
- Undo is one existing canvas history step. History remains bounded by the app's
  existing count/memory limits; it is not an unbounded agent rollback log.
- Submit/undo are limited to 128 accepted mutations per connection. Stop has a
  separate upper ceiling of 256 total receipts. Local Stop is always available.

## Compact stroke format (version 2)

```json
{
  "version": 2,
  "title": "Curve",
  "width": 256,
  "height": 256,
  "commands": [
    {"op":"set_brush","brush":"monoline","color":[0.15,0.4,0.85],"width":5},
    {"op":"draw_path","start":[0.15,0.75,1],"curves":[[0.15,0.1,0.85,0.1,0.85,0.75,1]],"duration":2}
  ]
}
```

`start` is `[x,y,pressure]`. Each cubic segment is
`[control1X,control1Y,control2X,control2Y,endX,endY,endPressure]`.
The previous endpoint starts the next segment. Coordinates and pressure are
normalized 0–1; origin is top-left. Pressure is interpolated through subdivision.
Use a few cubic segments instead of making the model emit sampled points.

The watch adaptively flattens curves at 0.35 document-unit chord tolerance (depth
cap 12), with at most 8,192 expanded vertices per stroke / 40,000 per batch.
Subdivision is prepared and budgeted before mutating the canvas. A live canvas
allows at most 100,000 expanded vertices, 1,000 commands and 600 requested drawing
seconds across batches; save and use New Canvas to reset these budgets.

Playback follows cumulative path length rather than assigning equal time to
unequal segments. Geometry updates are grouped into approximately 30 scheduled
wakeups/sec, using absolute clock deadlines. Every prepared vertex is preserved;
intermediate frame positions are interpolated locally. Dense geometry can still
require substantial rendering work, and heavy scenes can exceed the requested
duration. No device performance gain has been measured.

## Other commands and compatibility

- `set_brush`: brush name, RGB `color` (three 0–1 numbers), `width` 1–64 document
  units, optional `opacity` 0–1 (default 1). Sets a complete standard style.
  Names: monoline, pen, fountainPen, marker, pencil, crayon, reed, watercolor, eraser.
  Eraser is pixel mode. Unavailable brushes are rejected before drawing.
- `draw_stroke`: legacy polyline `points` of `[x,y]` or `[x,y,pressure]`. Supported
  in versions 1 and 2. Pressure defaults to 1.
- `add_layer`: inserts and selects a layer above the current layer.
- `select_layer`: zero-based `layer` index in the current bottom-to-top layer list.
  Inserting a layer shifts higher indices.
- `draw_path`: v2 cubic path, up to 64 segments. No raster/image commands.

Canvas dimensions: 16–1024 integers. Live batches must match the current canvas
size; a fresh canvas can take the dimensions of its first batch. Duration per
stroke: 0.1–30 seconds, default 1. File title: 1–120 characters.
File limits: 2 MiB, 1–1,000 commands, 2–2,048 points per legacy stroke, 20,000 supplied
points/control vertices per batch, 32 layers, 600 seconds total requested duration.
Unknown operations and nonfinite/out-of-range numbers are rejected. Extra JSON
fields are ignored for compatibility. Live messages have the stricter bounds above.

## File workflow and examples

`curve.json` demonstrates v2; `house.json` remains a compatible v1 example.
Import either on iPhone via More → Import File. Transfer is queued, not immediate.
After delivery, turn Live Connection off on the watch and tap Play. The latest
received script persists across launches; unsaved drawing results do not.

Prompt for a model:

> Use Paint Anytime drawing API v2 to draw [SUBJECT]. Plan from broad shapes to
> details. Use a 256×256 canvas, a restrained palette, set_brush and short draw_path
> commands with cubic Bezier controls. Start each batch with set_brush. Send small
> batches and inspect get_canvas only after completion, then refine the drawing.
> Coordinates/pressure are 0–1; brush width is in document units. Use real strokes,
> no images or executable code. Stay within the documented command budgets.

No builds, tests, validation commands or performance profiling have been run.
