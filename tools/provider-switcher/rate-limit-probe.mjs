import { spawn } from "node:child_process";

const [codexExe, codexHome, timeoutRaw = "15000"] = process.argv.slice(2);
const timeoutMs = Number.parseInt(timeoutRaw, 10);

if (!codexExe || !codexHome || !Number.isFinite(timeoutMs)) {
  process.stdout.write(
    JSON.stringify({
      ok: false,
      error: "usage: rate-limit-probe.mjs <codex-exe> <codex-home> [timeout-ms]",
    }),
  );
  process.exit(2);
}

const child = spawn(codexExe, ["app-server", "--stdio"], {
  env: { ...process.env, CODEX_HOME: codexHome },
  stdio: ["pipe", "pipe", "pipe"],
  windowsHide: true,
});

let stdoutBuffer = "";
let stderrBuffer = "";
let finished = false;

function send(message) {
  child.stdin.write(`${JSON.stringify(message)}\n`, "utf8");
}

function finish(payload, exitCode = 0) {
  if (finished) {
    return;
  }
  finished = true;
  clearTimeout(timer);
  process.stdout.write(JSON.stringify(payload));
  child.stdin.end();
  child.kill();
  process.exitCode = exitCode;
}

child.stderr.setEncoding("utf8");
child.stderr.on("data", (chunk) => {
  stderrBuffer = `${stderrBuffer}${chunk}`.slice(-4000);
});

child.stdout.setEncoding("utf8");
child.stdout.on("data", (chunk) => {
  stdoutBuffer += chunk;
  while (true) {
    const newline = stdoutBuffer.indexOf("\n");
    if (newline < 0) {
      break;
    }

    const line = stdoutBuffer.slice(0, newline).trim();
    stdoutBuffer = stdoutBuffer.slice(newline + 1);
    if (!line) {
      continue;
    }

    let message;
    try {
      message = JSON.parse(line);
    } catch {
      continue;
    }

    if (message.id === 0 && message.result) {
      send({ method: "initialized" });
      send({ method: "account/rateLimits/read", id: 7 });
      continue;
    }

    if (message.id === 7) {
      if (message.error) {
        finish({ ok: false, error: JSON.stringify(message.error) }, 1);
      } else {
        finish({ ok: true, result: message.result });
      }
    }
  }
});

child.on("error", (error) => {
  finish({ ok: false, error: error.message }, 1);
});

child.on("exit", (code) => {
  if (!finished) {
    finish(
      {
        ok: false,
        error: stderrBuffer || `app-server exited before rate-limit response (${code})`,
      },
      1,
    );
  }
});

const timer = setTimeout(() => {
  finish(
    {
      ok: false,
      error: stderrBuffer || `rate-limit probe timed out after ${timeoutMs}ms`,
    },
    1,
  );
}, timeoutMs);

send({
  method: "initialize",
  id: 0,
  params: {
    clientInfo: {
      name: "codex_provider_switcher",
      title: "Codex Provider Switcher",
      version: "0.1.0",
    },
  },
});
