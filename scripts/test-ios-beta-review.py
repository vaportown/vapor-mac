#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

"""Offline TestFlight beta review scenarios. No Apple account or network needed."""

import contextlib
import io
from pathlib import Path
import runpy
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit

review = runpy.run_path(str(Path(__file__).with_name("ios-beta-review.py")))
Stop = review["Stop"]


class ReviewTests(unittest.TestCase):
    def test_new_ios_tags_and_previous_testflight_builds(self):
        project = 'MARKETING_VERSION: "1.2.3"\nCURRENT_PROJECT_VERSION: "32"\n'
        with patch("subprocess.run") as run, patch("subprocess.check_output", return_value=project):
            for tag in ("ios-v1.2.3", "v1.2.3"):
                self.assertEqual(review["release"](tag), ("1.2.3", "32"))
                run.assert_called_with(["git", "merge-base", "--is-ancestor", "refs/tags/" + tag, "HEAD"], check=True)
            for tag in ("ios-v1.2.4", "desktop-v1.2.3-2", "ios-v1.2", "ios-v1.2.3^", "main"):
                with self.assertRaises(Stop):
                    review["release"](tag)

    def setUp(self):
        self.build = dict(version="32", processingState="VALID", expired=False,
                          buildAudienceType="APP_STORE_ELIGIBLE")
        self.group = dict(name=review["GROUP"], hasAccessToAllBuilds=None,
                          publicLinkEnabled=False, isInternalGroup=False)
        self.exists = False
        self.members = []
        self.members_more = False
        self.indiv = []
        self.indiv_more = False
        self.attached = False
        self.detail = dict(externalBuildState="READY_FOR_BETA_SUBMISSION", autoNotifyEnabled=True)
        self.keep_auto_notify = False
        self.status = None
        self.null_submission = False
        self.null_detail = False
        self.notes = []
        self.writes = []
        self.contact = {key: "private" for key in review["CONTACT"]}
        self.break_after_submit = False
        self.other = False
        self.nested = False
        self.build_groups_total = None
        self.omit_included = False
        self.api = patch.dict(review["apple"], api=self.request)
        self.api.start()
        self.addCleanup(self.api.stop)

    def request(self, url, method, body, *, missing_ok, retry):
        path = urlsplit(url).path
        args = parse_qs(urlsplit(url).query)
        group = dict(id="group", attributes=self.group)
        if method != "GET":
            self.assertFalse(retry)
            self.writes.append(path)
            data = body["data"]
            if path == "/v1/betaGroups":
                self.assertEqual(data["relationships"]["app"]["data"], {"type": "apps", "id": "app"})
                self.assertEqual(data["attributes"], dict(name=review["GROUP"], isInternalGroup=False,
                                                          publicLinkEnabled=False))
                self.exists = True
                return {"data": group}
            if path == "/v1/buildBetaDetails/details":
                self.assertEqual(data["attributes"], {"autoNotifyEnabled": False})
                if not self.keep_auto_notify:
                    self.detail.update(data["attributes"])
                return {}
            if path == "/v1/betaBuildLocalizations/loc1":
                self.assertEqual(method, "PATCH")
                self.assertEqual(data["id"], "loc1")
                self.notes[0]["attributes"].update(data["attributes"])
                return {}
            if path == "/v1/betaGroups/group/relationships/builds":
                self.assertEqual(data, [{"type": "builds", "id": "id32"}])
                self.assertFalse(self.detail["autoNotifyEnabled"])
                self.attached = True
                if self.nested:
                    self.status = "WAITING_FOR_REVIEW"
                return {}
            self.assertEqual(data["relationships"]["build"]["data"], {"type": "builds", "id": "id32"})
            if path == "/v1/betaBuildLocalizations":
                self.notes.append(data)
            elif path == "/v1/betaAppReviewSubmissions":
                self.assertTrue(self.attached)
                self.status = "WAITING_FOR_REVIEW"
                if self.break_after_submit:
                    raise SystemExit('failed: 503 {"errors":[{"code":"SERVICE_UNAVAILABLE","detail":"private response"}]}')
            else:
                self.fail(path)
            return {"data": data}
        self.assertTrue(retry)
        if path == "/v1/apps":
            self.assertEqual(args, {"filter[bundleId]": ["town.vapor.ios"]})
            return {"data": [dict(id="app", attributes=dict(bundleId="town.vapor.ios"))]}
        if path == "/v1/apps/app/betaAppReviewDetail":
            self.assertEqual(args, {"fields[betaAppReviewDetails]": [",".join(review["CONTACT"])]})
            return {"data": None} if self.null_detail else {"data": {"attributes": self.contact}}
        if path == "/v1/apps/app/betaAppLocalizations":
            return {"data": [dict(attributes=dict(locale="en-US", description="Test", feedbackEmail="private"))]}
        if path == "/v1/builds":
            self.assertEqual(args, {"filter[app]": ["app"], "filter[version]": ["32"],
                                    "filter[preReleaseVersion.version]": ["1.2.3"],
                                    "filter[preReleaseVersion.platform]": ["IOS"]})
            return {"data": [dict(id="id32", attributes=self.build)]}
        if path == "/v1/builds/id32/buildBetaDetail":
            return {"data": dict(id="details", attributes=self.detail.copy())}
        if path == "/v1/builds/id32/betaAppReviewSubmission":
            self.assertTrue(missing_ok)
            if self.status:
                return {"data": {"attributes": {"betaReviewState": self.status}}}
            return {"data": None} if self.null_submission else None
        if path == "/v1/builds/id32/relationships/individualTesters":
            return dict(data=self.indiv, links={"next": "https://api.example/next"} if self.indiv_more else {})
        if path == "/v1/builds/id32/betaBuildLocalizations":
            return {"data": self.notes}
        if path == "/v1/apps/app/betaGroups":
            self.assertEqual(args, {"limit": ["200"]})
            internal = dict(id="internal", type="betaGroups",
                            attributes=dict(name="Team", isInternalGroup=True, hasAccessToAllBuilds=True))
            return {"data": [internal, dict(type="betaGroups", **group)] if self.exists else [internal]}
        if path == "/v1/builds/id32":
            self.assertEqual(args, {"include": ["betaGroups"], "limit[betaGroups]": ["50"]})
            internal = dict(id="internal", type="betaGroups",
                            attributes=dict(name="Team", isInternalGroup=True))
            attached = [internal]
            if self.other:
                attached.append(dict(id="other", type="betaGroups",
                                     attributes=dict(isInternalGroup=False, name="Other")))
            elif self.attached:
                attached.append(dict(type="betaGroups", **group))
            refs = [dict(type="betaGroups", id=item["id"]) for item in attached]
            total = self.build_groups_total if self.build_groups_total is not None else len(refs)
            return {
                "data": {"id": "id32", "relationships": {"betaGroups": {
                    "data": refs, "meta": {"paging": {"total": total}}}}},
                "included": [] if self.omit_included else attached,
            }
        if path == "/v1/betaGroups/group":
            return {"data": group}
        if path == "/v1/betaGroups/group/relationships/betaTesters":
            return dict(data=self.members, links={"next": "https://api.example/next"} if self.members_more else {})
        self.fail(path)

    def check(self, submit=True, notes="Try the reader"):
        with contextlib.redirect_stdout(io.StringIO()) as output:
            review["check"]("1.2.3", "32", submit, notes)
        self.assertNotIn("private", output.getvalue())
        return output.getvalue()

    def test_read_only_and_wrong_build(self):
        self.assertIn("READY_FOR_BETA_SUBMISSION", self.check(False))
        for key, wrong in [("buildAudienceType", "INTERNAL_ONLY"), ("expired", True),
                           ("version", "33"), ("processingState", "PROCESSING")]:
            with patch.dict(self.build, {key: wrong}), self.assertRaises(Stop):
                self.check()
        with self.assertRaises(Stop):
            self.check(notes="")
        with self.assertRaises(Stop):
            self.check(notes="x" * 4001)
        self.null_detail = True
        with self.assertRaises(Stop):
            self.check()
        self.null_detail = False
        self.contact.clear()
        with self.assertRaises(Stop):
            self.check()
        self.assertFalse(self.writes)

    def test_never_distribute_to_testers(self):
        self.exists = True
        for key in ("publicLinkEnabled", "hasAccessToAllBuilds", "isInternalGroup"):
            with patch.dict(self.group, {key: True}), self.assertRaises(Stop):
                self.check()
        self.members = [{"type": "betaTesters"}]
        self.members_more = True
        with self.assertRaises(Stop) as exc:
            self.check()
        self.assertIn("contains testers", str(exc.exception))
        self.members = []
        self.members_more = False
        self.indiv = [{"type": "betaTesters"}]
        with self.assertRaises(Stop) as exc:
            self.check()
        self.assertIn("Individual testers", str(exc.exception))
        self.indiv = []
        self.indiv_more = True
        with self.assertRaises(Stop):
            self.check()
        self.indiv_more = False
        self.other = True
        with self.assertRaises(Stop):
            self.check()
        self.other = False
        self.build_groups_total = 99
        with self.assertRaises(Stop):
            self.check()
        self.build_groups_total = None
        self.omit_included = True
        with self.assertRaises(Stop):
            self.check()
        self.omit_included = False
        self.assertFalse(self.writes)

    def test_external_group_omitted_all_builds_and_patch_notes(self):
        self.group.pop("hasAccessToAllBuilds", None)
        self.null_submission = True
        self.notes = [dict(id="loc1", attributes=dict(locale="en-US", whatsNew=None))]
        self.check(notes="Updated notes")
        self.assertIn("/v1/betaBuildLocalizations/loc1", self.writes)
        self.assertEqual(self.notes[0]["attributes"]["whatsNew"], "Updated notes")

    def test_auto_notify_refused_stops_before_attach(self):
        self.exists = True
        self.keep_auto_notify = True
        with self.assertRaises(Stop) as exc:
            self.check()
        self.assertIn("automatic tester notifications", str(exc.exception))
        self.assertNotIn("/v1/betaGroups/group/relationships/builds", self.writes)
        self.assertNotIn("/v1/betaAppReviewSubmissions", self.writes)

    def test_lost_response_does_not_resubmit_or_print_response(self):
        self.break_after_submit = True
        with self.assertRaises(Stop) as exc:
            self.check()
        self.assertNotIn("private", str(exc.exception))
        self.assertIn("HTTP 503 SERVICE_UNAVAILABLE", str(exc.exception))
        self.assertIn("WAITING_FOR_REVIEW", self.check())
        self.assertEqual(self.writes, ["/v1/betaGroups", "/v1/betaBuildLocalizations",
                                       "/v1/buildBetaDetails/details", "/v1/betaGroups/group/relationships/builds",
                                       "/v1/betaAppReviewSubmissions"])

    def test_group_queued_review_or_apple_already_approved(self):
        self.nested = True
        self.assertIn("WAITING_FOR_REVIEW", self.check())
        self.assertNotIn("/v1/betaAppReviewSubmissions", self.writes)
        self.writes.clear()
        self.status = "APPROVED"
        self.assertIn("APPROVED", self.check())
        self.assertFalse(self.writes)

    def test_existing_selection_and_notes_are_reused(self):
        self.exists = self.attached = True
        self.notes = [dict(attributes=dict(locale="en-US", whatsNew="Saved"))]
        self.detail["autoNotifyEnabled"] = False
        self.check()
        self.assertEqual(self.writes, ["/v1/betaAppReviewSubmissions"])

    def test_foreign_tag_and_rejected_build(self):
        with self.assertRaises(Stop):
            review["release"]("main:ios/project.yml")
        self.status = "REJECTED"
        self.detail["externalBuildState"] = "BETA_REJECTED"
        with self.assertRaises(Stop):
            self.check()
        self.assertFalse(self.writes)


if __name__ == "__main__":
    unittest.main()
