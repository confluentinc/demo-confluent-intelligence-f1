"""Tests for terraform/aws-shared/scripts/confluent_egress_ips.py (no network)."""

import importlib.util
import io
import json
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "terraform/aws-shared/scripts/confluent_egress_ips.py"
spec = importlib.util.spec_from_file_location("confluent_egress_ips", SCRIPT)
egress = importlib.util.module_from_spec(spec)
spec.loader.exec_module(egress)

ENV = {"TF_VAR_confluent_cloud_api_key": "k", "TF_VAR_confluent_cloud_api_secret": "s"}


def page(prefixes, next_url=None):
    return {
        "data": [{"ip_prefix": p} for p in prefixes],
        "metadata": {"next": next_url},
    }


def run(pages, query=None):
    """Run main() with get_json returning `pages` in order; return (code, stdout)."""
    query = query or {"cloud": "AWS", "region": "us-east-1"}
    out = io.StringIO()
    with (
        mock.patch.dict("os.environ", ENV, clear=True),
        mock.patch("sys.stdin", io.StringIO(json.dumps(query))),
        mock.patch("sys.stdout", out),
        mock.patch.object(egress, "get_json", side_effect=list(pages)) as gj,
    ):
        try:
            egress.main()
            code = 0
        except SystemExit as e:
            code = e.code
    return code, out.getvalue(), gj


class EgressIpTests(unittest.TestCase):
    def test_follows_pagination_and_dedupes(self):
        code, out, gj = run(
            [
                page(["3.1.1.1/32", "3.1.1.2/32"], next_url="https://api.confluent.cloud/next"),
                page(["3.1.1.2/32", "52.0.0.9/32"]),
            ]
        )
        self.assertEqual(code, 0)
        result = json.loads(out)
        self.assertEqual(result["count"], "3")
        self.assertEqual(result["cidrs"], "3.1.1.1/32,3.1.1.2/32,52.0.0.9/32")
        self.assertEqual(gj.call_count, 2)

    def test_adjacent_ranges_are_collapsed(self):
        code, out, _ = run([page(["10.0.0.0/32", "10.0.0.1/32"])])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out)["cidrs"], "10.0.0.0/31")

    def test_empty_result_fails_closed(self):
        code, out, _ = run([page([])])
        self.assertEqual(code, 1)
        self.assertEqual(out, "")

    def test_catch_all_range_is_refused(self):
        code, out, _ = run([page(["0.0.0.0/0", "3.1.1.1/32"])])
        self.assertEqual(code, 1)
        self.assertEqual(out, "")

    def test_ignores_malformed_and_ipv6(self):
        code, out, _ = run([page(["not-a-cidr", "2001:db8::/32", "3.1.1.1/32"])])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out)["cidrs"], "3.1.1.1/32")

    def test_missing_credentials_fail(self):
        with (
            mock.patch.dict("os.environ", {}, clear=True),
            mock.patch("sys.stdin", io.StringIO('{"cloud":"AWS","region":"us-east-1"}')),
            self.assertRaises(SystemExit) as ctx,
        ):
            egress.main()
        self.assertEqual(ctx.exception.code, 1)

    def test_query_requires_cloud_and_region(self):
        code, _, _ = run([page(["3.1.1.1/32"])], query={"cloud": "AWS"})
        self.assertEqual(code, 1)


if __name__ == "__main__":
    unittest.main()
