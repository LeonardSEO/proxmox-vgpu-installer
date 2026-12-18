import json
import unittest

from codex_merge import BOT, eligible, green_run, jobs_passed


class MergeTest(unittest.TestCase):
    def setUp(self):
        self.code = dict(commit_sha="abc", status="completed", has_any_findings=False,
                         has_unresolved_findings=False)
        self.comment = dict(author={"id": BOT}, editor={"id": BOT})
        self.summary()
        self.pr = dict(state="OPEN", isDraft=False, baseRefName="main", headRefOid="abc",
                       headRefName="feature", isCrossRepository=True, mergeStateStatus="CLEAN",
                       reviewDecision=None, latestReviews=dict(nodes=[], pageInfo=dict(hasNextPage=False)),
                       comments=dict(nodes=[self.comment]))
        self.run = dict(id=1, head_sha="abc", head_branch="feature",
                        event="pull_request", conclusion="success")

    def summary(self, security=None):
        state = dict(code_review=self.code, security_review=security or dict(commit_sha=None))
        self.comment["body"] = ("<!-- codex-pull-request-review-summary -->\n"
                                f"<!-- codex-review-state:v1 {json.dumps(state)} -->")

    def test_ready_clean_pr(self):
        self.assertTrue(eligible(self.pr))
        self.assertEqual(green_run(self.pr, [self.run]), 1)

    def test_author_and_editor(self):
        for key in ("author", "editor"):
            with self.subTest(key=key):
                fake = dict(self.comment, **{key: {"id": "someone-else"}})
                self.assertFalse(eligible(dict(self.pr, comments=dict(nodes=[fake]))))

    def test_stale_pending_or_flagged(self):
        for change in (dict(commit_sha="old"), dict(status="running"),
                       dict(has_any_findings=True), dict(has_unresolved_findings=None)):
            original = self.code
            self.code = dict(original, **change)
            self.summary()
            self.assertFalse(eligible(self.pr))
            self.code = original
        self.summary(dict(self.code, has_any_findings=True))
        self.assertFalse(eligible(self.pr))
        self.comment["body"] = "Codex Review: Didn't find any major issues."
        self.assertFalse(eligible(self.pr))

    def test_draft_closed_wrong_base_or_blocked(self):
        for change in (dict(isDraft=True), dict(state="MERGED"), dict(baseRefName="dev"),
                       dict(mergeStateStatus="BLOCKED"), dict(reviewDecision="CHANGES_REQUESTED")):
            self.assertFalse(eligible(dict(self.pr, **change)))
        self.pr["latestReviews"]["nodes"].append(dict(state="CHANGES_REQUESTED"))
        self.assertFalse(eligible(self.pr))

    def test_no_old_or_wrong_ci(self):
        for change in (dict(head_sha="old"), dict(event="push"), dict(head_branch="other")):
            self.assertIsNone(green_run(self.pr, [dict(self.run, **change)]))
        for conclusion in ("failure", None, "cancelled"):
            self.assertIsNone(green_run(self.pr, [dict(self.run, conclusion=conclusion), self.run]))

    def test_only_generated_branch_accepts_dispatch(self):
        branch = "automation/nvidia-vgpu"
        self.pr.update(headRefName=branch, author=dict(login="github-actions"))
        self.run.update(head_branch=branch, event="workflow_dispatch")
        self.assertIsNone(green_run(self.pr, [self.run]))
        self.pr.update(isCrossRepository=False, mergeStateStatus="UNSTABLE")
        self.assertTrue(eligible(self.pr))
        self.assertEqual(green_run(self.pr, [self.run]), 1)

    def test_missing_or_skipped_jobs(self):
        jobs = [dict(name=name, conclusion="success") for name in
                ("shellcheck", "data", "tests (debian:bullseye)", "tests (debian:bookworm)",
                 "tests (debian:trixie)")]
        self.assertTrue(jobs_passed(dict(total_count=5, jobs=jobs)))
        self.assertFalse(jobs_passed(dict(total_count=4, jobs=jobs[1:])))
        jobs[0]["conclusion"] = "skipped"
        self.assertFalse(jobs_passed(dict(total_count=5, jobs=jobs)))
