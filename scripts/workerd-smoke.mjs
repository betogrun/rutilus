#!/usr/bin/env node
/**
 * Live smoke test for the hello example served by local Cloudflare workerd
 * (`bundle exec rutilus dev` → `cf dev` → Vite). Uses only Node.js built-ins.
 */

import { spawn } from "node:child_process";
import assert from "node:assert/strict";
import net from "node:net";
import path from "node:path";
import { fileURLToPath } from "node:url";

const READY_TIMEOUT_MS = 90_000;
const POLL_INTERVAL_MS = 250;
const KILL_GRACE_MS = 5_000;
const REQUEST_TIMEOUT_MS = 60_000;

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function parsePort(raw) {
  const port = Number.parseInt(String(raw), 10);
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new Error(`Invalid PORT value: ${raw}`);
  }
  return port;
}

// Bind an ephemeral localhost port, then release it for the dev server.
function allocateFreePort() {
  return new Promise((resolve, reject) => {
    const server = net.createServer();
    server.unref();
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const address = server.address();
      const port = address && typeof address === "object" ? address.port : null;
      server.close((err) => {
        if (err) {
          reject(err);
          return;
        }
        if (port == null) {
          reject(new Error("Failed to allocate a free localhost port"));
          return;
        }
        resolve(port);
      });
    });
  });
}

async function resolvePort() {
  if (process.env.PORT) {
    return parsePort(process.env.PORT);
  }
  return allocateFreePort();
}

function startDevServer(port) {
  // `rutilus dev` prepares `.rutilus/` and forwards args to `cf dev`, which
  // delegates to Vite. `--` keeps Vite flags (`--port`, `--strictPort`) intact.
  const child = spawn(
    "bundle",
    [
      "exec",
      "rutilus",
      "dev",
      "--",
      "--port",
      String(port),
      "--strictPort",
      "--host",
      "127.0.0.1",
    ],
    {
      cwd: repoRoot,
      detached: true,
      stdio: ["ignore", "pipe", "pipe"],
      env: process.env,
    }
  );

  let stdout = "";
  let stderr = "";
  child.stdout.setEncoding("utf8");
  child.stderr.setEncoding("utf8");
  child.stdout.on("data", (chunk) => {
    stdout += chunk;
  });
  child.stderr.on("data", (chunk) => {
    stderr += chunk;
  });

  const state = {
    child,
    spawnError: null,
    exited: false,
    logs() {
      return { stdout, stderr };
    },
  };

  child.once("error", (err) => {
    state.spawnError = err;
  });
  child.once("exit", () => {
    state.exited = true;
  });

  return state;
}

function formatLogs(state) {
  const { stdout, stderr } = state.logs();
  const parts = [];
  if (stdout.trim()) parts.push(`stdout:\n${stdout.trim()}`);
  if (stderr.trim()) parts.push(`stderr:\n${stderr.trim()}`);
  return parts.length > 0 ? `\n${parts.join("\n")}` : "";
}

async function waitUntilReachable(state, url) {
  const deadline = Date.now() + READY_TIMEOUT_MS;
  let lastError = "no response yet";

  while (Date.now() < deadline) {
    if (state.spawnError) {
      throw new Error(`Failed to start dev server: ${state.spawnError.message}`);
    }
    if (state.exited) {
      throw new Error(
        `Dev server exited before becoming reachable (code ${state.child.exitCode})${formatLogs(state)}`
      );
    }

    const remaining = Math.max(1, deadline - Date.now());
    try {
      // The first request also pays CRuby WASM cold-boot cost (~20–45s).
      const response = await fetch(url, {
        headers: { "x-user-email": "ci@example.test" },
        signal: AbortSignal.timeout(Math.min(REQUEST_TIMEOUT_MS, remaining)),
      });
      if (response.status > 0) {
        return;
      }
    } catch (err) {
      lastError = err instanceof Error ? err.message : String(err);
    }

    await sleep(POLL_INTERVAL_MS);
  }

  throw new Error(
    `Timed out after ${READY_TIMEOUT_MS}ms waiting for ${url}: ${lastError}${formatLogs(state)}`
  );
}

function contentType(response) {
  return response.headers.get("content-type") ?? "";
}

async function fetchWithTimeout(url, init = {}) {
  return fetch(url, {
    redirect: "manual",
    ...init,
    signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
  });
}

async function assertLiveContract(baseUrl) {
  {
    const response = await fetchWithTimeout(`${baseUrl}/`, {
      headers: { "x-user-email": "ci@example.test" },
    });
    assert.equal(response.status, 200, "GET / expected status 200");
    assert.ok(
      contentType(response).includes("application/json"),
      `GET / expected application/json content-type, got ${contentType(response)}`
    );
    assert.equal(response.headers.get("x-content-type-options"), "nosniff");
    assert.equal(response.headers.get("x-frame-options"), "DENY");

    const body = await response.json();
    assert.equal(body.framework, "Rutilus");
    assert.equal(body.user, "ci@example.test");
    assert.ok(
      typeof body.version === "string" && body.version.length > 0,
      "GET / expected a non-empty version"
    );
    assert.ok(
      typeof body.ruby_version === "string" && body.ruby_version.length > 0,
      "GET / expected a non-empty ruby_version"
    );
    console.log("PASS GET /");
  }

  {
    const response = await fetchWithTimeout(`${baseUrl}/`, { method: "HEAD" });
    assert.equal(response.status, 200, "HEAD / expected status 200");
    const text = await response.text();
    assert.equal(text, "", "HEAD / expected an empty response body");
    console.log("PASS HEAD /");
  }

  {
    const response = await fetchWithTimeout(`${baseUrl}/hello/ci-runner`);
    assert.equal(response.status, 200, "GET /hello/ci-runner expected status 200");
    assert.ok(
      contentType(response).includes("text/html"),
      `GET /hello/ci-runner expected text/html content-type, got ${contentType(response)}`
    );
    const text = await response.text();
    assert.ok(
      text.includes("<h1>Hello, ci-runner!</h1>"),
      `GET /hello/ci-runner body missing greeting: ${text}`
    );
    console.log("PASS GET /hello/ci-runner");
  }

  {
    const response = await fetchWithTimeout(`${baseUrl}/does-not-exist`);
    assert.equal(response.status, 404, "GET /does-not-exist expected status 404");
    assert.equal(response.headers.get("x-content-type-options"), "nosniff");
    console.log("PASS GET /does-not-exist");
  }
}

function signalProcessTree(pid, signal) {
  // detached:true makes the child a process-group leader on POSIX.
  try {
    process.kill(-pid, signal);
    return;
  } catch (err) {
    if (err && err.code === "ESRCH") {
      return;
    }
  }

  try {
    process.kill(pid, signal);
  } catch (err) {
    if (!err || err.code !== "ESRCH") {
      throw err;
    }
  }
}

async function stopDevServer(state) {
  const child = state?.child;
  if (!child?.pid) {
    return;
  }

  const pid = child.pid;
  const exited = new Promise((resolve) => {
    if (state.exited || child.exitCode !== null) {
      resolve();
      return;
    }
    child.once("exit", resolve);
  });

  signalProcessTree(pid, "SIGTERM");

  const timedOut = await Promise.race([
    exited.then(() => false),
    sleep(KILL_GRACE_MS).then(() => true),
  ]);

  if (timedOut) {
    signalProcessTree(pid, "SIGKILL");
    await Promise.race([exited, sleep(2_000)]);
  }
}

async function main() {
  const port = await resolvePort();
  const baseUrl = `http://127.0.0.1:${port}`;
  console.log(`Starting workerd smoke test at ${baseUrl}/`);

  const state = startDevServer(port);
  let cleanupPromise = null;
  const cleanup = () => {
    cleanupPromise ??= stopDevServer(state);
    return cleanupPromise;
  };

  // Stop the detached dev server process group on Ctrl+C / SIGTERM.
  const onSignal = (signal) => {
    console.error(`Received ${signal}; stopping workerd dev server`);
    cleanup().finally(() => {
      process.exit(signal === "SIGINT" ? 130 : 143);
    });
  };
  process.once("SIGINT", onSignal);
  process.once("SIGTERM", onSignal);

  try {
    await waitUntilReachable(state, `${baseUrl}/`);
    console.log(`Server reachable at ${baseUrl}/`);
    await assertLiveContract(baseUrl);
    console.log("workerd smoke test passed");
  } finally {
    process.off("SIGINT", onSignal);
    process.off("SIGTERM", onSignal);
    await cleanup();
  }
}

main().then(
  () => {
    process.exit(0);
  },
  (err) => {
    console.error("workerd smoke test failed");
    if (err instanceof Error) {
      console.error(err.stack ?? err.message);
    } else {
      console.error(err);
    }
    process.exit(1);
  }
);
