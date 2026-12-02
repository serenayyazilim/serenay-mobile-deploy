import { invoke } from "@tauri-apps/api/core";
import { listen, type UnlistenFn } from "@tauri-apps/api/event";
import type { WorkspaceProject } from "$lib/stores/projects.svelte";
import { confirmState } from "$lib/stores/confirm.svelte";
import { t } from "$lib/i18n/index.svelte";
import { createLogFormatter } from "$lib/log-format";

export type BuildStatus = "idle" | "running" | "success" | "error";

export interface FlutterDevice {
  name: string;
  id: string;
  platform: string;
  type: string;
}

interface BuildEvent {
  type: "log" | "error" | "done";
  message?: string;
  success?: boolean;
}

class BuildState {
  buildingProjectId = $state<string | null>(null);
  buildLogs = $state<string[]>([]);
  buildStatus = $state<BuildStatus>("idle");
  deviceDialogOpen = $state(false);
  selectedProject = $state<WorkspaceProject | null>(null);

  errorDialogOpen = $state(false);
  errorTitle = $state("");
  errorLogs = $state<string[]>([]);

  logsDialogOpen = $state(false);
  jobId = $state<string | null>(null);
  isReloading = $state(false);
  isRestarting = $state(false);
  isStopping = $state(false);
  /** ISO times the run started and was last used (start, hot reload, hot restart); shown in the MCP status. */
  startedAt = $state<string | null>(null);
  lastActivityAt = $state<string | null>(null);
  private idleTimer: ReturnType<typeof setInterval> | null = null;
  /** A run nobody touched for this long is stopped, so a forgotten one doesn't stay open for days. */
  private readonly idleLimitMs = 6 * 60 * 60 * 1000;
  // Set by a stop pressed before `flutter_build_start` hands back a job ID (project still activating).
  private stopRequested = false;

  private autoCloseTimer: ReturnType<typeof setTimeout> | null = null;
  private readonly autoCloseDelayMs = 4000;

  private scheduleAutoClose() {
    if (this.autoCloseTimer) clearTimeout(this.autoCloseTimer);
    this.autoCloseTimer = setTimeout(() => this.resetBuild(), this.autoCloseDelayMs);
  }

  private touch() {
    this.lastActivityAt = new Date().toISOString();
    if (this.idleTimer) return;
    this.idleTimer = setInterval(() => {
      if (this.buildStatus !== "running") {
        clearInterval(this.idleTimer!);
        this.idleTimer = null;
      } else if (Date.now() - Date.parse(this.lastActivityAt ?? "") > this.idleLimitMs) {
        this.buildLogs = [...this.buildLogs, `💤 ${t("build.idleStopped", { hours: this.idleLimitMs / 3600000 })}`];
        this.stopBuild();
      }
    }, 60_000);
  }

  /** Closes the run's dialogs, so a stale one can't sit in front of the next job. */
  closeDialogs() {
    this.deviceDialogOpen = false;
    this.errorDialogOpen = false;
    this.logsDialogOpen = false;
  }

  handleBuildClick(project: WorkspaceProject) {
    this.selectedProject = project;
    this.deviceDialogOpen = true;
  }

  async handleDeviceSelect(workspacePath: string, device: FlutterDevice | null) {
    const project = this.selectedProject;
    if (!project || !workspacePath) return;

    const isFlutter = !project.kind || project.kind === "flutter";
    const hasSplashImage =
      !isFlutter || (await invoke<boolean>("project_check_splash_image", { workspacePath, projectId: project.id }).catch(() => true));
    if (!hasSplashImage) {
      const proceed = await confirmState.ask(t("build.splashWarningTitle"), t("build.splashWarningDescription", { name: project.appName }));
      if (!proceed) return;
    }

    if (this.autoCloseTimer) {
      clearTimeout(this.autoCloseTimer);
      this.autoCloseTimer = null;
    }
    this.buildingProjectId = project.id;
    this.buildStatus = "running";
    this.startedAt = new Date().toISOString();
    this.touch();
    this.buildLogs = [];
    this.jobId = null;
    this.stopRequested = false;

    let unlisten: UnlistenFn | null = null;

    try {
      this.buildLogs = [...this.buildLogs, `📁 ${t("build.activatingProject")}`];
      await invoke("project_activate", { workspacePath, projectId: project.id, backup: false });
      this.buildLogs = [...this.buildLogs, `✅ ${t("build.projectActivated")}`];
      if (this.stopRequested) {
        this.buildStatus = "success";
        this.buildLogs = [...this.buildLogs, "✅ App stopped"];
        this.scheduleAutoClose();
        return;
      }

      const jobId = await invoke<string>("flutter_build_start", {
        workspacePath,
        deviceId: device?.id || null,
        devicePlatform: device?.platform || null,
        projectId: project.id,
      });
      this.jobId = jobId;
      if (this.stopRequested) invoke("flutter_run_stop", { jobId }).catch(() => {});
      const pushLog = createLogFormatter();

      await new Promise<void>((resolve) => {
        listen<BuildEvent>(`flutter-build-event-${jobId}`, (event) => {
          const data = event.payload;
          if (data.type === "log") {
            pushLog(this.buildLogs, data.message || "");
          } else if (data.type === "error") {
            this.buildLogs = [...this.buildLogs, `❌ ${data.message}`];
          } else if (data.type === "done") {
            if (data.success) {
              this.buildStatus = "success";
              this.buildLogs = [...this.buildLogs, `✅ ${data.message}`];
              this.scheduleAutoClose();
            } else {
              this.buildStatus = "error";
              const newLogs = [...this.buildLogs, `❌ ${data.message}`];
              this.buildLogs = newLogs;
              this.errorTitle = t("build.buildError", { name: project.appName });
              this.errorLogs = newLogs;
              this.errorDialogOpen = true;
            }
            resolve();
          }
        }).then((fn) => (unlisten = fn));
      });
    } catch (error) {
      const errorMsg = error instanceof Error ? error.message : String(error);
      this.buildStatus = "error";
      const newLogs = [...this.buildLogs, `❌ ${errorMsg}`];
      this.buildLogs = newLogs;
      this.errorTitle = t("build.buildError", { name: project.appName });
      this.errorLogs = newLogs;
      this.errorDialogOpen = true;
    } finally {
      (unlisten as UnlistenFn | null)?.();
    }
  }

  resetBuild() {
    if (this.autoCloseTimer) {
      clearTimeout(this.autoCloseTimer);
      this.autoCloseTimer = null;
    }
    this.buildingProjectId = null;
    this.buildStatus = "idle";
    this.startedAt = null;
    this.buildLogs = [];
    this.selectedProject = null;
    this.logsDialogOpen = false;
    this.jobId = null;
  }

  openLogsDialog() {
    this.logsDialogOpen = true;
  }

  async hotReload() {
    if (!this.jobId || this.buildStatus !== "running" || this.isReloading) return;
    this.isReloading = true;
    this.touch();
    this.buildLogs = [...this.buildLogs, `🔄 ${t("build.hotReloadTriggered")}`];
    try {
      await invoke("flutter_run_hot_reload", { jobId: this.jobId, restart: false });
    } catch (error) {
      const errorMsg = error instanceof Error ? error.message : String(error);
      this.buildLogs = [...this.buildLogs, `❌ ${errorMsg}`];
    } finally {
      this.isReloading = false;
    }
  }

  async hotRestart() {
    if (!this.jobId || this.buildStatus !== "running" || this.isRestarting) return;
    this.isRestarting = true;
    this.touch();
    this.buildLogs = [...this.buildLogs, `🔁 ${t("build.hotRestartTriggered")}`];
    try {
      await invoke("flutter_run_hot_reload", { jobId: this.jobId, restart: true });
    } catch (error) {
      const errorMsg = error instanceof Error ? error.message : String(error);
      this.buildLogs = [...this.buildLogs, `❌ ${errorMsg}`];
    } finally {
      this.isRestarting = false;
    }
  }

  async stopBuild() {
    if (this.buildStatus !== "running" || this.isStopping) return;
    if (this.stopRequested) {
      // A second stop while no job ever started (activation hung): force-clear instead of waiting.
      if (!this.jobId) this.resetBuild();
      return;
    }
    this.stopRequested = true;
    this.buildLogs = [...this.buildLogs, `⏹️ ${t("build.stopTriggered")}`];
    if (!this.jobId) return; // still activating: handled once `project_activate` returns
    this.isStopping = true;
    try {
      await invoke("flutter_run_stop", { jobId: this.jobId });
    } catch (error) {
      const errorMsg = error instanceof Error ? error.message : String(error);
      this.buildLogs = [...this.buildLogs, `❌ ${errorMsg}`];
      // The backend no longer knows this job (it died before reporting "done"): nothing is left to
      // stop, and staying "running" would block every next run, so clear the stuck state.
      // Any other failure may leave the app running, so let the stop be pressed again.
      if (errorMsg.includes("App is not running")) this.resetBuild();
      else this.stopRequested = false;
    } finally {
      this.isStopping = false;
    }
  }

  closeErrorDialog() {
    this.errorDialogOpen = false;
  }
}

export const buildState = new BuildState();
