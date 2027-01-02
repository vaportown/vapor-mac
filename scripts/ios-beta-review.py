#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

"""Check or request TestFlight Beta App Review for one release. Never invite testers."""

import os
from pathlib import Path
import re
import runpy
import subprocess
import sys
from urllib.parse import urlencode

apple = runpy.run_path(str(Path(__file__).with_name("ios-testflight.py")))
GROUP = "Vapor beta review"
CONTACT = ("contactFirstName", "contactLastName", "contactEmail", "contactPhone")


class Stop(Exception):
    pass


def require(ok, message):
    if not ok:
        raise Stop(message)


def release(tag):
    require(re.fullmatch(r"(?:ios-)?v[0-9]+\.[0-9]+\.[0-9]+", tag), "Use the uploaded build’s tag, such as ios-v0.14.122.")
    ref = "refs/tags/" + tag
    subprocess.run(["git", "merge-base", "--is-ancestor", ref, "HEAD"], check=True)
    project = subprocess.check_output(["git", "show", ref + ":ios/project.yml"], text=True)
    versions = re.findall(r'^ *MARKETING_VERSION: "([0-9.]+)" *$', project, re.M)
    builds = re.findall(r'^ *CURRENT_PROJECT_VERSION: "([0-9]+)" *$', project, re.M)
    require(versions == [tag.removeprefix("ios-")[1:]] and len(builds) == 1, "Check the tag and the iPhone project version.")
    return versions[0], builds[0]


def call(path, method="GET", body=None, *, optional=False, **query):
    # A failed write may have reached Apple. A subsequent run reads back state before writing.
    suffix = "?" + urlencode(query) if query else ""
    try:
        return apple["api"]("/v1/" + path + suffix, method, body, missing_ok=optional, retry=method == "GET")
    except SystemExit as error:
        # The API helper's message can include a response body with private account details.
        text = str(error)
        http = re.search(r"failed: ([0-9]{3})\b", text)
        api_code = re.search(r'"code"\s*:\s*"([A-Z0-9_.]{1,64})"', text)
        parts = [f"HTTP {http[1]}"] if http else []
        if api_code:
            parts.append(api_code[1])
        status = f" ({' '.join(parts)})" if parts else ""
        raise Stop(f"Apple did not confirm {method} {path.split('/')[0]}{status}. Check status before retrying.") from None


def rows(path, **query):
    result = call(path, **query)
    require(not result.get("links", {}).get("next"), "Apple returned more than one page. Check the exact build in TestFlight.")
    return result["data"]


def resource_id(item):
    value = item["id"]
    require(apple["RESOURCE_ID"].fullmatch(value), "Apple returned an unexpected resource identifier.")
    return value


def relation(kind, value):
    return {"type": kind, "id": value}


def insert(kind, parent, ref, **attributes):
    data = {"type": kind, "relationships": {parent: {"data": ref}}}
    if attributes:
        data["attributes"] = attributes
    return call(kind, "POST", {"data": data})["data"]


def revise(kind, item, **attributes):
    key = resource_id(item)
    data = dict(relation(kind, key), attributes=attributes)
    call(f"{kind}/{key}", "PATCH", {"data": data})


def test_information(app):
    # Limit the response at Apple. Do not request sign-in details or review notes.
    detail = call(f"apps/{app}/betaAppReviewDetail", optional=True,
                  **{"fields[betaAppReviewDetails]": ",".join(CONTACT)})
    attrs = ((detail or {}).get("data") or {}).get("attributes", {})
    missing = [name for name in CONTACT if not (attrs.get(name) or "").strip()]
    locales = rows(f"apps/{app}/betaAppLocalizations", **{
        "fields[betaAppLocalizations]": "locale,feedbackEmail,description", "limit": 200})
    english = next((item["attributes"] for item in locales if item["attributes"]["locale"] == "en-US"), {})
    missing += [name for name in ("feedbackEmail", "description") if not (english.get(name) or "").strip()]
    print("Test information needs " + ", ".join(missing) if missing else "Test information and review contact present.")
    return not missing


def attached_external_groups(build):
    doc = call(f"builds/{build}", include="betaGroups", **{"limit[betaGroups]": 50})
    rel = doc["data"]["relationships"]["betaGroups"]
    paging = rel.get("meta", {}).get("paging", {})
    total = paging.get("total")
    require(not rel.get("links", {}).get("next") and (total is None or total == len(rel["data"])),
            "Apple returned more than one page. Check the exact build in TestFlight.")
    included = {resource_id(item): item for item in doc.get("included", []) if item.get("type") == "betaGroups"}
    groups = []
    for ref in rel["data"]:
        require(ref.get("type") == "betaGroups", "Apple returned an unexpected beta group reference.")
        key = resource_id(ref)
        require(key in included, "Apple omitted an attached beta group. Check the exact build in TestFlight.")
        groups.append(included[key])
    return [g for g in groups if not g["attributes"]["isInternalGroup"]]


def private_group(app):
    matches = [g for g in rows(f"apps/{app}/betaGroups", limit=200) if g["attributes"]["name"] == GROUP]
    require(len(matches) <= 1, "More than one review group matches.")
    group = matches[0] if matches else insert(
        "betaGroups", "app", relation("apps", app), name=GROUP, isInternalGroup=False,
        publicLinkEnabled=False)
    key = resource_id(group)
    attrs = call("betaGroups/" + key)["data"]["attributes"]
    require(attrs["name"] == GROUP and attrs["isInternalGroup"] is False
            and attrs.get("publicLinkEnabled") is False and attrs.get("hasAccessToAllBuilds") in (False, None),
            "The review group must be external, private, and limited to selected builds.")
    testers = call(f"betaGroups/{key}/relationships/betaTesters", limit=1)
    require(not testers["data"] and not testers.get("links", {}).get("next"),
            "The review group contains testers. Use an empty group.")
    return key


def state(build):
    detail = call(f"builds/{build}/buildBetaDetail")["data"]
    external = detail["attributes"].get("externalBuildState")
    review = (call(f"builds/{build}/betaAppReviewSubmission", optional=True) or {}).get("data")
    status = review["attributes"]["betaReviewState"] if review else None
    for value in (external, status):
        require(value is None or re.fullmatch("[A-Z_]+", value), "Unexpected Apple review status.")
    print("External testing", external or "unknown", "| Beta App Review", status or "no submission")
    return detail, external, status


def ready(external, status):
    if external in ("BETA_APPROVED", "READY_FOR_BETA_TESTING", "IN_BETA_TESTING") or status == "APPROVED":
        print("Apple permits external testing.")
        return False
    if external in ("WAITING_FOR_BETA_REVIEW", "IN_BETA_REVIEW") or status in ("WAITING_FOR_REVIEW", "IN_REVIEW"):
        print("Apple has the submission. Check status again after review.")
        return False
    require(external == "READY_FOR_BETA_SUBMISSION" and status is None,
            "This build needs attention in App Store Connect before submission.")
    return True


def check(version, number, submit, notes):
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) and re.fullmatch("[0-9]+", number),
            "Use the version and build from the release tag.")
    apps = rows("apps", **{"filter[bundleId]": apple["BUNDLE_ID"]})
    require(len(apps) == 1 and apps[0]["attributes"]["bundleId"] == apple["BUNDLE_ID"], "Check the iPhone app record.")
    app = resource_id(apps[0])
    print(f"Vapor for iOS {version} ({number})")
    complete = test_information(app)
    found = rows("builds", **{"filter[app]": app, "filter[version]": number,
                              "filter[preReleaseVersion.version]": version,
                              "filter[preReleaseVersion.platform]": "IOS"})
    require(len(found) == 1 and found[0]["attributes"]["version"] == number, "No unique uploaded build matches the tag.")
    build = resource_id(found[0])
    attrs = found[0]["attributes"]
    require(attrs["processingState"] == "VALID" and attrs["expired"] is False, "Wait for a valid, unexpired build.")
    detail, external, status = state(build)
    if not submit or not ready(external, status):
        return
    require(attrs["buildAudienceType"] == "APP_STORE_ELIGIBLE", "The upload must allow external testing.")
    require(complete, "Complete Test Information in App Store Connect before submitting.")
    texts = rows(f"builds/{build}/betaBuildLocalizations", limit=200)
    text = next((item for item in texts if item["attributes"]["locale"] == "en-US"), None)
    needs_notes = not text or not (text["attributes"].get("whatsNew") or "").strip()
    require(not needs_notes or 0 < len(notes) <= 4000, "Enter What to Test for this build.")
    indiv = call(f"builds/{build}/relationships/individualTesters", limit=1)
    require(not indiv["data"] and not indiv.get("links", {}).get("next"),
            "Individual testers already have this build.")
    selected = attached_external_groups(build)
    require(all(g["attributes"]["name"] == GROUP for g in selected), "An external group already has this build.")
    group = private_group(app)
    require(all(resource_id(g) == group for g in selected), "Check the external group on this build.")
    if needs_notes:
        if text:
            revise("betaBuildLocalizations", text, whatsNew=notes)
        else:
            insert("betaBuildLocalizations", "build", relation("builds", build), locale="en-US", whatsNew=notes)
    if detail["attributes"].get("autoNotifyEnabled") is not False:
        revise("buildBetaDetails", detail, autoNotifyEnabled=False)
    detail, external, status = state(build)
    if not ready(external, status):
        return
    require(detail["attributes"].get("autoNotifyEnabled") is False, "Turn off automatic tester notifications first.")
    if not selected:
        call(f"betaGroups/{group}/relationships/builds", "POST", {"data": [relation("builds", build)]})
        detail, external, status = state(build)
        if not ready(external, status):
            return
    require(detail["attributes"].get("autoNotifyEnabled") is False, "Check automatic tester notifications.")
    insert("betaAppReviewSubmissions", "build", relation("builds", build))
    print("Submission sent. Check Apple's decision with the status action.")
    state(build)


if __name__ == "__main__":
    try:
        if sys.argv[1:2] == ["resolve"] and len(sys.argv) == 3:
            version, number = release(sys.argv[2])
            print(f"MARKETING={version}\nBUILD={number}")
        elif sys.argv[1:] in (["status"], ["submit"]):
            check(os.environ["MARKETING"], os.environ["BUILD"], sys.argv[1] == "submit",
                  os.environ.get("TEST_NOTES", "").strip())
        else:
            raise Stop("Choose status or submit.")
    except Stop as error:
        sys.exit(f"::error::{error}")
    except (KeyError, TypeError, ValueError, AttributeError, subprocess.CalledProcessError):
        sys.exit("::error::Check the release tag and Apple's build record.")
