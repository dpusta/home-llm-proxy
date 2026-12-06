#!/usr/bin/env python3
"""Publish this instance's public IPv4 (and ACME DNS-01 TXT records) to Route 53.

Zero third-party dependencies (stdlib SigV4 signing; no AWS CLI needed).
"""
from __future__ import annotations

import datetime as dt
import hashlib
import hmac
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

ENV_FILE = os.environ.get("HOME_LLM_AWS_ENV", "/etc/home-llm-proxy/aws.env")
R53 = "https://route53.amazonaws.com"
NS = {"r53": "https://route53.amazonaws.com/doc/2013-04-01/"}


def load_env(path: str) -> None:
    if not os.path.isfile(path):
        return
    with open(path, encoding="utf-8") as fh:
        for raw in fh:
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, val = line.split("=", 1)
            val = val.strip()
            if len(val) >= 2 and val[0] == val[-1] and val[0] in "'\"":
                val = val[1:-1]
            os.environ.setdefault(key.strip(), val)


def public_ip() -> str:
    req = urllib.request.Request(
        "http://169.254.169.254/opc/v2/vnics/",
        headers={"Authorization": "Bearer Oracle"},
    )
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            data = json.load(resp)
        if isinstance(data, list):
            for item in data:
                ip = (item or {}).get("publicIp") or ""
                if ip:
                    return ip
    except Exception:
        pass
    with urllib.request.urlopen("https://ifconfig.me", timeout=10) as resp:
        return resp.read().decode().strip()


def canonical_query(params: dict[str, str]) -> str:
    items = sorted((k, v) for k, v in params.items())
    return urllib.parse.urlencode(items, quote_via=urllib.parse.quote)


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sign(key: bytes, msg: str) -> bytes:
    return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).digest()


def aws_request(
    method: str,
    path: str,
    query: str,
    body: bytes,
    access_key: str,
    secret_key: str,
) -> bytes:
    now = dt.datetime.now(dt.timezone.utc)
    amz_date = now.strftime("%Y%m%dT%H%M%SZ")
    datestamp = now.strftime("%Y%m%d")
    region = "us-east-1"
    service = "route53"
    host = "route53.amazonaws.com"
    payload_hash = sha256_hex(body)
    canonical_headers = f"host:{host}\nx-amz-date:{amz_date}\n"
    signed_headers = "host;x-amz-date"
    canonical_request = "\n".join(
        [
            method,
            path,
            query,
            canonical_headers,
            signed_headers,
            payload_hash,
        ]
    )
    credential_scope = f"{datestamp}/{region}/{service}/aws4_request"
    string_to_sign = "\n".join(
        [
            "AWS4-HMAC-SHA256",
            amz_date,
            credential_scope,
            sha256_hex(canonical_request.encode("utf-8")),
        ]
    )
    k_date = sign(("AWS4" + secret_key).encode("utf-8"), datestamp)
    k_region = hmac.new(k_date, region.encode(), hashlib.sha256).digest()
    k_service = hmac.new(k_region, service.encode(), hashlib.sha256).digest()
    k_signing = hmac.new(k_service, b"aws4_request", hashlib.sha256).digest()
    signature = hmac.new(k_signing, string_to_sign.encode(), hashlib.sha256).hexdigest()
    auth = (
        f"AWS4-HMAC-SHA256 Credential={access_key}/{credential_scope}, "
        f"SignedHeaders={signed_headers}, Signature={signature}"
    )
    url = R53 + path + (("?" + query) if query else "")
    req = urllib.request.Request(url, data=body if method != "GET" else None, method=method)
    req.add_header("x-amz-date", amz_date)
    req.add_header("Authorization", auth)
    req.add_header("x-amz-content-sha256", payload_hash)
    if method != "GET":
        req.add_header("Content-Type", "application/xml")
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return resp.read()
    except urllib.error.HTTPError as exc:
        err = exc.read().decode("utf-8", "replace")
        raise SystemExit(f"route53 {method} {path} failed: {exc.code}\n{err}") from exc


def text(el: ET.Element | None) -> str:
    return (el.text or "").strip() if el is not None else ""


def find_zone_id(zone_name: str, access_key: str, secret_key: str) -> str:
    wanted = zone_name if zone_name.endswith(".") else zone_name + "."
    q = canonical_query({"dnsname": wanted})
    xml = aws_request("GET", "/2013-04-01/hostedzonesbyname", q, b"", access_key, secret_key)
    root = ET.fromstring(xml)
    for zone in root.findall(".//r53:HostedZone", NS):
        name = text(zone.find("r53:Name", NS))
        zid = text(zone.find("r53:Id", NS)).split("/")[-1]
        if name == wanted:
            return zid
    first = root.find(".//r53:HostedZone/r53:Id", NS)
    if first is None:
        raise SystemExit(f"no hosted zone for {zone_name}")
    return text(first).split("/")[-1]


def current_a(zone_id: str, fqdn: str, access_key: str, secret_key: str) -> str:
    q = canonical_query({"name": fqdn, "type": "A", "maxitems": "1"})
    xml = aws_request(
        "GET",
        f"/2013-04-01/hostedzone/{zone_id}/rrset",
        q,
        b"",
        access_key,
        secret_key,
    )
    root = ET.fromstring(xml)
    for rrset in root.findall(".//r53:ResourceRecordSet", NS):
        if text(rrset.find("r53:Name", NS)) == fqdn and text(rrset.find("r53:Type", NS)) == "A":
            val = rrset.find("r53:ResourceRecords/r53:ResourceRecord/r53:Value", NS)
            return text(val)
    return ""


def change_rrset(
    action: str,
    zone_id: str,
    fqdn: str,
    rtype: str,
    values: list[str],
    ttl: int,
    access_key: str,
    secret_key: str,
    comment: str,
) -> None:
    recs = "".join(
        f"<ResourceRecord><Value>{v}</Value></ResourceRecord>" for v in values
    )
    body = f"""<?xml version="1.0" encoding="UTF-8"?>
<ChangeResourceRecordSetsRequest xmlns="https://route53.amazonaws.com/doc/2013-04-01/">
  <ChangeBatch>
    <Comment>{comment}</Comment>
    <Changes>
      <Change>
        <Action>{action}</Action>
        <ResourceRecordSet>
          <Name>{fqdn}</Name>
          <Type>{rtype}</Type>
          <TTL>{ttl}</TTL>
          <ResourceRecords>
            {recs}
          </ResourceRecords>
        </ResourceRecordSet>
      </Change>
    </Changes>
  </ChangeBatch>
</ChangeResourceRecordSetsRequest>
""".encode()
    aws_request(
        "POST",
        f"/2013-04-01/hostedzone/{zone_id}/rrset/",
        "",
        body,
        access_key,
        secret_key,
    )


def upsert_a(zone_id: str, fqdn: str, ip: str, ttl: int, access_key: str, secret_key: str) -> None:
    change_rrset(
        "UPSERT", zone_id, fqdn, "A", [ip], ttl, access_key, secret_key, "home-llm-proxy ddns"
    )


def current_txt(zone_id: str, fqdn: str, access_key: str, secret_key: str) -> tuple[list[str], int]:
    q = canonical_query({"name": fqdn, "type": "TXT", "maxitems": "8"})
    xml = aws_request(
        "GET",
        f"/2013-04-01/hostedzone/{zone_id}/rrset",
        q,
        b"",
        access_key,
        secret_key,
    )
    root = ET.fromstring(xml)
    wanted = fqdn if fqdn.endswith(".") else fqdn + "."
    for rrset in root.findall(".//r53:ResourceRecordSet", NS):
        if text(rrset.find("r53:Name", NS)) != wanted:
            continue
        if text(rrset.find("r53:Type", NS)) != "TXT":
            continue
        ttl = int(text(rrset.find("r53:TTL", NS)) or "60")
        vals = []
        for rec in rrset.findall("r53:ResourceRecords/r53:ResourceRecord/r53:Value", NS):
            vals.append(text(rec).strip('"'))
        return vals, ttl
    return [], 60


def txt_quoted(value: str) -> str:
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def wait_txt(name: str, value: str, timeout: int = 90) -> None:
    url = "https://cloudflare-dns.com/dns-query?name=%s&type=TXT" % name.rstrip(".")
    deadline = time.time() + timeout
    while time.time() < deadline:
        req = urllib.request.Request(url, headers={"Accept": "application/dns-json"})
        try:
            with urllib.request.urlopen(req, timeout=10) as resp:
                data = json.load(resp)
        except Exception:
            data = {}
        for ans in data.get("Answer") or []:
            if ans.get("type") != 16:
                continue
            got = str(ans.get("data") or "").replace('"', "").strip()
            if got == value:
                print(f"dns txt {name} visible")
                return
        time.sleep(5)
    print(f"dns txt {name} not visible after {timeout}s; continuing")


def require_host() -> str:
    host = os.environ.get("PROXY_HOST", "").strip().rstrip(".")
    if not host:
        raise SystemExit(f"set PROXY_HOST in {ENV_FILE}")
    return host


def zone_id_for(access_key: str, secret_key: str) -> str:
    host = require_host()
    zone_name = os.environ.get("HOSTED_ZONE_NAME") or (
        host.split(".", 1)[1] if "." in host else host
    )
    return os.environ.get("HOSTED_ZONE_ID") or find_zone_id(zone_name, access_key, secret_key)


def require_keys() -> tuple[str, str]:
    access_key = os.environ.get("AWS_ACCESS_KEY_ID", "")
    secret_key = os.environ.get("AWS_SECRET_ACCESS_KEY", "")
    if not access_key or not secret_key:
        raise SystemExit(f"set AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY in {ENV_FILE}")
    return access_key, secret_key


def acme_auth() -> None:
    domain = os.environ.get("CERTBOT_DOMAIN", "").strip()
    token = os.environ.get("CERTBOT_VALIDATION", "").strip()
    if not domain or not token:
        raise SystemExit("CERTBOT_DOMAIN and CERTBOT_VALIDATION are required")
    access_key, secret_key = require_keys()
    zone_id = zone_id_for(access_key, secret_key)
    fqdn = f"_acme-challenge.{domain.rstrip('.')}."
    change_rrset(
        "UPSERT",
        zone_id,
        fqdn,
        "TXT",
        [txt_quoted(token)],
        60,
        access_key,
        secret_key,
        "home-llm-proxy acme",
    )
    print(f"dns txt {fqdn} upserted")
    wait_txt(fqdn, token)


def acme_cleanup() -> None:
    domain = os.environ.get("CERTBOT_DOMAIN", "").strip()
    if not domain:
        return
    access_key, secret_key = require_keys()
    zone_id = zone_id_for(access_key, secret_key)
    fqdn = f"_acme-challenge.{domain.rstrip('.')}."
    vals, ttl = current_txt(zone_id, fqdn, access_key, secret_key)
    if not vals:
        print(f"dns txt {fqdn} already gone")
        return
    try:
        change_rrset(
            "DELETE",
            zone_id,
            fqdn,
            "TXT",
            [txt_quoted(v) for v in vals],
            ttl,
            access_key,
            secret_key,
            "home-llm-proxy acme cleanup",
        )
        print(f"dns txt {fqdn} deleted")
    except SystemExit as exc:
        print(f"dns txt {fqdn} delete skipped: {exc}")


def ddns() -> None:
    access_key, secret_key = require_keys()
    host = require_host()
    ttl = int(os.environ.get("TTL", "60"))
    ip = public_ip()
    if not re.fullmatch(r"(\d{1,3}\.){3}\d{1,3}", ip):
        raise SystemExit(f"could not determine public IPv4: {ip}")

    zone_id = zone_id_for(access_key, secret_key)
    fqdn = host + "."
    existing = current_a(zone_id, fqdn, access_key, secret_key)
    if existing == ip:
        print(f"dns {host} already {ip}")
        return
    upsert_a(zone_id, fqdn, ip, ttl, access_key, secret_key)
    print(f"dns {host} {existing or 'none'} -> {ip} (ttl={ttl})")


def main() -> None:
    load_env(ENV_FILE)
    cmd = sys.argv[1] if len(sys.argv) > 1 else "ddns"
    if cmd == "ddns":
        ddns()
    elif cmd == "acme-auth":
        acme_auth()
    elif cmd == "acme-cleanup":
        acme_cleanup()
    else:
        raise SystemExit(f"usage: {sys.argv[0]} [ddns|acme-auth|acme-cleanup]")


if __name__ == "__main__":
    main()
