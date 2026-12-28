// Narrow capability proxy for the print runner. Never return the service key.
const base = Deno.env.get("SUPABASE_URL")!;
const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const expected = Uint8Array.from("520ca67d470f53ebf11952eb155cacde0e18446b4d10c0c48a05d23fd16f00e8".match(/../g)!, x => parseInt(x, 16));
Deno.serve(async (req: Request) => {
  const token = req.headers.get("x-print-worker-token") ?? "";
  if (!/^[0-9a-f]{64}$/.test(token)) return new Response(null, {status: 401});
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token)));
  if (digest.reduce((diff, byte, i) => diff | (byte ^ expected[i]), 0)) return new Response(null, {status: 401});
  const target = new URL(req.url).searchParams.get("target") ?? "";
  const rpc = /^\/rest\/v1\/rpc\/(claim_print_dispatch|start_print_smtp|finish_print_validation)$/.test(target) && req.method === "POST";
  const update = /^\/rest\/v1\/print_dispatch_jobs\?order_id=eq\.[a-f0-9]{32}&lease=eq\.[a-f0-9-]{36}$/.test(target) && req.method === "PATCH";
  const chunk = /^\/storage\/v1\/object\/print-reorders\/[a-f0-9-]{36}\/[a-f0-9]{32}\/[0-9]{1,2}\/[0-9]{1,9}$/.test(target) && ["GET", "DELETE"].includes(req.method);
  const artifact = /^\/storage\/v1\/object\/print-artifacts\/[a-f0-9]{32}\/[1-9][0-9]{0,8}\/canvas\.(png|psd|psb)\/[0-9]{1,4}$/.test(target) && ["GET", "POST"].includes(req.method);
  if (!rpc && !update && !chunk && !artifact) return new Response(null, {status: 404});
  const headers: Record<string, string> = {Authorization: "Bearer " + key, apikey: key, "Content-Type": artifact ? "application/octet-stream" : "application/json", Prefer: "return=representation"};
  const body = ["GET", "DELETE"].includes(req.method) ? undefined : await req.arrayBuffer();
  if (body && body.byteLength > (artifact ? 4194304 : 8 * 1024 * 1024)) return new Response(null, {status: 413});
  const upstream = await fetch(base + target, {method: req.method, headers, body, redirect: "error"});
  return new Response(upstream.body, {status: upstream.status, headers: {"Content-Type": upstream.headers.get("Content-Type") ?? "application/octet-stream"}});
});


