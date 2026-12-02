// Before a job starts from a button: finished jobs' leftovers are cleared, and a job still
// running is only stopped after the user says so (it may be an MCP job from another computer).
import { buildState } from "$lib/stores/build.svelte";
import { deployState } from "$lib/stores/deploy.svelte";
import { confirmState } from "$lib/stores/confirm.svelte";
import { t } from "$lib/i18n/index.svelte";

const since = (iso: string | null) => (iso ? new Date(iso).toLocaleString() : "?");

export async function freeUp(): Promise<boolean> {
  const deploying = deployState.deployStatus === "activating" || deployState.deployStatus === "deploying";
  const running = buildState.buildStatus === "running";
  if (!deploying && deployState.deployingProjectId !== null) deployState.resetDeploy();
  if (!running && buildState.buildingProjectId !== null) buildState.resetBuild();
  if (!deploying && !running) return true;

  const what = deploying
    ? t("busy.deploy", { name: deployState.activeProject?.appName ?? "?", since: since(deployState.startedAt) })
    : t("busy.run", { name: buildState.selectedProject?.appName ?? "?", since: since(buildState.startedAt) });
  if (!(await confirmState.ask(t("busy.title"), what))) return false;

  if (deploying) await deployState.stopDeploy();
  else await buildState.stopBuild();
  // The stop ends the job asynchronously; the next one can start once the state is idle.
  for (let i = 0; i < 60 && (deployState.deployStatus === "deploying" || deployState.deployStatus === "activating" || buildState.buildStatus === "running"); i++) {
    await new Promise((r) => setTimeout(r, 500));
  }
  deployState.resetDeploy();
  buildState.resetBuild();
  return true;
}
