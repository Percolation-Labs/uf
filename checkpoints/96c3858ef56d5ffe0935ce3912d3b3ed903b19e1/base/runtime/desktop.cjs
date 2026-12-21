// UF's local MCPB entry point. Keep stdio exclusively for MCP frames.
const { createInterface } = require("node:readline");
const { request } = require("node:http");
const { once } = require("node:events");

const { UF_PORT: port = "8787", UF_TOKEN: token } = process.env;
if (!/^[1-9][0-9]{0,4}$/.test(port) || Number(port) > 65535 ||
    !token || !/^[!-~]+$/.test(token)) {
  console.error("Set the UF port and bearer token in extension settings.");
  process.exit(1);
}

function forward(line) {
  return new Promise((resolve, reject) => {
    const req = request({
      host: "127.0.0.1", port: Number(port), path: "/mcp", method: "POST",
      agent: false, signal: AbortSignal.timeout(35000),
      headers: {
        Authorization: "Bearer " + token,
        "Content-Type": "application/json",
        Accept: "application/json, text/event-stream",
        "Content-Length": Buffer.byteLength(line)
      }
    }, res => {
      const chunks = [];
      let size = 0;
      res.on("error", reject);
      res.on("data", chunk => {
        size += chunk.length;
        if (size > 4194304) res.destroy(new Error("Response too large"));
        else chunks.push(chunk);
      });
      res.on("end", () => resolve([res.statusCode, Buffer.concat(chunks).toString()]));
    });
    req.on("error", reject);
    req.end(line);
  });
}

function failure(id, code, message) {
  return JSON.stringify({ jsonrpc: "2.0", id, error: { code, message } });
}

async function dispatch(line) {
  let msg;
  try { msg = JSON.parse(line); }
  catch { return failure(null, -32700, "Invalid JSON"); }
  if (!msg || msg.jsonrpc !== "2.0" || typeof msg.method !== "string")
    return failure(null, -32600, "Invalid MCP request");
  const notification = !Object.hasOwn(msg, "id");
  try {
    const [status, body] = await forward(line);
    if (notification) return;
    if (status === 401 || status === 403)
      return failure(msg.id, -32001, "Check the UF token and granted scopes.");
    if (status === 200) {
      const frame = JSON.parse(body);
      if (frame.jsonrpc === "2.0" && frame.id === msg.id &&
          (Object.hasOwn(frame, "result") || Object.hasOwn(frame, "error")))
        return body;
    }
  } catch { /* Never disclose credentials, server exceptions or payloads. */ }
  if (!notification)
    return failure(msg.id, -32000, "Check uf serve and the local port. Verify effects before retrying.");
}

async function main() {
  const lines = createInterface({ input: process.stdin, crlfDelay: Infinity });
  for await (const line of lines) {
    if (!line.trim()) continue;
    const frame = await dispatch(line);
    if (frame && !process.stdout.write(frame + "\n")) await once(process.stdout, "drain");
  }
}
main().catch(() => { process.exitCode = 1; });
