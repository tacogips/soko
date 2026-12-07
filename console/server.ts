import { join, normalize } from "node:path";

const distDir = join(import.meta.dir, "dist");
const adminUrl = (process.env.SOKO_ADMIN_URL || "http://127.0.0.1:9001").replace(/\/+$/, "");
const listenHost = process.env.CONSOLE_HOST || "127.0.0.1";
const listenPort = Number(process.env.CONSOLE_PORT || "9002");

async function proxyApi(req: Request, url: URL): Promise<Response> {
  const upstream = `${adminUrl}${url.pathname}${url.search}`;
  const headers = new Headers(req.headers);
  headers.delete("host");
  const init: RequestInit = {
    method: req.method,
    headers,
    redirect: "manual",
  };
  if (req.method !== "GET" && req.method !== "HEAD") {
    init.body = req.body;
  }
  const resp = await fetch(upstream, init);
  const outHeaders = new Headers(resp.headers);
  outHeaders.delete("transfer-encoding");
  return new Response(resp.body, {
    status: resp.status,
    statusText: resp.statusText,
    headers: outHeaders,
  });
}

async function serveStatic(pathname: string): Promise<Response> {
  const rel = pathname === "/" ? "index.html" : pathname.replace(/^\/+/, "");
  const safeRel = normalize(rel);
  if (safeRel.startsWith("..") || safeRel.includes("\0")) {
    return new Response("Forbidden", { status: 403 });
  }
  const candidate = Bun.file(join(distDir, safeRel));
  if (await candidate.exists()) {
    return new Response(candidate, {
      headers: {
        "X-Content-Type-Options": "nosniff",
        "Cache-Control": safeRel === "index.html" ? "no-cache" : "public, max-age=31536000, immutable",
      },
    });
  }
  const indexFile = Bun.file(join(distDir, "index.html"));
  if (await indexFile.exists()) {
    return new Response(indexFile, {
      headers: {
        "Content-Type": "text/html; charset=utf-8",
        "X-Content-Type-Options": "nosniff",
        "Cache-Control": "no-cache",
      },
    });
  }
  return new Response("Console dist not built. Run `bun run build` first.", { status: 503 });
}

const server = Bun.serve({
  hostname: listenHost,
  port: listenPort,
  async fetch(req) {
    const url = new URL(req.url);
    if (url.pathname === "/api" || url.pathname.startsWith("/api/")) {
      try {
        return await proxyApi(req, url);
      } catch (err) {
        return Response.json(
          { error: `Unable to reach soko admin API at ${adminUrl}: ${String(err)}` },
          { status: 502 },
        );
      }
    }
    return serveStatic(url.pathname);
  },
});

console.log(`soko-console listening on http://${server.hostname}:${server.port} (admin API: ${adminUrl})`);
