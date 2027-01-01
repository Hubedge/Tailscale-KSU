import {
  ArrowLeft,
  Circle,
  Copy,
  createIcons,
  ExternalLink,
  Power,
  PowerOff,
  RefreshCw,
  RotateCw,
  ScrollText,
} from "lucide";
import { toast } from "kernelsu";
import { runAction, type CommandResult, type ModuleAction } from "./api";
import { canRequestPanel, parseRuntimeStatus, type RuntimeStatus } from "./model";
import { renderDashboard, renderLogs, renderMessage, renderEngineUpdate } from "./render";
import { parseEngineStatus } from './engine';
import "./styles.css";

const applicationRoot = document.querySelector<HTMLElement>("#app");
if (!applicationRoot) throw new Error("Missing application root");
const root: HTMLElement = applicationRoot;

let currentStatus: RuntimeStatus | null = null;
let busy = false;
const idleDisabled = new WeakMap<HTMLButtonElement, boolean>();

function drawIcons(): void {
  createIcons({
    icons: { ArrowLeft, Circle, Copy, ExternalLink, Power, PowerOff, RefreshCw, RotateCw, ScrollText },
    attrs: { "stroke-width": 2, width: 18, height: 18 },
  });
}

function setBusy(value: boolean): void {
  busy = value;
  root.querySelectorAll<HTMLButtonElement>("button").forEach((button) => {
    if (value) {
      if (!idleDisabled.has(button)) idleDisabled.set(button, button.disabled);
      button.disabled = true;
    } else if (idleDisabled.has(button)) {
      button.disabled = idleDisabled.get(button)!;
      idleDisabled.delete(button);
    }
  });
  root.setAttribute("aria-busy", String(value));
}

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

function announce(message: string, isError = false): void {
  root.querySelector(".notice[role]")?.remove();
  const notice = document.createElement("p");
  notice.className = "notice";
  notice.setAttribute("role", isError ? "alert" : "status");
  notice.textContent = message;
  root.querySelector("header")?.after(notice);
}

function commandError({ exitCode, stderr, stdout }: CommandResult): string {
  return exitCode === 0 ? "" : stderr.trim() || stdout.trim() || `命令失败 (${exitCode})`;
}

async function execute(action: ModuleAction): Promise<string> {
  const result = await runAction(action);
  const failure = commandError(result);
  if (failure) throw new Error(failure);
  return result.stdout;
}

function showDashboard(status: RuntimeStatus): void {
  currentStatus = status;
  renderDashboard(root, currentStatus);
  drawIcons();
}

async function readStatus(): Promise<RuntimeStatus> {
  return parseRuntimeStatus(await execute("status-json"));
}

async function openPanel(): Promise<void> {
  let status = await readStatus();
  if (canRequestPanel(status) && status.components.web === "stopped") {
    await execute("web-restart");
    status = await readStatus();
  }
  if (!canRequestPanel(status) || status.components.web !== "running") {
    showDashboard(status);
    throw new Error("无法确认本地面板可用，请检查服务状态和诊断");
  }
  window.location.href = status.panelURL;
}

async function handleAction(action: string): Promise<void> {
  if (busy) return;
  if (action === 'engine-apply' && !window.confirm('应用已校验的 Tailscale 引擎？服务会短暂重启，登录与配置保留。')) return;
  setBusy(true);
  announce("处理中");
  try {
    switch (action) {
      case 'engine-page':
      case 'engine-status':
      case 'engine-check':
      case 'engine-prepare':
      case 'engine-apply': {
        const command = action === 'engine-page' ? 'engine-status' : action;
        announce(action === 'engine-prepare' ? '正在下载并校验，当前服务继续运行…' : '处理中');
        const engine = parseEngineStatus(await execute(command));
        renderEngineUpdate(root, engine);
        drawIcons();
        break;
      }
      case "refresh":
      case "back":
        showDashboard(await readStatus());
        break;
      case "logs":
      case "refresh-logs":
        renderLogs(root, await execute("logs"));
        drawIcons();
        break;
      case "copy-ip":
        if (currentStatus?.ipv4) {
          await navigator.clipboard.writeText(currentStatus.ipv4);
          announce("Tailscale IP 已复制");
          toast("Tailscale IP 已复制");
        }
        break;
      case "open-panel":
        await openPanel();
        break;
      case "enable":
      case "disable":
      case "restart": {
        // The manager flag can change before startup or shutdown fails.
        const failure = commandError(await runAction(action));
        const status = await readStatus().catch((error) => {
          throw new Error(`${failure} 刷新失败（${errorMessage(error)}），仍显示上次状态，请手动刷新。`.trim());
        });
        showDashboard(status);
        if (failure) announce(failure, true);
        break;
      }
    }
  } catch (error) {
    if (!currentStatus) {
      renderMessage(root, "状态不可用", errorMessage(error));
      drawIcons();
    }
    announce(errorMessage(error), true);
  } finally {
    setBusy(false);
  }
}

root.addEventListener("click", (event) => {
  const button = (event.target as Element).closest<HTMLButtonElement>("button[data-action]");
  if (button?.dataset.action) void handleAction(button.dataset.action);
});

renderMessage(root, "正在读取状态", "请稍候");
drawIcons();
void handleAction("refresh");
