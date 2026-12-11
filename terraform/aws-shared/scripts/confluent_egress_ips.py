#!/usr/bin/env python3
"""Fetch Confluent Cloud connector egress IP ranges for a cloud/region.

Used as a Terraform `external` data source (see ../main.tf). The managed
Postgres CDC connector runs in Confluent's network, so the shared Postgres host
only needs to accept connections from these ranges.

Protocol (hashicorp/external):
  stdin   JSON object of strings: {"cloud": "AWS", "region": "us-east-1",
          "services": "CONNECT"}  (services is optional, default CONNECT)
  stdout  JSON object of strings: {"cidrs": "a,b,c", "count": "3"}
  exit 1  with a message on stderr on any failure.

Credentials come from the process environment (TF_VAR_confluent_cloud_api_key /
TF_VAR_confluent_cloud_api_secret, which the demo already requires), NOT from
the data source query, so the secret never lands in Terraform state.

It fails closed: an API error or an empty result aborts the apply instead of
returning an empty list, so the database is never opened wider by accident.

Source: GET https://api.confluent.cloud/networking/v1/ip-addresses
        (Cloud API key, HTTP Basic auth). Stdlib only.
"""

import base64
import ipaddress
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

API = "https://api.confluent.cloud/networking/v1/ip-addresses"
MAX_PAGES = 50
MAX_ATTEMPTS = 5


def fail(msg: str) -> "None":
    print(f"confluent_egress_ips: {msg}", file=sys.stderr)
    sys.exit(1)


def credentials() -> tuple[str, str]:
    for key_var, secret_var in (
        ("TF_VAR_confluent_cloud_api_key", "TF_VAR_confluent_cloud_api_secret"),
        ("CONFLUENT_CLOUD_API_KEY", "CONFLUENT_CLOUD_API_SECRET"),
    ):
        key, secret = os.environ.get(key_var), os.environ.get(secret_var)
        if key and secret:
            return key, secret
    fail(
        "no Confluent Cloud API credentials in the environment "
        "(set TF_VAR_confluent_cloud_api_key / TF_VAR_confluent_cloud_api_secret)"
    )
    raise AssertionError  # unreachable


def get_json(url: str, auth: str) -> dict:
    req = urllib.request.Request(
        url, headers={"Authorization": f"Basic {auth}", "Accept": "application/json"}
    )
    for attempt in range(1, MAX_ATTEMPTS + 1):
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                return json.load(resp)
        except urllib.error.HTTPError as e:
            if e.code == 429 and attempt < MAX_ATTEMPTS:
                time.sleep(min(int(e.headers.get("Retry-After", "2") or 2), 30))
                continue
            if e.code in (401, 403):
                fail(f"Confluent API rejected the Cloud API key (HTTP {e.code})")
            fail(f"Confluent API returned HTTP {e.code} for {url.split('?')[0]}")
        except (urllib.error.URLError, TimeoutError) as e:
            if attempt < MAX_ATTEMPTS:
                time.sleep(2 * attempt)
                continue
            fail(f"could not reach the Confluent API: {e}")
    raise AssertionError  # unreachable


def main() -> None:
    try:
        query = json.load(sys.stdin)
    except json.JSONDecodeError:
        fail("stdin was not valid JSON")
    cloud = query.get("cloud", "")
    region = query.get("region", "")
    services = query.get("services") or "CONNECT"
    if not cloud or not region:
        fail("query must include 'cloud' and 'region'")

    key, secret = credentials()
    auth = base64.b64encode(f"{key}:{secret}".encode()).decode()

    params = urllib.parse.urlencode(
        {
            "cloud": cloud,
            "region": region,
            "services": services,
            "address_type": "EGRESS",
            "page_size": 100,
        }
    )
    url: str | None = f"{API}?{params}"
    networks: set[ipaddress.IPv4Network] = set()
    for _ in range(MAX_PAGES):
        if not url:
            break
        body = get_json(url, auth)
        for item in body.get("data", []):
            prefix = item.get("ip_prefix", "")
            try:
                net = ipaddress.ip_network(prefix, strict=False)
            except ValueError:
                continue
            if net.version == 4:
                networks.add(net)
        url = (body.get("metadata") or {}).get("next") or None
    else:
        fail(f"more than {MAX_PAGES} pages of results; refusing to continue")

    if not networks:
        fail(
            f"the API returned no {services} egress addresses for {cloud}/{region}. "
            "Check the region, or set the connector region explicitly."
        )
    # Never hand back a catch-all range, whatever the API says.
    if any(n.prefixlen == 0 for n in networks):
        fail("the API returned a /0 range; refusing to open the database to it")

    # Merge adjacent/overlapping ranges to keep the security-group rule count down.
    merged = sorted(ipaddress.collapse_addresses(networks))
    cidrs = [str(n) for n in merged]
    json.dump({"cidrs": ",".join(cidrs), "count": str(len(cidrs))}, sys.stdout)


if __name__ == "__main__":
    main()
