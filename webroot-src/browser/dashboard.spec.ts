import { expect, test, type Page } from "@playwright/test";
import running from "../src/fixtures/running.json" with { type: "json" };
import degraded from "../src/fixtures/degraded.json" with { type: "json" };
import needsLogin from "../src/fixtures/needs-login.json" with { type: "json" };
import migration from "../src/fixtures/migration-required.json" with { type: "json" };

interface Fixture {
  status: unknown;
  commands: string[];
  failures: Record<string, string>;
  prepared: boolean;
}
declare global { interface Window { __kst: Fixture; __kstRecordAction?: (action: string) => Promise<void> } }

async function mockBridge(page: Page, status: unknown, afterWebStart: unknown = running) {
  await page.addInitScript(({ status, running, afterWebStart }) => {
    const fixture: Fixture = { status, commands: [], failures: {}, prepared: false };
    window.__kst = fixture;
    Object.defineProperty(window, "ksu", { value: {
      exec(command: string, _options: string, callbackName: string) {
        const action = command.split(" ").at(-1)!;
        fixture.commands.push(action);
        void window.__kstRecordAction?.(action);
        let output = "done";
        if (action === "status-json") output = JSON.stringify(fixture.status);
        if (action === 'engine-status') output = '{"current":"1.104.2","latest":"","staged":""}';
        if (action === 'engine-check') output = '{"current":"1.104.2","latest":"1.106.0","staged":""}';
        if (action === 'engine-prepare' || (action === 'engine-status' && fixture.prepared)) output = '{"current":"1.104.2","latest":"1.106.0","staged":"1.106.0"}';
        if (action === 'engine-apply') output = '{"current":"1.106.0","latest":"1.106.0","staged":""}';
        if (action === "logs") output = '<script>bad()</script>\nfixture log line';
        if (action === "migrate-legacy") fixture.status = {
          ...running, lifecycle: "stopped", tailscale: null, prefs: null,
          components: { inotifyd: "running", daemon: "stopped", dataPlane: "stopped", web: "stopped" },
          diagnostics: [{ code: "migration-awaiting-enable", severity: "info", message: "Migrated identity is preserved; explicit enable or start is required" }],
        };
        if (action === "enable") fixture.status = running;
        if (action === "web-restart") fixture.status = afterWebStart;
        const error = fixture.failures[action];
        setTimeout(() => {
          const callback = (window as unknown as Record<string, (code: number, stdout: string, stderr: string) => void>)[callbackName];
          callback?.(error ? 1 : 0, error ? "" : output, error ?? "");
        }, 10);
      },
      toast() {},
    } });
  }, { status, running, afterWebStart });
  await page.goto("/");
  await expect(page.locator("#app")).toHaveAttribute("aria-busy", "false");
}

async function checkLayout(page: Page) {
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  expect(await page.locator("button").evaluateAll((buttons) => buttons.every((button) => {
    const box = button.getBoundingClientRect();
    return box.width >= 44 && box.height >= 44 && button.scrollWidth <= button.clientWidth + 1;
  }))).toBe(true);
  await expect(page.locator("i[data-lucide]")).toHaveCount(0);
}

test("dashboard layouts", { tag: "@layout" }, async ({ page }, info) => {
  const errors: string[] = [];
  page.on("pageerror", (error) => errors.push(error.message));
  await mockBridge(page, running);
  await expect(page.getByRole("heading", { name: "Tailscale for KSU" })).toBeVisible();
  await expect(page.locator(".device-name")).toHaveText("pkx110");
  await checkLayout(page);
  await page.screenshot({ path: info.outputPath("running.png"), fullPage: true });

  await page.evaluate((status) => { window.__kst.status = status; }, degraded);
  await page.locator('[data-action="refresh"]').click();
  await expect(page.locator('[data-lifecycle="degraded"]')).toContainText("降级");
  await expect(page.getByText("Android 重启", { exact: false })).toBeVisible();
  await checkLayout(page);
  await page.screenshot({ path: info.outputPath("degraded.png"), fullPage: true });

  await page.evaluate((status) => { window.__kst.status = status; }, migration);
  await page.locator('[data-action="refresh"]').click();
  await expect(page.locator('[data-action="migrate-legacy"]')).toBeVisible();
  await checkLayout(page);
  await page.screenshot({ path: info.outputPath("migration.png"), fullPage: true });
  expect(errors).toEqual([]);
});

test("logs and engine update layouts", { tag: "@layout" }, async ({ page }, info) => {
  await mockBridge(page, running);
  await page.locator('[data-action="logs"]').click();
  await expect(page.locator("pre")).toBeVisible();
  await page.evaluate(() => { window.__kst.failures.logs = "logs failed"; });
  await page.locator('[data-action="refresh-logs"]').click();
  await expect(page.getByRole("alert")).toContainText("logs failed");
  await checkLayout(page);
  await page.screenshot({ path: info.outputPath("logs-error.png"), fullPage: true });
  await page.locator('[data-action="back"]').click();
  await page.evaluate(() => { window.__kst.prepared = true; });
  await page.locator('[data-action="engine-page"]').click();
  await expect(page.locator('[data-action="engine-apply"]')).toBeVisible();
  await checkLayout(page);
});

test("engine update requires explicit apply after download", async ({ page }) => {
  await mockBridge(page, running);
  await page.locator('[data-action="engine-page"]').click();
  await page.locator('[data-action="engine-check"]').click();
  await page.locator('[data-action="engine-prepare"]').click();
  await expect(page.locator('[data-action="engine-apply"]')).toBeVisible();
  expect(await page.evaluate(() => window.__kst.commands)).toEqual(["status-json", "engine-status", "engine-check", "engine-prepare"]);
  page.once("dialog", (dialog) => dialog.dismiss());
  await page.locator('[data-action="engine-apply"]').click();
  expect(await page.evaluate(() => window.__kst.commands)).not.toContain("engine-apply");
  page.once("dialog", (dialog) => dialog.accept());
  await page.locator('[data-action="engine-apply"]').click();
  await expect(page.locator('[data-action="engine-apply"]')).toHaveCount(0);
  await expect(page.getByText("重新下载并校验")).toBeVisible();
});

test("explicit migration waits for a separate enable", async ({ page }) => {
  await mockBridge(page, migration);
  page.once("dialog", (dialog) => dialog.dismiss());
  await page.locator('[data-action="migrate-legacy"]').click();
  expect(await page.evaluate(() => window.__kst.commands)).not.toContain("migrate-legacy");
  page.once("dialog", (dialog) => dialog.accept());
  await page.locator('[data-action="migrate-legacy"]').click();
  await expect(page.locator('[data-action="enable"]')).toBeEnabled();
  expect(await page.evaluate(() => window.__kst.commands)).toEqual(["status-json", "migrate-legacy", "status-json"]);
  await expect(page.locator('[data-action="open-panel"]')).toBeDisabled();
  await page.locator('[data-action="enable"]').click();
  await expect(page.locator('[data-lifecycle="running"]')).toBeVisible();
});

test("official panel navigation uses the newly verified loopback address", async ({ page }) => {
  await mockBridge(page, running);
  await page.evaluate((status) => { window.__kst.status = status; }, { ...running, webListen: "127.0.0.1:9099" });
  await page.route("http://127.0.0.1:9099/**", (route) => route.fulfill({ body: "Official panel fixture", contentType: "text/plain" }));
  await page.locator('[data-action="open-panel"]').click();
  await expect(page).toHaveURL("http://127.0.0.1:9099/");
});

test("on-demand login uses a single fresh status after starting the panel", async ({ page }) => {
  const commands: string[] = [];
  await page.exposeFunction("__kstRecordAction", (action: string) => { commands.push(action); });
  const idle = { ...needsLogin, webRequested: false, components: { ...needsLogin.components, web: "stopped" } };
  await mockBridge(page, idle, { ...needsLogin, webListen: "127.0.0.1:9099" });
  await expect(page.locator(".backend-state")).toContainText("NeedsLogin");
  await expect(page.locator('[data-state="idle"] .component-value')).toHaveText("按需启动");
  await page.route("http://127.0.0.1:9099/**", (route) => route.fulfill({ body: "Official panel fixture", contentType: "text/plain" }));
  await page.locator('[data-action="open-panel"]').click();
  await expect(page).toHaveURL("http://127.0.0.1:9099/");
  expect(commands).toEqual(["status-json", "status-json", "web-restart", "status-json"]);
});
