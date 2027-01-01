import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { exec, toast } from "kernelsu";
import running from "./fixtures/running.json";
import degraded from "./fixtures/degraded.json";
import stopped from "./fixtures/stopped.json";

vi.mock("kernelsu", () => ({ exec: vi.fn(), toast: vi.fn() }));
const result = (stdout: string, errno = 0) => ({ stdout, stderr: "", errno });
const button = (action: string) => document.querySelector<HTMLButtonElement>(`[data-action="${action}"]`)!;
const settled = async () => vi.waitFor(() => expect(document.querySelector("#app")?.getAttribute("aria-busy")).toBe("false"));

async function boot(data: unknown = running) {
  vi.mocked(exec).mockResolvedValue(result(JSON.stringify(data)));
  await import("./main");
  await settled();
}

beforeEach(() => {
  vi.resetModules();
  vi.resetAllMocks();
  document.body.innerHTML = '<main id="app"></main>';
});
afterEach(() => { vi.useRealTimers(); vi.restoreAllMocks(); });

describe("dashboard actions", () => {
  it("restores valid buttons after a failing command without losing the dashboard", async () => {
    await boot(degraded);
    vi.mocked(exec).mockResolvedValueOnce(result('<img src=x onerror="bad()"> restart failed', 1));
    button("restart").click();
    await settled();
    expect(document.querySelector('[role="alert"]')?.textContent).toContain("restart failed");
    expect(document.querySelector("img")).toBeNull();
    expect(document.body.textContent).toContain("Android 重启");
    expect(button("restart")?.disabled).toBe(false);
    expect(button("refresh")?.disabled).toBe(false);
    expect(button("copy-ip")?.disabled).toBe(false);
  });

  it("keeps intrinsic disabled controls disabled after failure", async () => {
    await boot(stopped);
    vi.mocked(exec).mockResolvedValueOnce(result("enable failed", 1));
    button("enable").click();
    await settled();
    expect(button("enable")?.disabled).toBe(false);
    expect(button("restart")?.disabled).toBe(true);
    expect(button("copy-ip")?.disabled).toBe(true);
  });

  it("catches clipboard rejection and retains working controls", async () => {
    await boot();
    Object.defineProperty(navigator, "clipboard", { configurable: true, value: { writeText: vi.fn().mockRejectedValue(new Error("clipboard denied")) } });
    button("copy-ip").click();
    await settled();
    await vi.waitFor(() => expect(document.querySelector('[role="alert"]')?.textContent).toContain("clipboard denied"));
    expect(button("copy-ip")?.disabled).toBe(false);
    expect(toast).not.toHaveBeenCalled();
  });

  it("shows logs as text and retains them when log refresh fails", async () => {
    await boot();
    vi.mocked(exec).mockResolvedValueOnce(result("<script>bad()</script>\nlog line"));
    button("logs").click();
    await settled();
    expect(document.querySelector("pre")?.textContent).toContain("<script>bad()</script>");
    expect(document.querySelector("script")).toBeNull();
    vi.mocked(exec).mockResolvedValueOnce(result("logs failed", 1));
    button("refresh-logs").click();
    await settled();
    expect(document.querySelector("pre")?.textContent).toContain("log line");
    expect(document.querySelector('[role="alert"]')?.textContent).toContain("logs failed");
    expect(button("refresh-logs")?.disabled).toBe(false);
    expect(button("back")?.disabled).toBe(false);
  });

  it("shows malformed status as an error with a usable retry", async () => {
    vi.mocked(exec).mockResolvedValue(result("not json"));
    await import("./main");
    await settled();
    expect(document.body.textContent).toContain("Invalid runtime status");
    expect(button("refresh").disabled).toBe(false);
  });

  it("recovers buttons after a mutation callback exceeds its deadline", async () => {
    await boot();
    vi.useFakeTimers();
    vi.mocked(exec).mockReturnValueOnce(new Promise(() => {}));
    button("restart").click();
    expect(button("refresh").disabled).toBe(true);
    await vi.advanceTimersByTimeAsync(90_000);
    expect(document.querySelector('[role="alert"]')?.textContent).toContain("超时");
    expect(button("restart")?.disabled).toBe(false);
  });

  it.each([
    ["panel ownership is unknown", { ...running, components: { ...running.components, web: "unknown" } }],
    ["the module is disabled", { ...running, enabled: false, lifecycle: "disabled" }],
    ["the daemon stopped", { ...running, components: { ...running.components, daemon: "stopped" } }],
  ] as const)("does not open or restart a cached panel when %s", async (_, status) => {
    await boot();
    vi.mocked(exec).mockResolvedValueOnce(result(JSON.stringify(status)));
    button("open-panel").click();
    await settled();
    expect(vi.mocked(exec).mock.calls.map(([command]) => command.split(" ").at(-1))).toEqual(["status-json", "status-json"]);
    expect(document.querySelector('[role="alert"]')?.textContent).toContain("面板");
    expect(button("open-panel").disabled).toBe(true);
  });

  it.each([
    ["stopped", degraded, false],
    ["unknown", { ...running, components: { ...running.components, web: "unknown" } }, true],
    ["disabled", { ...running, enabled: false, lifecycle: "disabled" }, true],
    ["missing its address", { ...running, webListen: undefined }, false],
  ] as const)("checks once and stays on the dashboard when the started panel is %s", async (_, status, disabled) => {
    await boot(degraded);
    vi.mocked(exec).mockResolvedValueOnce(result(JSON.stringify(degraded)))
      .mockResolvedValueOnce(result("web started"))
      .mockResolvedValueOnce(result(JSON.stringify(status)));
    button("open-panel").click();
    await settled();
    expect(vi.mocked(exec).mock.calls.map(([command]) => command.split(" ").at(-1))).toEqual([
      "status-json", "status-json", "web-restart", "status-json",
    ]);
    expect(document.querySelector('[role="alert"]')).not.toBeNull();
    expect(button("open-panel").disabled).toBe(disabled);
  });

  it("reports a panel startup failure without navigating or restarting the daemon", async () => {
    await boot(degraded);
    vi.mocked(exec).mockResolvedValueOnce(result(JSON.stringify(degraded)))
      .mockResolvedValueOnce(result("listener busy", 1));
    button("open-panel").click();
    await settled();
    expect(document.querySelector('[role="alert"]')?.textContent).toContain("listener busy");
    expect(vi.mocked(exec).mock.calls.map(([command]) => command.split(" ").at(-1))).toEqual([
      "status-json", "status-json", "web-restart",
    ]);
    expect(button("open-panel").disabled).toBe(false);
  });

  it("bounds the post-start status check when the callback never returns", async () => {
    await boot(degraded);
    vi.useFakeTimers();
    vi.mocked(exec).mockResolvedValueOnce(result(JSON.stringify(degraded)))
      .mockResolvedValueOnce(result("web started")).mockReturnValueOnce(new Promise(() => {}));
    button("open-panel").click();
    await vi.advanceTimersByTimeAsync(40_000);
    expect(document.querySelector('[role="alert"]')?.textContent).toContain("超时");
    expect(button("open-panel")?.disabled).toBe(false);
    expect(vi.mocked(exec).mock.calls).toHaveLength(4);
  });
});
