const OWNER = "messaoud57dz";
const REPO = "smart-alert-hunter";
const WORKFLOW = "monitor-alerts.yml";
const BRANCH = "main";
const MAX_AGE_MINUTES = 8;

async function githubRequest(path, env, options = {}) {
  return fetch(`https://api.github.com${path}`, {
    ...options,
    headers: {
      Accept: "application/vnd.github+json",
      Authorization: `Bearer ${env.GITHUB_TOKEN}`,
      "User-Agent": "Smart-Alert-Hunter-Backup-Worker",
      "X-GitHub-Api-Version": "2022-11-28",
      "Content-Type": "application/json",
      ...options.headers
    }
  });
}

async function checkAndRecover(env) {
  if (!env.GITHUB_TOKEN) {
    throw new Error("GITHUB_TOKEN is missing");
  }

  const base = `/repos/${OWNER}/${REPO}/actions/workflows/${WORKFLOW}`;
  const response = await githubRequest(
    `${base}/runs?branch=${BRANCH}&per_page=10`,
    env
  );

  if (!response.ok) {
    const details = await response.text();
    throw new Error(`GitHub check failed: ${response.status}: ${details}`);
  }

  const data = await response.json();
  const runs = data.workflow_runs || [];
  const now = Date.now();

  const activeRun = runs.find(run =>
    run.status === "queued" || run.status === "in_progress"
  );

  if (activeRun) {
    const age = (now - Date.parse(activeRun.created_at)) / 60000;
    if (age < 15) {
      console.log("GitHub monitor is already active.");
      return;
    }
  }

  const latest = runs[0];
  if (latest) {
    const age = (now - Date.parse(latest.created_at)) / 60000;
    if (age < MAX_AGE_MINUTES) {
      console.log("Recent GitHub run found. No backup needed.");
      return;
    }
  }

  const dispatch = await githubRequest(`${base}/dispatches`, env, {
    method: "POST",
    body: JSON.stringify({ ref: BRANCH })
  });

  if (!dispatch.ok) {
    const details = await dispatch.text();
    throw new Error(`GitHub dispatch failed: ${dispatch.status}: ${details}`);
  }

  console.log("Backup trigger sent to GitHub.");
}

export default {
  async fetch() {
    return new Response("Smart Alert Hunter backup is active.");
  },

  async scheduled(event, env, ctx) {
    ctx.waitUntil(checkAndRecover(env));
  }
};
