import { DurableObject } from "cloudflare:workers";

// Parity Squawk relay.
//
// A Mac running Parity and a paired iPhone or iPad both connect here when they can't reach each
// other on the local network. Each pairing has its own room (a Durable Object). The room forwards
// sealed `CompanionEnvelope`s between the two sides and, while one side is away, keeps the latest
// snapshot and a short queue of alerts and commands for it.
//
// The relay can't read anything it forwards: envelopes are sealed end to end with HPKE on the
// devices. Both sides authenticate with the pairing's relay token, which they derive from the QR
// code; the relay only ever sees a SHA-256 hash of it, used as the room's name.
//
// First-time pairing can go through the relay too, for a phone that isn't on the Mac's network:
// while the pairing code is on screen the Mac waits in a pairing room (`/v1/pair`), named from a
// token derived from the code's one-time secret. The phone sends its pairing request there and the
// Mac answers; the request carries the proof that the phone saw the code, so the relay can't forge it.

const MAX_MESSAGE_BYTES = 512 * 1024;
const MAX_QUEUED_PER_SIDE = 100;
const MAX_MESSAGES_PER_MINUTE = 240;
const MINUTE = 60_000;
const HOUR = 60 * MINUTE;

type Side = "mac" | "device";
const otherSide = (side: Side): Side => (side === "mac" ? "device" : "mac");

type RoomKind = "channel" | "pairing";
type Policy = { from: Side; ttl: number; latestOnly: boolean };

/** Per kind of room: which side may send each message kind, how long it waits for the other side,
 *  and whether only the newest one is worth keeping. */
const POLICY: Record<RoomKind, Record<string, Policy>> = {
	channel: {
		snapshot: { from: "mac", ttl: 24 * HOUR, latestOnly: true },
		syncProgress: { from: "mac", ttl: 10 * MINUTE, latestOnly: true },
		alert: { from: "mac", ttl: 24 * HOUR, latestOnly: false },
		commandResult: { from: "mac", ttl: 5 * MINUTE, latestOnly: false },
		command: { from: "device", ttl: 5 * MINUTE, latestOnly: false },
	},
	// A pairing code lasts 10 minutes, so nothing in a pairing room needs to outlive that.
	pairing: {
		pair: { from: "device", ttl: 10 * MINUTE, latestOnly: true },
		pairAck: { from: "mac", ttl: 10 * MINUTE, latestOnly: true },
	},
};

const ROUTES: Record<string, RoomKind> = { "/v1/connect": "channel", "/v1/pair": "pairing" };

interface Attachment {
	side: Side;
	room: RoomKind;
	windowStart: number;
	count: number;
}

export default {
	async fetch(request, _env, ctx) {
		const url = new URL(request.url);
		if (url.pathname === "/") {
			return new Response("Parity Squawk relay\n", { headers: { "content-type": "text/plain" } });
		}
		const roomKind = ROUTES[url.pathname];
		if (!roomKind) return new Response("Not found\n", { status: 404 });
		if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
			return new Response("Expected a WebSocket upgrade\n", { status: 426 });
		}
		const side = url.searchParams.get("side");
		if (side !== "mac" && side !== "device") return new Response("Unknown side\n", { status: 400 });

		const token = bearerToken(request);
		if (!token) return new Response("Missing or malformed relay token\n", { status: 401 });

		const room = ctx.exports.PairingRoom.getByName(`${roomKind}:${await tokenHash(token)}`);
		const headers = new Headers(request.headers);
		headers.delete("Authorization");
		headers.set("X-Parity-Side", side);
		headers.set("X-Parity-Room", roomKind);
		return room.fetch(new Request(request, { headers }));
	},
} satisfies ExportedHandler<Env>;

export class PairingRoom extends DurableObject {
	/** False once `deleteAll()` has dropped the table, while this instance stays in memory. */
	private hasSchema = false;

	constructor(ctx: DurableObjectState, env: Env) {
		super(ctx, env);
		void ctx.blockConcurrencyWhile(async () => this.queueTable());
	}

	/** The queue table, created if this room has none (it's new, or its storage was cleared). */
	private queueTable(): SqlStorage {
		const sql = this.ctx.storage.sql;
		if (!this.hasSchema) {
			sql.exec(`CREATE TABLE IF NOT EXISTS queue (
				id INTEGER PRIMARY KEY AUTOINCREMENT,
				to_side TEXT NOT NULL,
				kind TEXT NOT NULL,
				expires_at INTEGER NOT NULL,
				body TEXT NOT NULL
			)`);
			this.hasSchema = true;
		}
		return sql;
	}

	async fetch(request: Request): Promise<Response> {
		const side = request.headers.get("X-Parity-Side");
		if (side !== "mac" && side !== "device") return new Response("Unknown side\n", { status: 400 });
		const room = request.headers.get("X-Parity-Room");
		if (room !== "channel" && room !== "pairing")
			return new Response("Unknown room\n", { status: 400 });

		// One connection per side: a reconnect replaces the old one.
		for (const old of this.ctx.getWebSockets(side)) {
			try {
				old.close(4000, "Replaced by a newer connection");
			} catch {}
		}

		const [client, server] = Object.values(new WebSocketPair());
		this.ctx.acceptWebSocket(server, [side]);
		server.serializeAttachment({
			side,
			room,
			windowStart: Date.now(),
			count: 0,
		} satisfies Attachment);
		this.deliverQueued(server, side);
		return new Response(null, { status: 101, webSocket: client });
	}

	async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer) {
		const attachment = ws.deserializeAttachment() as Attachment;
		const now = Date.now();
		if (now - attachment.windowStart > MINUTE) {
			attachment.windowStart = now;
			attachment.count = 0;
		}
		attachment.count += 1;
		ws.serializeAttachment(attachment);
		if (attachment.count > MAX_MESSAGES_PER_MINUTE) {
			ws.close(1008, "Too many messages");
			return;
		}

		const bytes =
			typeof message === "string"
				? new TextEncoder().encode(message).byteLength
				: message.byteLength;
		if (bytes > MAX_MESSAGE_BYTES) {
			ws.close(1009, "Message too large");
			return;
		}
		const text = typeof message === "string" ? message : new TextDecoder().decode(message);

		// Only sealed envelopes (or, in a pairing room, the pairing request and its answer) travel
		// through the relay, and each kind only in its own direction.
		const kind = messageKind(text, attachment.room);
		const policy = kind ? POLICY[attachment.room][kind] : undefined;
		if (!kind || !policy || policy.from !== attachment.side) {
			ws.close(1008, "That message can't be relayed here");
			return;
		}

		const to = otherSide(attachment.side);
		// Pick the newest open socket: an older socket that was just replaced with close(4000) may
		// still be in CLOSING while its close handshake finishes.
		const peer = this.ctx
			.getWebSockets(to)
			.findLast((socket) => socket.readyState === WebSocket.READY_STATE_OPEN);
		if (peer) {
			try {
				peer.send(message);
				return;
			} catch {
				// Fall through and keep it for when the peer reconnects.
			}
		}
		await this.enqueue(to, kind, text, now + policy.ttl, policy.latestOnly);
	}

	async webSocketClose(ws: WebSocket, code: number, reason: string) {
		try {
			ws.close(code, reason);
		} catch {}
	}

	async alarm() {
		const sql = this.queueTable();
		sql.exec("DELETE FROM queue WHERE expires_at <= ?", Date.now());
		const next = sql
			.exec<{ next: number | null }>("SELECT MIN(expires_at) AS next FROM queue")
			.one().next;
		if (next === null) {
			// Nothing waiting: drop the room's storage entirely. Hold incoming traffic across the
			// recheck and deleteAll() so a newly queued message can't race with wiping the table.
			await this.ctx.blockConcurrencyWhile(async () => {
				const stillNext = this.queueTable()
					.exec<{ next: number | null }>("SELECT MIN(expires_at) AS next FROM queue")
					.one().next;
				if (stillNext === null) {
					this.hasSchema = false;
					await this.ctx.storage.deleteAll();
				} else {
					await this.ctx.storage.setAlarm(stillNext);
				}
			});
		} else {
			await this.ctx.storage.setAlarm(next);
		}
	}

	private async enqueue(
		to: Side,
		kind: string,
		body: string,
		expiresAt: number,
		latestOnly: boolean,
	) {
		const sql = this.queueTable();
		if (latestOnly) sql.exec("DELETE FROM queue WHERE to_side = ? AND kind = ?", to, kind);
		sql.exec(
			"INSERT INTO queue (to_side, kind, expires_at, body) VALUES (?, ?, ?, ?)",
			to,
			kind,
			expiresAt,
			body,
		);
		// Keep the newest messages if the queue overflows.
		sql.exec(
			`DELETE FROM queue WHERE to_side = ? AND id NOT IN (
				SELECT id FROM queue WHERE to_side = ? ORDER BY id DESC LIMIT ?
			)`,
			to,
			to,
			MAX_QUEUED_PER_SIDE,
		);
		const alarm = await this.ctx.storage.getAlarm();
		if (alarm === null || alarm > expiresAt) await this.ctx.storage.setAlarm(expiresAt);
	}

	private deliverQueued(ws: WebSocket, side: Side) {
		const sql = this.queueTable();
		const rows = sql
			.exec<{ id: number; body: string }>(
				"SELECT id, body FROM queue WHERE to_side = ? AND expires_at > ? ORDER BY id",
				side,
				Date.now(),
			)
			.toArray();
		// Forget only what was handed over: if a send fails, the rest stay for the next connection.
		let delivered: number | null = null;
		for (const row of rows) {
			try {
				ws.send(row.body);
			} catch {
				break;
			}
			delivered = row.id;
		}
		if (delivered !== null)
			sql.exec("DELETE FROM queue WHERE to_side = ? AND id <= ?", side, delivered);
	}
}

/** The bearer token, if it is base64url for exactly 32 bytes (a CompanionChannel relay token). */
function bearerToken(request: Request): string | null {
	const match = /^Bearer ([A-Za-z0-9_-]{43})$/.exec(request.headers.get("Authorization") ?? "");
	return match ? match[1] : null;
}

/** The hex SHA-256 of the token, used in the room's name so the relay never keeps the token itself. */
async function tokenHash(token: string): Promise<string> {
	const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token));
	return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/** What a relayed `CompanionWireMessage` is: an envelope's kind (from its clear-text header) in a
 *  channel room, or `pair` / `pairAck` in a pairing room. */
function messageKind(text: string, room: RoomKind): string | null {
	try {
		const message = JSON.parse(text) as {
			type?: unknown;
			envelope?: { kind?: unknown; sealed?: unknown };
			pair?: unknown;
			pairAck?: unknown;
		};
		if (room === "pairing") {
			if (message.type === "pair" && typeof message.pair === "object" && message.pair !== null)
				return "pair";
			if (
				message.type === "pairAck" &&
				typeof message.pairAck === "object" &&
				message.pairAck !== null
			)
				return "pairAck";
			return null;
		}
		if (message.type !== "envelope" || typeof message.envelope?.sealed !== "string") return null;
		return typeof message.envelope.kind === "string" ? message.envelope.kind : null;
	} catch {
		return null;
	}
}
