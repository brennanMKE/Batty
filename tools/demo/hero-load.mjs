// hero-load.mjs: a bounded CPU load for the hero screenshot's System Metrics Pane (#1031).
//
// Starts one worker process per duty cycle below, so the values System Metrics
// shows are real and the cores differ. Every process ends by itself after
// 15 minutes, or when the Pane it runs in closes. Demo VM only.

import { fork } from "node:child_process";
import { fileURLToPath } from "node:url";

const DUTY_PERCENT = [90, 65, 45, 30];
const PERIOD_MS = 400;
const LIFETIME_MS = 15 * 60 * 1000;

if (process.argv[2]) {
  const busyMs = (PERIOD_MS * Number(process.argv[2])) / 100;
  process.on("disconnect", () => process.exit(0));
  setTimeout(() => process.exit(0), LIFETIME_MS);
  setInterval(() => {
    const end = Date.now() + busyMs;
    while (Date.now() < end) Math.sqrt(Math.random());
  }, PERIOD_MS);
} else {
  const workers = DUTY_PERCENT.map((duty) => fork(fileURLToPath(import.meta.url), [String(duty)]));
  const stop = () => {
    for (const worker of workers) worker.kill();
    process.exit(0);
  };
  for (const signal of ["SIGHUP", "SIGINT", "SIGTERM"]) process.on(signal, stop);
  setTimeout(stop, LIFETIME_MS);
  console.log("load running");
}
