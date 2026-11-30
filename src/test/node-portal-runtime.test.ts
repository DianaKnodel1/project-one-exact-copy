// Exercises the actual self-hosted adapter without compiling the application.
import { afterEach, expect, it } from "vitest";
import { spawn, type ChildProcess } from "node:child_process";
import { mkdtemp, mkdir, writeFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { resolve, join } from "node:path";
import { createServer } from "node:net";

let child: ChildProcess | undefined;
let fixture: string | undefined;

afterEach(async () => {
  if (child && child.exitCode === null) {
    const exited = new Promise<void>((done) => child?.once("exit", () => done()));
    child.kill("SIGTERM");
    await exited;
  }
  if (fixture) await rm(fixture, { recursive: true, force: true });
});

it("serves the portal handler and static assets using Node without Bun", async () => {
  fixture = await mkdtemp(join(tmpdir(), "portal-node-"));
  await mkdir(join(fixture, ".output/server"), { recursive: true });
  await mkdir(join(fixture, ".output/public"), { recursive: true });
  await writeFile(join(fixture, ".output/server/index.mjs"),
    'export default { fetch(request) { return new Response(new URL(request.url).pathname === "/login" ? "login-handler" : "missing", { status: new URL(request.url).pathname === "/login" ? 200 : 404 }); } };');
  await writeFile(join(fixture, ".output/public/health.txt"), "static-ready");
  const reservation = createServer();
  await new Promise<void>((done) => reservation.listen(0, "127.0.0.1", done));
  const address = reservation.address();
  if (!address || typeof address === "string") throw new Error("No free TCP port");
  const port = address.port;
  await new Promise<void>((done) => reservation.close(() => done()));
  child = spawn(process.execPath, [resolve("scripts/serve.mjs")], {
    env: { ...process.env, PORTAL_BUILD_DIR: fixture, PORT: String(port), HOST: "127.0.0.1" },
    stdio: ["ignore", "pipe", "pipe"],
  });
  const running = child;
  const origin = await new Promise<string>((done, fail) => {
    const timeout = setTimeout(() => fail(new Error("Node adapter did not start")), 5000);
    running.once("exit", (code) => { clearTimeout(timeout); fail(new Error(`Adapter exited: ${code}`)); });
    running.stdout?.on("data", (data: Buffer) => {
      const address = data.toString().match(/http:\/\/127\.0\.0\.1:(\d+)/)?.[1];
      if (address) { clearTimeout(timeout); done(`http://127.0.0.1:${address}`); }
    });
  });
  const response = await fetch(`${origin}/login`);
  expect(response.status).toBe(200);
  expect(await response.text()).toBe("login-handler");
  expect(await (await fetch(`${origin}/health.txt`)).text()).toBe("static-ready");
});