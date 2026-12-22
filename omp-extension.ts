import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent"

/** Saves which stored credential a gateway says served each reply, for probe.py. */
export default function (pi: ExtensionAPI) {
	pi.on("after_provider_response", (event, ctx) => {
		const name = Object.keys(event.headers).find(key => key.toLowerCase() === "x-omp-credential-id")
		if (!name || !ctx.model || !/^\d+$/.test(event.headers[name])) return
		pi.appendEntry("tern-omp-usage.credential", {
			provider: ctx.model.provider,
			model: ctx.model.id,
			credentialId: Number(event.headers[name]),
			at: Date.now(),
		})
	})
}
