import { Controller } from "@hotwired/stimulus"

// The run page's live investigation view (design §17). Reads /ui/runs/:id/stream
// (Server-Sent Events, one frame per stream event, `id:` = its seq) and renders:
// - the model's text as it streams, per turn and per attempt; an `attempt_abandoned`
//   event removes that attempt's partial text (a retried or superseded model call), and
//   `turn_completed` replaces the streamed text with the transcript's final text;
// - tool calls with their arguments, status and the start of their result (collapsed);
// - status changes (approvals, human waits), subagents started (linked), findings updates
//   (the findings frame reloads from the server).
// EventSource reconnects by itself and sends Last-Event-ID, so the server resumes right
// after the last frame received; if the browser gives up (a non-SSE answer), the
// controller reconnects with ?after=<last seq>. All text goes in through textContent.
export default class extends Controller {
  static targets = ["timeline", "state", "findings"]
  static values = { url: String, runsPath: String, findingsUrl: String }

  connect() {
    this.abandoned = new Set()
    this.texts = new Map()
    this.calls = new Map()
    this.turns = new Map()
    this.lastSeq = 0
    this.ended = false
    this.open(this.urlValue)
  }

  disconnect() {
    this.ended = true
    if (this.source) this.source.close()
    if (this.retryTimer) clearTimeout(this.retryTimer)
  }

  open(url) {
    const source = new EventSource(url)
    this.source = source
    source.onopen = () => this.setState("live")
    source.onmessage = (message) => {
      if (message.lastEventId) this.lastSeq = Number(message.lastEventId)
      this.handle(JSON.parse(message.data))
    }
    source.addEventListener("end", () => this.finish())
    source.onerror = () => {
      if (this.ended) return
      if (source.readyState === EventSource.CLOSED) {
        this.setState("reconnecting…")
        this.retryTimer = setTimeout(() => this.open(`${this.urlValue}?after=${this.lastSeq}`), 3000)
      } else {
        this.setState("reconnecting…")
      }
    }
  }

  handle(event) {
    const payload = event.payload || {}
    if (event.kind !== "attempt_abandoned" && this.isAbandoned(event.attempt)) return

    switch (event.kind) {
      case "turn_started": return this.turnStarted(event, payload)
      case "text_delta": return this.appendText(event.attempt, payload.text || "")
      case "turn_completed": return this.turnCompleted(event, payload)
      case "attempt_abandoned": return this.abandon(payload)
      case "tool_call_started":
      case "tool_result": return this.toolCall(event.kind, payload)
      case "findings_updated": return this.findingsUpdated(payload)
      case "subagent_started": return this.subagent(payload)
      case "run_status": return this.status(payload)
    }
  }

  // ---- model output

  turnStarted(event, payload) {
    const turn = this.turn(payload.turn)
    const meta = turn.querySelector(".turn-model")
    meta.textContent = `${payload.provider}/${payload.model}`
    this.textFor(event.attempt, payload.turn)
  }

  appendText(attempt, text) {
    const element = this.textFor(attempt)
    element.textContent += text
    this.scroll()
  }

  turnCompleted(event, payload) {
    const element = this.textFor(event.attempt, payload.turn)
    element.classList.remove("streaming")
    element.textContent = payload.text || ""
    if (payload.truncated) element.textContent += "\n… (the transcript has the full text)"
    if (!element.textContent) element.remove()
  }

  abandon(payload) {
    const attempt = payload.attempt
    if (!attempt) return
    this.abandoned.add(attempt)
    let removed = false
    for (const [id, element] of this.texts) {
      if (this.matches(id, attempt)) {
        element.remove()
        this.texts.delete(id)
        removed = true
      }
    }
    if (removed) this.note(`Model call ${payload.reason || "abandoned"}; its partial output was discarded.`, "abandoned")
  }

  // ---- tool calls

  toolCall(kind, payload) {
    let entry = this.calls.get(payload.tool_call_id)
    if (!entry) {
      entry = this.el("details", "tool-call")
      const summary = this.el("summary")
      entry.nameEl = this.el("strong", "mono", payload.name)
      entry.statusEl = this.el("span", "tool-status")
      summary.append(entry.nameEl, " ", this.el("span", "mono muted", payload.tool_call_id || ""), " · ", entry.statusEl)
      entry.append(summary, this.el("pre", "", JSON.stringify(payload.arguments || {}, null, 2)))
      this.calls.set(payload.tool_call_id, entry)
      this.turn(payload.turn).append(entry)
    }
    entry.statusEl.textContent = payload.result_status ? `${payload.status} (${payload.result_status})` : payload.status
    entry.dataset.status = payload.status
    if (payload.decision && payload.decision.action !== "allow") {
      entry.append(this.el("p", "decision", `Policy: ${payload.decision.action} by ${payload.decision.source}: ${payload.decision.reason}`))
    }
    if (kind === "tool_result") {
      const preview = payload.preview || ""
      entry.append(this.el("pre", "tool-result", payload.truncated ? `${preview}\n… (truncated; see the transcript)` : preview))
    }
    this.scroll()
  }

  // ---- run-level events

  findingsUpdated(payload) {
    const findings = payload.findings || {}
    this.note(`Findings v${payload.version}: ${(findings.status || "").replaceAll("_", " ")}`, "findings")
    if (!this.hasFindingsTarget) return
    const frame = this.findingsTarget
    // The frame is rendered inline; it gets its src (which loads it) on the first update.
    if (frame.getAttribute("src") && typeof frame.reload === "function") frame.reload()
    else frame.setAttribute("src", this.findingsUrlValue)
  }

  subagent(payload) {
    const line = this.el("p", "note subagent")
    const link = this.el("a", "mono", payload.run_id)
    link.href = `${this.runsPathValue}/${encodeURIComponent(payload.run_id)}`
    line.append("Subagent ", this.el("strong", "", payload.agent || ""), " started: ", link)
    this.timelineTarget.append(line)
  }

  status(payload) {
    const status = payload.status || ""
    this.note(`Run ${status.replaceAll("_", " ")}`, `status status-${status}`)
  }

  finish() {
    this.ended = true
    this.source.close()
    this.setState("finished")
    setTimeout(() => window.location.reload(), 1500)
  }

  // ---- helpers

  isAbandoned(attempt) {
    if (!attempt) return false
    for (const gone of this.abandoned) if (this.matches(attempt, gone)) return true
    return false
  }

  // An attempt id `<base>:<n>.<try>` belongs to an abandoned `<base>:<n>` or is that try.
  matches(id, abandoned) {
    return id === abandoned || id.startsWith(`${abandoned}.`)
  }

  turn(number) {
    const key = String(number ?? "?")
    let turn = this.turns.get(key)
    if (!turn) {
      turn = this.el("div", "live-turn")
      const header = this.el("div", "turn-header")
      header.append(this.el("span", "", `Turn ${key}`), " ", this.el("span", "turn-model muted"))
      turn.append(header)
      this.turns.set(key, turn)
      this.timelineTarget.append(turn)
    }
    return turn
  }

  textFor(attempt, turnNumber) {
    let element = this.texts.get(attempt)
    if (!element) {
      element = this.el("div", "live-text streaming")
      element.dataset.attempt = attempt || ""
      this.texts.set(attempt, element)
      const turn = turnNumber === undefined ? this.lastTurn() : this.turn(turnNumber)
      turn.append(element)
    }
    return element
  }

  lastTurn() {
    const turns = [...this.turns.values()]
    return turns.length ? turns[turns.length - 1] : this.turn("?")
  }

  note(text, kind) {
    this.timelineTarget.append(this.el("p", `note ${kind}`, text))
    this.scroll()
  }

  setState(text) {
    if (this.hasStateTarget) this.stateTarget.textContent = text
  }

  scroll() {
    const timeline = this.timelineTarget
    if (timeline.scrollHeight - timeline.scrollTop - timeline.clientHeight < 120) timeline.scrollTop = timeline.scrollHeight
  }

  el(tag, className = "", text = undefined) {
    const element = document.createElement(tag)
    if (className) element.className = className
    if (text !== undefined) element.textContent = text
    return element
  }
}
