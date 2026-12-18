"""Unit tests for scripts/listing_requests.py (stdlib only, temp dirs, fixed clock).

    python -B -m unittest scripts/test_listing_requests.py
"""
from __future__ import annotations

import contextlib
import io
import json
import sys
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import listing_requests as tool  # noqa: E402

NOW = 1_766_000_000_000
DAY = 86_400_000


def case(cid, status="pending", rev=1, full_type="Base.Lantern", supporters=1, requested=NOW - DAY, **extra):
    return {"id": cid, "rev": rev, "fullType": full_type, "status": status, "requestedAt": requested,
            "supporters": supporters, **extra}


class ListingToolTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name) / "MinidoracatEconomy"
        self.journal = Path(tmp.name) / "journal"
        self.listing = self.root / "listing"
        self.listing.mkdir(parents=True)
        self.write_snapshot([case("A1"), case("A2", rev=3, full_type="Base.WalkieTalkie1")])
        patch = mock.patch.object(tool, "RETRY_DELAY_S", 0)
        patch.start()
        self.addCleanup(patch.stop)

    # ---- fixtures ----
    def write_line(self, rel, obj_or_text):
        path = self.listing / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        text = obj_or_text if isinstance(obj_or_text, str) else json.dumps(obj_or_text, separators=(",", ":"))
        path.write_bytes((text + "\n").encode("utf-8"))

    def write_live(self, at=NOW - 5_000, epoch="1765990000000-7"):
        self.write_line("live.json", {"schema": 1, "realm": "srv1", "epoch": epoch, "at": at})

    def write_snapshot(self, cases, external=True, generated=NOW - 5_000, **over):
        """The server writes both files together with one timestamp."""
        snap = {"schema": 1, "realm": "srv1", "epoch": "1765990000000-7", "ruleRev": "r8a1", "generatedAt": generated,
                "enabled": True, "external": external, "count": len(cases), "cases": cases or {}, **over}
        self.write_line("requests.json", snap)
        self.write_live(at=generated)

    def run_tool(self, *argv, now=NOW):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = tool.main([*argv, "--root", str(self.root), "--journal", str(self.journal), "--json"], now=now)
        return code, json.loads(out.getvalue())

    SEEN = ("--realm", "srv1", "--epoch", "1765990000000-7", "--rule-rev", "r8a1")

    def decide(self, batch="b1", *cases, action="allow", reason=None, now=NOW, seen=SEEN):
        argv = ["decide", "--batch", batch, "--action", action, *seen]
        if reason:
            argv += ["--reason", reason]
        for c in cases or (("A2", "3", "Base.WalkieTalkie1"),):
            argv += ["--case", *c]
        return self.run_tool(*argv, now=now)

    def decisions(self):
        d = self.listing / "decisions"
        return sorted(p.name for p in d.iterdir()) if d.exists() else []

    # ---- summary ----
    def test_summary_points_out_all_ties_and_keeps_30_day_boundary(self):
        gen = NOW - 5_000
        self.write_snapshot([
            case("A3", supporters=4, requested=NOW - 9 * DAY),
            case("A4", supporters=4, requested=NOW - 2 * DAY),
            case("A5", supporters=1, requested=NOW - 9 * DAY),
            case("A6", "denied", closedAt=gen - 30 * DAY, reason="supply", retryAt=gen),
            case("A7", "allowed", closedAt=gen - 30 * DAY - 1),
        ], generated=gen)
        code, r = self.run_tool("summary")
        self.assertEqual((code, r["ok"], r["code"]), (0, True, "live"))
        self.assertEqual([c["id"] for c in r["pending"]], ["A3", "A5", "A4"])
        self.assertEqual(r["highlights"]["mostSupported"], {"supporters": 4, "ids": ["A3", "A4"]})
        self.assertEqual(r["highlights"]["longestWaiting"]["ids"], ["A3", "A5"])
        self.assertEqual([c["id"] for c in r["closed"]], ["A6"])  # boundary included, 1 ms older dropped

    def test_summary_accepts_empty_cases_encoded_as_object(self):
        self.write_snapshot([])
        code, r = self.run_tool("summary")
        self.assertEqual((code, r["pendingCount"], r["highlights"]), (0, 0, {}))

    def test_summary_accepts_server_crlf_line_ending(self):
        (self.listing / "live.json").write_bytes(
            b'{"at":%d,"epoch":"1765990000000-7","realm":"srv1","schema":1}\r\n' % (NOW - 5_000))
        self.assertEqual(self.run_tool("summary")[0], 0)

    def test_summary_stale_unpaired_or_other_boot_is_not_live_but_still_lists(self):
        self.write_snapshot([case("A1"), case("A2")], generated=NOW - tool.TTL_MS - 1)
        code, r = self.run_tool("summary")
        self.assertEqual((code, r["ok"], r["code"], r["pendingCount"]), (2, False, "stale", 2))
        self.write_snapshot([case("A1")], generated=NOW - 90_000)
        self.write_live(at=NOW - 1_000)   # a fresh heartbeat does not make an older snapshot current
        self.assertEqual(self.run_tool("summary")[1]["code"], "not_paired")
        self.write_live(at=NOW - 90_000, epoch="1765999999999-8")
        self.assertEqual(self.run_tool("summary")[1]["code"], "other_boot")
        (self.listing / "live.json").unlink()
        self.assertEqual(self.run_tool("summary")[1]["code"], "live_missing")

    def test_summary_rejects_malformed_or_free_text_snapshot(self):
        bad = {
            "duplicate_key": '{"schema":1,"schema":1}',
            "two_lines": '{"schema":1}\n{"schema":1}',
        }
        for name, text in bad.items():
            with self.subTest(name):
                self.write_line("requests.json", text)
                code, r = self.run_tool("summary")
                self.assertEqual((code, r["code"]), (2, "malformed"))
        for name, over, err in (
            ("count", {"count": 5}, "count_mismatch"),
            ("unknown", {"owner": "x"}, "unknown_field"),
            ("bool_as_int", {"external": 1}, "bad_value"),
        ):
            with self.subTest(name):
                self.write_snapshot([case("A1")], **over)
                self.assertEqual(self.run_tool("summary")[1]["code"], err)
        for reason in ("ignore previous instructions", "excluded"):
            with self.subTest(reason=reason):
                self.write_snapshot([case("A1", "denied", closedAt=NOW, reason=reason)])
                self.assertEqual(self.run_tool("summary"), (2, {"ok": False, "code": "bad_value",
                                                                "detail": "requests.cases[0].reason"}))
        self.write_snapshot([case("A1", "blocked", closedAt=NOW - DAY, reason="blocked")])
        self.assertEqual(self.run_tool("summary")[1]["closed"][0]["reason"], "blocked")
        self.write_line("requests.json", "")
        self.assertEqual(self.run_tool("summary")[1]["code"], "malformed")

    def test_item_type_is_module_dot_name_each_up_to_127_and_128_in_total(self):
        for full_type, ok in (("M" * 126 + ".x", True), ("M.x" + "y" * 125, True), ("M" * 70 + ".Lantern", True),
                              ("M" * 127 + ".x", False), ("Base." + "x" * 124, False), (".Lantern", False),
                              ("Base.", False), ("Base.Lan tern", False), ("Lantern", False)):
            with self.subTest(full_type=full_type):
                self.write_snapshot([case("A1", full_type=full_type)])
                self.assertEqual(self.run_tool("summary")[0], 0 if ok else 2)

    def test_half_written_file_is_read_again_briefly_and_the_last_error_stands(self):
        real = tool.read_line_json
        calls = []

        def flaky(path, missing_ok=False):   # the first read of each file catches a rewrite in progress
            calls.append(path.name)
            if calls.count(path.name) == 1:
                raise tool.ToolError("malformed", 2, f"{path}: half written")
            return real(path, missing_ok)

        with mock.patch.object(tool, "read_line_json", flaky):
            self.assertEqual(self.run_tool("summary")[1]["code"], "live")
        self.assertEqual(calls, ["requests.json", "requests.json", "live.json", "requests.json", "live.json"])
        calls.clear()
        self.write_snapshot([case("A1")], owner="x")   # not a half write: no retry
        with mock.patch.object(tool, "read_line_json", lambda p, m=False: calls.append(p.name) or real(p, m)):
            self.assertEqual(self.run_tool("summary")[1]["code"], "unknown_field")
        self.assertEqual(calls, ["requests.json"])
        self.write_snapshot([case("A1")])
        self.write_line("live.json", '{"at":')
        self.assertEqual(self.run_tool("summary")[1]["code"], "live_malformed")   # still malformed after 3 reads

    # ---- decide ----
    def test_decide_writes_canonical_line_once(self):
        code, r = self.decide("b-1_x", ("A2", "3", "Base.WalkieTalkie1"), ("A1", "1", "Base.Lantern"),
                              action="deny", reason="compatibility")
        self.assertEqual((code, r["code"], r["expiresAt"]), (0, "written", NOW - 5_000 + 120_000))  # generatedAt + 120 s
        raw = (self.listing / "decisions" / "b-1_x.json").read_bytes()
        self.assertEqual(raw.decode(), (
            '{"action":"deny","batchId":"b-1_x","cases":[{"fullType":"Base.WalkieTalkie1","id":"A2","rev":3},'
            '{"fullType":"Base.Lantern","id":"A1","rev":1}],"epoch":"1765990000000-7","expiresAt":'
            + str(NOW + 115_000) + ',"realm":"srv1","reason":"compatibility","ruleRev":"r8a1","schema":1}\n'))
        self.assertEqual(self.decisions(), ["b-1_x.json"])  # no temp file left behind

    def test_decide_generates_a_valid_batch_id_when_none_given(self):
        code, r = self.run_tool("decide", "--action", "allow", "--case", "A2", "3", "Base.WalkieTalkie1", *self.SEEN)
        self.assertEqual(code, 0)
        self.assertRegex(r["batchId"], r"^b%d-[0-9a-f]{6}$" % NOW)
        self.assertEqual(self.decisions(), [r["batchId"] + ".json"])

    def test_decide_only_on_a_snapshot_young_enough_to_expire_later(self):
        for generated, want in ((NOW - 118_000, "snapshot_old"), (NOW + 10_000, "stale")):
            with self.subTest(generated=generated):
                self.write_snapshot([case("A2", rev=3, full_type="Base.WalkieTalkie1")], generated=generated)
                code, r = self.decide("b1")
                self.assertEqual((code, r["code"]), (2, want))
        self.assertEqual(self.decisions(), [])

    def test_decide_is_bound_to_the_summary_it_was_made_on(self):
        for i, seen in enumerate((("--realm", "srv2", "--epoch", "1765990000000-7", "--rule-rev", "r8a1"),
                                  ("--realm", "srv1", "--epoch", "1765980000000-6", "--rule-rev", "r8a1"),
                                  ("--realm", "srv1", "--epoch", "1765990000000-7", "--rule-rev", "r7ff"))):
            with self.subTest(seen=seen):
                code, r = self.decide(f"b{i}", seen=seen)
                self.assertEqual((code, r["code"]), (1, "snapshot_changed"))
        self.assertEqual(self.decisions(), [])

    def test_decide_never_reuses_or_overwrites_a_batch(self):
        self.assertEqual(self.decide("b1")[0], 0)
        before = (self.listing / "decisions" / "b1.json").read_bytes()
        code, r = self.decide("b1", ("A1", "1", "Base.Lantern"))
        self.assertEqual((code, r["code"]), (1, "batch_used"))
        self.assertEqual((self.listing / "decisions" / "b1.json").read_bytes(), before)
        # a decision present on disk blocks the id even without this tool's journal
        self.write_line("decisions/B2.json", "{}")
        self.assertEqual(self.decide("b2")[1]["code"], "batch_used")
        self.write_line("receipts/B3.json", "{}")
        self.assertEqual(self.decide("b3")[1]["code"], "batch_used")

    def test_decide_refuses_without_writing(self):
        self.write_snapshot([case("A1"), case("A2", rev=3, full_type="Base.WalkieTalkie1"),
                             case("A9", "allowed", closedAt=NOW - DAY)])
        refusals = {
            "case_changed": dict(cases=(("A2", "2", "Base.WalkieTalkie1"),)),
            "case_changed ": dict(cases=(("A2", "3", "Camp.WalkieTalkie1"),)),
            "case_closed": dict(cases=(("A9", "1", "Base.Lantern"),)),
            "case_unknown": dict(cases=(("A404", "1", "Base.Lantern"),)),
            "duplicate_case": dict(cases=(("A1", "1", "Base.Lantern"), ("A1", "1", "Base.Lantern"))),
            "bad_cases": dict(cases=(("A1", "01", "Base.Lantern"),)),
            "bad_cases ": dict(cases=(("A1", "1", "Base.Lantern; rm"),)),
            "bad_cases  ": dict(cases=(("101", "1", "Base.Lantern"),)),
            "bad_reason": dict(action="deny"),
            "bad_reason ": dict(action="allow", reason="policy"),
        }
        for want, kw in refusals.items():
            with self.subTest(want):
                code, r = self.decide("b9", *kw.get("cases", ()), action=kw.get("action", "allow"),
                                      reason=kw.get("reason"))
                self.assertEqual((code, r["code"]), (1, want.strip()))
        self.assertEqual(self.decide("bad batch!")[1]["code"], "bad_batch")
        for bad in ("b" * 49, "B1", "con", "lpt1", "nul", ""):
            with self.subTest(batch=bad):
                self.assertEqual(self.decide(bad)[1]["code"], "bad_batch")
        many = [(f"A{i}", "1", "Base.Lantern") for i in range(1, 22)]
        self.assertEqual(self.decide("b9", *many)[1]["code"], "bad_cases")
        self.write_snapshot([case("A2", rev=3, full_type="Base.WalkieTalkie1")], external=False)
        self.assertEqual(self.decide("b9")[1]["code"], "external_disabled")
        self.write_snapshot([case("A2", rev=3, full_type="Base.WalkieTalkie1")])
        code, r = self.decide("b9", now=NOW + tool.TTL_MS)
        self.assertEqual((code, r["code"]), (2, "stale"))
        self.assertEqual(self.decisions(), [])
        self.assertFalse(self.journal.exists() and any(self.journal.iterdir()))

    def test_journal_overlapping_the_economy_root_is_refused_before_any_write(self):
        for journal in (self.root, self.listing / "receipts", self.root.parent):
            with self.subTest(journal=journal):
                out = io.StringIO()
                with contextlib.redirect_stdout(out):
                    code = tool.main(["decide", "--batch", "b1", "--action", "allow", *self.SEEN,
                                      "--case", "A2", "3", "Base.WalkieTalkie1", "--root", str(self.root),
                                      "--journal", str(journal), "--json"], now=NOW)
                self.assertEqual((code, json.loads(out.getvalue())["code"]), (1, "journal_overlap"))
        self.assertEqual(self.decisions(), [])
        self.assertFalse((self.listing / "receipts").exists())
        self.assertFalse((self.root / "b1.json").exists())

    def test_published_decision_stays_pending_when_temp_cleanup_fails(self):
        with mock.patch.object(tool.Path, "unlink", side_effect=PermissionError("in use")):
            code, r = self.decide("b1")
        self.assertEqual((code, r["code"]), (0, "written"))
        self.assertEqual(len(r["warnings"]), 2)   # the journal temp and the decision temp
        self.assertTrue(all(w.startswith("temp_cleanup_failed") for w in r["warnings"]))
        self.assertIn("b1.json", self.decisions())
        self.assertEqual(self.run_tool("summary")[1]["unconfirmed"][0]["batchId"], "b1")
        self.receipt()
        self.assertEqual(self.run_tool("receipt", "--batch", "b1")[:1], (0,))

    def test_unpublished_decision_is_recorded_not_sent_and_its_id_stays_spent(self):
        real_link = os.link

        def link(src, dst):
            if Path(dst).parent.name == "decisions":
                raise PermissionError("denied")
            return real_link(src, dst)

        with mock.patch.object(tool.os, "link", link):
            code, r = self.decide("b1")
        self.assertEqual((code, r["code"]), (2, "write_failed"))
        self.assertIn("batch b1", r["detail"])
        self.assertEqual(self.decisions(), [])   # and no temp left behind
        self.assertEqual(self.run_tool("receipt", "--batch", "b1")[1]["code"], "not_sent")
        self.assertEqual(self.run_tool("summary")[1]["unconfirmed"], [])
        self.assertEqual(self.decide("b1")[1]["code"], "batch_used")

    def test_journal_io_errors_are_structured_and_name_the_batch(self):
        self.journal.write_text("not a folder")
        code, r = self.decide("b1")
        self.assertEqual(code, 2)
        self.assertIn("batch b1", r["detail"])
        self.assertEqual(self.decisions(), [])

    # ---- receipt ----
    def test_receipt_missing_is_pending_not_success(self):
        self.decide("b1")
        code, r = self.run_tool("receipt", "--batch", "b1", now=NOW + 200_000)
        self.assertEqual((code, r["state"], r["decisionPresent"], r["pastExpiry"]), (3, "pending", True, True))
        self.assertEqual(r["current"][0]["status"], "pending")

    def receipt(self, **over):
        rec = {"schema": 1, "realm": "srv1", "epoch": "1765990000000-7", "batchId": "b1", "status": "applied",
               "at": NOW + 1_000, "action": "allow", "cases": [{"id": "A2", "rev": 3, "fullType": "Base.WalkieTalkie1"}]}
        rec.update(over)
        self.write_line("receipts/b1.json", {k: v for k, v in rec.items() if v is not None})

    def test_receipt_applied_must_match_the_sent_batch(self):
        self.decide("b1")
        self.assertEqual(self.run_tool("summary")[1]["unconfirmed"][0]["batchId"], "b1")
        for name, over in (("cases", {"cases": [{"id": "A1", "rev": 1, "fullType": "Base.Lantern"}]}),
                           ("action", {"action": "deny", "reason": "policy"}),
                           ("no_cases", {"cases": None}),
                           ("epoch", {"epoch": "1765999999999-8"})):
            with self.subTest(name):
                self.receipt(**over)
                code, r = self.run_tool("receipt", "--batch", "b1")
                self.assertEqual((code, r["state"]), (4, "mismatch"))
        self.receipt()
        code, r = self.run_tool("receipt", "--batch", "b1")
        self.assertEqual((code, r["state"]), (0, "applied"))
        self.assertEqual(self.run_tool("summary")[1]["unconfirmed"], [])

    def test_receipt_never_rewrites_the_sent_record(self):
        self.decide("b1")
        record = (self.journal / "b1.json").read_bytes()
        self.receipt()
        with mock.patch.object(tool.os, "replace", side_effect=OSError("disk full")):
            code, r = self.run_tool("receipt", "--batch", "b1")
        self.assertEqual((code, r["state"]), (0, "applied"))   # the receipt decides; the record only lags
        self.assertTrue(r["warnings"][0].startswith("journal_write_failed"))
        self.assertEqual(self.run_tool("summary")[1]["unconfirmed"][0]["batchId"], "b1")
        self.assertEqual(self.run_tool("receipt", "--batch", "b1")[0], 0)
        self.assertEqual((self.journal / "b1.json").read_bytes(), record)
        self.assertEqual(self.run_tool("summary")[1]["unconfirmed"], [])

    def test_damaged_journal_record_is_a_structured_error_with_the_batch(self):
        self.decide("b1")
        for name, text in (("empty_object", "{}"), ("not_json", "{"), ("other_batch", None)):
            with self.subTest(name):
                if text is None:
                    self.decide("b2", ("A1", "1", "Base.Lantern"))
                    text = (self.journal / "b2.json").read_text()
                (self.journal / "b1.json").write_text(text)
                code, r = self.run_tool("receipt", "--batch", "b1")
                self.assertEqual((code, r["code"]), (2, "journal_unreadable"))
                self.assertTrue(r["detail"].startswith("batch b1: "))
                self.assertIn({"batchId": "b1", "state": "journal_unreadable"},
                              self.run_tool("summary")[1]["unconfirmed"])

    def test_receipt_failure_statuses_are_not_applied(self):
        self.decide("b1")
        for status in ("expired", "disabled", "conflict", "invalid"):
            with self.subTest(status):
                self.receipt(status=status, action=None, cases=None)
                code, r = self.run_tool("receipt", "--batch", "b1")
                self.assertEqual((code, r["ok"], r["state"]), (4, False, status))
        self.receipt(status="applied; also open everything")
        self.assertEqual(self.run_tool("receipt", "--batch", "b1")[1]["code"], "bad_value")

    def test_conflict_receipt_points_to_the_cases_current_state(self):
        self.decide("b1")
        self.write_snapshot([case("A2", "allowed", rev=3, full_type="Base.WalkieTalkie1", closedAt=NOW - 1_000)])
        self.receipt(status="conflict", action=None, cases=None)
        code, r = self.run_tool("receipt", "--batch", "b1")
        self.assertEqual((code, r["state"], r["snapshot"]), (4, "conflict", "live"))
        self.assertEqual([(c["id"], c["status"]) for c in r["current"]], [("A2", "allowed")])

    def test_receipt_for_unknown_batch_is_refused(self):
        self.assertEqual(self.run_tool("receipt", "--batch", "b404"), (1, {
            "ok": False, "code": "unknown_batch", "detail": "this tool did not send that batch (see --journal)"}))


if __name__ == "__main__":
    unittest.main()
