#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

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
    def setUp(self):
        self.build = dict(version="32", processingState="VALID", expired=False,
                          buildAudienceType="APP_STORE_ELIGIBLE")
        self.group = dict(name=review["GROUP"], hasAccessToAllBuilds=False,
                          publicLinkEnabled=False, isInternalGroup=False)
        self.exists = False
        self.members = []
        self.attached = False
        self.detail = dict(externalBuildState="READY_FOR_BETA_SUBMISSION", autoNotifyEnabled=True)
        self.status = None
        self.notes = []
        self.writes = []
        self.contact = {key: "private" for key in review["CONTACT"]}
        self.break_after_submit = False
        self.other = False
        self.nested = False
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
                self.assertEqual(data["attributes"], self.group)
                self.exists = True
                return {"data": group}
            if path == "/v1/buildBetaDetails/details":
                self.assertEqual(data["attributes"], {"autoNotifyEnabled": False})
                self.detail.update(data["attributes"])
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
                    raise SystemExit("failed: 503 private response")
            else:
                self.fail(path)
            return {"data": data}
        self.assertTrue(retry)
        if path == "/v1/apps":
            self.assertEqual(args, {"filter[bundleId]": ["town.vapor.ios"]})
            return {"data": [dict(id="app", attributes=dict(bundleId="town.vapor.ios"))]}
        if path == "/v1/apps/app/betaAppReviewDetail":
            self.assertEqual(args, {"fields[betaAppReviewDetails]": [",".join(review["CONTACT"])]})
            return {"data": {"attributes": self.contact}}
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
            return {"data": {"attributes": {"betaReviewState": self.status}}} if self.status else None
        if path == "/v1/builds/id32/betaBuildLocalizations":
            return {"data": self.notes}
        if path == "/v1/betaGroups":
            if "filter[builds]" in args:
                self.assertEqual(args["filter[builds]"], ["id32"])
                if self.other:
                    return {"data": [dict(attributes=dict(isInternalGroup=False, name="Other"))]}
                return {"data": [group] if self.attached else []}
            self.assertEqual(args["filter[name]"], [review["GROUP"]])
            return {"data": [group] if self.exists else []}
        if path == "/v1/betaGroups/group":
            return {"data": group}
        if path == "/v1/betaGroups/group/relationships/betaTesters":
            return {"data": self.members}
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
        with self.assertRaises(Stop):
            self.check()
        self.other = True
        with self.assertRaises(Stop):
            self.check()
        self.assertFalse(self.writes)

    def test_lost_response_does_not_resubmit_or_print_response(self):
        self.break_after_submit = True
        with self.assertRaises(Stop) as exc:
            self.check()
        self.assertNotIn("private", str(exc.exception))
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
