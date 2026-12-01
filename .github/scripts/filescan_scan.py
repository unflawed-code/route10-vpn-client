#!/usr/bin/env python3
"""Submit selected files to FileScan.IO and fail on malicious verdicts."""

from __future__ import annotations

import argparse
import hashlib
import json
import mimetypes
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path


API_BASE = "https://www.filescan.io"
# Cloudflare fronts filescan.io and rejects the default Python-urllib agent
# with a 403 before the request reaches the API (error code 1010), so identify
# the client explicitly.
USER_AGENT = "route10-vpn-client-ci/1.0 (+https://github.com/unflawed-code/route10-vpn-client)"
DEFAULT_POLL_SECONDS = 15
# The scan queue regularly needs longer than ten minutes for one file, and every
# flow is polled at the same time, so the budget is wall clock rather than a poll
# count: files no longer pay their timeout one after another.
DEFAULT_TIMEOUT_SECONDS = 1200
DEFAULT_MAX_PARALLEL = 5
DEFAULT_SUBMIT_DELAY = 5
# A malicious verdict fails the job. `suspicious` is advisory: FileScan's
# heuristics raise it for benign behaviour such as the `chmod` calls in our own
# installer (SH002), so it is reported but does not turn the build red.
FAIL_VERDICTS = {"likely_malicious", "malicious"}
ADVISORY_VERDICTS = {"suspicious"}
UNKNOWN_VERDICT = {"verdict": "unknown", "threat_level": "", "confidence": ""}


class FileScanClient:
    def __init__(self, api_key: str) -> None:
        self.api_key = api_key

    def request(
        self,
        method: str,
        path: str,
        *,
        data: bytes | None = None,
        headers: dict[str, str] | None = None,
        retry_count: int = 0,
    ) -> dict[str, object]:
        req_headers = {"X-Api-Key": self.api_key, "User-Agent": USER_AGENT}
        if headers:
            req_headers.update(headers)
        request = urllib.request.Request(
            f"{API_BASE}{path}",
            data=data,
            headers=req_headers,
            method=method,
        )
        try:
            with urllib.request.urlopen(request, timeout=180) as response:
                body = response.read()
                if not body:
                    return {}
                return json.loads(body.decode("utf-8"))
        except urllib.error.HTTPError as exc:
            body = exc.read().decode("utf-8", errors="replace")
            if exc.code == 429 and retry_count < 5:
                retry_after = int(exc.headers.get("Retry-After", "60"))
                print(f"FileScan rate limit reached; sleeping {retry_after}s.", flush=True)
                time.sleep(retry_after)
                return self.request(
                    method,
                    path,
                    data=data,
                    headers=headers,
                    retry_count=retry_count + 1,
                )
            raise RuntimeError(f"FileScan HTTP {exc.code}: {body}") from exc

    def scan_file(self, path: Path) -> str:
        body, content_type = build_multipart_body(path)
        payload = self.request(
            "POST",
            "/api/scan/file",
            data=body,
            headers={"Content-Type": content_type},
        )
        return str(payload["flow_id"])

    def get_report(self, flow_id: str) -> dict[str, object]:
        query = urllib.parse.urlencode(
            [
                ("filter", "general"),
                ("filter", "finalVerdict"),
                ("filter", "taskReference"),
            ]
        )
        return self.request("GET", f"/api/scan/{urllib.parse.quote(flow_id)}/report?{query}")


def build_multipart_body(path: Path) -> tuple[bytes, str]:
    boundary = f"----route10-filescan-{uuid.uuid4().hex}"
    mime_type = mimetypes.guess_type(path.name)[0] or "application/octet-stream"
    head = (
        f"--{boundary}\r\n"
        f'Content-Disposition: form-data; name="file"; filename="{path.name}"\r\n'
        f"Content-Type: {mime_type}\r\n\r\n"
    ).encode("utf-8")
    tail = f"\r\n--{boundary}--\r\n".encode("utf-8")
    return head + path.read_bytes() + tail, f"multipart/form-data; boundary={boundary}"


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def poll_report(
    client: FileScanClient,
    flow_id: str,
    *,
    poll_seconds: int,
    timeout_seconds: int,
) -> dict[str, object]:
    deadline = time.monotonic() + timeout_seconds
    attempt = 0
    while True:
        attempt += 1
        payload = client.get_report(flow_id)
        state = str(payload.get("state") or "")
        all_finished = bool(payload.get("allFinished"))
        # `allFinished` can flip before the report carries a verdict: the scan
        # tasks are done but finalVerdict is still being assembled. Accept a
        # finished flow only once it actually returned a report, otherwise a
        # slow report is misreported as a detection.
        if (all_finished or state == "finished") and report_verdicts(payload):
            return payload
        # FileScan also finishes some plain text files without producing any
        # report at all (`reportsAmount` 0). Nothing is coming, so stop waiting
        # instead of burning the whole budget on a verdict that cannot arrive.
        if state == "finished" and no_report(payload):
            return payload

        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise RuntimeError(
                f"Timed out after {timeout_seconds}s waiting for FileScan flow {flow_id}"
            )

        pause = payload.get("pollPause")
        wait_seconds = poll_seconds
        if isinstance(pause, int) and pause > 0:
            wait_seconds = max(poll_seconds, pause)
        wait_seconds = min(wait_seconds, max(1.0, remaining))
        print(
            f"FileScan flow {flow_id} is state={state or 'unknown'}; "
            f"poll {attempt}, {int(remaining)}s left.",
            flush=True,
        )
        time.sleep(wait_seconds)


def no_report(payload: dict[str, object]) -> bool:
    """A finished flow that never produced a report and never will."""
    if payload.get("reports"):
        return False
    return payload.get("reportsAmount") in (None, 0, "0")


def report_verdicts(payload: dict[str, object]) -> list[dict[str, str]]:
    reports = payload.get("reports", {})
    if not isinstance(reports, dict):
        return []

    verdicts: list[dict[str, str]] = []
    for report_id, report in reports.items():
        if not isinstance(report, dict):
            continue
        final = report.get("finalVerdict", {})
        if not isinstance(final, dict):
            final = {}
        file_info = report.get("file", {})
        if not isinstance(file_info, dict):
            file_info = {}
        verdicts.append(
            {
                "report_id": str(report_id),
                "verdict": str(final.get("verdict") or "unknown").lower(),
                "threat_level": str(final.get("threatLevel") or ""),
                "confidence": str(final.get("confidence") or ""),
                "file_hash": str(file_info.get("hash") or ""),
                "file_type": str(file_info.get("type") or ""),
            }
        )
    return verdicts


@dataclass
class Submission:
    path: Path
    sha256: str
    flow_id: str = ""
    verdicts: list[dict[str, str]] = field(default_factory=list)
    error: str = ""
    no_report: bool = False


def submit_file(client: FileScanClient, path: Path) -> Submission:
    sha256 = sha256_file(path)
    print(f"Submitting {path} ({path.stat().st_size} bytes, sha256={sha256})", flush=True)
    try:
        flow_id = client.scan_file(path)
    except RuntimeError as exc:
        return Submission(path=path, sha256=sha256, error=f"submission failed: {exc}")
    return Submission(path=path, sha256=sha256, flow_id=flow_id)


def wait_for_verdict(
    client: FileScanClient,
    submission: Submission,
    *,
    poll_seconds: int,
    timeout_seconds: int,
) -> Submission:
    if submission.error:
        return submission
    try:
        payload = poll_report(
            client,
            submission.flow_id,
            poll_seconds=poll_seconds,
            timeout_seconds=timeout_seconds,
        )
    except RuntimeError as exc:
        submission.error = str(exc)
        return submission

    verdicts = report_verdicts(payload)
    if verdicts:
        submission.verdicts = verdicts
    elif no_report(payload):
        # Nothing to judge: note it, but it is not a verdict against the file.
        submission.no_report = True
    else:
        submission.error = f"no report verdict returned for flow {submission.flow_id}"
    return submission


def markdown_row(path: Path, sha256: str, flow_id: str, verdict: dict[str, str]) -> str:
    return (
        f"| `{path.as_posix()}` | `{sha256[:12]}` | `{flow_id}` | "
        f"{verdict['verdict']} | {verdict['threat_level']} | {verdict['confidence']} |"
    )


def write_summary(
    rows: list[str],
    advisories: list[str],
    no_reports: list[str],
    errors: list[str],
) -> None:
    summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
    if not summary_path:
        return
    with Path(summary_path).open("a", encoding="utf-8") as handle:
        handle.write("## FileScan.IO scan\n\n")
        if not rows:
            handle.write("No files were selected for scanning.\n")
            return
        handle.write("| File | SHA-256 | Flow | Verdict | Threat level | Confidence |\n")
        handle.write("| --- | --- | --- | --- | ---: | ---: |\n")
        for row in rows:
            handle.write(row + "\n")
        if advisories:
            handle.write(
                "\nSuspicious verdicts are advisory: they are listed above and "
                "annotated, but only malicious verdicts fail the job.\n"
            )
        if no_reports:
            handle.write(
                "\nFiles FileScan finished without reporting on (no verdict "
                "available):\n"
            )
            for item in no_reports:
                handle.write(f"- {item}\n")
        if errors:
            handle.write(
                "\nScans that never produced a verdict (infrastructure, not "
                "detections):\n"
            )
            for error in errors:
                handle.write(f"- {error}\n")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--poll-seconds", type=int, default=DEFAULT_POLL_SECONDS)
    parser.add_argument("--timeout-seconds", type=int, default=DEFAULT_TIMEOUT_SECONDS)
    parser.add_argument("--max-files", type=int, default=5)
    parser.add_argument("--max-parallel", type=int, default=DEFAULT_MAX_PARALLEL)
    parser.add_argument("--submit-delay", type=int, default=DEFAULT_SUBMIT_DELAY)
    parser.add_argument("files", nargs="+", type=Path)
    args = parser.parse_args()

    api_key = os.environ.get("FILESCAN_API_KEY")
    if not api_key:
        print("FILESCAN_API_KEY is not set.", file=sys.stderr)
        return 2

    selected = [path for path in args.files if path.is_file()]
    if len(selected) > args.max_files:
        print(f"Received {len(selected)} files; scanning first {args.max_files}.", flush=True)
        selected = selected[: args.max_files]
    if not selected:
        print("No existing files were selected for FileScan.IO scanning.", file=sys.stderr)
        return 2

    client = FileScanClient(api_key)

    # Submitting is cheap and the scan queue is what takes time, so upload one
    # file at a time to stay clear of the rate limit and then wait on every flow
    # at once. Sequentially, three files cost three full poll budgets in a row.
    submissions: list[Submission] = []
    for index, path in enumerate(selected):
        if index > 0 and args.submit_delay > 0:
            time.sleep(args.submit_delay)
        submissions.append(submit_file(client, path))

    workers = max(1, min(args.max_parallel, len(submissions)))
    print(
        f"Waiting for {len(submissions)} scan(s), up to {workers} at a time, "
        f"each for up to {args.timeout_seconds}s.",
        flush=True,
    )
    with ThreadPoolExecutor(max_workers=workers) as pool:
        results = list(
            pool.map(
                lambda submission: wait_for_verdict(
                    client,
                    submission,
                    poll_seconds=args.poll_seconds,
                    timeout_seconds=args.timeout_seconds,
                ),
                submissions,
            )
        )

    rows: list[str] = []
    failures: list[str] = []
    advisories: list[str] = []
    no_reports: list[str] = []
    errors: list[str] = []

    for result in results:
        if result.error:
            rows.append(markdown_row(result.path, result.sha256, result.flow_id, UNKNOWN_VERDICT))
            errors.append(f"{result.path}: {result.error}")
            print(f"::error file={result.path.as_posix()}::{result.error}", flush=True)
            continue

        if result.no_report:
            rows.append(
                markdown_row(
                    result.path,
                    result.sha256,
                    result.flow_id,
                    {"verdict": "no-report", "threat_level": "", "confidence": ""},
                )
            )
            note = f"{result.path}: no report returned for flow {result.flow_id}"
            no_reports.append(note)
            print(f"::warning file={result.path.as_posix()}::{note}", flush=True)
            continue

        for verdict in result.verdicts:
            rows.append(markdown_row(result.path, result.sha256, result.flow_id, verdict))
            if verdict["verdict"] in FAIL_VERDICTS:
                failure = f"{result.path}: verdict={verdict['verdict']}, sha256={result.sha256}"
                failures.append(failure)
                print(f"::error file={result.path.as_posix()}::{failure}", flush=True)
            elif verdict["verdict"] in ADVISORY_VERDICTS:
                advisory = (
                    f"{result.path}: verdict={verdict['verdict']} "
                    f"(threat={verdict['threat_level']}, confidence={verdict['confidence']}), "
                    f"sha256={result.sha256}"
                )
                advisories.append(advisory)
                print(f"::warning file={result.path.as_posix()}::{advisory}", flush=True)

    write_summary(rows, advisories, no_reports, errors)
    if advisories:
        print("FileScan.IO advisories (not failing the job):")
        for advisory in advisories:
            print(f"- {advisory}")
    if no_reports:
        print("FileScan.IO finished without a report for:")
        for note in no_reports:
            print(f"- {note}")
    if errors:
        print("FileScan.IO scan errors (infrastructure, not detections):", file=sys.stderr)
        for error in errors:
            print(f"- {error}", file=sys.stderr)
    if failures:
        print("FileScan.IO detections found:", file=sys.stderr)
        for failure in failures:
            print(f"- {failure}", file=sys.stderr)
        return 1
    if errors:
        return 3

    print("FileScan.IO scan completed without malicious verdicts.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
