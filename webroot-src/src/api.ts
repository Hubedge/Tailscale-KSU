import { exec } from "kernelsu";

const TIMEOUT_SECONDS = {
  "status-json": 40,
  enable: 90,
  disable: 90,
  restart: 90,
  logs: 40,
  "web-restart": 90,
  "migrate-legacy": 90,
  "engine-status": 90,
  "engine-check": 90,
  "engine-prepare": 180,
  "engine-apply": 90,
} as const;

export type ModuleAction = keyof typeof TIMEOUT_SECONDS;

export interface CommandResult {
  stdout: string;
  stderr: string;
  exitCode: number;
}

const SERVICE = "/data/adb/modules/tailscale-ksu/control.sh";

export function commandFor(action: ModuleAction): string {
  if (typeof action !== "string" || !Object.hasOwn(TIMEOUT_SECONDS, action)) throw new Error("Unsupported action");
  // Leave time for the native callback after terminating a stalled shell command.
  const seconds = TIMEOUT_SECONDS[action] - 5;
  return `/data/adb/ksu/bin/busybox timeout -s KILL ${seconds} sh ${SERVICE} ${action}`;
}

export async function runAction(action: ModuleAction): Promise<CommandResult> {
  const command = commandFor(action);
  const seconds = TIMEOUT_SECONDS[action];
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    const expired = new Promise<never>((_, reject) => {
      timer = setTimeout(() => reject(new Error(`操作超时 (${seconds}s)，请刷新状态确认结果`)), seconds * 1_000);
    });
    const result = await Promise.race([exec(command), expired]);
    return {
      stdout: String(result.stdout ?? ""),
      stderr: String(result.stderr ?? ""),
      exitCode: Number(result.errno),
    };
  } finally {
    clearTimeout(timer);
  }
}
