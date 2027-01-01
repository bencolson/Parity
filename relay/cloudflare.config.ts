import { defineConfig, exports } from "cf/config";
import * as entrypoint from "./src/index.ts" with { type: "cf-worker" };

// Parity Squawk relay: forwards end-to-end encrypted envelopes between a Mac running Parity and its
// paired iPhones/iPads when they aren't on the same network. It can't read anything it forwards.
export default defineConfig({
	worker: {
		name: "parity-squawk-relay",
		compatibilityDate: "2026-11-19",
		entrypoint,
		domains: ["relay.paritycapture.com"],
		exports: {
			default: exports.worker(),
			// One object per pairing, SQLite-backed (the only kind on the Workers Free plan).
			PairingRoom: exports.durableObject({ storage: "sqlite" }),
		},
	},
});
