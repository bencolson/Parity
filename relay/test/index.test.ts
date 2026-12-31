import { runDurableObjectAlarm, SELF } from "cloudflare:test";
import { exports } from "cloudflare:workers";
import { describe, expect, it } from "vite-plus/test";

// A relay token is base64url for 32 bytes: 43 characters, no padding.
const token = (seed: string) => (seed.repeat(43) + "A".repeat(43)).slice(0, 43);

interface Peer {
	ws: WebSocket;
	next(timeoutMs?: number): Promise<string>;
	closed: Promise<{ code: number; reason: string }>;
}

async function connect(side: "mac" | "device", tok: string, path = "/v1/connect"): Promise<Peer> {
	const response = await SELF.fetch(`https://relay.test${path}?side=${side}`, {
		headers: { Upgrade: "websocket", Authorization: `Bearer ${tok}` },
	});
	expect(response.status).toBe(101);
	const ws = response.webSocket!;
	ws.accept();
	const inbox: string[] = [];
	const waiters: ((m: string) => void)[] = [];
	ws.addEventListener("message", (event) => {
		const text =
			typeof event.data === "string"
				? event.data
				: new TextDecoder().decode(event.data as ArrayBuffer);
		const waiter = waiters.shift();
		if (waiter) waiter(text);
		else inbox.push(text);
	});
	const closed = new Promise<{ code: number; reason: string }>((resolve) =>
		ws.addEventListener("close", (event) => resolve({ code: event.code, reason: event.reason })),
	);
	return {
		ws,
		closed,
		next(timeoutMs = 2000) {
			const queued = inbox.shift();
			if (queued !== undefined) return Promise.resolve(queued);
			return new Promise((resolve, reject) => {
				const timer = setTimeout(() => reject(new Error("no message")), timeoutMs);
				waiters.push((m) => {
					clearTimeout(timer);
					resolve(m);
				});
			});
		},
	};
}

/** A wire message carrying a sealed envelope of the given kind. The relay only reads the header. */
const envelope = (kind: string, counter: number) =>
	JSON.stringify({
		type: "envelope",
		envelope: {
			version: 2,
			kind,
			sender: "00000000-0000-4000-8000-000000000001",
			recipient: "00000000-0000-4000-8000-000000000002",
			counter,
			sentAt: 1_800_000_000_000,
			encapsulatedKey: "AAAA",
			sealed: `sealed-${kind}-${counter}`,
		},
	});

describe("relay front door", () => {
	it("answers on / and refuses everything that isn't a proper WebSocket request", async () => {
		expect(await (await SELF.fetch("https://relay.test/")).text()).toContain("Parity Squawk relay");
		expect((await SELF.fetch("https://relay.test/nope")).status).toBe(404);
		expect((await SELF.fetch("https://relay.test/v1/connect?side=mac")).status).toBe(426);
		const upgrade = { Upgrade: "websocket" };
		expect(
			(await SELF.fetch("https://relay.test/v1/connect?side=mac", { headers: upgrade })).status,
		).toBe(401);
		expect(
			(
				await SELF.fetch("https://relay.test/v1/connect?side=mac", {
					headers: { ...upgrade, Authorization: "Bearer short" },
				})
			).status,
		).toBe(401);
		expect(
			(
				await SELF.fetch("https://relay.test/v1/connect?side=phone", {
					headers: { ...upgrade, Authorization: `Bearer ${token("a")}` },
				})
			).status,
		).toBe(400);
	});
});

describe("channel rooms", () => {
	it("forwards envelopes both ways while both sides are connected", async () => {
		const tok = token("b");
		const mac = await connect("mac", tok);
		const phone = await connect("device", tok);
		phone.ws.send(envelope("command", 1));
		expect(await mac.next()).toBe(envelope("command", 1));
		mac.ws.send(envelope("commandResult", 2));
		expect(await phone.next()).toBe(envelope("commandResult", 2));
	});

	it("keeps the latest snapshot and every alert for a phone that's away", async () => {
		const tok = token("c");
		const mac = await connect("mac", tok);
		mac.ws.send(envelope("snapshot", 1));
		mac.ws.send(envelope("alert", 2));
		mac.ws.send(envelope("snapshot", 3));
		await new Promise((r) => setTimeout(r, 100));
		const phone = await connect("device", tok);
		expect(await phone.next()).toBe(envelope("alert", 2));
		expect(await phone.next()).toBe(envelope("snapshot", 3));
		await expect(phone.next(200)).rejects.toThrow();
	});

	it("still queues after the cleanup alarm has cleared an empty room's storage", async () => {
		const tok = token("q");
		const mac = await connect("mac", tok);
		mac.ws.send(envelope("alert", 1));
		await new Promise((r) => setTimeout(r, 100));
		// The phone collects it, leaving the queue empty with the alarm still set.
		const phone = await connect("device", tok);
		expect(await phone.next()).toBe(envelope("alert", 1));
		phone.ws.close(1000, "away");
		await phone.closed;

		const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(tok));
		const hash = [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
		const room = exports.PairingRoom.getByName(`channel:${hash}`);
		expect(await runDurableObjectAlarm(room)).toBe(true);

		// The room is still in memory (the Mac is connected), but its table was dropped.
		mac.ws.send(envelope("alert", 2));
		await new Promise((r) => setTimeout(r, 100));
		const back = await connect("device", tok);
		expect(await back.next()).toBe(envelope("alert", 2));
	});

	it("keeps rooms apart: another token's phone gets nothing", async () => {
		const mac = await connect("mac", token("d"));
		mac.ws.send(envelope("snapshot", 1));
		await new Promise((r) => setTimeout(r, 100));
		const stranger = await connect("device", token("e"));
		await expect(stranger.next(200)).rejects.toThrow();
	});

	it("refuses messages that aren't envelopes, or go the wrong way", async () => {
		const tok = token("f");
		const mac = await connect("mac", tok);
		mac.ws.send(envelope("command", 1)); // commands only come from the phone
		expect((await mac.closed).code).toBe(1008);

		const phone = await connect("device", tok);
		phone.ws.send(JSON.stringify({ type: "hello", deviceID: "x" }));
		expect((await phone.closed).code).toBe(1008);
	});

	it("replaces an older connection from the same side and delivers to the new one", async () => {
		const tok = token("g");
		const first = await connect("mac", tok);
		const second = await connect("mac", tok);
		expect((await first.closed).code).toBe(4000);

		const phone = await connect("device", tok);
		phone.ws.send(envelope("command", 1));
		expect(await second.next()).toBe(envelope("command", 1));
	});
});

describe("pairing rooms", () => {
	const pair = JSON.stringify({ type: "pair", pair: { macID: "m", deviceID: "d", proof: "p" } });
	const ack = JSON.stringify({ type: "pairAck", pairAck: { accepted: true, macName: "Cart A" } });

	it("carries the pairing request to the Mac and its answer back, even if the Mac arrives second", async () => {
		const tok = token("h");
		const phone = await connect("device", tok, "/v1/pair");
		phone.ws.send(pair);
		await new Promise((r) => setTimeout(r, 100));
		const mac = await connect("mac", tok, "/v1/pair");
		expect(await mac.next()).toBe(pair);
		mac.ws.send(ack);
		expect(await phone.next()).toBe(ack);
	});

	it("only allows pairing messages, and keeps pairing rooms apart from channel rooms", async () => {
		const tok = token("i");
		const phone = await connect("device", tok, "/v1/pair");
		phone.ws.send(envelope("command", 1));
		expect((await phone.closed).code).toBe(1008);

		// The same token on /v1/connect is a different room.
		const pairingPhone = await connect("device", tok, "/v1/pair");
		pairingPhone.ws.send(pair);
		await new Promise((r) => setTimeout(r, 100));
		const channelMac = await connect("mac", tok);
		await expect(channelMac.next(200)).rejects.toThrow();
	});
});
