"""Merge reviewed PRs using only GitHub metadata and code from main."""
import json
import os
import re
import subprocess
from pathlib import Path

BOT = "BOT_kgDOC98s_g"  # chatgpt-codex-connector
QUERY = """
query($owner:String!, $name:String!, $number:Int!) {
  repository(owner:$owner, name:$name) {
    pullRequest(number:$number) {
      state isDraft baseRefName headRefOid headRefName isCrossRepository
      mergeStateStatus reviewDecision author { login }
      latestReviews(first:100) { nodes { state } pageInfo { hasNextPage } }
      comments(last:100) {
        nodes { body author { ... on Bot { id } } editor { ... on Bot { id } } }
      }
    }
  }
}
"""


def reviewed(comments, sha):
    # The summary is edited in place. Ignore free-form receipts and reactions.
    for comment in reversed(comments):
        if (comment["author"] or {}).get("id") != BOT:
            continue
        if not comment["body"].startswith("<!-- codex-pull-request-review-summary -->"):
            continue
        if comment["editor"] is not None and comment["editor"].get("id") != BOT:
            return False
        match = re.search(r"^<!-- codex-review-state:v1 (.+) -->$", comment["body"], re.M)
        if not match:
            return False
        state = json.loads(match[1])
        code = state["code_review"]
        security = state["security_review"]

        def clean(review):
            return (review["commit_sha"] == sha and review["status"] == "completed"
                    and review["has_any_findings"] is False
                    and review["has_unresolved_findings"] is False)

        return clean(code) and (security["commit_sha"] is None or clean(security))
    return False


def generated(pr):
    return (not pr["isCrossRepository"] and pr["headRefName"] == "automation/nvidia-vgpu"
            and pr["author"] == {"login": "github-actions"})


def eligible(pr):
    reviews = pr["latestReviews"]
    return (pr["state"] == "OPEN" and not pr["isDraft"] and pr["baseRefName"] == "main"
            and (pr["mergeStateStatus"] == "CLEAN"
                 or (generated(pr) and pr["mergeStateStatus"] == "UNSTABLE"))
            and pr["reviewDecision"] in (None, "APPROVED")
            and not reviews["pageInfo"]["hasNextPage"]
            and not any(r["state"] == "CHANGES_REQUESTED" for r in reviews["nodes"])
            and reviewed(pr["comments"]["nodes"], pr["headRefOid"]))


def green_run(pr, runs):
    event = "workflow_dispatch" if generated(pr) else "pull_request"
    for run in runs:  # GitHub returns newest first. Never fall back to older green runs.
        if (run["event"] == event and run["head_sha"] == pr["headRefOid"]
                and run["head_branch"] == pr["headRefName"]):
            if run["conclusion"] == "success":
                return run["id"]
            break
    return None


def api(*args):
    return json.loads(subprocess.check_output(["gh", "api", *args]))


def jobs_passed(jobs):
    required = {"shellcheck", "data", "tests (debian:bullseye)",
                "tests (debian:bookworm)", "tests (debian:trixie)"}
    return (jobs["total_count"] == len(jobs["jobs"])
            and all(j["conclusion"] == "success" for j in jobs["jobs"])
            and required <= {j["name"] for j in jobs["jobs"]})


def main():
    repo = os.environ["GITHUB_REPOSITORY"]
    owner, name = repo.split("/")
    root = f"repos/{repo}"
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    trigger = os.environ["GITHUB_EVENT_NAME"]
    if trigger == "issue_comment":
        numbers = [event["issue"]["number"]]
    else:
        sha = event.get("workflow_run", {}).get("head_sha")
        numbers = [p["number"] for p in api(f"{root}/pulls?base=main&state=open&per_page=100")
                   if not sha or p["head"]["sha"] == sha]

    for number in numbers:
        result = api("graphql", "-f", f"query={QUERY}", "-f", f"owner={owner}",
                     "-f", f"name={name}", "-F", f"number={number}")
        pr = result["data"]["repository"]["pullRequest"]
        if not eligible(pr):
            print(f"#{number}: waiting for a mergeable PR and clean Codex review")
            continue
        sha = pr["headRefOid"]
        runs = api(f"{root}/actions/workflows/ci.yml/runs?head_sha={sha}&per_page=100")
        run = green_run(pr, runs["workflow_runs"])
        if not run:
            print(f"#{number}: waiting for CI on {sha}")
            continue
        jobs = api(f"{root}/actions/runs/{run}/jobs?per_page=100")
        if not jobs_passed(jobs):
            print(f"#{number}: missing successful CI jobs")
            continue
        print(f"#{number}: clean Codex review and CI on {sha}")
        if trigger == "workflow_dispatch":
            continue
        merged = api("-X", "PUT", f"{root}/pulls/{number}/merge", "-f", f"sha={sha}",
                     "-f", "merge_method=squash")
        if not merged["merged"]:
            raise RuntimeError("GitHub declined the merge")
        print(f"#{number}: merged as {merged['sha']}")
        # A merge made by GITHUB_TOKEN does not fire push workflows.
        files = api(f"{root}/pulls/{number}/files?per_page=100")
        paths = {f[key] for f in files for key in ("filename", "previous_filename") if key in f}
        workflows = ["ci.yml"]
        for candidate in ("pages.yml", "gpu-audit.yml"):
            # Reuse the repository's literal paths and directory/** filters.
            config = Path(".github/workflows", candidate).read_text()
            filters = re.findall(r"^      - (\S+)$", config.split("permissions:")[0], re.M)
            if len(files) == 100 or any(path == pattern if not pattern.endswith("/**")
                                        else path.startswith(pattern[:-2])
                                        for pattern in filters for path in paths):
                workflows.append(candidate)
        for workflow in workflows:
            subprocess.run(["gh", "workflow", "run", workflow, "--ref", "main"], check=True)


if __name__ == "__main__":
    main()
