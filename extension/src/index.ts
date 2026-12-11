import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import {
  matchesKey,
  stripTerminalSequences,
  truncateToWidth,
  visibleWidth,
  wrapTextWithAnsi,
} from "@earendil-works/pi-tui";

interface AgentTokenFile {
  port: number;
  token: string;
}

/** Pi content block carrying an image attached to a user prompt. */
interface ImageBlock {
  type: "image";
  data: string;
  mimeType: string;
}

/** Thinking levels Pi accepts over the daemon socket (pi-agent-core ThinkingLevel). */
type ThinkingLevel = "off" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max";
const THINKING_LEVELS: readonly ThinkingLevel[] = ["off", "minimal", "low", "medium", "high", "xhigh", "max"];

function getTokenPath(): string {
  const agentDir = process.env.PI_CODING_AGENT_DIR?.trim()
    ? process.env.PI_CODING_AGENT_DIR.trim()
    : path.join(os.homedir(), ".pi", "agent");
  return path.join(agentDir, "pi-mesh", "agent-token");
}

function readAgentToken(): AgentTokenFile | null {
  try {
    const raw = fs.readFileSync(getTokenPath(), "utf8");
    const parsed = JSON.parse(raw) as Partial<AgentTokenFile>;
    if (typeof parsed.port === "number" && typeof parsed.token === "string" && parsed.token.length > 0) {
      return { port: parsed.port, token: parsed.token };
    }
  } catch {
    // Daemon not initialized yet.
  }
  return null;
}

interface PairCodeResponse {
  code?: string;
  hostname?: string;
  tailscaleUrl?: string | null;
  machineId?: string;
  port?: number;
  url?: string;
  /** Unicode QR rendering of the pairing payload (dense 1x2 blocks). */
  qr?: string;
  /** `pimesh://pair?...` deep link. */
  link?: string;
  error?: string;
}

async function requestPairCode(cfg: AgentTokenFile): Promise<PairCodeResponse> {
  const res = await fetch(`http://127.0.0.1:${cfg.port}/api/local/pair-code`, {
    method: "POST",
    headers: { Authorization: `Bearer ${cfg.token}` },
  });
  const body = (await res.json().catch(() => ({}))) as PairCodeResponse;
  if (!res.ok) {
    throw new Error(body.error ?? `daemon returned HTTP ${res.status}`);
  }
  if (!body.code) {
    throw new Error("daemon response did not include a pairing code");
  }
  return body;
}

interface PairDetails {
  hostname: string;
  url: string;
  code: string;
  link: string;
  qrLines: string[];
}

function pairLink(url: string, code: string, hostname: string): string {
  // Deep-link query values must be encoded, otherwise a "?" or "&" inside one breaks the rest.
  const query = `url=${encodeURIComponent(url)}&code=${encodeURIComponent(code)}`;
  return `pimesh://pair?${query}&host=${encodeURIComponent(hostname)}`;
}

function pairDetails(info: PairCodeResponse, cfg: AgentTokenFile): PairDetails {
  const hostname = info.hostname?.trim() || os.hostname() || "pi-host";
  const url =
    info.tailscaleUrl?.trim() || info.url?.trim() || `http://127.0.0.1:${cfg.port}`;
  const code = info.code ?? "";
  // Keep the quiet-zone rows: Dense1x2 packs two pixel rows per line, so blank
  // (space-only) lines are part of the scannable code.
  const qrLines = info.qr?.length ? info.qr.replace(/\n+$/, "").split("\n") : [];
  return {
    hostname,
    url,
    code,
    link: info.link?.trim() || pairLink(url, code, hostname),
    qrLines,
  };
}

/** Box border glyphs: [topLeft, topRight, bottomLeft, bottomRight, horizontal, vertical]. */
const FRAME = ["╭", "╮", "╰", "╯", "─", "│"] as const;

const graphemeSegmenter = new Intl.Segmenter(undefined, { granularity: "grapheme" });

/**
 * Word-wrap styled text (ANSI preserved) to `width` columns. A single word wider than the
 * line budget is split into grapheme-safe chunks so it can never overflow.
 */
function wrapLine(text: string, width: number): string[] {
  if (visibleWidth(text) <= width) return [text];
  return wrapTextWithAnsi(text, width).flatMap((wrapped) => {
    if (visibleWidth(wrapped) <= width) return [wrapped];
    const chunks: string[] = [];
    let chunk = "";
    for (const grapheme of graphemeSegmenter.segment(stripTerminalSequences(wrapped))) {
      if (visibleWidth(chunk + grapheme.segment) > width && chunk) {
        chunks.push(chunk);
        chunk = "";
      }
      chunk += grapheme.segment;
    }
    if (chunk) chunks.push(chunk);
    return chunks;
  });
}

/**
 * Character-wrap a plain (unstyled) token such as a URL so it fits in `width` columns.
 * A grapheme wider than the budget gets a line of its own rather than overshooting.
 */
function wrapToken(token: string, width: number): string[] {
  if (width <= 0) return token ? [token] : [];
  const parts: string[] = [];
  let current = "";
  for (const grapheme of graphemeSegmenter.segment(token)) {
    if (current && visibleWidth(current) + visibleWidth(grapheme.segment) > width) {
      parts.push(current);
      current = "";
    }
    current += grapheme.segment;
  }
  if (current) parts.push(current);
  return parts;
}

interface FrameStyle {
  border: (text: string) => string;
  title: (text: string) => string;
  muted: (text: string) => string;
  dim: (text: string) => string;
  bold: (text: string) => string;
}

/**
 * Lay out the pairing overlay as a bordered box spanning `width` columns: header, centered QR
 * code, then URL / Code / Link / footer wrapped to the inner width. Long values are
 * character-wrapped onto indented continuation lines so no line runs past the border.
 */
function renderPairBox(width: number, hostname: string, details: PairDetails, style: FrameStyle): string[] {
  const { url, code, link } = details;
  const qrLines = details.qrLines;
  const qrNatural = qrLines.reduce((max, line) => Math.max(max, visibleWidth(line)), 0);
  // The box needs room for the QR plus a border and one column of padding on each side.
  const qrFits = qrNatural + 4 <= width;
  const boxWidth = Math.min(width, Math.max(76, qrNatural + 6));
  const innerWidth = Math.max(1, boxWidth - 4);
  const fields: { label: string; value: string; decorate?: (text: string) => string }[] = [
    { label: "URL", value: url },
    { label: "Code", value: code, decorate: style.bold },
    { label: "Link", value: link },
  ];
  const labelWidth = Math.min(fields.reduce((max, field) => Math.max(max, field.label.length + 2), 0), innerWidth);
  const continuation = " ".repeat(labelWidth);
  const frame = (left: string, fill: string, right: string) =>
    style.border(left + fill.repeat(Math.max(0, boxWidth - 2)) + right);
  // Header/footer rows and the left border are the only rows whose right border is colored,
  // so their trailing padding always lands inside the frame.
  const row = (text: string) => style.border(`${FRAME[5]} `) + text + style.border(` ${FRAME[5]}`);
  // Content rows are padded to the full inner width before the right border is drawn. Measure the
  // plain text: the styling escapes would otherwise count against the padding budget.
  // A row that already fills the inner width gets no padding; never add one defensively.
  const bodyRow = (text: string) =>
    style.border(`${FRAME[5]} `) +
    text +
    " ".repeat(Math.max(0, innerWidth - visibleWidth(stripTerminalSequences(text)))) +
    style.border(` ${FRAME[5]}`);
  const blank = () => row(" ".repeat(innerWidth));

  const lines: string[] = [];
  const title = `pi--mesh Pairing (${hostname})`;
  lines.push(frame(FRAME[0], FRAME[4], FRAME[1]));
  lines.push(blank());
  for (const titleLine of wrapLine(style.title(title), innerWidth)) {
    lines.push(bodyRow(titleLine));
  }
  lines.push(blank());

  // Center the QR code inside the box. A cropped QR code cannot be scanned, so on terminals too
  // narrow for it we point at the URL/Link instead of drawing a broken one.
  if (!qrFits && qrLines.length > 0) {
    for (const notice of wrapLine(style.dim("QR code hidden: widen the terminal to"), innerWidth - 2)) {
      lines.push(bodyRow(` ${notice}`));
    }
    for (const notice of wrapLine(style.dim("scan it, or use the URL / Link below."), innerWidth - 2)) {
      lines.push(bodyRow(` ${notice}`));
    }
    lines.push(blank());
  } else if (qrLines.length > 0) {
    const qrWidth = qrLines.reduce((max, line) => Math.max(max, visibleWidth(line)), 0);
    const qrPad = " ".repeat(Math.max(0, Math.floor((innerWidth - qrWidth) / 2)));
    for (const line of qrLines) {
      const trailing = " ".repeat(Math.max(0, innerWidth - visibleWidth(qrPad) - visibleWidth(line)));
      lines.push(bodyRow(qrPad + line + trailing));
    }
    lines.push(blank());
  }

  // Labeled values wrap onto indented continuation lines so nothing trails off the side of the
  // box. All of them share one budget: the wrapped value plus a full-width label column, which is
  // also the indent of every continuation line.
  const valueWidth = Math.max(1, innerWidth - labelWidth);
  for (const { label, value, decorate = (text: string) => text } of fields) {
    const chunks = wrapToken(value, valueWidth);
    for (const [index, chunk] of chunks.entries()) {
      // Pad short labels ("URL:") so every value starts at the same column as its continuations.
      const prefix =
        index === 0
          ? style.muted(`${label}:`) + " ".repeat(Math.max(0, labelWidth - label.length - 1))
          : continuation;
      lines.push(bodyRow(prefix + decorate(chunk)));
    }
  }
  lines.push(blank());
  for (const expiryLine of wrapLine(style.dim("(expires in 10 min)"), innerWidth - 2)) {
    lines.push(bodyRow(` ${expiryLine}`));
  }
  lines.push(blank());
  for (const footerLine of wrapLine(
    style.dim("Scan with the pi--mesh mobile app or press Esc / Enter to close"),
    innerWidth,
  )) {
    lines.push(bodyRow(footerLine));
  }
  lines.push(blank());
  lines.push(frame(FRAME[2], FRAME[4], FRAME[3]));

  // The overlay composites these lines from the column it assigned, so the box itself must span
  // the full render width; this net only guards against a row that somehow grew past it.
  return lines.map((line) => (visibleWidth(line) > width ? truncateToWidth(line, width, "") : line));
}

function showPairModal(ctx: ExtensionContext, details: PairDetails): Promise<undefined> {
  const { hostname } = details;
  return ctx.ui.custom<undefined>(
    (_tui, theme, _keybindings, done) => {
      let cached: { width: number; lines: string[] } | undefined;
      const style: FrameStyle = {
        border: (text) => theme.fg("border", text),
        title: (text) => theme.fg("accent", theme.bold(text)),
        muted: (text) => theme.fg("muted", text),
        dim: (text) => theme.fg("dim", text),
        bold: (text) => theme.bold(text),
      };

      return {
        render(width: number): string[] {
          if (cached && cached.width === width) return cached.lines;
          const lines = renderPairBox(width, hostname, details, style);
          cached = { width, lines };
          return lines;
        },
        handleInput(data: string): void {
          if (
            matchesKey(data, "escape") ||
            matchesKey(data, "enter") ||
            matchesKey(data, "ctrl+c") ||
            data === "q" ||
            data === "Q"
          ) {
            done(undefined);
          }
        },
        invalidate(): void {
          cached = undefined;
        },
      };
    },
    {
      overlay: true,
      overlayOptions: () => ({
        // "100%" resolves to (terminal width - margins); the component then lays its box out
        // to the render width it is handed, so the frame stays level with the terminal.
        width: "100%",
        maxHeight: "95%",
        margin: 1,
        anchor: "center" as const,
      }),
      blocked: { kind: "question", message: "Pair a pi--mesh device" },
    },
  );
}

function extractMessages(ctx: ExtensionContext): unknown[] {
  try {
    const branch = ctx.sessionManager.getBranch();
    const out: unknown[] = [];
    for (const entry of branch) {
      if (entry.type === "message" && "message" in entry) {
        const msg = (entry as { message?: { role?: string } }).message;
        if (msg && msg.role && msg.role !== "system") {
          out.push(msg);
        }
      }
    }
    return out;
  } catch {
    return [];
  }
}

function extractPreview(messages: unknown[]): string | undefined {
  for (let i = messages.length - 1; i >= 0; i--) {
    const m = messages[i] as { role?: string; content?: unknown };
    if (m.role !== "user" && m.role !== "assistant") continue;
    if (typeof m.content === "string" && m.content.trim()) {
      return m.content.trim().slice(0, 140);
    }
    if (Array.isArray(m.content)) {
      for (const b of m.content as Array<{ type?: string; text?: string }>) {
        if (b?.type === "text" && typeof b.text === "string" && b.text.trim()) {
          return b.text.trim().slice(0, 140);
        }
      }
    }
  }
  return undefined;
}

/**
 * Strip `partial` (the whole assistant message so far) from a streaming event so each token
 * costs O(delta) on the wire instead of O(message). Clients rebuild text from `delta` and get
 * the final message from `message_end`. `toolcall_start` carries no id or name of its own, so
 * lift them from the partial's tool call block.
 */
export function streamDelta(event: object): Record<string, unknown> {
  const { partial, ...rest } = event as Record<string, unknown> & {
    partial?: { content?: Array<{ type?: string; id?: unknown; name?: unknown }> };
  };
  if (rest.type === "toolcall_start" && typeof rest.contentIndex === "number") {
    const block = partial?.content?.[rest.contentIndex];
    if (block?.type === "toolCall") {
      if (typeof block.id === "string") rest.id = block.id;
      if (typeof block.name === "string") rest.toolName = block.name;
    }
  }
  return rest;
}

interface BranchStats {
  sessionId: string;
  leafId: string | null;
  messageCount: number;
  lastPreview: string | undefined;
}

/**
 * message_count and last_preview for the current branch, as extractMessages/extractPreview
 * would compute them, but walking only the entries appended since `cached`. Session entries
 * are append-only, so if the previous leaf is an ancestor of the current one the old counts
 * still hold; otherwise (branch switch, new session) the walk reaches the root and recounts.
 */
export function branchStats(ctx: ExtensionContext, cached: BranchStats | null): BranchStats {
  const sm = ctx.sessionManager;
  const sessionId = sm.getSessionId();
  const leafId = sm.getLeafId();
  const base = cached && cached.sessionId === sessionId ? cached : null;
  if (base && base.leafId === leafId) return base;
  const fresh: unknown[] = [];
  let id = leafId;
  let reachedBase = false;
  while (id) {
    if (base && id === base.leafId) {
      reachedBase = true;
      break;
    }
    const entry = sm.getEntry(id);
    if (!entry) break;
    if (entry.type === "message" && "message" in entry) {
      const msg = (entry as { message?: { role?: string } }).message;
      if (msg && msg.role && msg.role !== "system") fresh.push(msg);
    }
    id = entry.parentId;
  }
  // A walk that ended at the root counts as reaching an empty base.
  if (!id && base && base.leafId === null) reachedBase = true;
  fresh.reverse();
  return {
    sessionId,
    leafId,
    messageCount: (reachedBase ? base!.messageCount : 0) + fresh.length,
    lastPreview: extractPreview(fresh) ?? (reachedBase ? base!.lastPreview : undefined),
  };
}

export default function (pi: ExtensionAPI) {
  let ws: WebSocket | null = null;
  let reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  let shuttingDown = false;
  let latestCtx: ExtensionContext | null = null;
  let isStreaming = false;

  const sendJson = (payload: unknown) => {
    if (ws && ws.readyState === WebSocket.OPEN) {
      try {
        ws.send(JSON.stringify(payload));
      } catch {
        // Ignore transient send errors.
      }
    }
  };

  let stats: BranchStats | null = null;
  const currentStats = (ctx: ExtensionContext): Pick<BranchStats, "messageCount" | "lastPreview"> => {
    try {
      stats = branchStats(ctx, stats);
      return stats;
    } catch {
      // Same fallback extractMessages used: report an empty branch rather than throw.
      stats = null;
      return { messageCount: 0, lastPreview: undefined };
    }
  };

  const pushState = (ctx: ExtensionContext) => {
    const { messageCount, lastPreview } = currentStats(ctx);
    sendJson({
      type: "state_update",
      session_file: ctx.sessionManager.getSessionFile() ?? null,
      name: pi.getSessionName() ?? null,
      model: ctx.model?.id ?? null,
      thinking_level: pi.getThinkingLevel(),
      is_streaming: isStreaming,
      message_count: messageCount,
      last_preview: lastPreview ?? null,
      pending_dialog: null,
    });
  };

  const scheduleReconnect = () => {
    if (shuttingDown || reconnectTimer) return;
    reconnectTimer = setTimeout(() => {
      reconnectTimer = null;
      connect();
    }, 3000);
    reconnectTimer.unref?.();
  };

  const connect = () => {
    if (shuttingDown || !latestCtx) return;
    if (latestCtx.mode !== "tui") return;
    const cfg = readAgentToken();
    if (!cfg) {
      scheduleReconnect();
      return;
    }

    const url = `ws://127.0.0.1:${cfg.port}/tui?token=${encodeURIComponent(cfg.token)}`;
    try {
      const socket = new WebSocket(url);
      ws = socket;

      socket.addEventListener("open", () => {
        if (!latestCtx) return;
        const { messageCount, lastPreview } = currentStats(latestCtx);
        sendJson({
          type: "register",
          session_id: latestCtx.sessionManager.getSessionId(),
          session_file: latestCtx.sessionManager.getSessionFile() ?? null,
          cwd: latestCtx.cwd,
          name: pi.getSessionName() ?? null,
          model: latestCtx.model?.id ?? null,
          thinking_level: pi.getThinkingLevel(),
          is_streaming: isStreaming,
          message_count: messageCount,
          last_preview: lastPreview ?? null,
        });
      });

      socket.addEventListener("message", async (ev) => {
        if (!latestCtx) return;
        let cmd: Record<string, unknown>;
        try {
          cmd = JSON.parse(String(ev.data)) as Record<string, unknown>;
        } catch {
          return;
        }
        const kind = cmd.type;
        if (kind === "get_messages" && typeof cmd.request_id === "string") {
          sendJson({
            type: "messages",
            request_id: cmd.request_id,
            messages: extractMessages(latestCtx),
          });
        } else if (
          kind === "prompt" &&
          (typeof cmd.message === "string" || (Array.isArray(cmd.images) && cmd.images.length > 0))
        ) {
          const message = typeof cmd.message === "string" ? cmd.message : "";
          // The app sends { data, mimeType } (camelCase over the wire, snake_case from Rust);
          // Pi only accepts images as content blocks alongside the text.
          const imageBlocks: ImageBlock[] = Array.isArray(cmd.images)
            ? cmd.images.flatMap((raw) => {
                const image = raw as { data?: unknown; mimeType?: unknown; mime_type?: unknown };
                if (!image || typeof image.data !== "string" || !image.data) return [];
                const mimeType =
                  typeof image.mimeType === "string"
                    ? image.mimeType
                    : typeof image.mime_type === "string"
                      ? image.mime_type
                      : "";
                if (!mimeType) return [];
                return [{ type: "image" as const, data: image.data, mimeType }];
              })
            : [];
          const content =
            imageBlocks.length > 0
              ? [...(message ? [{ type: "text" as const, text: message }] : []), ...imageBlocks]
              : message;
          const behavior = cmd.streaming_behavior;
          const deliverAs =
            behavior === "steer" || behavior === "followUp"
              ? behavior
              : isStreaming
                ? "steer"
                : undefined;
          try {
            pi.sendUserMessage(content, {
              deliverAs,
              expandPromptTemplates: true,
            });
          } catch (err) {
            sendJson({
              type: "command_result",
              request_id: cmd.request_id ?? null,
              ok: false,
              error: String(err),
            });
          }
        } else if (kind === "abort") {
          latestCtx.abort();
        } else if (kind === "shutdown") {
          // Asked by the daemon ("Move to Saved"): exit gracefully so Pi writes the
          // session file and the daemon can list it under Saved Sessions.
          latestCtx.shutdown();
        } else if (kind === "set_session_name" && typeof cmd.name === "string") {
          // Renaming from the app must also update Pi's own title, not just the daemon summary.
          pi.setSessionName(cmd.name);
          pushState(latestCtx);
        } else if (kind === "set_thinking_level" && typeof cmd.level === "string") {
          // The daemon sends free-form JSON; only hand Pi a level it actually understands.
          if ((THINKING_LEVELS as readonly string[]).includes(cmd.level)) {
            pi.setThinkingLevel(cmd.level as ThinkingLevel);
          }
        }
      });

      socket.addEventListener("close", () => {
        if (ws === socket) ws = null;
        scheduleReconnect();
      });

      socket.addEventListener("error", () => {
        // Close listener handles reconnect.
      });
    } catch {
      scheduleReconnect();
    }
  };

  pi.on("session_start", async (_event, ctx) => {
    latestCtx = ctx;
    if (ctx.mode !== "tui") return;
    isStreaming = !ctx.isIdle();
    connect();
  });

  pi.on("session_shutdown", async () => {
    shuttingDown = true;
    if (reconnectTimer) {
      clearTimeout(reconnectTimer);
      reconnectTimer = null;
    }
    try {
      ws?.close();
    } catch {
      // ignore
    }
    ws = null;
  });

  pi.on("agent_start", async (_event, ctx) => {
    latestCtx = ctx;
    isStreaming = true;
    pushState(ctx);
    sendJson({ type: "event", event: { type: "agent_start" } });
  });

  pi.on("agent_settled", async (event, ctx) => {
    latestCtx = ctx;
    isStreaming = false;
    pushState(ctx);
    sendJson({ type: "event", event: { type: "agent_settled", aborted: event.aborted } });
  });

  pi.on("message_start", async (event, ctx) => {
    latestCtx = ctx;
    sendJson({ type: "event", event: { type: "message_start", message: event.message } });
  });

  pi.on("message_update", async (event, ctx) => {
    latestCtx = ctx;
    sendJson({
      type: "event",
      event: {
        type: "message_update",
        assistantMessageEvent: streamDelta(event.assistantMessageEvent),
      },
    });
  });

  pi.on("message_end", async (event, ctx) => {
    latestCtx = ctx;
    pushState(ctx);
    sendJson({ type: "event", event: { type: "message_end", message: event.message } });
  });

  pi.on("tool_execution_start", async (event, ctx) => {
    latestCtx = ctx;
    sendJson({
      type: "event",
      event: {
        type: "tool_execution_start",
        toolCallId: event.toolCallId,
        toolName: event.toolName,
        args: event.args,
      },
    });
  });

  pi.on("tool_execution_update", async (event, ctx) => {
    latestCtx = ctx;
    sendJson({
      type: "event",
      event: {
        type: "tool_execution_update",
        toolCallId: event.toolCallId,
        toolName: event.toolName,
        args: event.args,
        partialResult: event.partialResult,
      },
    });
  });

  pi.on("tool_execution_end", async (event, ctx) => {
    latestCtx = ctx;
    sendJson({
      type: "event",
      event: {
        type: "tool_execution_end",
        toolCallId: event.toolCallId,
        toolName: event.toolName,
        result: event.result,
        isError: event.isError,
      },
    });
  });

  pi.on("session_info_changed", async (_event, ctx) => {
    latestCtx = ctx;
    pushState(ctx);
  });

  pi.registerCommand("mesh", {
    description: "pi--mesh status, or /mesh pair to generate a pairing code",
    handler: async (args, ctx) => {
      const cfg = readAgentToken();
      const sub = args.trim().toLowerCase();

      if (sub === "pair") {
        if (!cfg) {
          ctx.ui.notify(
            "pi--mesh: daemon not running (start `pi-mesh-daemon serve` or `pi-mesh-daemon install-service`)",
            "warning",
          );
          return;
        }
        try {
          const info = await requestPairCode(cfg);
          const details = pairDetails(info, cfg);
          if (ctx.hasUI) {
            await showPairModal(ctx, details);
          } else {
            ctx.ui.notify(
              `pi--mesh pair: URL ${details.url} — code ${details.code} (expires in 10 min) — link ${details.link}`,
              "info",
            );
          }
        } catch (err) {
          ctx.ui.notify(`pi--mesh pair failed: ${String(err)}`, "warning");
        }
        return;
      }

      const connected = ws !== null && ws.readyState === WebSocket.OPEN;
      if (connected && cfg) {
        ctx.ui.notify(`pi--mesh: connected to local daemon on 127.0.0.1:${cfg.port}`, "info");
      } else {
        ctx.ui.notify(
          "pi--mesh: daemon not running (start `pi-mesh-daemon serve` or `pi-mesh-daemon install-service`)",
          "warning",
        );
      }
    },
  });
}
